import Foundation

/// Selected same-account native metadata; this source does not add a searchable history catalog.
struct WorkBuddyNativeSession: Sendable, Equatable {
    let id: String
    let title: String
    let status: String
    let unread: Bool?
    let updatedAt: Date
    let lastActivityAt: Date
    let workspacePath: String?

    /// Validates the native session ID as one bounded path component and deep-link argument.
    ///
    /// Args:
    ///   value: Native session identifier from the local store.
    /// Returns:
    ///   Whether it follows WorkBuddy's 128-byte native identifier contract without traversal.
    static func isValidID(_ value: String) -> Bool {
        guard let first = value.utf8.first, value.utf8.count <= 128, isAlphanumeric(first) else { return false }
        return value.utf8.allSatisfy { isAlphanumeric($0) || [45, 46, 58, 95].contains($0) }
    }

    /// Checks the ASCII ranges permitted by the native identifier schema.
    private static func isAlphanumeric(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
    }
}

/// Correlated native message evidence; thinking and raw tool payloads are never retained here.
struct WorkBuddyTranscriptEvidence: Sendable {
    let requestID: String
    let userMessageID: String
    let userTimestamp: Date
    let assistantMessageID: String?
    let assistantTimestamp: Date?
    let text: String
    let assistantStatus: String?
    let pendingRequests: [AgentInboxRequest]
    let hasUnsettledTools: Bool
    let hasUserTurnBoundary: Bool

    /// Whether the bounded log contains a finished visible reply for its actual user request.
    var hasFinishedVisibleReply: Bool {
        hasUserTurnBoundary && assistantStatus == "completed" && assistantMessageID != nil
            && assistantTimestamp.map { $0 >= userTimestamp } == true && !text.isEmpty
            && !hasUnsettledTools && pendingRequests.isEmpty
    }
}

/// Projects durable native states while keeping fresh completion, pending actions and read state separate.
struct WorkBuddyInboxProjection {
    private struct ReplyIdentity: Equatable {
        let requestID: String
        let messageID: String
    }

    private struct Entry {
        var session: AgentSessionDescriptor
        var requestID: String?
        var requestAt: Date?
        var activeRequestID: String?
        var completionID: String?
        var status: AgentInboxStatus
        var observedWorking = false
        var restartBaseline = false
        var incompleteRequestID: String?
        var lastComplete: ReplyIdentity?
        var baseline: ReplyIdentity?
        var verifiedCompletion: ReplyIdentity?
        var awaitingNativeUnread = false
        var nativeUnreadSeen = false
    }

    private let configuration: AgentNotificationConfiguration
    private let startedAt: Date
    private var runtimeIdentity: String?
    private var entries: [String: Entry] = [:]

    /// Creates an empty, bounded observer without restoring historical notifications.
    ///
    /// Args:
    ///   configuration: Shared queue and preview bounds.
    ///   startedAt: Observer startup used to recognize new conversations between polls.
    init(configuration: AgentNotificationConfiguration = .init(), startedAt: Date = Date()) {
        self.configuration = configuration
        self.startedAt = startedAt
    }

    /// Identifies current or changed conversations whose bounded transcript evidence needs refreshing.
    ///
    /// Args:
    ///   session: Current native metadata, already restricted to the signed running app.
    ///   hasCachedEvidence: Whether the caller still retains this conversation's validated transcript.
    /// Returns:
    ///   True for active work, newly discovered rows or changed native activity.
    func needsTranscript(_ session: WorkBuddyNativeSession, hasCachedEvidence: Bool = true) -> Bool {
        guard hasCachedEvidence else { return true }
        guard let entry = entries[session.id] else { return true }
        return ["working", "planning", "pending"].contains(session.status)
            || entry.requestID == nil || (!entry.awaitingNativeUnread && (entry.observedWorking || entry.activeRequestID != nil))
            || session.updatedAt.timeIntervalSince1970 > entry.session.updatedAt
    }

    /// Applies one bounded native snapshot and acknowledges only the same conversation's native read state.
    ///
    /// Args:
    ///   sessions: Same-account local native conversations.
    ///   transcripts: Latest bounded, correlated visible message evidence.
    ///   refreshedTranscripts: IDs read after this metadata snapshot; nil means all supplied evidence is fresh.
    ///   runtimeIdentity: Verified process ID and kernel creation identity.
    ///   runtimeStartedAt: Kernel start time used to reject stale persisted working states.
    ///   observedAt: Receipt time used by the inbox to reject stale callbacks.
    /// Returns:
    ///   Current states, with completion receipts only for newly observed successful work.
    mutating func apply(sessions: [WorkBuddyNativeSession], transcripts: [String: WorkBuddyTranscriptEvidence],
                        runtimeIdentity: String, runtimeStartedAt: Date,
                        refreshedTranscripts: Set<String>? = nil,
                        observedAt: Date = Date()) -> [AgentInboxUpdate] {
        var updates: [AgentInboxUpdate] = []
        let restarting = self.runtimeIdentity != nil && self.runtimeIdentity != runtimeIdentity
        if self.runtimeIdentity != runtimeIdentity {
            updates += disconnected(observedAt: observedAt)
            entries.removeAll()
            self.runtimeIdentity = runtimeIdentity
        }
        let selected = Self.select(sessions, maximum: configuration.maximumSessions)
        let present = Set(selected.map(\.id))
        for id in entries.keys.sorted() where !present.contains(id) {
            if let removed = entries.removeValue(forKey: id) {
                updates.append(.init(session: removed.session, status: .unknown, observedAt: observedAt))
            }
        }
        for native in selected {
            let session = AgentSessionDescriptor(sessionID: native.id, application: .workBuddy,
                title: String(native.title.prefix(configuration.maximumPreviewCharacters)), workspacePath: nil,
                updatedAt: native.updatedAt.timeIntervalSince1970, matchTexts: [], openCapability: .workBuddyNativeNavigation)
            let previous = entries[native.id]
            var entry = previous ?? Entry(session: session, requestID: nil, status: .idle, restartBaseline: restarting)
            let evidence = transcripts[native.id].flatMap { candidate -> WorkBuddyTranscriptEvidence? in
                if let previousAt = entry.requestAt, candidate.userTimestamp < previousAt { return nil }
                return candidate
            }
            let freshWork = native.lastActivityAt >= runtimeStartedAt
            let working = ["working", "planning"].contains(native.status)
            if working && freshWork, !entry.observedWorking {
                entry.baseline = entry.lastComplete
                entry.observedWorking = true
                entry.awaitingNativeUnread = false
                entry.verifiedCompletion = nil
            }
            if let evidence {
                let changed = entry.requestID != evidence.requestID
                let terminalAssistant = ["cancelled", "canceled", "failed", "error"]
                    .contains(evidence.assistantStatus ?? "")
                if working && freshWork && evidence.hasUserTurnBoundary && !evidence.hasFinishedVisibleReply && !terminalAssistant {
                    entry.incompleteRequestID = evidence.requestID
                    entry.activeRequestID = evidence.requestID
                }
                let newSinceStartup = !entry.restartBaseline && evidence.userTimestamp >= startedAt
                let freshWorkingReply = !working || (evidence.assistantTimestamp ?? .distantPast) >= native.updatedAt
                if changed, newSinceStartup, freshWorkingReply {
                    entry.activeRequestID = evidence.requestID
                }
                if entry.incompleteRequestID == evidence.requestID { entry.activeRequestID = evidence.requestID }
                if changed {
                    entry.completionID = nil
                    entry.nativeUnreadSeen = false
                    entry.awaitingNativeUnread = false
                    entry.verifiedCompletion = nil
                }
                entry.requestID = evidence.requestID
                entry.requestAt = evidence.userTimestamp
                entry.restartBaseline = false
            }
            let refreshed = refreshedTranscripts?.contains(native.id) ?? (evidence != nil)
            if native.status == "completed", refreshed, let evidence, evidence.hasUserTurnBoundary {
                let currentRequest = entry.incompleteRequestID == evidence.requestID || evidence.userTimestamp >= startedAt
                if entry.observedWorking && freshWork && currentRequest { entry.activeRequestID = evidence.requestID }
                if evidence.hasFinishedVisibleReply, let messageID = evidence.assistantMessageID {
                    entry.verifiedCompletion = ReplyIdentity(requestID: evidence.requestID, messageID: messageID)
                }
            }
            entry.session = session
            if native.unread == true { entry.nativeUnreadSeen = true }
            var requests: [AgentInboxRequest]?
            var status: AgentInboxStatus
            var completion: String?
            switch native.status {
            case "working", "planning":
                status = freshWork ? .running : .unknown
                requests = freshWork ? [] : nil
            case "pending":
                let pending = evidence?.pendingRequests ?? []
                status = freshWork && !pending.isEmpty ? .waiting : .unknown
                requests = status == .waiting ? pending : nil
            case "terminated", "cancelled", "canceled":
                status = .interrupted
                requests = []
                entry.activeRequestID = nil
                entry.observedWorking = false
                entry.incompleteRequestID = nil
                entry.awaitingNativeUnread = false
            case "failed", "error":
                status = .failed
                requests = []
                entry.activeRequestID = nil
                entry.observedWorking = false
                entry.incompleteRequestID = nil
                entry.awaitingNativeUnread = false
            case "completed":
                requests = evidence.flatMap { item -> [AgentInboxRequest]? in
                    item.pendingRequests.isEmpty ? (item.hasFinishedVisibleReply ? [] : nil) : item.pendingRequests
                }
                let candidate = evidence.flatMap { item in item.assistantMessageID.map { ReplyIdentity(requestID: item.requestID, messageID: $0) } }
                let correlated = evidence?.requestID == entry.activeRequestID && entry.activeRequestID != nil
                    && candidate != entry.baseline && refreshed
                if let evidence, !evidence.pendingRequests.isEmpty {
                    status = .waiting
                } else if correlated, ["cancelled", "canceled"].contains(evidence?.assistantStatus ?? "") {
                    status = .interrupted
                    entry.activeRequestID = nil
                    entry.observedWorking = false
                    entry.incompleteRequestID = nil
                    entry.awaitingNativeUnread = false
                    requests = []
                } else if correlated, ["error", "failed"].contains(evidence?.assistantStatus ?? "") {
                    status = .failed
                    entry.activeRequestID = nil
                    entry.observedWorking = false
                    entry.incompleteRequestID = nil
                    entry.awaitingNativeUnread = false
                    requests = []
                } else {
                    status = entry.activeRequestID == nil && !entry.observedWorking ? .idle : .unknown
                    if let evidence, entry.activeRequestID == evidence.requestID,
                       evidence.hasUserTurnBoundary, !evidence.hasUnsettledTools,
                       evidence.assistantStatus == "completed", let messageID = evidence.assistantMessageID,
                       candidate != entry.baseline,
                       candidate == entry.verifiedCompletion,
                       let replyAt = evidence.assistantTimestamp, replyAt >= evidence.userTimestamp,
                       !evidence.text.isEmpty,
                       evidence.pendingRequests.isEmpty {
                        let receipt = evidence.requestID + ":" + messageID
                        if native.unread == true {
                            if receipt != entry.completionID { completion = receipt; entry.completionID = receipt }
                            entry.activeRequestID = nil
                            entry.observedWorking = false
                            entry.incompleteRequestID = nil
                            entry.awaitingNativeUnread = false
                            status = .completed
                            requests = []
                        } else if native.unread == false {
                            // WorkBuddy writes unread after completed, and intentionally skips
                            // unread for the currently viewed chat. Keep the candidate until an
                            // owner unread update arrives instead of consuming its receipt early.
                            entry.awaitingNativeUnread = true
                            entry.observedWorking = false
                            status = .idle
                            requests = []
                        }
                    }
                }
            default:
                status = .unknown
                requests = nil
            }
            // Zero is also the persisted default. A fresh result needs an observed native
            // unread-to-read transition or a separate exact native viewing receipt.
            var unread: Bool?
            if native.unread == true {
                unread = true
            } else if native.unread == false {
                if entry.nativeUnreadSeen || entry.completionID == nil { unread = false }
            }
            if native.status == "completed", native.unread == false, entry.nativeUnreadSeen,
               (requests?.isEmpty ?? true) {
                // A native read transition can clear terminal attention even when visible
                // reply evidence is temporarily unavailable; it never manufactures a result.
                status = .idle
            }
            entry.status = status
            if let evidence, evidence.hasFinishedVisibleReply, let messageID = evidence.assistantMessageID {
                entry.lastComplete = ReplyIdentity(requestID: evidence.requestID, messageID: messageID)
            }
            entries[native.id] = entry
            updates.append(.init(session: session, status: status, pendingRequests: requests,
                preview: String((evidence?.text ?? "").prefix(configuration.maximumPreviewCharacters)),
                previewMessageID: evidence?.assistantMessageID,
                completionID: completion, nativeHasUnreadTurn: unread, observedAt: observedAt))
        }
        return updates
    }

    /// Invalidates active observation without consuming completed results or unanswered requests.
    ///
    /// Args:
    ///   observedAt: Receipt time retained by the shared inbox.
    /// Returns:
    ///   One unknown update for each previously observable conversation.
    mutating func disconnected(observedAt: Date = Date()) -> [AgentInboxUpdate] {
        entries.keys.sorted().compactMap { id in
            guard var entry = entries[id], entry.status != .unknown else { return nil }
            entry.status = .unknown
            entries[id] = entry
            return .init(session: entry.session, status: .unknown, observedAt: observedAt)
        }
    }

    /// Rejects ambiguous IDs while bounding metadata retained by the source.
    ///
    /// Args:
    ///   sessions: Native local metadata rows.
    ///   maximum: Maximum conversations retained at one time.
    /// Returns:
    ///   Unique safe identities, prioritizing active work and recent activity.
    static func select(_ sessions: [WorkBuddyNativeSession], maximum: Int) -> [WorkBuddyNativeSession] {
        let counts = Dictionary(sessions.map { ($0.id, 1) }, uniquingKeysWith: +)
        return sessions.filter { WorkBuddyNativeSession.isValidID($0.id) && counts[$0.id] == 1 }.sorted {
            let left = ["working", "planning", "pending"].contains($0.status)
            let right = ["working", "planning", "pending"].contains($1.status)
            if left != right { return left }
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.id < $1.id
        }.prefix(maximum).map { $0 }
    }
}
