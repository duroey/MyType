import Foundation

/// Native runtime state, independent of outstanding questions and unread messages.
enum AgentInboxStatus: String, Codable, Sendable {
    case running, waiting, idle, completed, interrupted, failed, unknown
}

struct AgentInboxRequest: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case input, approval }
    let id: String
    let kind: Kind
    let text: String
}

struct AgentInboxItem: Codable, Equatable, Identifiable, Sendable {
    struct CodexCompletion: Codable, Equatable, Sendable {
        let turnID: String
        var acknowledged = false
    }

    var session: AgentSessionDescriptor
    var status: AgentInboxStatus
    var pendingRequests: [AgentInboxRequest]
    var preview: String
    var previewMessageID: String? = nil
    /// Last meaningful state/request/completion change, excluding polling and streamed text.
    var updatedAt: Date
    var isUnread: Bool
    var previewTurn: CodexInboxTurn? = nil
    /// The verified completion and its acknowledgement survive observations of the same turn.
    var codexCompletion: CodexCompletion? = nil
    var id: String { session.id }

    /// Turns eligible for a native Codex read receipt belong to unread, completed work without requests.
    var unreadCodexCompletionTurnID: String? {
        guard session.application == .codex, !session.isChatGPTConversation,
              status == .completed, pendingRequests.isEmpty, isUnread,
              let codexCompletion, !codexCompletion.acknowledged else { return nil }
        return codexCompletion.turnID
    }

    /// Whether this completed or failed update can be acknowledged without visiting its conversation.
    var canAcknowledge: Bool {
        (status == .completed || status == .failed) && pendingRequests.isEmpty
    }

    /// Whether the row still needs attention, independently of its execution state.
    var needsAttention: Bool {
        if !pendingRequests.isEmpty { return true }
        switch status {
        case .failed: return true
        case .completed, .idle, .unknown: return isUnread
        case .running, .waiting, .interrupted: return false
        }
    }
}

struct AgentInboxUpdate: Sendable {
    let session: AgentSessionDescriptor
    let status: AgentInboxStatus
    var pendingRequests: [AgentInboxRequest]?
    var preview: String
    var previewMessageID: String? = nil
    let completionID: String?
    let nativeHasUnreadTurn: Bool?
    let observedAt: Date
    let codexTurn: CodexInboxTurn?

    /// Creates a verified observation without conflating idle with completion.
    ///
    /// Args:
    ///   session: Exact original desktop conversation identity.
    ///   status: Observed runtime state, or unknown after a connection failure.
    ///   pendingRequests: Authoritative requests; nil preserves last known requests.
    ///   preview: Visible assistant text only, without tool payloads.
    ///   completionID: Stable ID only for a newly observed successful turn.
    ///   nativeHasUnreadTurn: Fresh owner read state or verified same-turn completion receipt; nil means unavailable.
    ///   observedAt: Local observation time used to reject late updates.
    ///   codexTurn: Known Codex turn that owns this update's visible preview.
    init(session: AgentSessionDescriptor, status: AgentInboxStatus,
         pendingRequests: [AgentInboxRequest]? = nil, preview: String = "", previewMessageID: String? = nil,
         completionID: String? = nil, nativeHasUnreadTurn: Bool? = nil, observedAt: Date = Date(),
         codexTurn: CodexInboxTurn? = nil) {
        self.session = session
        self.status = status
        self.pendingRequests = pendingRequests
        self.preview = preview
        self.previewMessageID = previewMessageID
        self.completionID = completionID
        self.nativeHasUnreadTurn = nativeHasUnreadTurn
        self.observedAt = observedAt
        self.codexTurn = codexTurn
    }
}

/// Bounded, non-secret defaults shared by passive native observers.
struct AgentNotificationConfiguration: Codable, Equatable, Sendable {
    /// Bounds each socket read and the consumed prefix retained before amortized compaction.
    static let codexReceiveChunkBytes = 65_536

    var discoveryIntervalSeconds: Double = 30
    var reconnectDelaySeconds: Double = 3
    var ioTimeoutSeconds: Double = 3
    var socketPollSeconds: Double = 0.25
    var claudeReconcileIntervalSeconds: Double = 2
    var antigravityReconcileIntervalSeconds: Double = 2
    var maximumAntigravityResponseBytes = 8_388_608
    var maximumAntigravityDescriptors = 4_096
    var maximumAntigravityNavigationElements = 2_048
    var maximumAntigravityTranscriptReads = 8
    var antigravitySigningTeamIdentifier = "EQHXZ8M8AV"
    var workBuddyReconcileIntervalSeconds: Double = 1
    var workBuddyDatabaseBusyTimeoutMilliseconds: Int32 = 100
    var workBuddyDatabaseQueryTimeoutSeconds: Double = 1
    var workBuddyDatabaseProgressInterval: Int32 = 1_000
    var maximumWorkBuddyCatalogSessions = 2_000
    var maximumWorkBuddyDatabaseSnapshotBytes = 16_777_216
    var maximumWorkBuddyTranscriptReads = 8
    var workBuddyNavigationConfirmationSamples = 2
    var workBuddyNavigationTimeoutSeconds: Double = 15
    var workBuddySigningTeamIdentifier = "FN2V63AD2J"
    var codexReadReconcileIntervalSeconds: Double = 2
    var chatGPTActivityEvidenceSeconds: Double = 300
    var maximumCodexReadRefreshes = 4
    var completionAlertDelaySeconds: Double = 2.5
    var viewingPollSeconds: Double = 0.25
    var viewingStableSeconds: Double = 1
    var viewingEvidenceMaxAgeSeconds: Double = 1
    var maximumClaudeFocusLogBytes = 262_144
    var maximumClaudeFocusMetadataBytes = 16_777_216
    var maximumClaudeFocusMetadataEntries = 2_048
    var claudeSigningTeamIdentifier = "Q6L2SF6YDW"
    var maximumFrameBytes = 33_554_432
    var maximumCodexStateBytes = 67_108_864
    var maximumSnapshotRetries = 3
    var maximumSubscriptionAttempts = 3
    var codexSigningTeamIdentifier = "2DC432GLL2"
    var maximumSessions = 256
    var maximumPreviewCharacters = 1_000
    var maximumRegistryEntries = 512
    var maximumRegistryFileBytes = 65_536
    var maximumTranscriptTailBytes = 2_097_152
    var maximumInboxItems = 256
    var maximumPendingRequests = 20
    var maximumCompletionReceipts = 4_096

    /// Reads packaged limits, retaining defaults for an unpackaged development build.
    ///
    /// Args:
    ///   bundle: Application containing AgentNotificationConfig.json.
    ///
    /// Returns:
    ///   Validated notification bounds.
    ///
    /// Raises:
    ///   Error: The existing resource is invalid; it is never silently ignored.
    static func bundled(in bundle: Bundle = .main) throws -> Self {
        let value: Self
        if let url = bundle.url(forResource: "AgentNotificationConfig", withExtension: "json") {
            value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        } else {
            value = Self()
        }
        try value.validate()
        return value
    }

    /// Rejects busy loops, unlimited memory, and unsupported retry counts.
    ///
    /// Raises:
    ///   CocoaError: At least one configured bound is invalid.
    func validate() throws {
        let intervals = [discoveryIntervalSeconds, reconnectDelaySeconds, ioTimeoutSeconds,
                         socketPollSeconds, claudeReconcileIntervalSeconds,
                         viewingPollSeconds, viewingStableSeconds, viewingEvidenceMaxAgeSeconds]
        guard intervals.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 300 }),
              antigravityReconcileIntervalSeconds.isFinite, (0.5...30).contains(antigravityReconcileIntervalSeconds),
              (1_024...16_777_216).contains(maximumAntigravityResponseBytes),
              (128...16_384).contains(maximumAntigravityDescriptors),
              (128...4_096).contains(maximumAntigravityNavigationElements),
              (1...32).contains(maximumAntigravityTranscriptReads),
              antigravitySigningTeamIdentifier == "EQHXZ8M8AV",
              workBuddyReconcileIntervalSeconds.isFinite, (0.5...30).contains(workBuddyReconcileIntervalSeconds),
              (1...1_000).contains(workBuddyDatabaseBusyTimeoutMilliseconds),
              workBuddyDatabaseQueryTimeoutSeconds.isFinite, (0.1...5).contains(workBuddyDatabaseQueryTimeoutSeconds),
              (100...10_000).contains(workBuddyDatabaseProgressInterval),
              (1...2_000).contains(maximumWorkBuddyCatalogSessions), maximumWorkBuddyCatalogSessions >= maximumSessions,
              (1_048_576...134_217_728).contains(maximumWorkBuddyDatabaseSnapshotBytes),
              (1...32).contains(maximumWorkBuddyTranscriptReads),
              (2...4).contains(workBuddyNavigationConfirmationSamples),
              workBuddyNavigationTimeoutSeconds.isFinite, (3...30).contains(workBuddyNavigationTimeoutSeconds),
              workBuddySigningTeamIdentifier == "FN2V63AD2J",
              discoveryIntervalSeconds >= 5, reconnectDelaySeconds >= 1,
              socketPollSeconds >= 0.05, claudeReconcileIntervalSeconds >= 0.5,
              codexReadReconcileIntervalSeconds.isFinite, (0.5...30).contains(codexReadReconcileIntervalSeconds),
              chatGPTActivityEvidenceSeconds.isFinite, (codexReadReconcileIntervalSeconds...1_800).contains(chatGPTActivityEvidenceSeconds),
              (1...16).contains(maximumCodexReadRefreshes),
              completionAlertDelaySeconds.isFinite, (0...10).contains(completionAlertDelaySeconds),
              (0.1...2).contains(viewingPollSeconds), (0.5...5).contains(viewingStableSeconds),
              viewingEvidenceMaxAgeSeconds >= viewingPollSeconds, viewingEvidenceMaxAgeSeconds <= 5,
              (1_024...1_048_576).contains(maximumClaudeFocusLogBytes),
              (1_024...16_777_216).contains(maximumClaudeFocusMetadataBytes),
              (1...4_096).contains(maximumClaudeFocusMetadataEntries),
              claudeSigningTeamIdentifier == "Q6L2SF6YDW",
              (1_024...33_554_432).contains(maximumFrameBytes),
              (maximumFrameBytes...134_217_728).contains(maximumCodexStateBytes),
              (1...3).contains(maximumSnapshotRetries), (1...512).contains(maximumSessions),
              (1...3).contains(maximumSubscriptionAttempts), codexSigningTeamIdentifier == "2DC432GLL2",
              (1...4_000).contains(maximumPreviewCharacters),
              (1...2_048).contains(maximumRegistryEntries),
              (1_024...262_144).contains(maximumRegistryFileBytes),
              (1_024...8_388_608).contains(maximumTranscriptTailBytes),
              (1...512).contains(maximumInboxItems), (1...32).contains(maximumPendingRequests),
              (1...8_192).contains(maximumCompletionReceipts) else {
            throw CocoaError(.propertyListReadCorrupt)
        }
    }
}
