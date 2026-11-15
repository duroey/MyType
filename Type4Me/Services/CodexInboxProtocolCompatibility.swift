import CoreFoundation
import Foundation

/// Validates the notification subset of the desktop protocol without pinning its envelope version.
enum CodexInboxProtocolCompatibility {
    static let approvalMethods: Set<String> = [
        "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval",
    ]
    static let inputMethods: Set<String> = ["item/tool/requestUserInput", "mcpServer/elicitation/request"]
    private static let runtimeTypes: Set<String> = ["active", "idle", "notLoaded", "systemError"]
    private static let turnStatuses: Set<String> = ["inProgress", "completed", "interrupted", "failed", "unknown"]

    /// Reads integer protocol metadata without accepting JSON booleans or fractional numbers.
    ///
    /// Args:
    ///   value: Untrusted decoded version or revision.
    /// Returns:
    ///   A nonnegative integer, independently of whether that version has been seen before.
    static func nonnegativeInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = value as? Int, integer >= 0, number.doubleValue == Double(integer) else { return nil }
        return integer
    }

    /// Checks fields used for notifications, retaining unknown fields for later patch replay.
    ///
    /// Args:
    ///   state: Entire candidate state after an atomic snapshot or patch batch.
    /// Raises:
    ///   CodexInboxError: A required shape or critical state has incompatible semantics.
    static func validate(_ state: [String: Any]) throws {
        guard let requests = state["requests"] as? [[String: Any]] else { throw CodexInboxError.protocolMismatch }
        if let raw = nonNull(state["threadRuntimeStatus"]) {
            guard let runtime = raw as? [String: Any], let type = runtime["type"] as? String else {
                throw CodexInboxError.protocolMismatch
            }
            guard runtimeTypes.contains(type) else { throw CodexInboxError.unsupportedState }
            if let flags = nonNull(runtime["activeFlags"]), !(flags is [String]) {
                throw CodexInboxError.protocolMismatch
            }
        }
        if let turns = nonNull(state["turns"]) {
            guard let values = turns as? [[String: Any]] else { throw CodexInboxError.protocolMismatch }
            try validateTurns(values)
        }
        if let raw = nonNull(state["turnHistory"]) {
            guard let container = raw as? [String: Any] else { throw CodexInboxError.protocolMismatch }
            if let rawHistory = nonNull(container["history"]) {
                guard let history = rawHistory as? [String: Any],
                      let entities = history["entitiesByKey"] as? [String: Any],
                      entities.values.allSatisfy({ $0 is [String: Any] }) else { throw CodexInboxError.protocolMismatch }
                try validateTurns(entities.values.compactMap { $0 as? [String: Any] })
            }
        }
        if let submissions = nonNull(state["unconfirmedTurnSubmissions"]), !(submissions is [[String: Any]]) {
            throw CodexInboxError.protocolMismatch
        }
        for request in requests {
            guard let method = request["method"] as? String,
                  request["params"] is [String: Any], let id = request["id"],
                  (id as? String).map({ !$0.isEmpty && $0.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters }) == true
                    || nonnegativeInteger(id) != nil else { throw CodexInboxError.protocolMismatch }
            // A new blocking action cannot be silently treated as an empty request list.
            guard approvalMethods.contains(method) || inputMethods.contains(method) else {
                throw CodexInboxError.unsupportedState
            }
        }
    }

    /// Rejects changed turn shapes before they can consume pending questions or read receipts.
    ///
    /// Args:
    ///   turns: Live or canonical turn records; unknown item types remain opaque.
    /// Raises:
    ///   CodexInboxError: A turn has an unreadable shape or an unrecognized lifecycle status.
    private static func validateTurns(_ turns: [[String: Any]]) throws {
        for turn in turns {
            if let id = nonNull(turn["turnId"]), !(id is String) { throw CodexInboxError.protocolMismatch }
            if let raw = nonNull(turn["status"]) {
                guard let status = raw as? String else { throw CodexInboxError.protocolMismatch }
                guard turnStatuses.contains(status) else { throw CodexInboxError.unsupportedState }
            }
            guard let rawItems = nonNull(turn["items"]) else { continue }
            guard let items = rawItems as? [[String: Any]] else { throw CodexInboxError.protocolMismatch }
            for item in items {
                guard let type = item["type"] as? String else { throw CodexInboxError.protocolMismatch }
                if type == "agentMessage", let questions = nonNull(item["questions"]), !(questions is [[String: Any]]) {
                    throw CodexInboxError.protocolMismatch
                }
            }
        }
    }

    /// Treats explicitly nullable desktop fields like absent optional values.
    ///
    /// Args:
    ///   value: Decoded optional field.
    /// Returns:
    ///   The unchanged non-null value, or nil.
    private static func nonNull(_ value: Any?) -> Any? { value is NSNull ? nil : value }

    /// Distinguishes queued work from terminal acknowledgements retained in current desktop snapshots.
    ///
    /// Args:
    ///   state: Validated desktop state, with optional submission receipts.
    /// Returns:
    ///   True unless every retained submission is explicitly terminal; absent flags remain pending.
    static func hasPendingTurnSubmission(in state: [String: Any]) -> Bool {
        (state["unconfirmedTurnSubmissions"] as? [[String: Any]] ?? []).contains {
            guard let terminal = $0["terminal"] as? NSNumber,
                  CFGetTypeID(terminal) == CFBooleanGetTypeID() else { return true }
            return !terminal.boolValue
        }
    }
}

/// Retains per-owner incompatibility across reconnects without allowing healthy owners to mask failures.
struct CodexInboxCompatibilityHealth {
    private(set) var incompatibleSessions: Set<String> = []
    private var incompatibleConnection = false
    var issue: AgentInboxSourceIssue? {
        incompatibleConnection || !incompatibleSessions.isEmpty ? .incompatibleFormat : nil
    }

    /// Records only format failures, allowing callers to log each affected owner once per recovery.
    ///
    /// Args:
    ///   error: Fixed protocol failure category, never a native error body.
    ///   sessionID: Verified owner subscription, or nil for connection initialization.
    /// Returns:
    ///   Whether this failure introduces a new affected owner or connection.
    mutating func recordFailure(_ error: CodexInboxError?, sessionID: String? = nil) -> Bool {
        guard let error, [.protocolMismatch, .unsupportedState, .invalidPatch].contains(error) else { return false }
        if let sessionID { return incompatibleSessions.insert(sessionID).inserted }
        let changed = !incompatibleConnection
        incompatibleConnection = true
        return changed
    }

    /// Clears only the exact owner whose format was successfully read.
    ///
    /// Args:
    ///   sessionID: Recovered owner, or nil for successful connection initialization.
    mutating func recordSuccess(sessionID: String? = nil) {
        if let sessionID { incompatibleSessions.remove(sessionID) }
        else { incompatibleConnection = false }
    }

    /// Bounds retained failures to the current metadata discovery window.
    ///
    /// Args:
    ///   ids: The current bounded set of discovery candidates.
    mutating func retainSessions(_ ids: Set<String>) { incompatibleSessions.formIntersection(ids) }

    /// Clears compatibility warnings when the desktop endpoint itself is no longer available.
    mutating func reset() { incompatibleSessions.removeAll(); incompatibleConnection = false }
}
