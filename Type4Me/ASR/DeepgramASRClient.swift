import Foundation
import os

enum DeepgramASRError: Error, LocalizedError, Equatable {
    case unsupportedProvider
    case handshakeTimedOut
    case closedBeforeHandshake(code: Int, reason: String?)
    case closed(code: Int, reason: String?)

    var errorDescription: String? {
        switch self {
        case .unsupportedProvider:
            return L("Deepgram 识别配置无效", "DeepgramASRClient requires DeepgramASRConfig")
        case .handshakeTimedOut:
            return L("Deepgram 握手超时", "Deepgram WebSocket handshake timed out")
        case .closedBeforeHandshake(let code, let reason):
            if let reason, !reason.isEmpty {
                return L("Deepgram 连接在握手完成前关闭（\(code)）：\(reason)", "Deepgram WebSocket closed before handshake completed (\(code)): \(reason)")
            }
            return L("Deepgram 连接在握手完成前关闭（\(code)）", "Deepgram WebSocket closed before handshake completed (\(code))")
        case .closed(let code, let reason):
            if let reason, !reason.isEmpty {
                return L("Deepgram 连接意外关闭（\(code)）：\(reason)", "Deepgram WebSocket closed unexpectedly (\(code)): \(reason)")
            }
            return L("Deepgram 连接意外关闭（\(code)）", "Deepgram WebSocket closed unexpectedly (\(code))")
        }
    }

    static func unexpectedClose(
        code: URLSessionWebSocketTask.CloseCode,
        reason: String?
    ) -> DeepgramASRError? {
        switch code {
        case .normalClosure, .goingAway, .noStatusReceived:
            return nil
        default:
            return .closed(code: Int(code.rawValue), reason: reason)
        }
    }
}

actor DeepgramCloseTracker {

    private var closeError: DeepgramASRError?

    func recordClose(
        code: URLSessionWebSocketTask.CloseCode,
        reason: String?
    ) {
        guard closeError == nil,
              let error = DeepgramASRError.unexpectedClose(code: code, reason: reason)
        else { return }
        closeError = error
    }

    func consumeCloseError() -> DeepgramASRError? {
        defer { closeError = nil }
        return closeError
    }
}

actor DeepgramASRClient: SpeechRecognizer {

    private let logger = Logger(
        subsystem: "com.mytype.asr",
        category: "DeepgramASRClient"
    )

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var session: URLSession?
    private var sessionDelegate: DeepgramWebSocketDelegate?
    private var closeTracker: DeepgramCloseTracker?

    private var eventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var _events: AsyncStream<RecognitionEvent>?

    private var confirmedSegments: [String] = []
    private var lastTranscript: RecognitionTranscript = .empty
    private var audioPacketCount = 0
    private var didRequestClose = false
    private var connectionGate: DeepgramConnectionGate?

    var events: AsyncStream<RecognitionEvent> {
        if let existing = _events {
            return existing
        }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream
        return stream
    }

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions = ASRRequestOptions()) async throws {
        guard let deepgramConfig = config as? DeepgramASRConfig else {
            throw DeepgramASRError.unsupportedProvider
        }

        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream

        let url = try DeepgramProtocol.buildWebSocketURL(
            config: deepgramConfig,
            options: options
        )
        var request = URLRequest(url: url)
        if DeepgramProtocol.usesStandardAuthorization(for: deepgramConfig.baseURL) {
            request.setValue("Token \(deepgramConfig.apiKey)", forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(deepgramConfig.apiKey, forHTTPHeaderField: "X-API-Key")
        }

        let connectionGate = DeepgramConnectionGate()
        let closeTracker = DeepgramCloseTracker()
        let delegate = DeepgramWebSocketDelegate(
            connectionGate: connectionGate,
            closeTracker: closeTracker
        )
        let session = URLSession(configuration: options.urlSessionConfiguration, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.resume()

        self.connectionGate = connectionGate
        self.closeTracker = closeTracker
        sessionDelegate = delegate
        self.session = session
        webSocketTask = task
        confirmedSegments = []
        lastTranscript = .empty
        audioPacketCount = 0
        didRequestClose = false

        try await connectionGate.waitUntilOpen(timeout: .seconds(5))
        logger.info("Deepgram WebSocket connected: \(url.absoluteString, privacy: .private(mask: .hash))")
        startReceiveLoop()
    }

    func sendAudio(_ data: Data) async throws {
        guard let task = webSocketTask else { return }
        try await task.send(.data(data))
        audioPacketCount += 1
    }

    func endAudio() async throws {
        guard let task = webSocketTask else { return }
        didRequestClose = true
        do {
            try await task.send(.string(DeepgramProtocol.closeStreamMessage()))
        } catch {
            didRequestClose = false
            throw error
        }
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        sessionDelegate = nil
        closeTracker = nil
        eventContinuation?.finish()
        eventContinuation = nil
        _events = nil
        connectionGate = nil
        confirmedSegments = []
        lastTranscript = .empty
        audioPacketCount = 0
        didRequestClose = false
        logger.info("Deepgram disconnected")
    }

    private func startReceiveLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    guard let task = await self.webSocketTask else { break }
                    let message = try await task.receive()
                    await self.handleMessage(message)
                } catch {
                    if Task.isCancelled {
                        break
                    }

                    logger.info("Deepgram receive loop ended: \(String(describing: error), privacy: .public)")
                    let didRequestClose = await self.didRequestClose
                    let audioPacketCount = await self.audioPacketCount
                    if let closeError = await self.closeTracker?.consumeCloseError() {
                        await self.emitEvent(.error(closeError))
                        await self.emitEvent(.completed)
                    } else if didRequestClose || audioPacketCount > 0 {
                        await self.emitSessionFinalAfterCleanClose()
                        await self.emitEvent(.completed)
                    } else {
                        await self.emitEvent(.error(error))
                        await self.emitEvent(.completed)
                    }
                    break
                }
            }

            await self.eventContinuation?.finish()
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        do {
            let data: Data
            switch message {
            case .data(let payload):
                data = payload
            case .string(let text):
                data = Data(text.utf8)
            @unknown default:
                return
            }

            guard let event = try DeepgramProtocol.parseServerEvent(
                from: data,
                confirmedSegments: confirmedSegments
            ) else { return }
            switch event {
            case .transcript(let update):
                confirmedSegments = update.confirmedSegments
                guard update.transcript != lastTranscript else { return }
                lastTranscript = update.transcript

                logger.info(
                    "Deepgram transcript update confirmed=\(update.transcript.confirmedSegments.count) partial=\(update.transcript.partialText.count) final=\(update.transcript.isFinal)"
                )
                emitEvent(.transcript(update.transcript))
            case .metadata:
                guard didRequestClose else { return }
                if let transcript = DeepgramProtocol.sessionFinalTranscript(
                    for: event, transcript: lastTranscript, requestedEnd: didRequestClose
                ) {
                    lastTranscript = transcript
                    emitEvent(.transcript(transcript))
                }
                emitEvent(.completed)
                eventContinuation?.finish()
            }
        } catch {
            logger.error("Deepgram decode error: \(String(describing: error), privacy: .public)")
            emitEvent(.error(error))
        }
    }

    private func emitEvent(_ event: RecognitionEvent) {
        eventContinuation?.yield(event)
    }

    /// Accepts only a requested, normal server close after all provisional text was finalized.
    ///
    /// Args:
    ///   transcript: Latest complete transcript projection.
    ///   requestedEnd: Whether this client sent CloseStream after its audio.
    ///   closeCode: Native WebSocket close code supplied by URLSession.
    /// Returns:
    ///   A recording-level final snapshot, or nil for an unproven or truncated close.
    nonisolated static func sessionFinalTranscript(
        _ transcript: RecognitionTranscript, requestedEnd: Bool,
        closeCode: URLSessionWebSocketTask.CloseCode
    ) -> RecognitionTranscript? {
        guard requestedEnd, closeCode == .normalClosure,
              transcript.isFinal, transcript.partialText.isEmpty else { return nil }
        return transcript.completingSession()
    }

    /// Emits successful closure evidence without treating transport errors as final recognition.
    private func emitSessionFinalAfterCleanClose() {
        guard let transcript = Self.sessionFinalTranscript(
            lastTranscript, requestedEnd: didRequestClose,
            closeCode: webSocketTask?.closeCode ?? .invalid
        ) else { return }
        lastTranscript = transcript
        emitEvent(.transcript(transcript))
    }
}

final class DeepgramWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate {

    private let connectionGate: DeepgramConnectionGate
    private let closeTracker: DeepgramCloseTracker

    init(
        connectionGate: DeepgramConnectionGate,
        closeTracker: DeepgramCloseTracker = DeepgramCloseTracker()
    ) {
        self.connectionGate = connectionGate
        self.closeTracker = closeTracker
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        Task {
            await connectionGate.markOpen()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        Task {
            await connectionGate.markFailure(error)
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        // Only report failure if handshake hasn't completed yet.
        // Post-handshake closes are normal session endings, not errors.
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) }
        Task {
            if await !connectionGate.hasOpened {
                await connectionGate.markFailure(
                    DeepgramASRError.closedBeforeHandshake(
                        code: Int(closeCode.rawValue),
                        reason: reasonText
                    )
                )
                return
            }

            await closeTracker.recordClose(code: closeCode, reason: reasonText)
        }
    }
}
