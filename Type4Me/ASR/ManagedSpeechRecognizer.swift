import Foundation
@preconcurrency import AVFoundation

/// Adapter-declared ownership of recognition resources, independent of provider names.
enum ASRResourcePolicy: Sendable, Equatable {
    case independent
    case exclusive(String)
}

/// Adapter-declared budgets for waiting, connecting, and completing one recognition session.
struct ASRSessionPolicy: Sendable, Equatable {
    var resource: ASRResourcePolicy = .independent
    var acquisitionTimeout: Duration = .seconds(120)
    var connectionTimeout: Duration = .seconds(30)
    var finalizationTimeout: Duration = .seconds(45)
}

enum ManagedSpeechRecognizerError: LocalizedError, Equatable, Sendable {
    enum Stage: Sendable, Equatable { case acquisition, connection, finalization }
    case timedOut(Stage)
    case alreadyStarted
    case notReady

    /// Describes recognition failures in the currently selected application language.
    var errorDescription: String? {
        switch self {
        case .timedOut(.acquisition):
            return L("语音识别仍在处理上一段录音，请稍后重试。", "Speech recognition is still processing the previous recording. Try again shortly.")
        case .timedOut(.connection):
            return L("语音识别连接超时，请重试。", "Speech recognition took too long to connect. Please try again.")
        case .timedOut(.finalization):
            return L("语音识别处理超时，请重试。", "Speech recognition took too long to finish. Please try again.")
        case .alreadyStarted:
            return L("这段录音已经开始识别。", "Speech recognition has already started for this recording.")
        case .notReady:
            return L("语音识别尚未就绪。", "Speech recognition is not ready yet.")
        }
    }
}

/// FIFO ownership for shared engines; cancellation removes only the requesting waiter.
actor ASRSessionResources {
    static let shared = ASRSessionResources()

    struct Lease: Sendable, Equatable {
        fileprivate let id: UUID
        fileprivate let resource: ASRResourcePolicy
    }

    private struct Waiter {
        let lease: Lease
        let continuation: CheckedContinuation<Lease, Error>
        let timer: Task<Void, Never>
    }

    private var owners: [String: UUID] = [:]
    private var waiters: [String: [Waiter]] = [:]

    /// Acquires a named resource without preventing unrelated engines from running.
    ///
    /// Args:
    ///   resource: Independent ownership or a stable shared-resource key.
    ///   timeout: Maximum queued waiting time; it does not limit the current owner's lease.
    /// Returns:
    ///   An ownership token that must be released after actual adapter cleanup.
    /// Throws:
    ///   CancellationError or an acquisition timeout, without affecting another owner.
    func acquire(_ resource: ASRResourcePolicy, timeout: Duration) async throws -> Lease {
        try Task.checkCancellation()
        let lease = Lease(id: UUID(), resource: resource)
        guard case .exclusive(let key) = resource else { return lease }
        let acquired = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if owners[key] == nil {
                    owners[key] = lease.id
                    continuation.resume(returning: lease)
                } else {
                    let timer = Task { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        await self?.removeWaiter(
                            key: key, id: lease.id,
                            error: ManagedSpeechRecognizerError.timedOut(.acquisition)
                        )
                    }
                    waiters[key, default: []].append(
                        Waiter(lease: lease, continuation: continuation, timer: timer)
                    )
                }
            }
        } onCancel: {
            Task { await self.removeWaiter(key: key, id: lease.id, error: CancellationError()) }
        }
        // Cancellation can race a FIFO grant. Ownership has not reached the caller yet,
        // so this method must return that grant rather than leaving an orphaned lease.
        if Task.isCancelled {
            release(acquired)
            throw CancellationError()
        }
        return acquired
    }

    /// Releases only the matching owner and transfers ownership to the oldest remaining waiter.
    ///
    /// Args:
    ///   lease: Token returned by acquire; duplicate or stale releases have no effect.
    func release(_ lease: Lease) {
        guard case .exclusive(let key) = lease.resource, owners[key] == lease.id else { return }
        owners.removeValue(forKey: key)
        guard var pending = waiters[key], !pending.isEmpty else { return }
        let next = pending.removeFirst()
        waiters[key] = pending.isEmpty ? nil : pending
        owners[key] = next.lease.id
        next.timer.cancel()
        next.continuation.resume(returning: next.lease)
    }

    /// Removes one queued request; a granted owner is released only by its lease holder.
    ///
    /// Args:
    ///   key: Resource queue containing the request.
    ///   id: Identity of the request being cancelled or timed out.
    ///   error: Failure delivered only to that request.
    private func removeWaiter(key: String, id: UUID, error: Error) {
        guard var pending = waiters[key], let index = pending.firstIndex(where: { $0.lease.id == id }) else { return }
        let removed = pending.remove(at: index)
        waiters[key] = pending.isEmpty ? nil : pending
        removed.timer.cancel()
        removed.continuation.resume(throwing: error)
    }

    #if DEBUG
    /// Exposes only queue length for deterministic isolated ownership tests.
    func waitingCount(for key: String) -> Int { waiters[key]?.count ?? 0 }
    #endif
}

/// Adds provider-neutral ownership and bounded caller waits to a single adapter instance.
///
/// A timeout ends the caller's wait, not the native operation's lifetime. The lease
/// stays owned until every started operation and final adapter cleanup actually return.
actor ManagedSpeechRecognizer: SpeechRecognizer {
    private enum Phase { case idle, connecting, connected, ending, ended, disconnecting, closed }
    private enum OperationKind { case connection, audio, finalization }
    private struct Operation {
        let kind: OperationKind
        let task: Task<Void, Never>
        var timer: Task<Void, Never>?
        var continuation: CheckedContinuation<Void, Error>?
    }

    private let client: any SpeechRecognizer
    private let policy: ASRSessionPolicy
    private let resources: ASRSessionResources
    private var phase = Phase.idle
    private var lease: ASRSessionResources.Lease?
    private var operations: [UUID: Operation] = [:]
    private var cleanupTask: Task<Void, Never>?

    /// Wraps one adapter without starting recognition or reading global configuration.
    ///
    /// Args:
    ///   client: Private adapter instance whose lifecycle belongs to this wrapper.
    ///   policy: Resource identity and deadlines declared by that adapter.
    ///   resources: Shared ownership coordinator; isolated tests supply a fresh actor.
    init(client: any SpeechRecognizer, policy: ASRSessionPolicy, resources: ASRSessionResources = .shared) {
        self.client = client
        self.policy = policy
        self.resources = resources
    }

    var events: AsyncStream<RecognitionEvent> { get async { await client.events } }

    /// Acquires resource ownership before starting the adapter's own connection deadline.
    ///
    /// Args:
    ///   config: Immutable adapter configuration captured for this segment.
    ///   options: Immutable recognition options for the same segment.
    /// Throws:
    ///   Adapter, acquisition, connection-timeout, or cancellation errors.
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        guard phase == .idle else { throw ManagedSpeechRecognizerError.alreadyStarted }
        phase = .connecting
        let id = UUID()
        do {
            try await perform(id: id, kind: .connection) { [self] in
                let acquired = try await resources.acquire(policy.resource, timeout: policy.acquisitionTimeout)
                try await connectAfterAcquiring(acquired, operationID: id, config: config, options: options)
            }
        } catch {
            _ = beginDisconnect()
            throw error
        }
    }

    /// Forwards PCM bytes while tracking their real lifetime for safe resource release.
    ///
    /// Args:
    ///   data: Adapter-compatible PCM bytes, forwarded without modification.
    func sendAudio(_ data: Data) async throws {
        guard phase == .connected else { throw ManagedSpeechRecognizerError.notReady }
        try await perform(id: UUID(), kind: .audio) { [client] in try await client.sendAudio(data) }
    }

    /// Forwards native buffers for adapters such as Apple Speech without copying or conversion.
    ///
    /// Args:
    ///   buffer: Native PCM buffer owned by the recording pipeline.
    func sendAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws {
        guard phase == .connected else { throw ManagedSpeechRecognizerError.notReady }
        try await perform(id: UUID(), kind: .audio) { [client] in try await client.sendAudioBuffer(buffer) }
    }

    /// Ends audio with the adapter's deadline, preserving ownership if native finalization outlives it.
    func endAudio() async throws {
        guard phase == .connected else { throw ManagedSpeechRecognizerError.notReady }
        phase = .ending
        try await perform(id: UUID(), kind: .finalization, timeout: policy.finalizationTimeout) { [client] in
            try await client.endAudio()
        }
    }

    /// Waits for actual cleanup; cancellation or a caller deadline never pretends the engine is free.
    func disconnect() async { await beginDisconnect().value }

    /// Installs an acquired lease before any adapter work, rejecting late grants after cancellation.
    ///
    /// Args:
    ///   acquired: Lease granted to this connect operation.
    ///   operationID: Operation whose connection deadline starts now.
    ///   config: Captured adapter configuration.
    ///   options: Captured recognition options.
    private func connectAfterAcquiring(
        _ acquired: ASRSessionResources.Lease, operationID: UUID,
        config: any ASRProviderConfig, options: ASRRequestOptions
    ) async throws {
        guard phase == .connecting, !Task.isCancelled else {
            await resources.release(acquired)
            throw CancellationError()
        }
        lease = acquired
        armDeadline(for: operationID, duration: policy.connectionTimeout, stage: .connection)
        try await client.connect(config: config, options: options)
    }

    /// Runs native work independently of the caller's cancellable continuation.
    ///
    /// Args:
    ///   id: Identity shared by completion, cancellation, and deadline callbacks.
    ///   kind: Lifecycle transition applied only after successful native completion.
    ///   timeout: Optional deadline; connection starts its timer after resource acquisition.
    ///   body: Native adapter operation; it may not cooperate with Swift cancellation.
    private func perform(
        id: UUID, kind: OperationKind, timeout: Duration? = nil,
        body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = Task { [weak self] in
                    let result: Result<Void, Error>
                    do { try Task.checkCancellation(); try await body(); result = .success(()) }
                    catch { result = .failure(error) }
                    await self?.operationFinished(id: id, result: result)
                }
                operations[id] = Operation(kind: kind, task: task, continuation: continuation)
                if let timeout { armDeadline(for: id, duration: timeout, stage: .finalization) }
                if Task.isCancelled { abortOperation(id: id, error: CancellationError()) }
            }
        } onCancel: {
            Task { await self.abortOperation(id: id, error: CancellationError()) }
        }
    }

    /// Resolves a caller exactly once while keeping late native operations tracked for cleanup.
    ///
    /// Args:
    ///   id: Operation to stop waiting for.
    ///   error: Timeout or cancellation returned to its caller.
    private func abortOperation(id: UUID, error: Error) {
        guard var operation = operations[id] else { return }
        operation.continuation?.resume(throwing: error)
        operation.continuation = nil
        operation.timer?.cancel()
        operations[id] = operation
        _ = beginDisconnect()
    }

    /// Completes native work and starts cleanup on failure without cancelling another engine's lease.
    ///
    /// Args:
    ///   id: Identity of the native operation that actually returned.
    ///   result: Adapter success or failure.
    private func operationFinished(id: UUID, result: Result<Void, Error>) {
        guard let operation = operations.removeValue(forKey: id) else { return }
        operation.timer?.cancel()
        switch result {
        case .success:
            if operation.kind == .connection, phase == .connecting { phase = .connected }
            if operation.kind == .finalization, phase == .ending { phase = .ended }
        case .failure:
            _ = beginDisconnect()
        }
        operation.continuation?.resume(with: result)
    }

    /// Arms one unstructured timer so a noncooperative native call cannot hold the caller's deadline open.
    ///
    /// Args:
    ///   id: Operation that owns this timer.
    ///   duration: Maximum caller wait for this stage.
    ///   stage: Timeout category returned to the caller.
    private func armDeadline(for id: UUID, duration: Duration, stage: ManagedSpeechRecognizerError.Stage) {
        guard operations[id] != nil else { return }
        operations[id]?.timer?.cancel()
        operations[id]?.timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.abortOperation(id: id, error: ManagedSpeechRecognizerError.timedOut(stage))
        }
    }

    /// Starts a single cleanup sequence, retaining ownership across native operations that return late.
    ///
    /// Returns:
    ///   The shared cleanup task awaited by every disconnect caller.
    private func beginDisconnect() -> Task<Void, Never> {
        if let cleanupTask { return cleanupTask }
        phase = .disconnecting
        let running = operations.values.map(\.task)
        for id in Array(operations.keys) {
            operations[id]?.timer?.cancel()
            operations[id]?.task.cancel()
            operations[id]?.continuation?.resume(throwing: CancellationError())
            operations[id]?.continuation = nil
        }
        let task = Task { [self, client] in
            // Disconnect first can unblock an adapter's pending end or connect wait.
            // Connect may nevertheless return late and create state after this call.
            if !running.isEmpty { await client.disconnect() }
            for operation in running { await operation.value }
            await client.disconnect()
            await finishDisconnect()
        }
        cleanupTask = task
        return task
    }

    /// Releases the lease only after native cleanup and every previously started call have returned.
    private func finishDisconnect() async {
        if let lease {
            self.lease = nil
            await resources.release(lease)
        }
        phase = .closed
    }
}
