import AppKit
import Darwin
import Foundation
import Security
import OSLog

/// Share the rollout reader's catalog while the socket worker owns all subscription state.
final class CodexInboxInvalidations: @unchecked Sendable {
    private let lock = NSLock()
    private var catalog: [AgentSessionDescriptor] = []
    private var active: [AgentSessionDescriptor] = []
    private var activeChanged = false
    private var discovery = false
    private var receipts = false

    init() {}

    func publishSessions(_ sessions: [AgentSessionDescriptor]) {
        lock.withLock {
            catalog = sessions
            discovery = true
        }
    }

    func sessionSnapshot() -> [AgentSessionDescriptor] { lock.withLock { catalog } }

    func activeTurnsChanged(_ sessions: [AgentSessionDescriptor]) {
        lock.withLock {
            active = sessions
            activeChanged = true
        }
    }

    func invalidateDiscovery() { lock.withLock { discovery = true } }
    func invalidateReceipts() { lock.withLock { receipts = true } }

    /// Active turns can change immediately, even while a catalog refresh is coalescing.
    func take(allowDiscovery: Bool) -> (discovery: Bool, receipts: Bool, active: [AgentSessionDescriptor]?) {
        lock.withLock {
            let reload = allowDiscovery && discovery
            let refresh = receipts
            let priority: [AgentSessionDescriptor]? = reload || activeChanged ? active : nil
            if reload { discovery = false }
            activeChanged = false
            receipts = false
            return (reload, refresh, priority)
        }
    }
}

/// Passively follows desktop-owned conversations; it never starts an agent or sends user input.
final class CodexDesktopNotificationSource: @unchecked Sendable {
    typealias SessionLoader = @Sendable () throws -> [AgentSessionDescriptor]
    private let configuration: AgentNotificationConfiguration
    private let invalidations: CodexInboxInvalidations
    private let loadSessions: SessionLoader

    /// Creates a bounded observer of Codex's existing, same-user desktop IPC endpoint.
    ///
    /// Args:
    ///   configuration: Discovery, socket, memory, and preview limits.
    ///   invalidations: Coalesced metadata and receipt changes from the local file watcher.
    ///   loadSessions: Shared catalog snapshot or an independent reader. Metadata alone never proves ownership.
    init(configuration: AgentNotificationConfiguration = .init(), invalidations: CodexInboxInvalidations = .init(),
         loadSessions: SessionLoader? = nil) {
        self.configuration = configuration
        self.invalidations = invalidations
        self.loadSessions = loadSessions ?? {
            try CodexMetadataSessionCatalog(configuration: .init(excludesSubagents: true)).loadSessions()
        }
    }

    /// Observes until cancellation, reconnecting without replaying historical completion alerts.
    ///
    /// Args:
    ///   reportIssue: Receives format availability independently of conversation contents.
    ///   emit: Receives verified native states; unavailable states retain previous unanswered requests.
    func run(reportIssue: @escaping @Sendable (AgentInboxSourceIssue?) async -> Void = { _ in },
             emit: @escaping @Sendable (AgentInboxUpdate) async -> Void) async {
        guard (try? configuration.validate()) != nil else { return }
        let worker = Task.detached(priority: .utility) { [self] in
            var reconnectAttempt = 0
            var health = CodexInboxCompatibilityHealth()
            while !Task.isCancelled {
                let started = ProcessInfo.processInfo.systemUptime
                do { try await observe(health: &health, reportIssue: reportIssue, emit: emit) }
                catch is CancellationError { return }
                catch {
                    let previousIssue = health.issue
                    if error as? CodexInboxError == .socketUnavailable { health.reset() }
                    else { _ = health.recordFailure(error as? CodexInboxError) }
                    if health.issue != previousIssue { await reportIssue(health.issue) }
                    let reason = (error as? CodexInboxError).map { String(describing: $0) } ?? "unexpectedError"
                    Logger(subsystem: "com.mytype.app", category: "AgentInbox").error("Codex observer reconnecting: \(reason, privacy: .public)")
                }
                reconnectAttempt = ProcessInfo.processInfo.systemUptime - started >= configuration.discoveryIntervalSeconds
                    ? 0 : min(reconnectAttempt + 1, configuration.maximumSnapshotRetries)
                let delay = min(configuration.discoveryIntervalSeconds,
                                configuration.reconnectDelaySeconds * pow(2, Double(reconnectAttempt)))
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
        }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    /// Maintains one authenticated connection and a bounded set of explicitly discovered owners.
    ///
    /// Args:
    ///   health: Bounded compatibility evidence retained across reconnections.
    ///   reportIssue: Destination for content-free availability changes.
    ///   emit: Destination for visible conversation observations.
    ///
    /// Raises:
    ///   Error: The peer disappeared, violated the protocol, or exceeded configured bounds.
    private func observe(health: inout CodexInboxCompatibilityHealth,
                         reportIssue: @escaping @Sendable (AgentInboxSourceIssue?) async -> Void,
                         emit: @escaping @Sendable (AgentInboxUpdate) async -> Void) async throws {
        let socket = try CodexInboxSocket(configuration: configuration)
        defer { socket.close() }
        let initializeID = UUID().uuidString
        try socket.send(["type": "request", "requestId": initializeID, "sourceClientId": "", "version": 0,
                         "method": "initialize", "params": ["clientType": "mytype-notification-observer"]])
        let initializationDeadline = ProcessInfo.processInfo.systemUptime + configuration.ioTimeoutSeconds
        var clientID: String?
        var discovery = CodexInboxOwnerDiscovery(configuration: configuration)
        var owners: [String: String] = [:]
        var reducers: [String: CodexInboxStateReducer] = [:]
        var followDeadlines: [String: TimeInterval] = [:]
        var pendingReadRefreshes: Set<String> = []
        var readReconciliation = CodexReadReconciliationSchedule(configuration: configuration)
        var retries: [String: Int] = [:]
        var allowReloadAfter: TimeInterval = 0
        do {
            while !Task.isCancelled {
                let now = ProcessInfo.processInfo.systemUptime
                if clientID == nil, now >= initializationDeadline { throw CodexInboxError.timeout }
                let changes = clientID.map { _ in invalidations.take(allowDiscovery: now >= allowReloadAfter) }
                if changes?.receipts == true { readReconciliation.invalidate() }
                if let clientID, let active = changes?.active {
                    var catalog: [AgentSessionDescriptor]?
                    if changes?.discovery == true {
                        catalog = try loadSessions()
                        allowReloadAfter = now + configuration.reconnectDelaySeconds
                    }
                    let previous = discovery.sessions
                    discovery.replaceSessions(catalog, active: active, owners: owners)
                    let wanted = Set(discovery.sessions.keys)
                    let previousIssue = health.issue
                    health.retainSessions(wanted)
                    if health.issue != previousIssue { await reportIssue(health.issue) }
                    for id in Array(owners.keys) where !wanted.contains(id) {
                        try socket.follow(clientID: clientID, ownerID: owners[id]!, sessionID: id, following: false)
                        if let session = previous[id] { await emit(.init(session: session, status: .unknown)) }
                        owners[id] = nil; reducers[id] = nil; followDeadlines[id] = nil
                    }
                    retries = retries.filter { wanted.contains($0.key) }
                    pendingReadRefreshes.formIntersection(wanted)
                }
                if let clientID {
                    for request in discovery.requests(now: now) {
                        try socket.send(["type": "request", "requestId": request.requestID, "sourceClientId": clientID,
                                         "version": 1, "method": "thread-owner-discovery",
                                         "timeoutMs": Int(configuration.ioTimeoutSeconds * 1_000),
                                         "params": ["hostId": "local", "conversationId": request.sessionID]])
                    }
                }
                for id in Array(followDeadlines.keys) where followDeadlines[id]! < now {
                    guard let owner = owners[id], let clientID else { continue }
                    if let session = discovery.sessions[id] { await emit(.init(session: session, status: .unknown)) }
                    let attempts = retries[id, default: 0] + 1
                    retries[id] = attempts
                    if attempts > configuration.maximumSnapshotRetries {
                        try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: false)
                        owners[id] = nil; reducers[id] = nil; followDeadlines[id] = nil; retries[id] = nil
                        pendingReadRefreshes.remove(id)
                        discovery.retry(id, after: now + configuration.discoveryIntervalSeconds)
                        continue
                    }
                    try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: false)
                    try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                    followDeadlines[id] = now + configuration.ioTimeoutSeconds
                }
                if let clientID, readReconciliation.isDue(now: now) {
                    let candidates = Set(owners.keys.filter { reducers[$0]?.readReconciliationTurnID != nil })
                    for id in readReconciliation.dueSessionIDs(candidates: candidates,
                        inFlight: Set(followDeadlines.keys), now: now) {
                        guard let owner = owners[id] else { continue }
                        // Read changes can omit stream patches. Refresh only unresolved completed
                        // turns, without interrupting a subscription or racing an in-flight snapshot.
                        try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                        followDeadlines[id] = now + configuration.ioTimeoutSeconds
                    }
                }
                guard let packet = try socket.receive() else { continue }
                if packet["type"] as? String == "client-discovery-request" {
                    // The router can ask all peers whether they implement an action. This observer implements none.
                    if let requestID = packet["requestId"] as? String {
                        try socket.send(["type": "client-discovery-response", "requestId": requestID,
                                         "response": ["canHandle": false]])
                    }
                    continue
                }
                if packet["type"] as? String == "response", let requestID = packet["requestId"] as? String {
                    if requestID == initializeID {
                        guard packet["resultType"] as? String == "success",
                              let result = packet["result"] as? [String: Any],
                              let value = result["clientId"] as? String, UUID(uuidString: value) != nil else {
                            throw CodexInboxError.protocolMismatch
                        }
                        clientID = value
                        invalidations.invalidateDiscovery()
                        let previousIssue = health.issue
                        health.recordSuccess()
                        if health.issue != previousIssue { await reportIssue(health.issue) }
                    } else if let session = discovery.resolve(requestID), let clientID {
                        let id = session.sessionID
                        let owner = packet["handledByClientId"] as? String
                        guard packet["resultType"] as? String == "success", let owner, UUID(uuidString: owner) != nil else {
                            let previousIssue = health.issue
                            health.recordSuccess(sessionID: id)
                            if health.issue != previousIssue { await reportIssue(health.issue) }
                            if let previous = owners.removeValue(forKey: id) {
                                try socket.follow(clientID: clientID, ownerID: previous, sessionID: id, following: false)
                                await emit(.init(session: session, status: .unknown))
                                discovery.retry(id, after: now + configuration.reconnectDelaySeconds)
                            }
                            reducers[id] = nil; followDeadlines[id] = nil
                            pendingReadRefreshes.remove(id)
                            continue
                        }
                        if owners[id] != owner {
                            if let previous = owners[id] {
                                try socket.follow(clientID: clientID, ownerID: previous, sessionID: id, following: false)
                                await emit(.init(session: session, status: .unknown))
                            }
                            pendingReadRefreshes.remove(id)
                            owners[id] = owner
                            reducers[id] = CodexInboxStateReducer(configuration: configuration)
                            retries[id] = 0
                            try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                            followDeadlines[id] = now + configuration.ioTimeoutSeconds
                        }
                    }
                    continue
                }
                if packet["method"] as? String == "ipc-connection-reset" { throw CodexInboxError.disconnected }
                if let id = CodexInboxStateReducer.readStateRefreshSessionID(packet: packet),
                   let owner = owners[id], reducers[id] != nil, let clientID {
                    // Broadcasts are hints only. Re-following returns a fresh, owner-validated snapshot
                    // without detaching or resetting turn history, even at the same revision.
                    if followDeadlines[id] != nil {
                        pendingReadRefreshes.insert(id)
                    } else {
                        try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                        followDeadlines[id] = now + configuration.ioTimeoutSeconds
                    }
                }
                if packet["method"] as? String == "client-status-changed",
                   let params = packet["params"] as? [String: Any],
                   let peer = params["clientId"] as? String, peer != clientID {
                    if params["status"] as? String == "disconnected" {
                        for id in Array(owners.keys) where owners[id] == peer {
                            if let session = discovery.sessions[id] { await emit(.init(session: session, status: .unknown)) }
                            owners[id] = nil; reducers[id] = nil; followDeadlines[id] = nil
                            pendingReadRefreshes.remove(id)
                            discovery.retry(id, after: now + configuration.reconnectDelaySeconds)
                        }
                    } else if params["status"] as? String == "connected" {
                        for id in discovery.sessions.keys where owners[id] == nil { discovery.request(id) }
                    }
                    continue
                }
                // An ownership transfer can precede the previous owner's disconnect. Only a
                // targeted discovery response may switch subscriptions or authorize a new sender.
                if let method = packet["method"] as? String,
                   method == "thread-stream-following-status-requested" || method == "thread-stream-state-changed",
                   let params = packet["params"] as? [String: Any], params["hostId"] as? String == "local",
                   let id = params["conversationId"] as? String,
                   let sender = packet["sourceClientId"] as? String, sender != owners[id] {
                    discovery.request(id)
                    continue
                }
                if packet["method"] as? String == "thread-stream-following-status-requested",
                   CodexInboxProtocolCompatibility.nonnegativeInteger(packet["version"]) != nil,
                   let params = packet["params"] as? [String: Any],
                   params["hostId"] as? String == "local", let id = params["conversationId"] as? String,
                   let owner = owners[id], packet["sourceClientId"] as? String == owner, let clientID {
                    reducers[id]?.invalidateRevision()
                    try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                    followDeadlines[id] = now + configuration.ioTimeoutSeconds
                }
                guard packet["method"] as? String == "thread-stream-state-changed",
                      let parameters = packet["params"] as? [String: Any],
                      let id = parameters["conversationId"] as? String,
                      let owner = owners[id], let session = discovery.sessions[id], var reducer = reducers[id], let clientID else { continue }
                do {
                    let update = try reducer.accept(packet: packet, ownerID: owner, session: session)
                    reducers[id] = reducer
                    if reducers.values.reduce(0, { $0 + $1.estimatedBytes }) > configuration.maximumCodexStateBytes {
                        for key in Array(reducers.keys) { try reducers[key]?.recountBytes() }
                        guard reducers.values.reduce(0, { $0 + $1.estimatedBytes }) <= configuration.maximumCodexStateBytes else {
                            throw CodexInboxError.capacityExceeded
                        }
                    }
                    let receivedSnapshot = (parameters["change"] as? [String: Any])?["type"] as? String == "snapshot"
                    // A patch can arrive while the owner is preparing the requested snapshot. It
                    // does not acknowledge that refresh, including a same-revision read refresh.
                    if receivedSnapshot {
                        followDeadlines[id] = nil
                        retries[id] = 0
                    }
                    let previousIssue = health.issue
                    health.recordSuccess(sessionID: id)
                    if health.issue != previousIssue {
                        DebugFileLogger.log("[AgentInbox] source=codex stage=projection compatibility=recovered")
                        await reportIssue(health.issue)
                    }
                    await emit(update)
                    if receivedSnapshot, pendingReadRefreshes.remove(id) != nil {
                        try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                        followDeadlines[id] = now + configuration.ioTimeoutSeconds
                    }
                } catch {
                    let previousIssue = health.issue
                    if health.recordFailure(error as? CodexInboxError, sessionID: id) {
                        let version = CodexInboxProtocolCompatibility.nonnegativeInteger(packet["version"]).map(String.init) ?? "invalid"
                        let reason = (error as? CodexInboxError).map { String(describing: $0) } ?? "unexpectedError"
                        DebugFileLogger.log("[AgentInbox] source=codex stage=projection compatibility=unavailable version=\(version) reason=\(reason)")
                    }
                    if health.issue != previousIssue { await reportIssue(health.issue) }
                    await emit(.init(session: session, status: .unknown))
                    let attempts = retries[id, default: 0] + 1
                    if error as? CodexInboxError == .capacityExceeded || attempts > configuration.maximumSnapshotRetries {
                        // A large conversation must not disconnect healthy streams or trigger an immediate retry loop.
                        try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: false)
                        owners[id] = nil; reducers[id] = nil; followDeadlines[id] = nil; retries[id] = nil
                        pendingReadRefreshes.remove(id)
                        discovery.retry(id, after: now + configuration.discoveryIntervalSeconds)
                        continue
                    }
                    reducers[id]?.invalidateRevision()
                    retries[id] = attempts
                    try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: false)
                    try socket.follow(clientID: clientID, ownerID: owner, sessionID: id, following: true)
                    followDeadlines[id] = now + configuration.ioTimeoutSeconds
                }
            }
        } catch {
            for (id, session) in discovery.sessions where owners[id] != nil { await emit(.init(session: session, status: .unknown)) }
            throw error
        }
        // Socket close is the router's authoritative follower cleanup, including cancellation during a partial frame.
    }
}

enum CodexInboxError: Error, Equatable {
    case socketUnavailable, untrustedPeer, timeout, disconnected, protocolMismatch, unsupportedState, revisionGap, invalidPatch, capacityExceeded
}

/// Keeps at most one outstanding ownership probe per catalog entry. A timeout retries
/// that entry alone and never tears down an otherwise healthy stream.
struct CodexInboxOwnerDiscovery {
    private let configuration: AgentNotificationConfiguration
    private(set) var sessions: [String: AgentSessionDescriptor] = [:]
    private var recent: [AgentSessionDescriptor] = []
    private var activeIDs: Set<String> = []
    private var queued: Set<String> = []
    private var pending: [String: (id: String, deadline: TimeInterval)] = [:]
    private var notBefore: [String: TimeInterval] = [:]
    private var attempts: [String: Int] = [:]

    init(configuration: AgentNotificationConfiguration) { self.configuration = configuration }

    /// A turn transition can promote a previously dormant thread without reading the catalog.
    mutating func replaceSessions(_ catalog: [AgentSessionDescriptor]?, active: [AgentSessionDescriptor] = [],
                                  owners: [String: String] = [:]) {
        func valid(_ session: AgentSessionDescriptor) -> Bool {
            session.application == .codex && UUID(uuidString: session.sessionID) != nil
        }
        let limit = configuration.maximumSessions
        if let catalog {
            recent = Array(catalog.filter(valid).sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
        }
        let live = active.filter(valid).sorted { $0.updatedAt > $1.updatedAt }.prefix(limit)
        var next = Dictionary(live.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        activeIDs = Set(next.keys)
        for session in recent where next.count < limit || activeIDs.contains(session.sessionID) {
            next[session.sessionID] = session
        }
        queued.formIntersection(next.keys)
        let inFlight = Set(pending.values.map { $0.id })
        for (id, session) in next where owners[id] == nil && !inFlight.contains(id) {
            if sessions[id] != session || activeIDs.contains(id) { queued.insert(id) }
        }
        pending = pending.filter { next[$0.value.id] != nil }
        notBefore = notBefore.filter { next[$0.key] != nil }
        attempts = attempts.filter { next[$0.key] != nil }
        sessions = next
    }

    mutating func request(_ id: String) {
        if sessions[id] != nil { queued.insert(id) }
    }

    /// Discard replies issued before the disconnect or failed subscription.
    mutating func retry(_ id: String, after deadline: TimeInterval) {
        guard sessions[id] != nil else { return }
        pending = pending.filter { $0.value.id != id }
        attempts[id] = nil
        notBefore[id] = deadline
        queued.insert(id)
    }

    mutating func requests(now: TimeInterval) -> [(requestID: String, sessionID: String)] {
        for (key, request) in pending where request.deadline <= now {
            pending[key] = nil
            if attempts[request.id, default: 0] < configuration.maximumSubscriptionAttempts {
                queued.insert(request.id)
                notBefore[request.id] = now + configuration.reconnectDelaySeconds
            } else {
                attempts[request.id] = nil
            }
        }
        guard !queued.isEmpty else { return [] }
        let inFlight = Set(pending.values.map { $0.id })
        let due = queued.filter { !inFlight.contains($0) && notBefore[$0, default: 0] <= now }
        queued.subtract(due)
        return due.compactMap { sessions[$0] }.sorted {
            let left = activeIDs.contains($0.sessionID), right = activeIDs.contains($1.sessionID)
            return left == right ? $0.updatedAt > $1.updatedAt : left
        }.map { session in
            let id = session.sessionID
            let key = UUID().uuidString
            pending[key] = (id, now + configuration.ioTimeoutSeconds)
            attempts[id, default: 0] += 1
            notBefore[id] = now + configuration.reconnectDelaySeconds
            return (key, id)
        }
    }

    mutating func resolve(_ requestID: String) -> AgentSessionDescriptor? {
        guard let request = pending.removeValue(forKey: requestID) else { return nil }
        attempts[request.id] = nil
        return sessions[request.id]
    }
}

/// Each receipt change schedules one finite pass over unresolved completions.
struct CodexReadReconciliationSchedule {
    private let intervalSeconds: TimeInterval
    private let maximumRefreshes: Int
    private var nextCheck: TimeInterval = 0
    private var invalidated = false
    private var remaining: Set<String> = []
    private var lastScheduled: [String: TimeInterval] = [:]

    /// Creates a small read-state reconciliation budget from the notification configuration.
    ///
    /// Args:
    ///   configuration: Refresh cadence and maximum simultaneous refresh requests.
    init(configuration: AgentNotificationConfiguration) {
        intervalSeconds = configuration.codexReadReconcileIntervalSeconds
        maximumRefreshes = configuration.maximumCodexReadRefreshes
    }

    mutating func invalidate() { invalidated = true }

    func isDue(now: TimeInterval) -> Bool {
        now >= nextCheck && (invalidated || !remaining.isEmpty)
    }

    /// Selects the longest-unchecked completions, leaving outstanding requests untouched.
    ///
    /// Args:
    ///   candidates: Verified owners whose latest completed turn still lacks read evidence.
    ///   inFlight: Sessions already waiting for an owner snapshot, regardless of its trigger.
    ///   now: Monotonic observation time.
    ///
    /// Returns:
    ///   A bounded set of session identities to refresh this cycle.
    mutating func dueSessionIDs(candidates: Set<String>, inFlight: Set<String>, now: TimeInterval) -> [String] {
        guard isDue(now: now) else { return [] }
        if invalidated {
            remaining = candidates
            invalidated = false
        } else {
            remaining.formIntersection(candidates)
        }
        lastScheduled = lastScheduled.filter { candidates.contains($0.key) }
        nextCheck = now + intervalSeconds
        let available = max(0, maximumRefreshes - inFlight.count)
        let selected = remaining.subtracting(inFlight).sorted {
            let left = lastScheduled[$0] ?? -TimeInterval.infinity
            let right = lastScheduled[$1] ?? -TimeInterval.infinity
            return left == right ? $0 < $1 : left < right
        }.prefix(available)
        remaining.subtract(selected)
        for id in selected { lastScheduled[id] = now }
        return Array(selected)
    }
}

/// Atomic replay of the desktop's versioned Immer state without interpreting tool output as dialogue.
struct CodexInboxStateReducer {
    private let configuration: AgentNotificationConfiguration
    private(set) var state: [String: Any]?
    private(set) var revision: Int?
    private(set) var estimatedBytes = 0
    private(set) var readReconciliationTurnID: String?
    private var turnStatuses: [String: String] = [:]
    private var confirmedCompletedTurnID: String?
    private var deferredCompletionTurnID: String?
    private var readCompletedTurnID: String?
    private var lastProjectedStatus: AgentInboxStatus?
    private var outstanding: [String: (request: AgentInboxRequest, position: Position, sourceEnded: Bool)] = [:]
    private var answeredQuestionIDs: [String] = []
    private var retiredQuestionIDs: [String] = []

    private struct Position: Comparable {
        let time: Double
        let turnID: String
        let itemIndex: Int
        static func < (left: Self, right: Self) -> Bool {
            if left.time != right.time { return left.time < right.time }
            if left.turnID != right.turnID { return left.turnID < right.turnID }
            return left.itemIndex < right.itemIndex
        }
    }

    private struct ItemIdentity: Hashable {
        let type: String
        let id: String
    }

    /// Creates an isolated stream reducer with explicit payload bounds.
    ///
    /// Args:
    ///   configuration: Preview, request, and state limits.
    init(configuration: AgentNotificationConfiguration = .init()) { self.configuration = configuration }

    /// Extracts a native read-state hint without accepting it as proof of reading.
    ///
    /// Args:
    ///   packet: Broadcast received through the verified desktop router.
    ///
    /// Returns:
    ///   Local session identity to refresh from its known owner, or nil for other packets.
    static func readStateRefreshSessionID(packet: [String: Any]) -> String? {
        guard packet["type"] as? String == "broadcast",
              packet["method"] as? String == "thread-read-state-changed",
              CodexInboxProtocolCompatibility.nonnegativeInteger(packet["version"]) != nil,
              let params = packet["params"] as? [String: Any], params["hostId"] as? String == "local",
              let unread = params["hasUnreadTurn"] as? NSNumber, CFGetTypeID(unread) == CFBooleanGetTypeID(),
              let id = params["conversationId"] as? String, UUID(uuidString: id) != nil else { return nil }
        return id
    }

    /// Invalidates patch state while retaining accepted answers and superseded-question evidence.
    mutating func invalidateRevision() {
        state = nil; revision = nil; estimatedBytes = 0; turnStatuses = [:]
        confirmedCompletedTurnID = nil; deferredCompletionTurnID = nil; readCompletedTurnID = nil
        readReconciliationTurnID = nil; lastProjectedStatus = nil
    }

    /// Recomputes actual state size only when conservative incremental accounting reaches its budget.
    ///
    /// Raises:
    ///   Error: State contains a non-JSON value.
    mutating func recountBytes() throws {
        estimatedBytes = try state.map { try JSONSerialization.data(withJSONObject: $0).count } ?? 0
    }

    /// Validates sender, identity, schema, and revision before committing an entire native state change.
    ///
    /// Args:
    ///   packet: One decoded desktop broadcast.
    ///   ownerID: Owner established by this connection's targeted discovery reply.
    ///   session: Exact native conversation metadata.
    ///
    /// Returns:
    ///   Current visible state and turn-bound read evidence; snapshots never generate completion alerts.
    ///
    /// Raises:
    ///   CodexInboxError: State cannot safely be attributed or replayed.
    mutating func accept(packet: [String: Any], ownerID: String, session: AgentSessionDescriptor) throws -> AgentInboxUpdate {
        guard packet["type"] as? String == "broadcast", packet["method"] as? String == "thread-stream-state-changed",
              CodexInboxProtocolCompatibility.nonnegativeInteger(packet["version"]) != nil,
              packet["sourceClientId"] as? String == ownerID,
              let parameters = packet["params"] as? [String: Any], parameters["hostId"] as? String == "local",
              parameters["conversationId"] as? String == session.sessionID,
              let change = parameters["change"] as? [String: Any],
              let nextRevision = CodexInboxProtocolCompatibility.nonnegativeInteger(change["revision"]) else {
            throw CodexInboxError.protocolMismatch
        }
        guard let changeType = change["type"] as? String,
              ["snapshot", "patches"].contains(changeType) else { throw CodexInboxError.protocolMismatch }
        let isSnapshot = changeType == "snapshot"
        var hasFreshReadState = isSnapshot
        let next: [String: Any]
        var nextBytes = estimatedBytes
        if isSnapshot {
            guard let snapshot = change["conversationState"] as? [String: Any], revision == nil || nextRevision >= revision! else { throw CodexInboxError.protocolMismatch }
            next = Self.notificationValue(snapshot) as! [String: Any]
            nextBytes = try JSONSerialization.data(withJSONObject: next).count
        } else {
            guard let baseRevision = CodexInboxProtocolCompatibility.nonnegativeInteger(change["baseRevision"]),
                  let patches = change["patches"] as? [[String: Any]] else { throw CodexInboxError.protocolMismatch }
            guard let revision, let state, baseRevision == revision, nextRevision > revision else {
                throw CodexInboxError.revisionGap
            }
            var root: Any = state
            for patch in patches {
                guard let path = patch["path"] as? [Any], let operation = patch["op"] as? String else { throw CodexInboxError.invalidPatch }
                guard ["add", "replace", "remove"].contains(operation), path.count <= 128 else {
                    throw CodexInboxError.invalidPatch
                }
                let imageDepth = Self.imageResultDepth(in: root, path: path)
                // Descendants of an opaque image result have no notification semantics.
                if let imageDepth, imageDepth < path.count - 1 { continue }
                let value = patch["value"].map { imageDepth == nil ? Self.notificationValue($0) : NSNull() }
                root = try Self.patch(root, path: ArraySlice(path), operation: operation, value: value)
                if path as? [String] == ["hasUnreadTurn"] { hasFreshReadState = true }
                if let value {
                    nextBytes += try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]).count
                }
            }
            guard let result = root as? [String: Any] else { throw CodexInboxError.invalidPatch }
            next = result
        }
        guard next["id"] as? String == session.sessionID, next["hostId"] as? String == "local" else {
            throw CodexInboxError.protocolMismatch
        }
        try CodexInboxProtocolCompatibility.validate(next)
        // A full-state recount limits long-running text replacement streams without serializing history every token.
        if nextBytes > configuration.maximumCodexStateBytes {
            nextBytes = try JSONSerialization.data(withJSONObject: next).count
            guard nextBytes <= configuration.maximumCodexStateBytes else { throw CodexInboxError.capacityExceeded }
        }
        state = next; revision = nextRevision; estimatedBytes = nextBytes
        let unread = next["hasUnreadTurn"] as? NSNumber
        let nativeHasUnreadTurn = hasFreshReadState && unread.map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true
            ? unread?.boolValue : nil
        return project(next, session: session, snapshot: isSnapshot,
                       hasFreshReadState: hasFreshReadState, nativeHasUnreadTurn: nativeHasUnreadTurn)
    }

    /// Removes generated image bytes while preserving identities and every patch-addressable array position.
    ///
    /// Args:
    ///   value: A native snapshot or replacement subtree, used only in memory.
    /// Returns:
    ///   The same JSON structure with opaque image results replaced by null.
    private static func notificationValue(_ value: Any) -> Any {
        if var object = value as? [String: Any] {
            if object["type"] as? String == "imageGeneration", object["result"] != nil {
                object["result"] = NSNull()
            }
            return object.mapValues { notificationValue($0) }
        }
        if let array = value as? [Any] { return array.map { notificationValue($0) } }
        return value
    }

    /// Locates an image result in an incoming patch, including future nested result formats.
    ///
    /// Args:
    ///   root: Already filtered native state before applying this patch.
    ///   path: Original native patch path; unrelated invalid paths still fail normal validation.
    /// Returns:
    ///   Index of the opaque result component, or nil for notification-relevant fields.
    private static func imageResultDepth(in root: Any, path: [Any]) -> Int? {
        var node = root
        for (depth, component) in path.enumerated() {
            if let object = node as? [String: Any], let key = component as? String {
                if object["type"] as? String == "imageGeneration", key == "result" { return depth }
                guard let child = object[key] else { return nil }
                node = child
            } else if let array = node as? [Any], let index = component as? Int,
                      let number = component as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      array.indices.contains(index) {
                node = array[index]
            } else { return nil }
        }
        return nil
    }

    /// Applies one bounded Immer path with strict array bounds and no partial state mutation.
    ///
    /// Args:
    ///   node: Current JSON subtree.
    ///   path: Remaining string/integer path components.
    ///   operation: Native add, replace, or remove operation.
    ///   value: Required for add and replace, including explicit JSON null.
    ///
    /// Returns:
    ///   A new subtree sharing unchanged values with its predecessor.
    ///
    /// Raises:
    ///   CodexInboxError: Unsupported operation, missing parent, or invalid index.
    static func patch(_ node: Any, path: ArraySlice<Any>, operation: String, value: Any?) throws -> Any {
        guard ["add", "replace", "remove"].contains(operation), path.count <= 128 else { throw CodexInboxError.invalidPatch }
        guard let key = path.first else {
            guard operation != "remove", let value else { throw CodexInboxError.invalidPatch }
            return value
        }
        if var object = node as? [String: Any], let key = key as? String {
            if path.count == 1 {
                if operation == "remove" {
                    guard object.removeValue(forKey: key) != nil else { throw CodexInboxError.invalidPatch }
                } else {
                    guard let value, operation == "add" || object[key] != nil else { throw CodexInboxError.invalidPatch }
                    object[key] = value
                }
            } else {
                guard let child = object[key] else { throw CodexInboxError.invalidPatch }
                object[key] = try patch(child, path: path.dropFirst(), operation: operation, value: value)
            }
            return object
        }
        if var array = node as? [Any], let index = key as? Int, let number = key as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), index >= 0 {
            if path.count == 1, operation == "add" {
                guard index <= array.count, let value else { throw CodexInboxError.invalidPatch }
                array.insert(value, at: index)
            } else {
                guard array.indices.contains(index) else { throw CodexInboxError.invalidPatch }
                if path.count > 1 { array[index] = try patch(array[index], path: path.dropFirst(), operation: operation, value: value) }
                else if operation == "remove" { array.remove(at: index) }
                else { guard let value else { throw CodexInboxError.invalidPatch }; array[index] = value }
            }
            return array
        }
        throw CodexInboxError.invalidPatch
    }

    /// Separates explicit turn completion from runtime idle and persistent asynchronous questions.
    ///
    /// Args:
    ///   state: Validated, completely replayed native state.
    ///   session: Exact conversation descriptor.
    ///   snapshot: Whether this is baseline/recovery state that must stay quiet.
    ///   hasFreshReadState: Whether this packet explicitly supplied or removed the native read field.
    ///   nativeHasUnreadTurn: Read state explicitly refreshed by this packet, never inherited from cached fields.
    ///
    /// Returns:
    ///   A bounded UI projection with no tool execution output.
    private mutating func project(_ state: [String: Any], session: AgentSessionDescriptor, snapshot: Bool,
                                  hasFreshReadState: Bool, nativeHasUnreadTurn: Bool?) -> AgentInboxUpdate {
        let history = ((state["turnHistory"] as? [String: Any])?["history"] as? [String: Any])?["entitiesByKey"] as? [String: Any] ?? [:]
        var turnsByID: [String: [String: Any]] = [:]
        for turn in (state["turns"] as? [[String: Any]] ?? []) + history.values.compactMap({ $0 as? [String: Any] }) {
            if let id = turn["turnId"] as? String {
                turnsByID[id] = turnsByID[id].map { Self.mergeTurn(live: $0, canonical: turn) } ?? turn
            }
        }
        let turns = turnsByID.values.sorted {
            let left = $0["turnStartedAtMs"] as? Double ?? 0, right = $1["turnStartedAtMs"] as? Double ?? 0
            return left == right ? ($0["turnId"] as? String ?? "") < ($1["turnId"] as? String ?? "") : left < right
        }
        var completion: String?
        var newStatuses: [String: String] = [:]
        for turn in turns {
            guard let turnID = turn["turnId"] as? String else { continue }
            let status = turn["status"] as? String ?? ""
            newStatuses[turnID] = status
            if !snapshot, status == "completed", turnStatuses[turnID] == "inProgress" {
                completion = turnID
            }
            for (index, item) in (turn["items"] as? [[String: Any]] ?? []).enumerated() {
                let position = Position(time: turn["turnStartedAtMs"] as? Double ?? 0, turnID: turnID, itemIndex: index)
                guard item["type"] as? String == "agentMessage" else { continue }
                if item["delivery"] as? String == "async", let questions = item["questions"] as? [[String: Any]],
                   !questions.isEmpty, let id = item["id"] as? String,
                   !id.isEmpty, id.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters {
                    for (questionIndex, question) in questions.enumerated() {
                        guard let identity = CodexAsyncInput.identity(sourceID: id, index: questionIndex) else { continue }
                        let text = (question["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                            ?? item["text"] as? String ?? ""
                        let sourceEnded = Self.isTerminalTurn(status) || outstanding[identity]?.sourceEnded == true
                        outstanding[identity] = (.init(id: CodexAsyncInput.requestID(sourceID: id, index: questionIndex), kind: .input,
                            text: String(text.prefix(configuration.maximumPreviewCharacters))), position, sourceEnded)
                    }
                }
            }
        }
        // Native async cards stop being actionable when their source turn ends.
        // Remember that lifecycle evidence across partial or stale history snapshots;
        // independently reported blocking input and approval requests remain below.
        for identity in Array(outstanding.keys) {
            if let pending = outstanding[identity], Self.isTerminalTurn(newStatuses[pending.position.turnID] ?? "") {
                outstanding[identity]?.sourceEnded = true
            }
        }
        var retired = Set(retiredQuestionIDs)
        for (identity, pending) in outstanding.sorted(by: { $0.value.position < $1.value.position }) {
            if pending.sourceEnded, retired.insert(identity).inserted {
                retiredQuestionIDs.append(identity)
            }
        }
        retiredQuestionIDs = Array(retiredQuestionIDs.suffix(configuration.maximumCompletionReceipts))
        // A card response can become an accepted steering item without a new userMessage.
        // Gather every question first, then match exact native IDs so item order, partial
        // answers and subsequent history snapshots cannot clear or resurrect other questions.
        var answered = Set(answeredQuestionIDs)
        for turn in turns {
            for item in turn["items"] as? [[String: Any]] ?? [] {
                for identity in acceptedAnswerIDs(in: item) {
                    answered.insert(identity)
                    answeredQuestionIDs.append(identity)
                }
            }
        }
        // Refresh chronological order on replay so older answers cannot evict newer receipts.
        var recentAnswers: [String] = []
        var retainedAnswers = Set<String>()
        for identity in answeredQuestionIDs.reversed() {
            guard retainedAnswers.insert(identity).inserted else { continue }
            recentAnswers.append(identity)
            if recentAnswers.count >= configuration.maximumCompletionReceipts { break }
        }
        answeredQuestionIDs = recentAnswers.reversed()
        outstanding = outstanding.filter { !answered.contains($0.key) && !retired.contains($0.key) }
        // Bound retained question state even if the native history contains repeated unanswered prompts.
        outstanding = Dictionary(uniqueKeysWithValues: outstanding.sorted {
            $0.value.position == $1.value.position ? $0.key < $1.key : $0.value.position > $1.value.position
        }
            .prefix(configuration.maximumPendingRequests).map { ($0.key, $0.value) })
        var requests = (state["requests"] as? [[String: Any]] ?? []).compactMap { request -> AgentInboxRequest? in
            guard let method = request["method"] as? String, let id = request["id"],
                  let parameters = request["params"] as? [String: Any],
                  parameters["threadId"] == nil || parameters["threadId"] as? String == session.sessionID else { return nil }
            let requestID: String
            if let value = id as? String, value.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters { requestID = value }
            else if let value = id as? NSNumber { requestID = value.stringValue }
            else { return nil }
            let approvalMethods = CodexInboxProtocolCompatibility.approvalMethods
            let inputMethods = CodexInboxProtocolCompatibility.inputMethods
            guard approvalMethods.contains(method) || inputMethods.contains(method) else { return nil }
            let questions = parameters["questions"] as? [[String: Any]] ?? []
            let text = parameters["reason"] as? String ?? parameters["message"] as? String
                ?? questions.compactMap { $0["question"] as? String ?? $0["header"] as? String }.joined(separator: "\n")
            return .init(id: "request:\(requestID)", kind: approvalMethods.contains(method) ? .approval : .input,
                         text: String(text.prefix(configuration.maximumPreviewCharacters)))
        }
        let hasBlockingRequest = !requests.isEmpty
        let runtime = state["threadRuntimeStatus"] as? [String: Any] ?? [:]
        let runtimeType = runtime["type"] as? String
        let hasKnownRuntime = runtimeType == "active" || runtimeType == "idle"
        let latest = turns.last?["status"] as? String
        let flags = runtime["activeFlags"] as? [String] ?? []
        let waiting = hasBlockingRequest || flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput")
        let hasUnrecognizedActiveFlags = runtimeType == "active" && flags.contains {
            $0 != "waitingOnApproval" && $0 != "waitingOnUserInput"
        }
        let latestTurnID = turns.last?["turnId"] as? String
        if runtimeType == "active", flags.contains("waitingOnUserInput"),
           !requests.contains(where: { $0.kind == .input }) {
            requests.append(.init(id: CodexAsyncInput.waitingFlagPrefix + (latestTurnID ?? ""), kind: .input, text: ""))
        }
        // Optional questions cannot stand in for the runtime's blocking input flag.
        requests += outstanding.sorted {
            $0.value.position == $1.value.position ? $0.key < $1.key : $0.value.position < $1.value.position
        }.map(\.value.request)
        let hasKnownTurnLifecycle = latestTurnID != nil && latest != nil && latest != "unknown"
        let hasPendingTurnSubmission = CodexInboxProtocolCompatibility.hasPendingTurnSubmission(in: state)
        let completedWithoutRequests = hasKnownRuntime && latest == "completed" && requests.isEmpty
            && !waiting && !hasPendingTurnSubmission && !hasUnrecognizedActiveFlags
        // Completion and a submission's terminal receipt can arrive in separate patch batches.
        // Keep only an observed live transition, never infer a new event from a loaded snapshot.
        if let completion, completion == latestTurnID { deferredCompletionTurnID = completion }
        if latest != "completed" || deferredCompletionTurnID != latestTurnID { deferredCompletionTurnID = nil }
        completion = !snapshot && completedWithoutRequests ? deferredCompletionTurnID : nil
        if completion != nil { deferredCompletionTurnID = nil }
        if latest != "completed" || confirmedCompletedTurnID != latestTurnID || hasPendingTurnSubmission {
            confirmedCompletedTurnID = nil
        }
        if completion != nil, !hasPendingTurnSubmission { confirmedCompletedTurnID = completion }
        if !completedWithoutRequests || readCompletedTurnID != latestTurnID
            || nativeHasUnreadTurn == true || (hasFreshReadState && nativeHasUnreadTurn == nil) {
            readCompletedTurnID = nil
        }
        if completedWithoutRequests, nativeHasUnreadTurn == false {
            // A verified read can precede runtime idle. Retain evidence for this completed turn
            // only; a new/in-progress turn cannot inherit the previous turn's read receipt.
            readCompletedTurnID = latestTurnID
        }
        readReconciliationTurnID = completedWithoutRequests && readCompletedTurnID != latestTurnID
            ? latestTurnID : nil
        let status: AgentInboxStatus
        if !hasKnownRuntime { status = .unknown }
        else if runtimeType == "idle", !hasKnownTurnLifecycle, requests.isEmpty { status = .unknown }
        else if completion != nil { status = .completed }
        // A runtime-active snapshot can lag the explicit completion patch. Keep that exact
        // completed turn stable so reconciliation cannot cancel its pending notification.
        else if completedWithoutRequests, confirmedCompletedTurnID != nil,
                confirmedCompletedTurnID == latestTurnID { status = .completed }
        else if runtime["type"] as? String == "active" { status = waiting ? .waiting : .running }
        else if latest == "interrupted" { status = .interrupted }
        else if latest == "failed" { status = .failed }
        else if latest == "completed" { status = .completed }
        else if !requests.isEmpty { status = .waiting }
        else if runtime["type"] as? String == "idle" { status = .idle }
        else { status = .unknown }
        turnStatuses = newStatuses
        let resolvedReadState: Bool?
        if !hasKnownRuntime || !hasKnownTurnLifecycle || hasPendingTurnSubmission || hasUnrecognizedActiveFlags {
            resolvedReadState = nil
        }
        else if status == .completed, lastProjectedStatus != .completed, completedWithoutRequests,
                readCompletedTurnID != nil, readCompletedTurnID == latestTurnID { resolvedReadState = false }
        else { resolvedReadState = nativeHasUnreadTurn }
        lastProjectedStatus = status
        let latestTurn = latestTurnID.flatMap { id -> CodexInboxTurn? in
            guard AgentSessionMetadataValidation.isValidIdentifier(id) else { return nil }
            let startedAt = (turns.last?["turnStartedAtMs"] as? Double).flatMap {
                $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0 / 1_000) : nil
            }
            return .init(id: id, startedAt: startedAt)
        }
        let latestItems = turns.last?["items"] as? [[String: Any]] ?? []
        let canonical = latestTurnID.flatMap { history[$0] as? [String: Any] }
        let canonicalItems = canonical?["items"] as? [[String: Any]] ?? []
        let canonicalPreview = canonicalItems.last { Self.previewText($0) != nil }
        let canonicalPreviewID = canonicalPreview?["id"] as? String
        // A card merged solely for request tracking doesn't replace an existing canonical preview.
        let visibleItem = latestItems.last { item in
            (canonicalPreview == nil || item["delivery"] as? String != "async" || item["id"] as? String == canonicalPreviewID)
                && Self.previewText(item) != nil
        } ?? canonicalPreview
        let text = visibleItem.flatMap(Self.visibleAgentText) ?? ""
        return .init(session: session, status: status, pendingRequests: Array(requests.prefix(configuration.maximumPendingRequests)),
                     preview: String(text.prefix(configuration.maximumPreviewCharacters)),
                     previewMessageID: visibleItem?["id"] as? String, completionID: completion,
                     nativeHasUnreadTurn: resolvedReadState, codexTurn: latestTurn)
    }

    /// Questions have their own detail. Keep the progress preview usable after a notice closes.
    private static func previewText(_ item: [String: Any]) -> String? {
        if item["delivery"] as? String == "async", let questions = item["questions"] as? [[String: Any]],
           !questions.isEmpty { return nil }
        return visibleAgentText(item)
    }

    /// Projects a public assistant message and supports older native items without a phase field.
    private static func visibleAgentText(_ item: [String: Any]) -> String? {
        let phase = item["phase"] as? String
        guard item["type"] as? String == "agentMessage",
              item["phase"] == nil || item["phase"] is NSNull || phase == "commentary" || phase == "final_answer",
              let text = item["text"] as? String, !text.isEmpty else { return nil }
        return text
    }

    /// Preserves live-only cards and accepted receipts when canonical history overlaps a live turn.
    ///
    /// Args:
    ///   live: Live representation already present in the stream.
    ///   canonical: Canonical history representation of the same turn.
    /// Returns:
    ///   Canonical metadata with a union of items; terminal and accepted states do not regress.
    private static func mergeTurn(live: [String: Any], canonical: [String: Any]) -> [String: Any] {
        var merged = live.merging(canonical) { _, canonicalValue in canonicalValue }
        if isTerminalTurn(live["status"] as? String ?? ""),
           !isTerminalTurn(canonical["status"] as? String ?? "") {
            merged["status"] = live["status"]
        }
        var items = canonical["items"] as? [[String: Any]] ?? []
        var indexes: [ItemIdentity: Int] = [:]
        for (index, item) in items.enumerated() {
            if let type = item["type"] as? String, let id = item["id"] as? String {
                indexes[ItemIdentity(type: type, id: id)] = index
            }
        }
        for item in live["items"] as? [[String: Any]] ?? [] {
            guard let type = item["type"] as? String, let id = item["id"] as? String else {
                items.append(item)
                continue
            }
            let identity = ItemIdentity(type: type, id: id)
            if let index = indexes[identity] {
                if type == "steeringUserMessage", item["status"] as? String == "accepted" {
                    items[index] = item
                } else if type == "agentMessage", !isTerminalTurn(canonical["status"] as? String ?? ""),
                          let text = visibleAgentText(item),
                          !(visibleAgentText(items[index]) ?? "").hasPrefix(text) {
                    items[index] = item
                }
            } else {
                indexes[identity] = items.count
                items.append(item)
            }
        }
        merged["items"] = items
        return merged
    }

    /// Identifies explicit ended-turn states without treating absent state or runtime idle as completion.
    ///
    /// Args:
    ///   status: Native turn status.
    /// Returns:
    ///   Whether the source turn is explicitly terminal.
    private static func isTerminalTurn(_ status: String) -> Bool {
        ["completed", "interrupted", "failed"].contains(status)
    }

    /// Reads only accepted native card-answer envelopes, never ordinary chat or tool output.
    ///
    /// Args:
    ///   item: Visible user message or a locally submitted steering message.
    /// Returns:
    ///   Exact answered question IDs; malformed, unsent and failed responses return no IDs.
    private func acceptedAnswerIDs(in item: [String: Any]) -> [String] {
        let content: [[String: Any]]?
        switch item["type"] as? String {
        case "userMessage": content = item["content"] as? [[String: Any]]
        case "steeringUserMessage":
            guard item["status"] as? String == "accepted" else { return [] }
            content = item["input"] as? [[String: Any]]
        default: return []
        }
        guard let content, content.count == 1, content[0]["type"] as? String == "text",
              let raw = content[0]["text"] as? String else { return [] }
        return CodexAsyncInput.answeredIdentities(in: raw, maximumBytes: configuration.maximumFrameBytes)
    }
}

/// Nonblocking framed socket whose peer is the signed original Codex desktop process.
final class CodexInboxSocket {
    private let configuration: AgentNotificationConfiguration
    private var descriptor: Int32 = -1
    private var buffer = Data()
    private var peerPID: Int32 = 0
    private var peerStart: UInt64 = 0
    private var partialFrameStarted: TimeInterval?
    private var discardRemainingBytes = 0

    /// Connects without starting an app and verifies the socket, live process, and signing identity.
    ///
    /// Args:
    ///   configuration: I/O and framing limits.
    ///
    /// Raises:
    ///   CodexInboxError: Endpoint ownership, transport, or process identity cannot be verified.
    init(configuration: AgentNotificationConfiguration) throws {
        self.configuration = configuration
        let endpoint = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/ipc/ipc.sock")
        guard Self.owned(endpoint, type: S_IFSOCK), Self.owned(endpoint.deletingLastPathComponent(), type: S_IFDIR) else {
            throw CodexInboxError.socketUnavailable
        }
        descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw CodexInboxError.socketUnavailable }
        do {
            var noSignal: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else { throw CodexInboxError.socketUnavailable }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(endpoint.path.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw CodexInboxError.socketUnavailable }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            if connected != 0 {
                guard errno == EINPROGRESS else { throw CodexInboxError.socketUnavailable }
                try wait(events: Int16(POLLOUT), timeout: configuration.ioTimeoutSeconds)
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw CodexInboxError.socketUnavailable }
            }
            var uid: uid_t = 0, gid: gid_t = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getpeereid(descriptor, &uid, &gid) == 0, uid == getuid(),
                  getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &size) == 0,
                  let start = Self.processStart(peerPID), Self.trustedDesktop(peerPID, signingTeam: configuration.codexSigningTeamIdentifier) else { throw CodexInboxError.untrustedPeer }
            peerStart = start
        } catch { close(); throw error }
    }

    /// Closes this observer's connection only; closing never terminates the desktop owner.
    func close() {
        if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
        buffer.removeAll(); discardRemainingBytes = 0; partialFrameStarted = nil
    }
    deinit { close() }

    /// Writes one complete length-prefixed JSON frame against a shared monotonic deadline.
    ///
    /// Args:
    ///   packet: Control-plane subscription packet, never user content or approval decisions.
    ///
    /// Raises:
    ///   CodexInboxError: Write failed, was cancelled, or exceeded its deadline.
    func send(_ packet: [String: Any]) throws {
        let body = try JSONSerialization.data(withJSONObject: packet)
        guard body.count <= configuration.maximumFrameBytes else { throw CodexInboxError.capacityExceeded }
        var size = UInt32(body.count).littleEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }
        data.append(body)
        let deadline = ProcessInfo.processInfo.systemUptime + configuration.ioTimeoutSeconds
        var offset = 0
        try data.withUnsafeBytes { bytes in
            while offset < data.count {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw CodexInboxError.timeout }
                let result = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset, 0)
                if result > 0 { offset += result }
                else if result < 0, errno == EINTR { continue }
                else if result < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    try wait(events: Int16(POLLOUT), timeout: deadline - ProcessInfo.processInfo.systemUptime)
                } else { throw CodexInboxError.disconnected }
            }
        }
    }

    /// Returns a complete frame or nil after a short poll, preserving incomplete frames within bounds.
    ///
    /// Returns:
    ///   One native JSON object; no historical transcript is logged.
    ///
    /// Raises:
    ///   CodexInboxError: Peer disappeared, frame is oversized, or JSON is incompatible.
    func receive() throws -> [String: Any]? {
        try Task.checkCancellation()
        guard Self.processStart(peerPID) == peerStart else { throw CodexInboxError.untrustedPeer }
        if let started = partialFrameStarted, ProcessInfo.processInfo.systemUptime - started > configuration.ioTimeoutSeconds {
            throw CodexInboxError.timeout
        }
        if let packet = try takeFrame() { return packet }
        do { try wait(events: Int16(POLLIN), timeout: configuration.socketPollSeconds) }
        catch CodexInboxError.timeout { return nil }
        var bytes = [UInt8](repeating: 0, count: min(configuration.maximumFrameBytes + 4 - buffer.count,
                                                   AgentNotificationConfiguration.codexReceiveChunkBytes))
        guard !bytes.isEmpty else { throw CodexInboxError.capacityExceeded }
        let count = Darwin.recv(descriptor, &bytes, bytes.count, 0)
        if count > 0 {
            if partialFrameStarted == nil { partialFrameStarted = ProcessInfo.processInfo.systemUptime }
            buffer.append(contentsOf: bytes.prefix(count)); return try takeFrame()
        }
        if count < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { return nil }
        throw CodexInboxError.disconnected
    }

    /// Builds the exact non-mutating native follower subscription frame.
    ///
    /// Args:
    ///   clientID: Initialized observer identity.
    ///   ownerID: Discovered owner identity.
    ///   sessionID: Exact native conversation UUID.
    ///   following: Whether to attach or detach this observer.
    ///
    /// Raises:
    ///   Error: The frame could not be fully sent.
    func follow(clientID: String, ownerID: String, sessionID: String, following: Bool) throws {
        try send(["type": "broadcast", "sourceClientId": clientID, "targetClientIds": [ownerID], "version": 1,
                  "method": "thread-stream-following-changed",
                  "params": ["hostId": "local", "conversationId": sessionID, "following": following]])
    }

    /// Removes only one complete little-endian frame, retaining any following frame bytes.
    ///
    /// Returns:
    ///   Decoded JSON or nil while the first frame is incomplete.
    ///
    /// Raises:
    ///   CodexInboxError: Invalid length or root JSON shape.
    private func takeFrame() throws -> [String: Any]? {
        let result = try Self.decodeFrame(from: &buffer, maximumBytes: configuration.maximumFrameBytes,
                                         discardRemainingBytes: &discardRemainingBytes)
        if result != nil || (buffer.isEmpty && discardRemainingBytes == 0) {
            partialFrameStarted = buffer.isEmpty ? nil : ProcessInfo.processInfo.systemUptime
        }
        return result
    }

    /// Decodes a bounded frame without assuming any alignment or network packet boundary.
    ///
    /// Args:
    ///   buffer: Incomplete/coalesced bytes; only a successfully decoded frame is consumed.
    ///   maximumBytes: Largest accepted JSON payload.
    ///
    /// Returns:
    ///   The first complete JSON object, or nil until its bytes arrive.
    ///
    /// Raises:
    ///   CodexInboxError: Frame length or JSON root is unsupported.
    static func decodeFrame(from buffer: inout Data, maximumBytes: Int) throws -> [String: Any]? {
        guard buffer.count >= 4 else { return nil }
        let size = buffer.prefix(4).enumerated().reduce(0) { $0 | (Int($1.element) << ($1.offset * 8)) }
        guard size > 0, size <= maximumBytes else { throw CodexInboxError.capacityExceeded }
        guard buffer.count >= size + 4 else { return nil }
        let body = Data(buffer.dropFirst(4).prefix(size))
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw CodexInboxError.protocolMismatch }
        consumePrefix(size + 4, from: &buffer)
        return object
    }

    /// Reclaims consumed storage without repeatedly copying a larger coalesced tail.
    ///
    /// Args:
    ///   count: Number of validated or deliberately discarded bytes to consume.
    ///   buffer: Receive storage whose remaining frame bytes must remain unchanged.
    private static func consumePrefix(_ count: Int, from buffer: inout Data) {
        guard count > 0 else { return }
        buffer.removeFirst(count)
        if buffer.isEmpty {
            // Data.removeFirst only advances slice bounds, including for an empty slice.
            buffer = Data()
        } else if buffer.startIndex >= AgentNotificationConfiguration.codexReceiveChunkBytes,
                  buffer.startIndex >= buffer.count {
            // Copy only live bytes; another slice would keep the consumed allocation alive.
            buffer = buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
        }
    }

    /// Tracks an oversized payload across socket reads without losing subsequent frame boundaries.
    ///
    /// Args:
    ///   buffer: Bytes received on the authenticated connection.
    ///   maximumBytes: Largest retained JSON payload.
    ///   discardRemainingBytes: Number of oversized payload bytes still to drain.
    /// Returns:
    ///   The next supported JSON object, or nil while waiting for more bytes.
    static func decodeFrame(from buffer: inout Data, maximumBytes: Int,
                            discardRemainingBytes: inout Int) throws -> [String: Any]? {
        while true {
            if discardRemainingBytes > 0 {
                let consumed = min(discardRemainingBytes, buffer.count)
                consumePrefix(consumed, from: &buffer)
                discardRemainingBytes -= consumed
                guard discardRemainingBytes == 0 else { return nil }
            }
            guard buffer.count >= 4 else { return nil }
            let size = buffer.prefix(4).enumerated().reduce(0) { $0 | (Int($1.element) << ($1.offset * 8)) }
            guard size > 0 else { throw CodexInboxError.protocolMismatch }
            if size > maximumBytes {
                Logger(subsystem: "com.mytype.app", category: "AgentInbox")
                    .notice("Draining oversized Codex frame: \(size, privacy: .public) bytes")
                consumePrefix(4, from: &buffer)
                discardRemainingBytes = size
                continue
            }
            return try decodeFrame(from: &buffer, maximumBytes: maximumBytes)
        }
    }

    /// Polls in cancellation-sized slices while preserving one operation deadline.
    ///
    /// Args:
    ///   events: Required read/write readiness bits.
    ///   timeout: Maximum total wait duration in seconds.
    ///
    /// Raises:
    ///   CodexInboxError: Poll failure, hangup without readable data, or timeout.
    private func wait(events: Int16, timeout: TimeInterval) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            var pollDescriptor = pollfd(fd: descriptor, events: events, revents: 0)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let count = Darwin.poll(&pollDescriptor, 1, Int32(ceil(min(configuration.socketPollSeconds, remaining) * 1_000)))
            if count > 0 {
                if pollDescriptor.revents & events != 0 { return }
                throw CodexInboxError.disconnected
            }
            if count < 0, errno != EINTR { throw CodexInboxError.disconnected }
        }
        throw CodexInboxError.timeout
    }

    /// Checks private socket-directory ownership without following symlinks.
    ///
    /// Args:
    ///   url: Native endpoint or its private containing directory.
    ///   type: Required POSIX object type.
    ///
    /// Returns:
    ///   Whether this user exclusively owns the expected object type.
    private static func owned(_ url: URL, type: mode_t) -> Bool {
        var information = stat()
        return lstat(url.path, &information) == 0 && information.st_uid == getuid()
            && information.st_mode & S_IFMT == type && information.st_mode & 0o077 == 0
    }

    /// Returns the exact kernel process generation used to reject PID reuse.
    ///
    /// Args:
    ///   pid: Actual socket peer PID.
    ///
    /// Returns:
    ///   Kernel start microseconds, or nil after process exit or inaccessible identity.
    private static func processStart(_ pid: Int32) -> UInt64? {
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, size) == size else { return nil }
        return information.pbi_start_tvsec * 1_000_000 + information.pbi_start_tvusec
    }

    /// Verifies the live signed executable against the installed desktop bundle's designated requirement.
    ///
    /// Args:
    ///   pid: PID obtained from the connected Unix socket rather than supplied metadata.
    ///   signingTeam: Packaged OpenAI developer identity pinned to the validated desktop publisher.
    ///
    /// Returns:
    ///   Whether this is the registered original desktop's valid running executable.
    private static func trustedDesktop(_ pid: Int32, signingTeam: String) -> Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        let executable = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard AgentDesktopLauncherService.isValidApplication(at: bundle, bundleIdentifier: AgentDesktopApplication.codex.bundleIdentifier),
              let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AgentDesktopApplication.codex.bundleIdentifier),
              registered.resolvingSymlinksInPath() == bundle else { return false }
        guard !signingTeam.isEmpty, signingTeam.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return false }
        var publisher: SecRequirement?
        let expression = "anchor apple generic and identifier \"com.openai.codex\" and certificate leaf[subject.OU] = \"\(signingTeam)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &publisher) == errSecSuccess, let publisher else { return false }
        var installed: SecStaticCode?
        var requirement: SecRequirement?
        var dynamic: SecCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &installed) == errSecSuccess, let installed,
              SecStaticCodeCheckValidity(installed, [], publisher) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(installed, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: pid] as CFDictionary, [], &dynamic) == errSecSuccess,
              let dynamic, SecCodeCheckValidity(dynamic, [], requirement) == errSecSuccess,
              SecCodeCheckValidity(dynamic, [], publisher) == errSecSuccess else { return false }
        return true
    }
}
