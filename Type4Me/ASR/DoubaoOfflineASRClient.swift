import Darwin
import Foundation

/// Streams PCM to an isolated native worker; the application never loads its engine image.
actor DoubaoOfflineASRClient: SpeechRecognizer {
    private let owner = UUID()
    private var stream: AsyncStream<RecognitionEvent>?
    private var continuation: AsyncStream<RecognitionEvent>.Continuation?
    private var connected = false
    private var ending = false

    deinit {
        let owner = owner
        Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
    }

    var events: AsyncStream<RecognitionEvent> {
        if let stream { return stream }
        return makeEventStream()
    }

    /// Initialize the installed runtime and begin a fresh recognition session.
    ///
    /// Args:
    ///   config: Local runtime directory captured when recording began.
    ///   options: Recognition settings; only the verified hotword context is forwarded.
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        guard !connected, let config = config as? DoubaoOfflineASRConfig else {
            throw DoubaoOfflineASRError.invalidConfiguration
        }
        let runtime = try config.validatedRuntime()
        let context = try DoubaoOfflineProtocol.beginPayload(hotwords: options.hotwords)
        _ = makeEventStream()
        guard let continuation else { throw DoubaoOfflineASRError.notReady }
        ending = false
        connected = true
        let owner = owner
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await DoubaoOfflineWorker.shared.begin(
                    owner: owner, runtime: runtime, context: context, events: continuation
                )
            } onCancel: {
                Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
            }
        } catch {
            connected = false
            continuation.finish()
            throw error
        }
    }

    /// Send ordered 16 kHz mono signed-16-bit little-endian audio with bounded frames.
    ///
    /// Args:
    ///   data: PCM bytes supplied by AudioCaptureEngine.
    func sendAudio(_ data: Data) async throws {
        guard connected, !ending else { throw DoubaoOfflineASRError.notReady }
        guard data.count.isMultiple(of: DoubaoOfflineLimits.bytesPerSample) else {
            throw DoubaoOfflineASRError.invalidAudio
        }
        let owner = owner
        try await withTaskCancellationHandler {
            var offset = 0
            while offset < data.count {
                try Task.checkCancellation()
                let end = min(offset + DoubaoOfflineLimits.maximumAudioFrameBytes, data.count)
                try await DoubaoOfflineWorker.shared.sendAudio(
                    owner: owner, data: data.subdata(in: offset..<end)
                )
                offset = end
            }
        } onCancel: {
            Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
        }
    }

    /// Flush final correction and await the worker's session-completed marker.
    func endAudio() async throws {
        guard connected else { throw DoubaoOfflineASRError.notReady }
        guard !ending else { return }
        ending = true
        let owner = owner
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await DoubaoOfflineWorker.shared.end(owner: owner)
        } onCancel: {
            Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
        }
    }

    /// Cancel active work, or return a completed worker to the bounded warm cache.
    func disconnect() async {
        connected = false
        ending = false
        await DoubaoOfflineWorker.shared.release(owner: owner)
        continuation?.finish()
    }

    /// Create a bounded event stream; every transcript is a complete replaceable snapshot.
    private func makeEventStream() -> AsyncStream<RecognitionEvent> {
        continuation?.finish()
        let pair = AsyncStream<RecognitionEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(DoubaoOfflineLimits.recognitionEventCapacity)
        )
        stream = pair.stream
        continuation = pair.continuation
        return pair.stream
    }
}

/// Owns one warm subprocess across recognizer instances, with one recording owner at a time.
private actor DoubaoOfflineWorker {
    static let shared = DoubaoOfflineWorker()

    private enum Phase { case idle, starting, recording, ending, completed }
    private enum WaitKind { case initialized, ready, completed }
    private struct PendingWrite {
        let data: Data
        var offset: Int = 0
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private var process: Process?
    private var generation: UUID?
    private var runtimeDirectory: URL?
    private var inputHandle: FileHandle?
    private var outputHandle: FileHandle?
    private var errorHandle: FileHandle?
    private var outputContinuation: AsyncStream<Data>.Continuation?
    private var errorContinuation: AsyncStream<Data>.Continuation?
    private var outputTask: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var initializationTimer: Task<Void, Never>?
    private var readyTimer: Task<Void, Never>?
    private var completionTimer: Task<Void, Never>?
    private var initializationWaiter: CheckedContinuation<Void, Error>?
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var completionWaiter: CheckedContinuation<Void, Error>?
    private var initialized = false
    private var ready = false
    private var phase = Phase.idle
    private var owner: UUID?
    private var sessionEvents: AsyncStream<RecognitionEvent>.Continuation?
    private var transcript = DoubaoOfflineTranscriptAccumulator()
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var pendingWrites: [PendingWrite] = []
    private var queuedBytes = 0
    private var lastFailure: Error?

    /// Claim the worker and wait for both process initialization and session readiness.
    ///
    /// Args:
    ///   owner: Unique recognizer identity, used to reject stale cleanup and writes.
    ///   runtime: Validated local executable and manifest.
    ///   context: Verified native set_context JSON.
    ///   events: Bounded recognition event destination.
    func begin(
        owner: UUID, runtime: DoubaoOfflineRuntime, context: Data,
        events: AsyncStream<RecognitionEvent>.Continuation
    ) async throws {
        try Task.checkCancellation()
        guard self.owner == nil || phase == .completed else { throw DoubaoOfflineASRError.busy }
        idleTask?.cancel()
        idleTask = nil
        if runtimeDirectory != runtime.directory || process?.isRunning != true {
            stopProcess(error: nil, cancel: false)
        }
        self.owner = owner
        sessionEvents = events
        transcript = DoubaoOfflineTranscriptAccumulator()
        lastFailure = nil
        ready = false
        phase = .starting
        do {
            if process == nil { try launch(runtime) }
            try await wait(for: .initialized, owner: owner)
            try checkOwner(owner)
            try await enqueue(.begin, payload: context)
            try await wait(for: .ready, owner: owner)
        } catch {
            if self.owner == owner { fail(error) }
            throw error
        }
    }

    /// Queue one PCM frame; backpressure never accumulates more than the configured bound.
    func sendAudio(owner: UUID, data: Data) async throws {
        try checkOwner(owner)
        guard phase == .recording else { throw DoubaoOfflineASRError.notReady }
        guard !data.isEmpty else { return }
        do { try await enqueue(.audio, payload: data) }
        catch {
            if self.owner == owner { fail(error) }
            throw error
        }
    }

    /// End input after every queued audio frame, then wait for final callbacks to drain.
    func end(owner: UUID) async throws {
        try checkOwner(owner)
        guard phase == .recording else {
            if phase == .completed { return }
            throw DoubaoOfflineASRError.notReady
        }
        phase = .ending
        do {
            try await enqueue(.end)
            try await wait(for: .completed, owner: owner)
        } catch {
            if self.owner == owner { fail(error) }
            throw error
        }
    }

    /// Keep a successfully completed worker warm; cancellation always destroys its state.
    func release(owner: UUID) {
        guard self.owner == owner else { return }
        if phase == .completed {
            self.owner = nil
            sessionEvents = nil
            scheduleIdleShutdown()
        } else {
            stopProcess(error: CancellationError(), cancel: true)
        }
    }

    /// Launch the local worker with clean environment and bounded read streams.
    private func launch(_ runtime: DoubaoOfflineRuntime) throws {
        let input = Pipe(), output = Pipe(), errors = Pipe()
        let child = Process()
        let token = UUID()
        generation = token
        runtimeDirectory = runtime.directory
        child.executableURL = runtime.worker
        child.currentDirectoryURL = runtime.directory
        child.arguments = ["--runtime-directory", runtime.directory.path]
        let inherited = ProcessInfo.processInfo.environment
        child.environment = inherited.filter { ["HOME", "TMPDIR", "LANG", "LC_ALL", "PATH"].contains($0.key) }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        inputHandle = input.fileHandleForWriting
        outputHandle = output.fileHandleForReading
        errorHandle = errors.fileHandleForReading
        let inputFD = input.fileHandleForWriting.fileDescriptor
        let outputFD = output.fileHandleForReading.fileDescriptor
        let errorFD = errors.fileHandleForReading.fileDescriptor
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) != -1 else {
            throw DoubaoOfflineASRError.workerFailed(L("无法建立本地音频管道", "Unable to create the local audio pipe"))
        }
        for fd in [inputFD, outputFD, errorFD] {
            let flags = fcntl(fd, F_GETFL)
            guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw DoubaoOfflineASRError.workerFailed(L("无法建立本地音频管道", "Unable to create the local audio pipe"))
            }
        }

        let stdout = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(DoubaoOfflineLimits.stdoutQueueChunks))
        outputContinuation = stdout.continuation
        outputTask = Task { [weak self] in
            for await data in stdout.stream {
                guard !Task.isCancelled else { return }
                await self?.consumeStdout(data, generation: token)
            }
            if !Task.isCancelled { await self?.stdoutClosed(generation: token) }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            do {
                guard let bytes = try Self.readAvailableData(fileDescriptor: outputFD) else { return }
                if bytes.isEmpty {
                    handle.readabilityHandler = nil
                    stdout.continuation.finish()
                } else if case .dropped = stdout.continuation.yield(bytes) {
                    handle.readabilityHandler = nil
                    stdout.continuation.finish()
                    Task { await self?.ioFailed(.outputTooLarge, generation: token) }
                }
            } catch {
                handle.readabilityHandler = nil
                stdout.continuation.finish()
                Task { await self?.ioFailed(.invalidOutput, generation: token) }
            }
        }
        let stderr = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(DoubaoOfflineLimits.stderrQueueChunks))
        errorContinuation = stderr.continuation
        errorTask = Task { [weak self] in
            for await data in stderr.stream {
                guard !Task.isCancelled else { return }
                await self?.consumeStderr(data, generation: token)
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            do {
                guard let bytes = try Self.readAvailableData(fileDescriptor: errorFD) else { return }
                if bytes.isEmpty {
                    handle.readabilityHandler = nil
                    stderr.continuation.finish()
                } else { stderr.continuation.yield(bytes) }
            } catch {
                handle.readabilityHandler = nil
                stderr.continuation.finish()
            }
        }
        child.terminationHandler = { [weak self] child in
            let status = child.terminationStatus
            Task { await self?.didExit(status: status, generation: token) }
        }
        process = child
        try child.run()
    }

    /// Read only bytes currently in a nonblocking pipe, including short NDJSON lines.
    ///
    /// Args:
    ///   fileDescriptor: Descriptor captured before the readability handler was installed.
    /// Returns:
    ///   Available bytes, empty data at EOF, or nil when a readiness notification is stale.
    /// Throws:
    ///   A protocol error for a pipe read failure other than interruption/backpressure.
    private nonisolated static func readAvailableData(fileDescriptor: Int32) throws -> Data? {
        // Foundation read(upToCount:) waits for its requested length or EOF on
        // macOS pipes. A short initialized/ready line must be delivered immediately.
        var bytes = Data(count: DoubaoOfflineLimits.readChunkBytes)
        let count = bytes.withUnsafeMutableBytes { buffer in
            Darwin.read(fileDescriptor, buffer.baseAddress!, buffer.count)
        }
        if count >= 0 {
            bytes.count = count
            return bytes
        }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return nil }
        throw DoubaoOfflineASRError.invalidOutput
    }

    /// Write a framed command through a single nonblocking FIFO.
    private func enqueue(_ kind: DoubaoOfflineProtocol.FrameKind, payload: Data = Data()) async throws {
        guard let generation, inputHandle != nil else { throw lastFailure ?? DoubaoOfflineASRError.notReady }
        let frame = try DoubaoOfflineProtocol.frame(kind, payload: payload)
        guard queuedBytes + frame.count <= DoubaoOfflineLimits.maximumQueuedAudioBytes else {
            throw DoubaoOfflineASRError.queueFull
        }
        try await withCheckedThrowingContinuation { continuation in
            queuedBytes += frame.count
            pendingWrites.append(PendingWrite(
                data: frame, deadline: .now.advanced(by: DoubaoOfflineLimits.writeTimeout),
                continuation: continuation
            ))
            if writeTask == nil {
                writeTask = Task { [weak self] in await self?.drainWrites(generation: generation) }
            }
        }
    }

    /// Drain without blocking the actor on a full pipe; every wait has a deadline.
    private func drainWrites(generation token: UUID) async {
        while generation == token, !Task.isCancelled, !pendingWrites.isEmpty {
            guard let inputHandle else { break }
            guard ContinuousClock.now < pendingWrites[0].deadline else {
                fail(DoubaoOfflineASRError.timedOut)
                return
            }
            let pending = pendingWrites[0]
            let count = pending.data.withUnsafeBytes { bytes in
                Darwin.write(inputHandle.fileDescriptor, bytes.baseAddress!.advanced(by: pending.offset),
                             pending.data.count - pending.offset)
            }
            if count > 0 {
                pendingWrites[0].offset += count
                if pendingWrites[0].offset == pending.data.count {
                    let completed = pendingWrites.removeFirst()
                    queuedBytes -= completed.data.count
                    completed.continuation.resume()
                }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                do { try await Task.sleep(for: DoubaoOfflineLimits.writeRetryDelay) }
                catch { return }
            } else {
                fail(DoubaoOfflineASRError.workerFailed(L("本地音频管道已关闭", "The local audio pipe closed")))
                return
            }
        }
        if generation == token { writeTask = nil }
    }

    /// Await one protocol milestone, allowing an already-arrived response without a lost wakeup.
    private func wait(for kind: WaitKind, owner: UUID) async throws {
        try checkOwner(owner)
        switch kind {
        case .initialized where initialized: return
        case .ready where ready: return
        case .completed where phase == .completed: return
        default: break
        }
        guard let token = generation else { throw lastFailure ?? DoubaoOfflineASRError.notReady }
        try await withCheckedThrowingContinuation { continuation in
            let duration: Duration
            switch kind {
            case .initialized:
                initializationWaiter = continuation
                duration = DoubaoOfflineLimits.initializationTimeout
            case .ready:
                readyWaiter = continuation
                duration = DoubaoOfflineLimits.beginTimeout
            case .completed:
                completionWaiter = continuation
                duration = DoubaoOfflineLimits.completionTimeout
            }
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: duration) }
                catch { return }
                await self?.milestoneTimedOut(kind, owner: owner, generation: token)
            }
            switch kind {
            case .initialized: initializationTimer = timer
            case .ready: readyTimer = timer
            case .completed: completionTimer = timer
            }
        }
    }

    /// Reject stale clients after cancellation, timeout or handover to a new recording.
    private func checkOwner(_ owner: UUID) throws {
        guard self.owner == owner, generation != nil else {
            throw lastFailure ?? DoubaoOfflineASRError.notReady
        }
    }

    /// Parse bounded NDJSON lines; no partial line can grow without limit.
    private func consumeStdout(_ data: Data, generation token: UUID) {
        guard generation == token else { return }
        stdoutBuffer.append(data)
        do {
            while let newline = stdoutBuffer.firstIndex(of: 10) {
                var line = Data(stdoutBuffer[..<newline])
                stdoutBuffer.removeSubrange(...newline)
                if line.last == 13 { line.removeLast() }
                guard !line.isEmpty else { continue }
                try receive(DoubaoOfflineProtocol.decode(line))
                guard generation == token else { return }
            }
            guard stdoutBuffer.count <= DoubaoOfflineLimits.maximumOutputLineBytes else {
                throw DoubaoOfflineASRError.outputTooLarge
            }
        } catch { fail(error) }
    }

    /// Dispatch milestones and replaceable transcripts; per-segment final is never completed.
    private func receive(_ message: DoubaoOfflineProtocol.Message) throws {
        switch message.type {
        case "initialized":
            guard !initialized else { throw DoubaoOfflineASRError.invalidOutput }
            initialized = true
            initializationTimer?.cancel()
            initializationTimer = nil
            let waiter = initializationWaiter
            initializationWaiter = nil
            waiter?.resume()
        case "ready":
            guard initialized, phase == .starting, !ready else { throw DoubaoOfflineASRError.invalidOutput }
            ready = true
            phase = .recording
            readyTimer?.cancel()
            readyTimer = nil
            sessionEvents?.yield(.ready)
            let waiter = readyWaiter
            readyWaiter = nil
            waiter?.resume()
        case "transcript":
            guard phase == .recording || phase == .ending, let payload = message.payload else {
                throw DoubaoOfflineASRError.invalidOutput
            }
            if let snapshot = try transcript.update(payload) { sessionEvents?.yield(.transcript(snapshot)) }
        case "completed":
            guard phase == .ending, transcript.partials.isEmpty else {
                throw DoubaoOfflineASRError.invalidOutput
            }
            phase = .completed
            completionTimer?.cancel()
            completionTimer = nil
            sessionEvents?.yield(.transcript(transcript.transcript(completed: true)))
            sessionEvents?.yield(.completed)
            sessionEvents?.finish()
            sessionEvents = nil
            let waiter = completionWaiter
            completionWaiter = nil
            waiter?.resume()
            scheduleIdleShutdown()
        case "error":
            throw DoubaoOfflineASRError.workerFailed(String((message.message ?? L("未知错误", "Unknown error")).prefix(1000)))
        default:
            throw DoubaoOfflineASRError.invalidOutput
        }
    }

    /// Keep only a bounded diagnostic tail without recording recognized text in app logs.
    private func consumeStderr(_ data: Data, generation token: UUID) {
        guard generation == token else { return }
        stderrBuffer.append(data)
        if stderrBuffer.count > DoubaoOfflineLimits.maximumStderrBytes {
            stderrBuffer = Data(stderrBuffer.suffix(DoubaoOfflineLimits.maximumStderrBytes))
        }
    }

    /// Treat missing stdout as worker failure rather than fabricated successful completion.
    private func stdoutClosed(generation token: UUID) {
        guard generation == token else { return }
        fail(DoubaoOfflineASRError.workerFailed(L("离线引擎输出已关闭", "Offline runtime output closed")))
    }

    /// Forward a bounded-pipe failure only to its owning process generation.
    private func ioFailed(_ error: DoubaoOfflineASRError, generation token: UUID) {
        guard generation == token else { return }
        fail(error)
    }

    /// Reject unexpected process exit even when no native error envelope was produced.
    private func didExit(status: Int32, generation token: UUID) {
        guard generation == token else { return }
        fail(DoubaoOfflineASRError.workerExited(status))
    }

    /// Expire only a still-pending milestone of the current recording.
    private func milestoneTimedOut(_ kind: WaitKind, owner: UUID, generation token: UUID) {
        guard generation == token, self.owner == owner else { return }
        switch kind {
        case .initialized where initializationWaiter != nil,
             .ready where readyWaiter != nil,
             .completed where completionWaiter != nil:
            fail(DoubaoOfflineASRError.timedOut)
        default: break
        }
    }

    /// Release model memory after a bounded idle interval, retaining quick repeated dictation.
    private func scheduleIdleShutdown() {
        idleTask?.cancel()
        let token = generation
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: DoubaoOfflineLimits.idleTimeout) }
            catch { return }
            await self?.shutdownIdle(generation: token)
        }
    }

    /// Stop only the idle process generation for which the timer was scheduled.
    private func shutdownIdle(generation token: UUID?) {
        guard generation == token, owner == nil || phase == .completed else { return }
        stopProcess(error: nil, cancel: false)
    }

    /// Emit one error and invalidate the process so the next attempt starts cleanly.
    private func fail(_ error: Error) {
        sessionEvents?.yield(.error(error))
        stopProcess(error: error, cancel: true)
    }

    /// Cancel every continuation and close every pipe before reaping the child off the actor.
    private func stopProcess(error: Error?, cancel: Bool) {
        generation = nil
        initialized = false
        ready = false
        phase = .idle
        owner = nil
        lastFailure = error
        idleTask?.cancel()
        idleTask = nil
        initializationTimer?.cancel()
        readyTimer?.cancel()
        completionTimer?.cancel()
        initializationTimer = nil
        readyTimer = nil
        completionTimer = nil
        let failure = error ?? CancellationError()
        initializationWaiter?.resume(throwing: failure)
        readyWaiter?.resume(throwing: failure)
        completionWaiter?.resume(throwing: failure)
        initializationWaiter = nil
        readyWaiter = nil
        completionWaiter = nil
        for pending in pendingWrites { pending.continuation.resume(throwing: failure) }
        pendingWrites.removeAll()
        queuedBytes = 0
        writeTask?.cancel()
        writeTask = nil
        let child = process
        process = nil
        child?.terminationHandler = nil
        if let inputHandle, let frame = try? DoubaoOfflineProtocol.frame(cancel ? .cancel : .shutdown) {
            _ = frame.withUnsafeBytes { Darwin.write(inputHandle.fileDescriptor, $0.baseAddress!, $0.count) }
        }
        outputHandle?.readabilityHandler = nil
        errorHandle?.readabilityHandler = nil
        outputContinuation?.finish()
        errorContinuation?.finish()
        outputTask?.cancel()
        errorTask?.cancel()
        outputTask = nil
        errorTask = nil
        outputContinuation = nil
        errorContinuation = nil
        try? inputHandle?.close()
        try? outputHandle?.close()
        try? errorHandle?.close()
        inputHandle = nil
        outputHandle = nil
        errorHandle = nil
        stdoutBuffer.removeAll(keepingCapacity: false)
        stderrBuffer.removeAll(keepingCapacity: false)
        transcript = DoubaoOfflineTranscriptAccumulator()
        sessionEvents?.finish()
        sessionEvents = nil
        if let child, child.isRunning { Self.reap(child, cancel: cancel) }
    }

    /// Bound shutdown and ensure a stuck inference process cannot remain orphaned.
    private nonisolated static func reap(_ process: Process, cancel: Bool) {
        if cancel { process.terminate() }
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(DoubaoOfflineLimits.shutdownGrace)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: DoubaoOfflineLimits.shutdownPollInterval)
            }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
    }
}
