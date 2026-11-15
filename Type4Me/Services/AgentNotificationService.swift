import Foundation

/// Owns passive observers while the menu bar app is alive; no agent runtime is started.
@MainActor
final class AgentNotificationService {
    static let shared = AgentNotificationService()
    private var task: Task<Void, Never>?
    private var generation = UUID()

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
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await CodexDesktopNotificationSource(configuration: configuration)
                        .run(reportIssue: reportCodexIssue, emit: emit)
                }
                group.addTask { await ClaudeDesktopNotificationSource(configuration: configuration).run(emit: emit) }
                group.addTask { await AntigravityDesktopNotificationSource(configuration: configuration).run(emit: emit) }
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
        task?.cancel()
        task = nil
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
