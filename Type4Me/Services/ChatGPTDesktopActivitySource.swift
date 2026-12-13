import AppKit
import Foundation

/// Combines the desktop's actual ChatGPT turn phases with its account-scoped conversation catalog.
struct ChatGPTInboxActivity {
    private typealias Observation = ChatGPTDesktopActivityLog.Observation
    private typealias Row = ChatGPTDesktopActivityCatalog.Row
    private typealias TitleObservation = ChatGPTDesktopSidebarActivity.TitleObservation
    // Local Work can have no async status or heartbeat between prepare and cancel. Bound
    // recovery to the current launch and an hour in case the final record was lost.
    static let workRouteLifetime: TimeInterval = 60 * 60
    private let maximumSessions: Int
    private let evidenceLifetime: TimeInterval
    private var observations: [String: Observation] = [:]
    private var applied: [String: Observation] = [:]
    private var lastRows: [String: Row] = [:]
    private var diagnosticRunning: Set<String> = []
    private var restarted: Set<String> = []
    private var suppressedNative: Set<String> = []
    private var displayed: [String: AgentSessionDescriptor] = [:]
    private var nativeEvidence: [String: Date] = [:]
    private var sidebarBindings: [String: TitleObservation] = [:]
    private(set) var host: String?
    private var lastScopeEvidence: Date?

    /// Sets the maximum number and lifetime of uncorroborated desktop indicators.
    init(maximumSessions: Int = AgentNotificationConfiguration().maximumSessions,
         evidenceLifetime: TimeInterval = AgentNotificationConfiguration().chatGPTActivityEvidenceSeconds) {
        self.maximumSessions = maximumSessions
        self.evidenceLifetime = evidenceLifetime
    }

    /// Most recent native indicators are last. Unindexed conversations can be looked up again on the next poll.
    var eventIDs: [String] {
        observations.values.filter { applied[$0.conversationID] != $0 }.sorted {
            $0.timestamp == $1.timestamp ? $0.conversationID < $1.conversationID : $0.timestamp < $1.timestamp
        }.map(\.conversationID)
    }

    var trackedIDs: Set<String> { Set(displayed.keys).union(suppressedNative) }

    /// Only recent native evidence plus a temporary binding may precede the first catalog row.
    /// A long-lived Work route on its own always needs an account-scoped row.
    func pendingCatalogIDs(owner: String?) -> Set<String> {
        guard let owner else { return [] }
        return Set(observations.values.compactMap {
            $0.activity == .running && $0.work == .binding(owner: owner) && nativeEvidence[$0.conversationID] != nil
                ? $0.conversationID : nil
        })
    }

    /// Provides exact IDs from recent native events or from the same previously bound sidebar row.
    func sidebarEvidenceIDs(for samples: [ChatGPTDesktopSidebarActivity.TitleObservation], now: Date) -> Set<String> {
        guard !samples.isEmpty else { return [] }
        let cutoff = now.addingTimeInterval(-evidenceLifetime)
        let visibleRows = Dictionary(grouping: samples, by: \.title)
        let bound = sidebarBindings.compactMap { id, binding -> String? in
            guard binding.timestamp >= cutoff,
                  visibleRows[binding.title]?.contains(where: { $0.row == binding.row }) == true else { return nil }
            return id
        }
        let boundIDs = Set(bound)
        let recent = nativeEvidence.filter { $0.value >= cutoff && !boundIDs.contains($0.key) }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        return Set((bound + recent.map(\.key)).prefix(maximumSessions))
    }

    /// Allows a brief gap between native account evidence without indefinitely reusing a signed-out account.
    func previousHost(at now: Date) -> String? {
        guard let lastScopeEvidence, now.timeIntervalSince(lastScopeEvidence) < evidenceLifetime else { return nil }
        return host
    }

    /// Retains bounded, fresh evidence and ignores late or repeated log entries after rotation.
    ///
    /// Args:
    ///   events: Native conversation phase observations from the current desktop process.
    ///   now: Current poll time.
    mutating func observe(_ events: [ChatGPTDesktopActivityLog.Observation], now: Date) {
        let cutoff = now.addingTimeInterval(-evidenceLifetime)
        nativeEvidence = nativeEvidence.filter { $0.value >= cutoff }
        for event in events where event.timestamp >= cutoff {
            nativeEvidence[event.conversationID] = max(nativeEvidence[event.conversationID] ?? event.timestamp, event.timestamp)
        }
        if nativeEvidence.count > maximumSessions {
            for (id, _) in nativeEvidence.sorted(by: { $0.value < $1.value }).prefix(nativeEvidence.count - maximumSessions) {
                nativeEvidence.removeValue(forKey: id)
            }
        }
        record(events, now: now)
    }

    private mutating func record(_ events: [Observation], now: Date) {
        let cutoff = now.addingTimeInterval(-evidenceLifetime)
        let workCutoff = now.addingTimeInterval(-Self.workRouteLifetime)
        for event in events where event.timestamp >= min(cutoff, workCutoff) {
            // During startup, replay older stops too, including a settled native refetch
            // after a prepare. Ordinary activity alone still has the short freshness limit.
            if event.timestamp < cutoff, event.work == nil, observations[event.conversationID]?.work == nil {
                continue
            }
            if let previous = observations[event.conversationID],
               previous.timestamp > event.timestamp || (previous.timestamp == event.timestamp && previous.activity != .running) {
                continue
            }
            if event.activity == .running, let previous = observations[event.conversationID],
               previous.activity != .running, previous.timestamp < event.timestamp, displayed[event.conversationID] != nil {
                restarted.insert(event.conversationID)
            }
            var next = event
            if next.activity == .running, next.work == nil,
               let previous = observations[next.conversationID], previous.activity == .running {
                next.work = previous.work
            }
            observations[event.conversationID] = next
        }
        observations = observations.filter { _, event in
            event.timestamp >= cutoff || (event.work != nil && event.activity == .running && event.timestamp >= workCutoff)
        }
        if observations.count > maximumSessions {
            let oldest = observations.values.sorted { $0.timestamp < $1.timestamp }.prefix(observations.count - maximumSessions)
            for event in oldest { observations.removeValue(forKey: event.conversationID) }
        }
        diagnosticRunning.formIntersection(observations.keys)
        applied = applied.filter { observations[$0.key] != nil }
    }

    /// Produces changes for running rows only. Losing a live observation cannot create a completion alert.
    ///
    /// Args:
    ///   catalog: Display metadata and native async flags for one verified ChatGPT account.
    ///   sidebarTitles: Current native sidebar observations whose rows expose a title without a conversation URL.
    ///   now: Current poll time, also used to expire diagnostics that have lost their owner.
    /// Returns:
    ///   Stable additions, title updates, and withdrawals for the existing inbox.
    mutating func reconcile(_ catalog: ChatGPTDesktopActivityCatalog.Snapshot,
                            sidebarTitles: [ChatGPTDesktopSidebarActivity.TitleObservation] = [],
                            now: Date) -> [AgentInboxUpdate] {
        record([], now: now)
        var updates: [AgentInboxUpdate] = []
        if let host, host != catalog.host {
            // A newly received event may be the only evidence for the first turn in the next account.
            let unresolved = observations.filter { applied[$0.key] != $0.value }
            updates = reset(now: now)
            observations = unresolved.filter { catalog.host == nil || catalog.rows[$0.key] != nil }
        }
        if catalog.host != nil, previousHost(at: now) == nil { lastScopeEvidence = now }
        host = catalog.host
        guard host != nil else { return updates }
        var resolved: [Observation] = []
        for sample in sidebarTitles {
            guard let id = catalog.resolvedSidebarTitles[sample.title], catalog.rows[id] != nil,
                  now.timeIntervalSince(sample.timestamp) <= evidenceLifetime else { continue }
            if let previous = observations[id], previous.timestamp > sample.timestamp { continue }
            if sample.activity == .running {
                sidebarBindings[id] = sample
            } else {
                // A rename or account switch can give this title to a different conversation between polls.
                guard let binding = sidebarBindings[id], binding.title == sample.title, binding.row == sample.row else { continue }
                sidebarBindings.removeValue(forKey: id)
            }
            resolved.append(.init(conversationID: id, timestamp: sample.timestamp, activity: sample.activity))
        }
        if !resolved.isEmpty { record(resolved, now: now) }
        sidebarBindings = sidebarBindings.filter { observations[$0.key]?.activity == .running }
        var next: [String: AgentSessionDescriptor] = [:]
        for (id, row) in catalog.rows {
            if let previous = lastRows[id], previous.asyncStatus != row.asyncStatus {
                suppressedNative.remove(id)
                // An updated native phase supersedes the prior diagnostic hint. A new event below wins.
                if ChatGPTAsyncActivity.isRunning(previous.asyncStatus) || ChatGPTAsyncActivity.isRunning(row.asyncStatus)
                    || row.asyncStatus == ChatGPTAsyncActivity.unread {
                    diagnosticRunning.remove(id)
                }
            }
            if let event = observations[id], applied[id] != event {
                applied[id] = event
                lastScopeEvidence = max(lastScopeEvidence ?? event.timestamp, event.timestamp)
                if event.activity == .running {
                    diagnosticRunning.insert(id)
                    suppressedNative.remove(id)
                } else {
                    diagnosticRunning.remove(id)
                    if ChatGPTAsyncActivity.isRunning(row.asyncStatus) { suppressedNative.insert(id) }
                }
            }
            guard diagnosticRunning.contains(id) || (ChatGPTAsyncActivity.isRunning(row.asyncStatus) && !suppressedNative.contains(id)) else { continue }
            let descriptor = AgentSessionDescriptor(sessionID: id, application: .codex, title: row.title,
                workspacePath: nil, updatedAt: displayed[id]?.updatedAt ?? now.timeIntervalSince1970,
                matchTexts: [], openCapability: .chatGPTConversation)
            next[id] = descriptor
            let beganAnotherTurn = restarted.remove(id) != nil
            if beganAnotherTurn, let old = displayed[id] { updates.append(.init(session: old, status: .idle, observedAt: now)) }
            if beganAnotherTurn || displayed[id] != descriptor {
                updates.append(.init(session: descriptor, status: .running, observedAt: now))
            }
        }
        for (id, session) in displayed where next[id] == nil {
            updates.append(.init(session: session, status: .idle, observedAt: now))
        }
        suppressedNative.formIntersection(catalog.rows.keys)
        diagnosticRunning.formIntersection(catalog.rows.keys)
        restarted.formIntersection(next.keys)
        lastRows = catalog.rows
        displayed = next
        return updates
    }

    /// Withdraws the previous process or account and forgets its transient identities and title metadata.
    mutating func reset(now: Date = Date()) -> [AgentInboxUpdate] {
        let updates = displayed.values.map { AgentInboxUpdate(session: $0, status: .idle, observedAt: now) }
        self = Self(maximumSessions: maximumSessions, evidenceLifetime: evidenceLifetime)
        return updates
    }

}

/// Passively observes an already-running ChatGPT desktop without opening conversations or starting an agent.
struct ChatGPTDesktopActivitySource: Sendable {
    let configuration: AgentNotificationConfiguration
    var home = FileManager.default.homeDirectoryForCurrentUser
    var allowed: @Sendable () -> Bool = { AgentSessionPrivacy.isAllowed }

    /// Runs the existing inbox emission contract and rechecks consent and process identity after each read.
    ///
    /// Args:
    ///   emit: Generation-checked callback shared by the inbox's desktop observers.
    func run(emit: @escaping @Sendable (AgentInboxUpdate) async -> Void) async {
        guard allowed(), !Task.isCancelled else { return }
        let worker = Task.detached(priority: .utility) {
            var activity = ChatGPTInboxActivity(maximumSessions: configuration.maximumSessions,
                                               evidenceLifetime: configuration.chatGPTActivityEvidenceSeconds)
            let catalog = ChatGPTDesktopActivityCatalog(database: home.appendingPathComponent(".codex/sqlite/codex.db"),
                profile: home.appendingPathComponent("Library/Application Support/Codex").path,
                maximumSessions: configuration.maximumSessions,
                rendererDatabase: home.appendingPathComponent(".codex/.codex-global-state.sqlite"))
            let logRoot = home.appendingPathComponent("Library/Logs/com.openai.codex")
            var logConfiguration = ChatGPTDesktopActivityLog.Configuration()
            // The main log can hold the whole turn. Keep the total poll budget unchanged.
            logConfiguration.maximumBytesPerFile = logConfiguration.maximumBytesPerPoll
            logConfiguration.maximumObservationAge = max(configuration.chatGPTActivityEvidenceSeconds,
                                                          ChatGPTInboxActivity.workRouteLifetime)
            logConfiguration.maximumBindingWait = configuration.chatGPTActivityEvidenceSeconds
            logConfiguration.maximumWorkRoutes = configuration.maximumSessions * 2
            var runtime: AgentIndexProcessIdentity?
            var log: ChatGPTDesktopActivityLog?
            var rendererOwner: String?
            var sidebar = ChatGPTDesktopSidebarActivity()
            var failureSince: Date?
            while allowed(), !Task.isCancelled {
                let now = Date()
                var updates: [AgentInboxUpdate] = []
                if let existing = runtime, AgentIndexProcessIdentity.read(pid: existing.pid) != existing {
                    updates = activity.reset(now: now)
                    runtime = nil
                    log = nil
                    rendererOwner = nil
                    sidebar = ChatGPTDesktopSidebarActivity()
                }
                if runtime == nil, let found = findDesktop() {
                    runtime = found
                    log = ChatGPTDesktopActivityLog(logRoot: logRoot, monitoringStartedAt: now, desktopPID: found.pid,
                                                    configuration: logConfiguration)
                    failureSince = nil
                }
                if let current = runtime {
                    do {
                        var events = try log?.poll(now: now) ?? []
                        try Task.checkCancellation()
                        guard allowed() else { return }
                        let localIDs = log?.pendingWorkIDs ?? []
                        let renderer = log?.launchID == nil ? nil : try catalog.renderer(localIDs: localIDs)
                        if rendererOwner != nil && rendererOwner != renderer?.owner {
                            updates += activity.reset(now: now)
                            sidebar = ChatGPTDesktopSidebarActivity()
                            log?.discardWorkRoutes()
                            events.removeAll()
                        }
                        rendererOwner = renderer?.owner
                        if let renderer { events += log?.resolveWork(renderer) ?? [] }
                        events += sidebar.snapshot(pid: current.pid, now: now)
                        try Task.checkCancellation()
                        guard allowed() else { return }
                        activity.observe(events.sorted { $0.timestamp < $1.timestamp }, now: now)
                        let ids = activity.eventIDs
                        let sidebarTitles = Array(sidebar.titleObservations.prefix(configuration.maximumSessions))
                        let sidebarEvidence = activity.sidebarEvidenceIDs(for: sidebarTitles, now: now)
                        if log?.launchID != nil || !ids.isEmpty || !activity.trackedIDs.isEmpty || !sidebarEvidence.isEmpty {
                            let snapshot = try catalog.snapshot(launchID: log?.launchID, eventIDs: ids,
                                trackedIDs: activity.trackedIDs, previousHost: activity.previousHost(at: now),
                                sidebarTitles: sidebarTitles.map(\.title), sidebarEvidenceIDs: sidebarEvidence,
                                rendererOwner: rendererOwner, workIDs: activity.pendingCatalogIDs(owner: rendererOwner))
                            try Task.checkCancellation()
                            guard allowed() else { return }
                            if AgentIndexProcessIdentity.read(pid: current.pid) == current {
                                // Owner settings and catalog live in separate databases. A switch between
                                // the two reads must never publish the old account's titles.
                                if let renderer, try catalog.renderer(localIDs: localIDs)?.owner != renderer.owner {
                                    updates += activity.reset(now: now)
                                    log?.discardWorkRoutes()
                                    sidebar = ChatGPTDesktopSidebarActivity()
                                } else {
                                    updates += activity.reconcile(snapshot, sidebarTitles: sidebarTitles, now: now)
                                }
                                failureSince = nil
                            }
                        }
                    } catch is CancellationError { return }
                    catch {
                        if failureSince == nil {
                            DebugFileLogger.log("[AgentInbox] ChatGPT desktop activity metadata unavailable")
                            failureSince = now
                        }
                        if let failureSince, now.timeIntervalSince(failureSince) >= configuration.chatGPTActivityEvidenceSeconds {
                            updates += activity.reset()
                        }
                    }
                }
                for update in updates {
                    guard allowed(), !Task.isCancelled else { return }
                    await emit(update)
                }
                do { try await Task.sleep(for: .seconds(configuration.codexReadReconcileIntervalSeconds)) }
                catch { return }
            }
        }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    /// Selects the current, same-user ChatGPT main process with the same publisher checks as the Codex observer.
    private func findDesktop() -> AgentIndexProcessIdentity? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: AgentDesktopApplication.codex.bundleIdentifier)
        guard let app = apps.first(where: { !$0.isTerminated }), let process = AgentIndexProcessIdentity.read(pid: app.processIdentifier),
              CodexInboxSocket.trustedDesktop(app.processIdentifier, signingTeam: configuration.codexSigningTeamIdentifier)
        else { return nil }
        return process
    }
}
