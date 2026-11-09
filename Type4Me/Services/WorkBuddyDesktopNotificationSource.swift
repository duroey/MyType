import Foundation

/// Owns passive, bounded WorkBuddy metadata and visible-message reads while consent remains enabled.
final class WorkBuddyDesktopNotificationSource: @unchecked Sendable {
    private struct TranscriptRevision: Equatable {
        let status: String
        let updatedAt: Date
        let activityAt: Date
        let unread: Bool?
    }

    private let configuration: AgentNotificationConfiguration
    private let home: URL
    private let accessCheck: @Sendable () -> Bool

    /// Creates an observer governed by the existing local-conversation permission.
    ///
    /// Args:
    ///   configuration: Polling, native identity and resource bounds.
    ///   home: Profile root, replaceable by isolated fixtures.
    ///   accessCheck: Permission checked before and after every snapshot and callback.
    init(configuration: AgentNotificationConfiguration = .init(),
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         accessCheck: @escaping @Sendable () -> Bool = { AgentSessionPrivacy.isAllowed }) {
        self.configuration = configuration
        self.home = home
        self.accessCheck = accessCheck
    }

    /// Reconciles signed native activity without creating tasks, modifying sessions or restoring old alerts.
    ///
    /// Args:
    ///   emit: Existing generation-checked queue callback.
    func run(emit: @escaping @Sendable (AgentInboxUpdate) async -> Void) async {
        guard accessCheck(), !Task.isCancelled else { return }
        let worker = Task.detached(priority: .utility) { [self] in
            var projection = WorkBuddyInboxProjection(configuration: configuration)
            var runtime: WorkBuddyLocalState.Runtime?
            var previousIdentity: String?
            var nextDiscovery: TimeInterval = 0
            var evidence: [String: WorkBuddyTranscriptEvidence] = [:]
            var retries: [String: (revision: TranscriptRevision, after: TimeInterval)] = [:]
            var cursor = 0
            var failureCategory: String?
            while !Task.isCancelled, accessCheck() {
                do {
                    let now = ProcessInfo.processInfo.systemUptime
                    if runtime == nil || now >= nextDiscovery || runtime?.isCurrent() != true {
                        runtime = try WorkBuddyLocalState.discover(configuration: configuration, home: home)
                        nextDiscovery = now + configuration.discoveryIntervalSeconds
                    }
                    guard !Task.isCancelled, accessCheck() else { return }
                    if let runtime {
                        if previousIdentity != runtime.identity {
                            evidence.removeAll()
                            retries.removeAll()
                            cursor = 0
                            previousIdentity = runtime.identity
                        }
                        let rows = try WorkBuddyLocalState.sessions(runtime: runtime, configuration: configuration, home: home)
                        guard !Task.isCancelled, accessCheck(), runtime.isCurrent() else { throw CancellationError() }
                        let selected = WorkBuddyInboxProjection.select(rows, maximum: configuration.maximumSessions)
                        let present = Set(selected.map(\.id))
                        evidence = evidence.filter { present.contains($0.key) }
                        retries = retries.filter { present.contains($0.key) }
                        let needed = selected.filter { row in
                            let revision = TranscriptRevision(status: row.status, updatedAt: row.updatedAt,
                                activityAt: row.lastActivityAt, unread: row.unread)
                            return projection.needsTranscript(row, hasCachedEvidence: evidence[row.id] != nil)
                                && (retries[row.id].map { $0.revision != revision || now >= $0.after } ?? true)
                        }
                        var refreshed = Set<String>()
                        if !needed.isEmpty {
                            let count = min(needed.count, configuration.maximumWorkBuddyTranscriptReads)
                            for offset in 0..<count {
                                guard !Task.isCancelled, accessCheck() else { return }
                                let row = needed[(cursor + offset) % needed.count]
                                if let tail = WorkBuddyLocalState.transcript(session: row, home: home, configuration: configuration) {
                                    evidence[row.id] = tail
                                    refreshed.insert(row.id)
                                    if row.status == "pending", tail.pendingRequests.isEmpty {
                                        retries[row.id] = (TranscriptRevision(status: row.status, updatedAt: row.updatedAt,
                                            activityAt: row.lastActivityAt, unread: row.unread), now + configuration.discoveryIntervalSeconds)
                                    } else { retries.removeValue(forKey: row.id) }
                                } else {
                                    evidence.removeValue(forKey: row.id)
                                    let active = ["working", "planning", "pending"].contains(row.status)
                                        || row.lastActivityAt >= runtime.startedAt
                                    retries[row.id] = (TranscriptRevision(status: row.status, updatedAt: row.updatedAt,
                                        activityAt: row.lastActivityAt, unread: row.unread),
                                        now + (active ? configuration.reconnectDelaySeconds : configuration.discoveryIntervalSeconds))
                                }
                            }
                            cursor = (cursor + count) % needed.count
                        }
                        guard !Task.isCancelled, accessCheck(), runtime.isCurrent() else { throw CancellationError() }
                        let verifiedRows = try WorkBuddyLocalState.sessions(runtime: runtime, configuration: configuration, home: home)
                        guard !Task.isCancelled, accessCheck(), runtime.isCurrent() else { throw CancellationError() }
                        let current = WorkBuddyInboxProjection.select(verifiedRows, maximum: configuration.maximumSessions)
                        let previousByID = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0) })
                        let verifiedIDs = Set(current.map(\.id))
                        evidence = evidence.filter { verifiedIDs.contains($0.key) }
                        for row in current where previousByID[row.id] != row {
                            evidence.removeValue(forKey: row.id)
                            refreshed.remove(row.id)
                            retries.removeValue(forKey: row.id)
                        }
                        failureCategory = nil
                        let updates = projection.apply(sessions: current, transcripts: evidence,
                            runtimeIdentity: runtime.identity, runtimeStartedAt: runtime.startedAt,
                            refreshedTranscripts: refreshed)
                        for update in updates {
                            guard !Task.isCancelled, accessCheck() else { return }
                            await emit(update)
                        }
                    } else {
                        for update in projection.disconnected() {
                            guard !Task.isCancelled, accessCheck() else { return }
                            await emit(update)
                        }
                    }
                } catch is CancellationError {
                    if Task.isCancelled || !accessCheck() { return }
                    runtime = nil
                    for update in projection.disconnected() {
                        guard !Task.isCancelled, accessCheck() else { return }
                        await emit(update)
                    }
                } catch {
                    guard !Task.isCancelled, accessCheck() else { return }
                    runtime = nil
                    let category = String(describing: type(of: error))
                    if category != failureCategory {
                        NSLog("[AgentInbox] WorkBuddy native observation unavailable (%@).", category)
                        failureCategory = category
                    }
                    for update in projection.disconnected() {
                        guard !Task.isCancelled, accessCheck() else { return }
                        await emit(update)
                    }
                }
                do { try await Task.sleep(for: .seconds(configuration.workBuddyReconcileIntervalSeconds)) }
                catch { return }
            }
        }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
