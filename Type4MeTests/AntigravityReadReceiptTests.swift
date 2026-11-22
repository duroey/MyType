import Foundation
import XCTest
@testable import Type4Me

/// Exercises direct native viewing through the production projection and inbox without navigation.
@MainActor
final class AntigravityReadReceiptTests: XCTestCase {
    private let identifier = "00000000-0000-4000-8000-000000000001"
    private let start = Date(timeIntervalSince1970: 2_000_000_000)

    /// A later native view consumes only its exact completed conversation and stays quiet on refresh.
    func testDirectNativeViewConsumesOnlyItsCompletedNotification() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        observe(try native("RUNNING"), projection: &projection, inbox: inbox)
        observe(try native(), projection: &projection, inbox: inbox, tail: finalReply())
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        let other = AgentSessionDescriptor(sessionID: identifier, application: .codex, title: "Same title",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
        inbox.apply(.init(session: other, status: .completed, completionID: "other-turn"))

        for _ in 0..<2 {
            observe(try native(viewedAt: 11.125), projection: &projection, inbox: inbox, tail: finalReply())
            XCTAssertEqual(inbox.items.map(\.id), [other.id])
        }
        XCTAssertEqual(popups, 2)
    }

    /// A verified foreground conversation consumes its own result when the native view time is stale.
    func testForegroundConversationConsumesItsExactCompletionWithoutNativeReceipt() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let finished = try native(viewedAt: 5)
        observe(try native("RUNNING"), projection: &projection, inbox: inbox)
        observe(finished, projection: &projection, inbox: inbox, tail: finalReply())
        observe(finished, projection: &projection, inbox: inbox,
                viewedConversationID: "00000000-0000-4000-8000-000000000002")
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)

        observe(finished, projection: &projection, inbox: inbox, viewedConversationID: identifier)

        XCTAssertTrue(inbox.items.isEmpty)
        observe(finished, projection: &projection, inbox: inbox)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Native restart may discard reply caches but cannot prevent a subsequent direct read receipt.
    func testDirectViewAfterNativeRestartWorksWithoutTranscriptCache() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        observe(try native("RUNNING"), projection: &projection, inbox: inbox)
        observe(try native(), projection: &projection, inbox: inbox, tail: finalReply())
        observe(try native(), projection: &projection, inbox: inbox, runtime: "two")
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)

        observe(try native(viewedAt: 11.125), projection: &projection, inbox: inbox, runtime: "two")
        XCTAssertTrue(inbox.items.isEmpty)
        observe(try native(viewedAt: 11.125), projection: &projection, inbox: inbox, runtime: "two")
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(popups, 1)
    }

    /// Reading a question or approval clears its unread badge without answering or approving it.
    func testDirectViewMarksRequestsReadButKeepsThemActionable() throws {
        for (field, interaction) in [
            ("askQuestion", ["questions": [["question": "Which branch?"]]] as [String: Any]),
            ("permission", ["actionDescription": "Review build"] as [String: Any]),
        ] {
            let inbox = store()
            var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
            let fields: [String: Any] = ["waitingSteps": [["stepIndex": 3,
                "step": ["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": [field: interaction]]]]]
            observe(try native(extra: fields), projection: &projection, inbox: inbox,
                    viewedConversationID: identifier)
            let pending = try XCTUnwrap(inbox.items.first)
            XCTAssertTrue(pending.isUnread)

            observe(try native(viewedAt: 11.125, extra: fields), projection: &projection, inbox: inbox)
            let read = try XCTUnwrap(inbox.items.first)
            XCTAssertFalse(read.isUnread)
            XCTAssertEqual(read.pendingRequests, pending.pendingRequests)
            XCTAssertTrue(read.needsAttention)
            XCTAssertFalse(read.canAcknowledge)
        }
    }

    /// A viewed native failure can be consumed without requiring a successful reply transcript.
    func testDirectViewConsumesFailureWithoutTranscript() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        observe(try native("RUNNING"), projection: &projection, inbox: inbox)
        observe(try native(reason: "ERROR"), projection: &projection, inbox: inbox)
        XCTAssertEqual(inbox.items.first?.status, .failed)
        observe(try native(reason: "ERROR", viewedAt: 11.125), projection: &projection, inbox: inbox)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Viewing during generation does not consume the final result or the next user turn.
    func testEarlierViewCannotConsumeFinalResultOrNextTurn() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        observe(try native("RUNNING", viewedAt: 5), projection: &projection, inbox: inbox)
        observe(try native(viewedAt: 5), projection: &projection, inbox: inbox, tail: finalReply())
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        observe(try native(viewedAt: 11.125), projection: &projection, inbox: inbox)
        XCTAssertTrue(inbox.items.isEmpty)

        let next: [String: Any] = ["lastUserInputTime": timestamp(20.125), "lastModifiedTime": timestamp(30.875),
                                   "lastUserInputStepIndex": 5, "stepCount": 9]
        observe(try native("RUNNING", viewedAt: 11.125, extra: next), projection: &projection, inbox: inbox)
        let reply = AntigravityTranscriptTail(stepIndex: 8, date: start.addingTimeInterval(22), text: "New result")
        observe(try native(viewedAt: 11.125, extra: next), projection: &projection, inbox: inbox, tail: reply,
                viewedConversationID: identifier)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
    }

    /// Explicit native unread wins until that exact conversation receives a native read update.
    func testExplicitNativeUnreadOverridesViewingTime() throws {
        let inbox = store()
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        observe(try native("RUNNING"), projection: &projection, inbox: inbox)
        let unread: [String: Any] = ["annotations": ["lastUserViewTime": timestamp(11.125), "markedAsUnread": true]]
        observe(try native(extra: unread), projection: &projection, inbox: inbox, tail: finalReply(),
                viewedConversationID: identifier)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        observe(try native(viewedAt: 11.125), projection: &projection, inbox: inbox)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Running work, inconsistent turn times and absent timestamps cannot manufacture read evidence.
    func testReadReceiptRequiresConsistentQuiescentNativeState() throws {
        let cases: [(String, [String: Any])] = [
            ("RUNNING", [:]),
            ("IDLE", ["notFullyIdle": true]),
            ("IDLE", ["lastModifiedTime": timestamp(1.1)]),
            ("IDLE", ["lastModifiedTime": "invalid"]),
            ("IDLE", ["lastUserInputTime": NSNull()]),
            ("IDLE", ["lastUserInputStepIndex": NSNull()]),
        ]
        for (status, fields) in cases {
            var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
            let summary = try native(status, viewedAt: 11.125, extra: fields)
            let updates = projection.apply(summaries: [identifier: summary], tails: [:], runtimeIdentity: "one")
            XCTAssertNil(updates.last?.nativeHasUnreadTurn)
        }
    }

    /// Builds exact native protocol fields from synthetic input with no desktop reads.
    ///
    /// Args:
    ///   status: Native execution state suffix.
    ///   reason: Native termination reason suffix.
    ///   viewedAt: Optional native view time relative to the fixture clock.
    ///   extra: Additional or replacement native fields for boundary cases.
    /// Returns:
    ///   The production-decoded synthetic native summary.
    /// Raises:
    ///   Error: The synthetic native summary cannot be encoded or decoded.
    private func native(_ status: String = "IDLE", reason: String = "NO_TOOL_CALL", viewedAt: Double? = nil,
                        extra: [String: Any] = [:]) throws -> AntigravityNativeSummary {
        var fields: [String: Any] = ["summary": "Same title", "stepCount": 5, "lastUserInputStepIndex": 0,
            "lastUserInputTime": timestamp(1.125), "lastModifiedTime": timestamp(10.875),
            "status": "CASCADE_RUN_STATUS_" + status, "latestExecutorTerminationReason": "EXECUTOR_TERMINATION_REASON_" + reason]
        if let viewedAt { fields["annotations"] = ["lastUserViewTime": timestamp(viewedAt)] }
        fields.merge(extra) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: ["trajectorySummaries": [identifier: fields]])
        return try XCTUnwrap(AntigravityInboxProjection.decodeSummaries(data)[identifier])
    }

    /// Delivers production updates to the memory-only inbox without invoking an opener.
    ///
    /// Args:
    ///   native: Current synthetic native snapshot for the exact fixture conversation.
    ///   projection: Stateful production projection being exercised.
    ///   inbox: Memory-only inbox receiving the projected updates.
    ///   tail: Optional cached final reply, omitted after a native process restart.
    ///   runtime: Synthetic verified runtime identity.
    ///   viewedConversationID: Exact synthetic foreground conversation, if verified.
    private func observe(_ native: AntigravityNativeSummary, projection: inout AntigravityInboxProjection,
                         inbox: AgentInboxStore, tail: AntigravityTranscriptTail? = nil, runtime: String = "one",
                         viewedConversationID: String? = nil) {
        let tails = tail.map { [identifier: $0] } ?? [:]
        for update in projection.apply(summaries: [identifier: native], tails: tails,
                                       viewedConversationID: viewedConversationID, runtimeIdentity: runtime) {
            inbox.apply(update)
        }
    }

    /// Creates an inbox with immediate alerts so read behavior needs no sleeps.
    private func store() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        return AgentInboxStore(configuration: configuration)
    }

    /// Supplies finished visible reply evidence at the native JSONL's whole-second precision.
    private func finalReply() -> AntigravityTranscriptTail {
        .init(stepIndex: 4, date: start.addingTimeInterval(2), text: "Final result")
    }

    /// Formats a synthetic clock offset using the native high-precision timestamp shape.
    ///
    /// Args:
    ///   offset: Seconds relative to the deterministic fixture clock.
    /// Returns:
    ///   An ISO 8601 timestamp retaining fractional seconds.
    private func timestamp(_ offset: Double) -> String {
        start.addingTimeInterval(offset).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
