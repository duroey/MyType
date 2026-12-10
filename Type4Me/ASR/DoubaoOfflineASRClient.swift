import Darwin
import Foundation

/// Streams PCM to an isolated native worker; the application never loads its engine image.
actor DoubaoOfflineASRClient: SpeechRecognizer {
    private let owner = UUID()
    private var stream: AsyncStream<RecognitionEvent>?
    private var continuation: AsyncStream<RecognitionEvent>.Continuation?
    private var connected = false
    private var ending = false
    private var cohere: CohereOfflineFinalizer?
    private var coherePCM = Data()

    deinit {
        let owner = owner
        Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
    }

    var events: AsyncStream<RecognitionEvent> {
        if let stream { return stream }
        return makeEventStream()
    }

    /// Load and retain the selected local runtime without starting a recording.
    ///
    /// Args:
    ///   config: Selected runtime installation; no audio or microphone access is required.
    /// Throws:
    ///   Installation, initialization, timeout, cancellation or active-runtime conflict errors.
    ///   Cancelling this wait does not revoke another caller's retention intent; use
    ///   releasePreparedRuntime when the provider is no longer selected.
    static func prepareRuntime(config: DoubaoOfflineASRConfig) async throws {
        let request = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let runtime = try config.validatedRuntime()
            try await DoubaoOfflineWorker.shared.prepare(runtime, request: request)
        } onCancel: {
            Task { await DoubaoOfflineWorker.shared.cancelPreparation(request: request) }
        }
    }

    /// Withdraw selection retention, preserving any recording until its client disconnects.
    static func releasePreparedRuntime() async {
        await DoubaoOfflineWorker.shared.releasePrepared()
    }

    /// Synchronously stop this application's workers when its event loop is terminating.
    static func shutdownForApplicationExit() {
        DoubaoOfflineProcessRegistry.shared.shutdown()
    }

    /// Initialize the installed runtime and begin a fresh recognition session.
    ///
    /// Args:
    ///   config: Local runtime directory captured when recording began.
    ///   options: Hotwords and any input context captured for this offline session.
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        guard !connected, let config = config as? DoubaoOfflineASRConfig else {
            throw DoubaoOfflineASRError.invalidConfiguration
        }
        let runtime = try config.validatedRuntime()
        let context = try DoubaoOfflineProtocol.beginPayload(
            hotwords: options.hotwords, inputContext: options.doubaoOfflineContext
        )
        _ = makeEventStream()
        guard let continuation else { throw DoubaoOfflineASRError.notReady }
        ending = false
        cohere = CohereOfflineFinalizer.configured()
        coherePCM.removeAll(keepingCapacity: false)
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
        if cohere != nil {
            if data.count <= CohereOfflineFinalizer.maximumAudioBytes - coherePCM.count {
                coherePCM.append(data)
            } else {
                cohere = nil
                coherePCM.removeAll(keepingCapacity: false)
            }
        }
        let owner = owner
        try await withTaskCancellationHandler {
            for chunk in DoubaoOfflineProtocol.audioChunks(data) {
                try Task.checkCancellation()
                try await DoubaoOfflineWorker.shared.sendAudio(
                    owner: owner, data: chunk
                )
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
        let pcm = coherePCM
        coherePCM.removeAll(keepingCapacity: false)
        let trial: Task<String?, Never>? = cohere.flatMap { endpoint in
            guard !pcm.isEmpty else { return nil }
            return Task { await endpoint.transcribe(pcm) }
        }
        defer { trial?.cancel() }
        let owner = owner
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await DoubaoOfflineWorker.shared.end(owner: owner, trial: trial)
        } onCancel: {
            Task { await DoubaoOfflineWorker.shared.release(owner: owner) }
        }
    }

    /// Cancel active work, or retain a completed worker only while its provider is selected.
    func disconnect() async {
        connected = false
        ending = false
        cohere = nil
        coherePCM.removeAll(keepingCapacity: false)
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

/// Tracks only children launched here, including children still inside native initialization.
private final class DoubaoOfflineProcessRegistry: @unchecked Sendable {
    static let shared = DoubaoOfflineProcessRegistry()
    private let lock = NSLock()
    private var children: [UUID: Process] = [:]
    private var shuttingDown = false

    /// Atomically launch and register a child so application exit cannot miss a concurrent spawn.
    func run(_ child: Process, id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !shuttingDown else { throw CancellationError() }
        children[id] = child
        do { try child.run() }
        catch {
            children.removeValue(forKey: id)
            throw error
        }
    }

    /// Remove an exited or reaped child without affecting any newer process generation.
    func remove(id: UUID) {
        lock.lock()
        children.removeValue(forKey: id)
        lock.unlock()
    }

    /// Stop only registered living children; no actor task or parent timeout must survive exit.
    func shutdown() {
        lock.lock()
        shuttingDown = true
        let ownedChildren = Array(children.values)
        lock.unlock()
        for child in ownedChildren where child.isRunning {
            Darwin.kill(child.processIdentifier, SIGKILL)
        }
    }
}

/// Owns one selected runtime and one recording, sharing initialization across both lifetimes.
private actor DoubaoOfflineWorker {
    static let shared = DoubaoOfflineWorker()

    private enum Phase { case idle, starting, recording, ending, completed }
    private enum WaitKind { case initialized, ready, completed }
    /// Accessed exclusively by this actor, including after an awaiting caller resumes.
    private final class Milestone {
        let generation: UUID
        var result: Result<Void, Error>?
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        init(generation: UUID) { self.generation = generation }
    }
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
    private var initializationTimer: Task<Void, Never>?
    private var readyTimer: Task<Void, Never>?
    private var completionTimer: Task<Void, Never>?
    private var initializationMilestone: Milestone?
    private var readyMilestone: Milestone?
    private var completionMilestone: Milestone?
    private var preparationWaiters: [UUID: Milestone] = [:]
    private var retainedRuntime: DoubaoOfflineRuntime?
    private var retentionIntent: UUID?
    private var retainedRuntimeDirectory: URL? { retainedRuntime?.directory }
    private var sessionCommandSent = false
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
    private var cohereTrial: Task<String?, Never>?

    /// Retain one installation and share its initialization with all waiting callers.
    ///
    /// Args:
    ///   runtime: Validated installation selected by the application.
    ///   request: Identity used to cancel only this preparation's wait.
    func prepare(_ runtime: DoubaoOfflineRuntime, request: UUID) async throws {
        try Task.checkCancellation()
        if owner != nil {
            guard runtimeDirectory == runtime.directory else { throw DoubaoOfflineASRError.busy }
            guard process?.isRunning == true else { throw lastFailure ?? DoubaoOfflineASRError.notReady }
        }
        if retainedRuntimeDirectory != runtime.directory { retentionIntent = UUID() }
        retainedRuntime = runtime
        let milestone = try ensureProcess(runtime)
        preparationWaiters[request] = milestone
        defer { preparationWaiters.removeValue(forKey: request) }
        try await wait(for: milestone, waiter: request)
        try Task.checkCancellation()
        guard preparationWaiters[request] === milestone,
              retainedRuntimeDirectory == runtime.directory,
              generation == milestone.generation else { throw CancellationError() }
    }

    /// Detach a cancelled preparation without cancelling initialization needed by a recording.
    func cancelPreparation(request: UUID) {
        guard let milestone = preparationWaiters.removeValue(forKey: request) else { return }
        milestone.waiters.removeValue(forKey: request)?.resume(throwing: CancellationError())
    }

    /// Revoke retention and preparation waits; an owned recording keeps its process until release.
    func releasePrepared() {
        retainedRuntime = nil
        retentionIntent = nil
        for request in Array(preparationWaiters.keys) { cancelPreparation(request: request) }
        if owner == nil { stopProcess(error: nil, cancel: !initialized) }
    }

    /// Reuse a matching process or create one generation with one initialization deadline.
    ///
    /// Args:
    ///   runtime: Installation required by preparation or the next recording.
    /// Returns:
    ///   The generation's shared initialization milestone.
    private func ensureProcess(_ runtime: DoubaoOfflineRuntime) throws -> Milestone {
        if runtimeDirectory != runtime.directory || process?.isRunning != true {
            guard owner == nil || phase == .completed else { throw DoubaoOfflineASRError.busy }
            stopProcess(error: nil, cancel: !initialized)
            do { try launch(runtime) }
            catch {
                fail(error)
                throw error
            }
        }
        guard let initializationMilestone else { throw DoubaoOfflineASRError.notReady }
        return initializationMilestone
    }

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
        let initialization = try ensureProcess(runtime)
        let readiness = Milestone(generation: initialization.generation)
        self.owner = owner
        sessionEvents = events
        transcript = DoubaoOfflineTranscriptAccumulator()
        lastFailure = nil
        ready = false
        sessionCommandSent = false
        readyMilestone = readiness
        completionMilestone = nil
        phase = .starting
        do {
            try await wait(for: initialization, waiter: owner)
            try checkOwner(owner)
            try Task.checkCancellation()
            sessionCommandSent = true
            readyTimer = milestoneTimer(.ready, owner: owner, generation: initialization.generation,
                                        duration: DoubaoOfflineLimits.beginTimeout)
            try await enqueue(.begin, payload: context)
            try await wait(for: readiness, waiter: owner)
        } catch {
            if self.owner == owner {
                if error is CancellationError { release(owner: owner) }
                else { fail(error) }
            }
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
            if self.owner == owner {
                if error is CancellationError { release(owner: owner) }
                else { fail(error) }
            }
            throw error
        }
    }

    /// End input after every queued audio frame, then wait for final callbacks to drain.
    func end(owner: UUID, trial: Task<String?, Never>?) async throws {
        try checkOwner(owner)
        guard phase == .recording else {
            if phase == .completed { return }
            throw DoubaoOfflineASRError.notReady
        }
        guard let generation else { throw DoubaoOfflineASRError.notReady }
        let completion = Milestone(generation: generation)
        completionMilestone = completion
        cohereTrial = trial
        phase = .ending
        completionTimer = milestoneTimer(.completed, owner: owner, generation: generation,
                                         duration: DoubaoOfflineLimits.completionTimeout)
        do {
            try await enqueue(.end)
            try await wait(for: completion, waiter: owner)
        } catch {
            if self.owner == owner {
                if error is CancellationError { release(owner: owner) }
                else { fail(error) }
            }
            throw error
        }
    }

    /// Release recording ownership; selected models remain loaded after normal completion.
    func release(owner: UUID) {
        guard self.owner == owner else { return }
        if phase == .completed {
            self.owner = nil
            sessionEvents = nil
            phase = .idle
            if retainedRuntimeDirectory != runtimeDirectory { stopProcess(error: nil, cancel: false) }
        } else if !sessionCommandSent, retainedRuntimeDirectory == runtimeDirectory {
            // No begin command reached native code, so cancelling this recording
            // need not destroy a concurrent preparation's model initialization.
            initializationMilestone?.waiters.removeValue(forKey: owner)?.resume(throwing: CancellationError())
            resolve(readyMilestone, with: .failure(CancellationError()))
            self.owner = nil
            sessionEvents?.finish()
            sessionEvents = nil
            phase = .idle
        } else {
            let retained = retainedRuntime
            let intent = retentionIntent
            stopProcess(error: CancellationError(), cancel: true)
            if let retained, let intent {
                Task { [weak self] in await self?.restoreAfterCancellation(retained, intent: intent) }
            }
        }
    }

    /// Restore a selected runtime once after cancellation required killing native inference.
    ///
    /// Args:
    ///   runtime: Previously validated installation that the application still selected.
    ///   intent: Retention identity; switching away or changing paths invalidates this work.
    private func restoreAfterCancellation(_ runtime: DoubaoOfflineRuntime, intent: UUID) async {
        guard retentionIntent == intent, retainedRuntimeDirectory == runtime.directory, owner == nil else { return }
        let request = UUID()
        do {
            let milestone = try ensureProcess(runtime)
            preparationWaiters[request] = milestone
            defer { preparationWaiters.removeValue(forKey: request) }
            try await wait(for: milestone, waiter: request)
        } catch is CancellationError {
            // Selection changes or a replacement generation intentionally ended this attempt.
        } catch {
            NSLog("[DoubaoOffline] Runtime preparation after cancellation failed: %@", error.localizedDescription)
        }
    }

    /// Launch the local worker with clean environment and bounded read streams.
    private func launch(_ runtime: DoubaoOfflineRuntime) throws {
        let input = Pipe(), output = Pipe(), errors = Pipe()
        let child = Process()
        let token = UUID()
        generation = token
        initializationMilestone = Milestone(generation: token)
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
            DoubaoOfflineProcessRegistry.shared.remove(id: token)
            let status = child.terminationStatus
            Task { await self?.didExit(status: status, generation: token) }
        }
        process = child
        try DoubaoOfflineProcessRegistry.shared.run(child, id: token)
        initializationTimer = milestoneTimer(.initialized, owner: nil, generation: token,
                                             duration: DoubaoOfflineLimits.initializationTimeout)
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

    /// Await one shared milestone without overwriting another caller's continuation.
    ///
    /// Args:
    ///   milestone: A generation-bound signal retained across suspension and process cleanup.
    ///   waiter: Unique preparation or recording identity.
    private func wait(for milestone: Milestone, waiter: UUID) async throws {
        if let result = milestone.result { return try result.get() }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            milestone.waiters[waiter] = continuation
        }
    }

    /// Resolve a milestone once so late waiters observe the same result as existing waiters.
    private func resolve(_ milestone: Milestone?, with result: Result<Void, Error>) {
        guard let milestone, milestone.result == nil else { return }
        milestone.result = result
        let waiters = milestone.waiters.values
        milestone.waiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    /// Create a bounded deadline tied to the process generation and optional recording owner.
    private func milestoneTimer(
        _ kind: WaitKind, owner: UUID?, generation token: UUID, duration: Duration
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: duration) }
            catch { return }
            await self?.milestoneTimedOut(kind, owner: owner, generation: token)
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
            resolve(initializationMilestone, with: .success(()))
        case "ready":
            guard initialized, phase == .starting, !ready else { throw DoubaoOfflineASRError.invalidOutput }
            ready = true
            phase = .recording
            readyTimer?.cancel()
            readyTimer = nil
            sessionEvents?.yield(.ready)
            resolve(readyMilestone, with: .success(()))
        case "transcript":
            guard phase == .recording || phase == .ending, let payload = message.payload else {
                throw DoubaoOfflineASRError.invalidOutput
            }
            if let snapshot = try transcript.update(payload), !(message.final == true && cohereTrial != nil) {
                sessionEvents?.yield(.transcript(snapshot))
            }
        case "completed":
            guard phase == .ending, transcript.partials.isEmpty else {
                throw DoubaoOfflineASRError.invalidOutput
            }
            if let trial = cohereTrial, let owner, let generation {
                Task { [weak self] in
                    let text = await trial.value
                    await self?.finishTranscript(text, owner: owner, generation: generation)
                }
            } else if let owner, let generation {
                finishTranscript(nil, owner: owner, generation: generation)
            }
        case "error":
            throw DoubaoOfflineASRError.workerFailed(String((message.message ?? L("未知错误", "Unknown error")).prefix(1000)))
        default:
            throw DoubaoOfflineASRError.invalidOutput
        }
    }

    private func finishTranscript(_ replacement: String?, owner: UUID, generation: UUID) {
        guard self.owner == owner, self.generation == generation, phase == .ending else { return }
        cohereTrial = nil
        phase = .completed
        completionTimer?.cancel()
        completionTimer = nil
        let final = replacement.map {
            RecognitionTranscript(confirmedSegments: [$0], partialText: "",
                                  authoritativeText: $0, isFinal: true, isSessionFinal: true)
        } ?? transcript.transcript(completed: true).completingSession()
        sessionEvents?.yield(.transcript(final))
        sessionEvents?.yield(.completed)
        sessionEvents?.finish()
        sessionEvents = nil
        resolve(completionMilestone, with: .success(()))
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

    /// Expire a pending generation or recording milestone without affecting newer work.
    private func milestoneTimedOut(_ kind: WaitKind, owner: UUID?, generation token: UUID) {
        guard generation == token else { return }
        if let owner, self.owner != owner { return }
        switch kind {
        case .initialized where initializationMilestone?.result == nil,
             .ready where readyMilestone?.result == nil,
             .completed where completionMilestone?.result == nil:
            fail(DoubaoOfflineASRError.timedOut)
        default: break
        }
    }

    /// Emit one error and invalidate the process so the next attempt starts cleanly.
    private func fail(_ error: Error) {
        sessionEvents?.yield(.error(error))
        stopProcess(error: error, cancel: true)
    }

    /// Cancel every continuation and close every pipe before reaping the child off the actor.
    private func stopProcess(error: Error?, cancel: Bool) {
        cohereTrial?.cancel()
        cohereTrial = nil
        let registryID = generation
        generation = nil
        initialized = false
        ready = false
        phase = .idle
        owner = nil
        sessionCommandSent = false
        runtimeDirectory = nil
        lastFailure = error
        initializationTimer?.cancel()
        readyTimer?.cancel()
        completionTimer?.cancel()
        initializationTimer = nil
        readyTimer = nil
        completionTimer = nil
        let failure = error ?? CancellationError()
        resolve(initializationMilestone, with: .failure(failure))
        resolve(readyMilestone, with: .failure(failure))
        resolve(completionMilestone, with: .failure(failure))
        initializationMilestone = nil
        readyMilestone = nil
        completionMilestone = nil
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
        if let child, let registryID {
            if child.isRunning { Self.reap(child, cancel: cancel, registryID: registryID) }
            else { DoubaoOfflineProcessRegistry.shared.remove(id: registryID) }
        }
    }

    /// Bound shutdown and ensure a stuck inference process cannot remain orphaned.
    private nonisolated static func reap(_ process: Process, cancel: Bool, registryID: UUID) {
        if cancel { process.terminate() }
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(DoubaoOfflineLimits.shutdownGrace)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: DoubaoOfflineLimits.shutdownPollInterval)
            }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            DoubaoOfflineProcessRegistry.shared.remove(id: registryID)
        }
    }
}
