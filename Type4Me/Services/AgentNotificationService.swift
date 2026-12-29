import Foundation

/// Owns passive observers while the menu bar app is alive; no agent runtime is started.
@MainActor
final class AgentNotificationService {
    static let shared = AgentNotificationService()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var codexActivity = CodexInboxActivity()
    private var antigravityRuntime: (endpoint: AntigravityLocalRuntime.Endpoint, expires: TimeInterval)?

    /// Share the observer's verified runtime only until its next scheduled discovery.
    var currentAntigravityEndpoint: AntigravityLocalRuntime.Endpoint? {
        guard let antigravityRuntime, ProcessInfo.processInfo.systemUptime < antigravityRuntime.expires,
              AgentSessionPrivacy.isAllowed else { return nil }
        return antigravityRuntime.endpoint
    }

    /// Starts live desktop observers without restoring messages from a previous app lifetime.
    func start() {
        guard AgentSessionPrivacy.isAllowed else { stop(); return }
        guard task == nil else { return }
        let token = UUID()
        generation = token
        AgentInboxStore.shared.clearSourceIssues()
        task = Task { [weak self] in
            let configuration: AgentNotificationConfiguration
            do { configuration = try .bundled() }
            catch {
                NSLog("[AgentInbox] Notification configuration is invalid; observers were not started.")
                if self?.generation == token { self?.task = nil }
                return
            }
            guard !Task.isCancelled, self?.generation == token, AgentSessionPrivacy.isAllowed else { return }
            let emit: @Sendable (AgentInboxUpdate) async -> Void = { [weak self] update in
                guard !Task.isCancelled else { return }
                await self?.receive(update, generation: token)
            }
            let reportCodexIssue: @Sendable (AgentInboxSourceIssue?) async -> Void = { [weak self] issue in
                guard !Task.isCancelled else { return }
                await self?.receiveSourceIssue(issue, from: .codex, generation: token)
            }
            let applyCodexSnapshot: @MainActor @Sendable (CodexRolloutActivity.Snapshot) -> [String: String] = { [weak self] snapshot in
                self?.receiveCodexRollouts(snapshot, generation: token) ?? [:]
            }
            let acknowledgeCodexReads: @MainActor @Sendable ([String: String]) -> Void = { [weak self] receipts in
                guard !Task.isCancelled, self?.generation == token, AgentSessionPrivacy.isAllowed else { return }
                AgentInboxStore.shared.acknowledgeCodexReadReceipts(receipts)
            }
            let codexEvents = CodexRolloutEvents()
            let invalidations = CodexInboxInvalidations()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    await CodexDesktopNotificationSource(configuration: configuration, invalidations: invalidations,
                                                         loadSessions: { invalidations.sessionSnapshot() })
                        .run(reportIssue: reportCodexIssue) { [weak self] update in
                            guard !Task.isCancelled else { return }
                            await self?.receiveCodexNative(update, generation: token)
                            if update.completionID != nil { codexEvents.completionArrived() }
                        }
                }
                group.addTask {
                    await CodexRolloutActivity(configuration: configuration).run(
                        events: codexEvents, invalidations: invalidations,
                        pendingReads: { [weak self] in
                            guard self?.generation == token, AgentSessionPrivacy.isAllowed else { return [:] }
                            return AgentInboxStore.shared.unreadCodexCompletionTurns
                        },
                        applySnapshot: applyCodexSnapshot, acknowledgeReads: acknowledgeCodexReads
                    )
                }
                group.addTask { await ClaudeDesktopNotificationSource(configuration: configuration).run(emit: emit) }
                group.addTask { [weak self] in
                    let source = AntigravityDesktopNotificationSource(
                        configuration: configuration,
                        runtimeChanged: { [weak self] endpoint, expires in
                            guard self?.generation == token else { return }
                            self?.antigravityRuntime = endpoint.map { ($0, expires) }
                        },
                        completionCandidates: { [weak self] in
                            guard self?.generation == token, AgentSessionPrivacy.isAllowed else { return [] }
                            return Set(AgentInboxStore.shared.items.lazy.filter {
                                $0.session.application == .antigravity
                                    && $0.status == .completed && $0.pendingRequests.isEmpty
                            }.map(\.session.sessionID))
                        }
                    )
                    await source.run(emit: emit)
                }
                group.addTask { await WorkBuddyDesktopNotificationSource(configuration: configuration).run(emit: emit) }
                group.addTask { [weak self] in
                    await ClaudeSessionViewingSource(configuration: configuration).run { [weak self] observation in
                        guard !Task.isCancelled else { return }
                        await self?.receiveViewing(observation, generation: token)
                    }
                }
                await group.waitForAll()
            }
        }
    }

    /// Cancels this app's listeners; it never interrupts or closes the original agents.
    func stop() {
        generation = UUID()
        antigravityRuntime = nil
        task?.cancel()
        task = nil
        for update in codexActivity.receiveRollouts(.init()) { AgentInboxStore.shared.apply(update) }
        codexActivity = CodexInboxActivity()
        AgentInboxStore.shared.clearSourceIssues()
        AgentInboxStore.shared.cancelCompletionAlerts()
    }

    /// Rejects stale or disallowed source reports before changing the visible warning.
    ///
    /// Args:
    ///   issue: Content-free issue, or nil for verified recovery.
    ///   application: Source whose warning is being changed.
    ///   token: Monitoring lifecycle that produced the report.
    private func receiveSourceIssue(
        _ issue: AgentInboxSourceIssue?, from application: AgentDesktopApplication, generation token: UUID
    ) {
        guard generation == token, AgentSessionPrivacy.isAllowed else { return }
        AgentInboxStore.shared.setSourceIssue(issue, for: application)
    }

    private func receiveCodexNative(_ update: AgentInboxUpdate, generation token: UUID) {
        guard generation == token, AgentSessionPrivacy.isAllowed, !codexActivity.isDelegated(update) else { return }
        receive(codexActivity.receiveNative(update), generation: token)
    }

    /// Applies local activity first so even a completion that just arrived can be checked immediately.
    ///
    /// Args:
    ///   snapshot: Local turns observed in this event batch.
    ///   token: Monitoring generation that requested the snapshot.
    /// Returns:
    ///   Local Codex sessions and exact completed turns currently awaiting acknowledgment.
    private func receiveCodexRollouts(_ snapshot: CodexRolloutActivity.Snapshot, generation token: UUID) -> [String: String] {
        guard !Task.isCancelled, generation == token, AgentSessionPrivacy.isAllowed else { return [:] }
        if !snapshot.delegated.isEmpty {
            AgentInboxStore.shared.discardDelegatedCodexTurns(snapshot.delegated)
        }
        for update in codexActivity.receiveRollouts(snapshot) { receive(update, generation: token) }
        return AgentInboxStore.shared.unreadCodexCompletionTurns
    }

    /// Rejects callbacks from a stopped observer before changing the shared UI state.
    ///
    /// Args:
    ///   update: Native observation delivered off the main actor.
    ///   token: Lifecycle generation that created the observer.
    private func receive(_ update: AgentInboxUpdate, generation token: UUID) {
        guard generation == token, AgentSessionPrivacy.isAllowed else { return }
        let store = AgentInboxStore.shared
        let previous = store.items.first { $0.id == update.session.id }
        store.apply(update)
        let current = store.items.first { $0.id == update.session.id }
        if previous?.status != current?.status || previous?.pendingRequests.count != current?.pendingRequests.count {
            DebugFileLogger.log("[AgentInbox] source=\(update.session.application.rawValue) observed=\(update.status.rawValue) "
                + "retained=\(current?.status.rawValue ?? "none") items=\(store.items.count) "
                + "running=\(store.items.filter { $0.status == .running }.count)")
        }
    }

    /// Drops late observer callbacks from an earlier monitoring lifecycle.
    ///
    /// Args:
    ///   observation: Stable viewing evidence without any task/approval side effect.
    ///   token: Monitoring lifecycle that produced the evidence.
    private func receiveViewing(_ observation: ClaudeSessionViewingObservation, generation token: UUID) {
        guard generation == token, AgentSessionPrivacy.isAllowed else { return }
        AgentInboxStore.shared.applyViewedSession(observation)
    }
}
