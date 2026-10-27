import Foundation
import os

enum ElevenLabsASRError: Error, LocalizedError {
    case unsupportedProvider
    case handshakeTimedOut
    case commitTimedOut
    case sessionClosed
    case unexpectedCommit
    case closedBeforeHandshake(code: Int, reason: String?)

    var errorDescription: String? {
        switch self {
        case .unsupportedProvider:
            return L("ElevenLabs 识别配置无效", "ElevenLabsASRClient requires ElevenLabsASRConfig")
        case .handshakeTimedOut:
            return L("ElevenLabs 握手超时", "ElevenLabs WebSocket handshake timed out")
        case .commitTimedOut:
            return L("ElevenLabs 未及时确认这段录音", "ElevenLabs did not acknowledge the audio segment in time")
        case .sessionClosed:
            return L("ElevenLabs 识别连接已结束", "ElevenLabs recognition session has ended")
        case .unexpectedCommit:
            return L("ElevenLabs 返回了无法对应的录音回执", "ElevenLabs returned an unmatched audio acknowledgment")
        case .closedBeforeHandshake(let code, let reason):
            if let reason, !reason.isEmpty {
                return L("ElevenLabs 连接在握手前关闭（\(code)）：\(reason)", "ElevenLabs WebSocket closed before handshake (\(code)): \(reason)")
            }
            return L("ElevenLabs 连接在握手前关闭（\(code)）", "ElevenLabs WebSocket closed before handshake (\(code))")
        }
    }
}

protocol ElevenLabsWebSocketTransport: Sendable {
    func start() async
    func send(_ message: String) async throws
    func receive() async throws -> Data
    func close() async
}

typealias ElevenLabsWebSocketTransportFactory = @Sendable (
    URLRequest, URLSessionConfiguration, ElevenLabsConnectionGate
) -> any ElevenLabsWebSocketTransport

actor ElevenLabsASRClient: SpeechRecognizer {
    private struct PendingCommit {
        let isFinal: Bool
        let gate: ElevenLabsResponseGate
    }

    private let logger = Logger(subsystem: "com.mytype.asr", category: "ElevenLabsASRClient")
    private let transportFactory: ElevenLabsWebSocketTransportFactory
    private let commitTimeout: Duration
    private var transport: (any ElevenLabsWebSocketTransport)?
    private var receiveTask: Task<Void, Never>?
    private var connectionGate: ElevenLabsConnectionGate?
    private var eventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var _events: AsyncStream<RecognitionEvent>?
    private var confirmedSegments: [String] = []
    private var lastTranscript: RecognitionTranscript = .empty
    private var uncommittedPCMBytes = 0
    private var pendingCommit: PendingCommit?
    private var didRequestClose = false
    private var didComplete = false
    private var failure: Error?
    private var languageCode = ""
    private var operationTail: Task<Void, Error>?
    private var operationTailID: UUID?
    private var operations: [UUID: Task<Void, Error>] = [:]
    private var cleanupTask: Task<Void, Never>?

    /// Creates a client with a per-session transport and bounded commit wait.
    ///
    /// Args:
    ///   commitTimeout: Maximum wait for a segment receipt, without timing guesses.
    ///   transportFactory: Injectable WebSocket transport for isolated lifecycle tests.
    init(
        commitTimeout: Duration = ElevenLabsProtocol.commitTimeout,
        transportFactory: @escaping ElevenLabsWebSocketTransportFactory = { request, configuration, gate in
            ElevenLabsURLSessionWebSocketTransport(request: request, configuration: configuration, gate: gate)
        }
    ) {
        self.commitTimeout = commitTimeout
        self.transportFactory = transportFactory
    }

    var events: AsyncStream<RecognitionEvent> {
        if let existing = _events { return existing }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream
        return stream
    }

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions = ASRRequestOptions()) async throws {
        guard let config = config as? ElevenLabsASRConfig else { throw ElevenLabsASRError.unsupportedProvider }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream
        let url = try ElevenLabsProtocol.buildWebSocketURL(config: config, options: options)
        var request = URLRequest(url: url)
        request.setValue(config.apiKey, forHTTPHeaderField: "xi-api-key")
        let gate = ElevenLabsConnectionGate()
        let transport = transportFactory(request, options.urlSessionConfiguration, gate)
        connectionGate = gate
        self.transport = transport
        languageCode = config.language
        confirmedSegments = []
        lastTranscript = .empty
        uncommittedPCMBytes = 0
        pendingCommit = nil
        didRequestClose = false
        didComplete = false
        failure = nil
        await transport.start()
        do {
            try await gate.waitUntilOpen(timeout: .seconds(5))
            try Task.checkCancellation()
            if let failure { throw failure }
            startReceiveLoop()
        } catch {
            await fail(error)
            throw error
        }
    }

    /// Uploads PCM in order, awaiting each intermediate commit before the next window.
    ///
    /// Args:
    ///   data: Mono 16 kHz Int16 PCM; sliced Data and whole-recording replay are supported.
    func sendAudio(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard !didRequestClose else { throw ElevenLabsASRError.sessionClosed }
        try await enqueue { try await self.upload(data) }
    }

    /// Waits for previously submitted audio and its segment receipts, then commits once.
    func endAudio() async throws {
        if didRequestClose {
            if let operationTail { try await operationTail.value }
            if let failure { throw failure }
            return
        }
        didRequestClose = true
        try await enqueue { try await self.commit(isFinal: true) }
    }

    /// Cancels only this client's transport, pending receipts, and queued uploads.
    func disconnect() async {
        await fail(CancellationError(), emitError: false)
        eventContinuation = nil
        _events = nil
        connectionGate = nil
        operationTail = nil
        operationTailID = nil
        logger.info("ElevenLabs disconnected")
    }

    /// Serializes upload and end requests even while the actor awaits a segment receipt.
    ///
    /// Args:
    ///   operation: The next wire operation in submission order.
    private func enqueue(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        if let failure { throw failure }
        guard transport != nil else { throw ElevenLabsASRError.sessionClosed }
        try Task.checkCancellation()
        let id = UUID()
        let previous = operationTail
        let task = Task {
            if let previous { try await previous.value }
            try Task.checkCancellation()
            try await operation()
        }
        operations[id] = task
        operationTail = task
        operationTailID = id
        defer {
            operations.removeValue(forKey: id)
            if operationTailID == id { operationTail = nil; operationTailID = nil }
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
                try Task.checkCancellation()
            } onCancel: {
                task.cancel()
                Task { await self.fail(CancellationError()) }
            }
        } catch {
            await fail(error)
            throw error
        }
    }

    /// Sends at most one configured audio window before requiring its commit receipt.
    private func upload(_ data: Data) async throws {
        var offset = data.startIndex
        while offset < data.endIndex {
            try Task.checkCancellation()
            if let failure { throw failure }
            if uncommittedPCMBytes == ElevenLabsProtocol.manualCommitWindowBytes {
                try await commit(isFinal: false)
            }
            guard let transport else { throw ElevenLabsASRError.sessionClosed }
            let length = min(
                ElevenLabsProtocol.audioChunkBytes,
                ElevenLabsProtocol.manualCommitWindowBytes - uncommittedPCMBytes,
                data.distance(from: offset, to: data.endIndex)
            )
            let next = data.index(offset, offsetBy: length)
            try await transport.send(ElevenLabsProtocol.audioChunkMessage(data.subdata(in: offset..<next)))
            uncommittedPCMBytes += length
            offset = next
        }
    }

    /// Installs the receipt gate before sending so an immediate reply cannot be lost.
    ///
    /// Args:
    ///   isFinal: Whether this is the user's end, rather than an intermediate window.
    private func commit(isFinal: Bool) async throws {
        if let failure { throw failure }
        guard let transport else { throw ElevenLabsASRError.sessionClosed }
        let gate = ElevenLabsResponseGate()
        pendingCommit = PendingCommit(isFinal: isFinal, gate: gate)
        try await transport.send(ElevenLabsProtocol.commitMessage())
        try await gate.wait(timeout: commitTimeout)
    }

    private func startReceiveLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    guard let transport = await self.transport else { break }
                    let data = try await transport.receive()
                    await self.handleMessage(data)
                } catch {
                    if !Task.isCancelled { await self.fail(error) }
                    break
                }
            }
        }
    }

    /// Applies segment text before releasing its upload gate; only the end receipt completes.
    private func handleMessage(_ data: Data) async {
        guard failure == nil, !didComplete else { return }
        do {
            guard let update = try ElevenLabsProtocol.makeTranscriptUpdate(
                from: data, confirmedSegments: confirmedSegments,
                isFinalCommit: pendingCommit?.isFinal == true, languageCode: languageCode
            ) else { return }
            if update.isCommitAcknowledgment, pendingCommit == nil {
                throw ElevenLabsASRError.unexpectedCommit
            }
            let receipt = update.isCommitAcknowledgment ? pendingCommit : nil
            confirmedSegments = update.confirmedSegments
            let value = receipt?.isFinal == true ? update.transcript.completingSession() : update.transcript
            if value != lastTranscript {
                lastTranscript = value
                eventContinuation?.yield(.transcript(value))
            }
            if let receipt {
                pendingCommit = nil
                uncommittedPCMBytes = 0
                if receipt.isFinal {
                    didComplete = true
                    eventContinuation?.yield(.completed)
                    eventContinuation?.finish()
                }
                await receipt.gate.succeed()
            }
        } catch {
            await fail(error)
        }
    }

    /// Resolves all local waiters before closing transport; failed commits never advance audio.
    ///
    /// Args:
    ///   error: Failure or cancellation that invalidates this recognition attempt.
    ///   emitError: Whether this is a failure to display, rather than an explicit disconnect.
    private func fail(_ error: Error, emitError: Bool = true) async {
        guard failure == nil else {
            await cleanupTask?.value
            return
        }
        failure = error
        let pending = pendingCommit
        pendingCommit = nil
        let transport = self.transport
        self.transport = nil
        receiveTask?.cancel()
        receiveTask = nil
        for operation in operations.values { operation.cancel() }
        if !didComplete {
            didComplete = true
            if emitError { eventContinuation?.yield(.error(error)) }
            eventContinuation?.yield(.completed)
            eventContinuation?.finish()
        }
        let connectionGate = self.connectionGate
        let cleanup = Task {
            await pending?.gate.fail(error)
            await connectionGate?.markFailure(error)
            await transport?.close()
        }
        cleanupTask = cleanup
        await cleanup.value
    }
}

// MARK: - Receipt and connection gates

actor ElevenLabsResponseGate {
    private var result: Result<Void, Error>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    /// Waits for a real receipt, with cancellation and a deadline that do not join stuck tasks.
    ///
    /// Args:
    ///   timeout: Maximum receipt wait.
    ///   timeoutError: The operation-specific error to report when the deadline expires.
    func wait(timeout: Duration, timeoutError: ElevenLabsASRError = .commitTimedOut) async throws {
        try Task.checkCancellation()
        let id = UUID()
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            self.fail(timeoutError)
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if let result { continuation.resume(with: result) }
                else { waiters[id] = continuation }
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { await self.fail(CancellationError()) }
        }
    }

    func succeed() { resolve(.success(())) }
    func fail(_ error: Error) { resolve(.failure(error)) }

    /// Resolves once, preserving replies that arrive before the waiter registers.
    private func resolve(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending { continuation.resume(with: result) }
    }
}

actor ElevenLabsConnectionGate {
    private let gate = ElevenLabsResponseGate()
    private(set) var isOpen = false
    var hasOpened: Bool { isOpen }

    func waitUntilOpen(timeout: Duration) async throws {
        try await gate.wait(timeout: timeout, timeoutError: .handshakeTimedOut)
    }

    func markOpen() async { isOpen = true; await gate.succeed() }
    func markFailure(_ error: Error) async { await gate.fail(error) }
}

private final class ElevenLabsURLSessionWebSocketTransport: ElevenLabsWebSocketTransport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let delegate: ElevenLabsWebSocketDelegate

    /// Owns the socket and its delegate for exactly one recognition session.
    init(request: URLRequest, configuration: URLSessionConfiguration, gate: ElevenLabsConnectionGate) {
        let delegate = ElevenLabsWebSocketDelegate(gate: gate)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.delegate = delegate
        self.session = session
        self.task = session.webSocketTask(with: request)
    }

    func start() async { task.resume() }
    func send(_ message: String) async throws { try await task.send(.string(message)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        case .string(let text): return Data(text.utf8)
        @unknown default: throw ElevenLabsASRError.sessionClosed
        }
    }
    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// MARK: - WebSocket Delegate

final class ElevenLabsWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {

    private let gate: ElevenLabsConnectionGate

    init(gate: ElevenLabsConnectionGate) { self.gate = gate }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        Task { await gate.markOpen() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { await gate.markFailure(error) }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) }
        Task {
            guard await !gate.hasOpened else { return }
            await gate.markFailure(ElevenLabsASRError.closedBeforeHandshake(code: Int(closeCode.rawValue), reason: reasonText))
        }
    }
}
