import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class WorkBuddyInboxProjectionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000_000)
    private let identifier = "00000000-0000-4000-8000-000000000001"

    /// Historical replies remain quiet even when their transcript arrives after the metadata baseline.
    func testHistoryAndDelayedTranscriptNeverBecomeNewCompletions() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        let row = session(activity: -10)
        XCTAssertNil(apply(row, evidence: nil, to: &projection).last?.completionID)
        let old = evidence(userAt: -20, replyAt: -10)
        for _ in 0..<2 {
            let update = apply(row, evidence: old, to: &projection).last
            XCTAssertEqual(update?.status, .idle)
            XCTAssertNil(update?.completionID)
        }
    }

    /// Successful current work alerts once and direct native viewing consumes only its own notification.
    func testNativeReadConsumesExactCompletionAndNextTurnCanNotify() throws {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        let inbox = store()
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        for update in apply(session("working"), evidence: evidence(reply: false), to: &projection) { inbox.apply(update) }
        for update in apply(session(), evidence: evidence(), to: &projection) { inbox.apply(update) }
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        XCTAssertEqual(popups, 1)
        let foreign = AgentSessionDescriptor(sessionID: identifier, application: .codex, title: "Same title",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
        inbox.apply(.init(session: foreign, status: .completed, completionID: "foreign-turn"))
        for update in apply(session(unread: false), evidence: evidence(), to: &projection) { inbox.apply(update) }
        XCTAssertEqual(inbox.items.map(\.id), [foreign.id])
        for update in apply(session(unread: false), evidence: evidence(), to: &projection) { inbox.apply(update) }
        XCTAssertEqual(inbox.items.map(\.id), [foreign.id])
        let next = evidence(request: "next-request", message: "next-reply", userAt: 20, replyAt: 30)
        for update in apply(session(activity: 30), evidence: next, to: &projection) { inbox.apply(update) }
        XCTAssertTrue(inbox.items.first(where: { $0.session.application == .workBuddy })?.isUnread == true)
        XCTAssertEqual(popups, 3)
    }

    /// A new request completed between polls is distinct from a title edit or read-state refresh.
    func testFastNewRequestCompletesWithoutReplayingTitleOrReadChanges() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session(activity: -10), evidence: evidence(userAt: -20, replyAt: -10), to: &projection)
        let next = evidence(request: "new-request", message: "new-reply", userAt: 1, replyAt: 10)
        XCTAssertNotNil(apply(session(), evidence: next, to: &projection).last?.completionID)
        XCTAssertNil(apply(session(title: "Renamed", activity: 20), evidence: next, to: &projection).last?.completionID)
        XCTAssertNil(apply(session(title: "Renamed", unread: false, activity: 20), evidence: next, to: &projection).last?.completionID)
    }

    /// Tool output, unfinished assistant text and unmatched requests cannot manufacture successful work.
    func testUnfinishedToolsOrAssistantCannotComplete() {
        for incomplete in [
            evidence(reply: false), evidence(status: "streaming"), evidence(unsettled: true),
            evidence(complete: false), evidence(request: "other-request", complete: false),
        ] {
            var projection = WorkBuddyInboxProjection(startedAt: start)
            _ = apply(session("working"), evidence: evidence(reply: false), to: &projection)
            let update = apply(session(), evidence: incomplete, to: &projection).last
            XCTAssertEqual(update?.status, .unknown)
            XCTAssertNil(update?.completionID)
        }
    }

    /// Native pending actions remain actionable after reading and resolve only when native work resumes.
    func testPendingActionsSurviveReadAndClearOnResume() throws {
        for kind in [AgentInboxRequest.Kind.input, .approval] {
            let request = AgentInboxRequest(id: "request", kind: kind, text: "Review")
            let pending = evidence(reply: false, requests: [request])
            var projection = WorkBuddyInboxProjection(startedAt: start)
            let inbox = store()
            for update in apply(session("pending"), evidence: pending, to: &projection) { inbox.apply(update) }
            XCTAssertEqual(inbox.items.first?.pendingRequests, [request])
            for update in apply(session("pending", unread: false), evidence: pending, to: &projection) { inbox.apply(update) }
            XCTAssertFalse(try XCTUnwrap(inbox.items.first).isUnread)
            XCTAssertTrue(try XCTUnwrap(inbox.items.first).needsAttention)
            for update in apply(session(unread: false), evidence: nil, to: &projection) { inbox.apply(update) }
            XCTAssertEqual(inbox.items.first?.pendingRequests, [request])
            XCTAssertTrue(try XCTUnwrap(inbox.items.first).needsAttention)
            for update in apply(session("working"), evidence: pending, to: &projection) { inbox.apply(update) }
            XCTAssertEqual(inbox.items.first?.pendingRequests, [])
            XCTAssertEqual(inbox.items.first?.status, .running)
        }
    }

    /// Persisted old work and cancelled/error replies never produce successful completion receipts.
    func testStaleWorkingAndTerminalErrorsDoNotComplete() {
        var stale = WorkBuddyInboxProjection(startedAt: start)
        XCTAssertEqual(apply(session("working", activity: -10), evidence: nil, to: &stale).last?.status, .unknown)
        XCTAssertNil(apply(session(activity: -10), evidence: evidence(userAt: -20, replyAt: -10), to: &stale).last?.completionID)
        for (status, expected) in [("terminated", AgentInboxStatus.interrupted), ("failed", .failed)] {
            var projection = WorkBuddyInboxProjection(startedAt: start)
            _ = apply(session("working"), evidence: evidence(reply: false), to: &projection)
            let update = apply(session(status), evidence: evidence(), to: &projection).last
            XCTAssertEqual(update?.status, expected)
            XCTAssertNil(update?.completionID)
        }
        var cancelled = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working"), evidence: evidence(reply: false), to: &cancelled)
        XCTAssertEqual(apply(session(), evidence: evidence(status: "cancelled"), to: &cancelled).last?.status, .interrupted)
    }

    /// Reconnection restores read evidence without replaying an old completion or relying on a reply cache.
    func testRuntimeRestartDoesNotReplayAndReadStillSynchronizes() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        let inbox = store()
        for update in apply(session("working"), evidence: evidence(reply: false), to: &projection) { inbox.apply(update) }
        for update in apply(session(), evidence: evidence(), to: &projection) { inbox.apply(update) }
        for update in projection.disconnected() { inbox.apply(update) }
        XCTAssertTrue(inbox.items.first?.isUnread == true)
        let restarted = apply(session(), evidence: nil, to: &projection, runtime: "two")
        XCTAssertTrue(restarted.allSatisfy { $0.completionID == nil })
        restarted.forEach { inbox.apply($0) }
        for update in apply(session(unread: false), evidence: nil, to: &projection, runtime: "two") { inbox.apply(update) }
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertNil(apply(session(), evidence: evidence(), to: &projection, runtime: "two").last?.completionID)
    }

    /// Reading a terminal native update can clear its roster row while its reply file is unavailable.
    func testNativeReadTransitionClearsUnverifiedTerminalRow() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        let inbox = store()
        for update in apply(session("working", unread: false), evidence: nil, to: &projection) { inbox.apply(update) }
        for update in apply(session(unread: true), evidence: nil, to: &projection) { inbox.apply(update) }
        XCTAssertFalse(inbox.items.isEmpty)
        let read = apply(session(unread: false), evidence: nil, to: &projection)
        XCTAssertTrue(read.allSatisfy { $0.completionID == nil })
        read.forEach { inbox.apply($0) }
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Delayed native unread marking can still notify after a quiet default-zero completion snapshot.
    func testFreshZeroUnreadDefersReceiptUntilOwnerMarksUnread() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working", unread: false), evidence: evidence(reply: false), to: &projection)
        let first = apply(session(unread: false), evidence: evidence(), to: &projection).last
        XCTAssertNil(first?.completionID)
        XCTAssertEqual(first?.status, .idle)
        let repeated = apply(session(unread: false), evidence: evidence(), to: &projection).last
        XCTAssertNil(repeated?.completionID)
        XCTAssertTrue(projection.needsTranscript(session(unread: true), hasCachedEvidence: false))
        let unread = apply(session(unread: true), evidence: evidence(), to: &projection).last
        XCTAssertNotNil(unread?.completionID)
        XCTAssertEqual(unread?.nativeHasUnreadTurn, true)
        XCTAssertEqual(apply(session(unread: false), evidence: evidence(), to: &projection).last?.nativeHasUnreadTurn, false)
    }

    /// A first working snapshot may already contain the new final before metadata catches up.
    func testFirstWorkingSnapshotWithFreshFinalCanComplete() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working"), evidence: evidence(), to: &projection)
        XCTAssertNotNil(apply(session(), evidence: evidence(), to: &projection).last?.completionID)
    }

    /// Metadata title changes do not permanently reject a current final that predates the title write.
    func testTitleUpdateAfterAssistantCreationStillAllowsFreshCompletion() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working", activity: 15), evidence: evidence(replyAt: 10), to: &projection)
        XCTAssertNotNil(apply(session(activity: 20), evidence: evidence(replyAt: 10), to: &projection).last?.completionID)
    }

    /// Cached outcomes cannot finish a cycle until its completed native metadata is rechecked with fresh evidence.
    func testCachedFinalWaitsForFreshPostCompletionEvidence() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working"), evidence: evidence(reply: false), to: &projection)
        let cached = projection.apply(sessions: [session()], transcripts: [identifier: evidence()],
            runtimeIdentity: "one", runtimeStartedAt: start, refreshedTranscripts: [])
        XCTAssertNil(cached.last?.completionID)
        XCTAssertNotNil(apply(session(), evidence: evidence(), to: &projection).last?.completionID)
    }

    /// Missing evidence is retried after native completion, including a delayed first user record.
    func testLateEvidenceRemainsEligibleForRefreshAndCompletion() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("working"), evidence: nil, to: &projection)
        _ = apply(session(), evidence: nil, to: &projection)
        XCTAssertTrue(projection.needsTranscript(session()))
        XCTAssertNotNil(apply(session(), evidence: evidence(), to: &projection).last?.completionID)
    }

    /// Two historical requests arriving late stay quiet when the desktop app predates this observer.
    func testChangingHistoricalRequestsDoesNotReplayOldWork() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        for (request, time) in [("old-a", -20.0), ("old-b", -10.0)] {
            let result = projection.apply(sessions: [session(activity: time)],
                transcripts: [identifier: evidence(request: request, userAt: time - 5, replyAt: time)],
                runtimeIdentity: "one", runtimeStartedAt: start.addingTimeInterval(-3_600))
            XCTAssertTrue(result.allSatisfy { $0.completionID == nil })
        }
    }

    /// Working metadata without a user record cannot turn a later stale historical final into current work.
    func testWorkingWithoutEvidenceCannotActivateHistoricalReply() {
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = projection.apply(sessions: [session("working", activity: 1)], transcripts: [:],
            runtimeIdentity: "one", runtimeStartedAt: start.addingTimeInterval(-3_600))
        let updates = projection.apply(sessions: [session(activity: 2)],
            transcripts: [identifier: evidence(request: "old", userAt: -20, replyAt: -10)],
            runtimeIdentity: "one", runtimeStartedAt: start.addingTimeInterval(-3_600))
        XCTAssertTrue(updates.allSatisfy { $0.completionID == nil })
        XCTAssertTrue(projection.needsTranscript(session(activity: 2)))
    }

    /// Native completion metadata cannot silently clear conflicting unresolved native requests.
    func testCompletedMetadataPreservesOutstandingActions() {
        let request = AgentInboxRequest(id: "pending", kind: .input, text: "Review")
        var projection = WorkBuddyInboxProjection(startedAt: start)
        _ = apply(session("pending"), evidence: evidence(reply: false, requests: [request]), to: &projection)
        let update = apply(session(), evidence: evidence(requests: [request]), to: &projection).last
        XCTAssertEqual(update?.pendingRequests, [request])
        XCTAssertNil(update?.completionID)
    }

    /// Ambiguous IDs and traversal cannot identify a conversation; native punctuation remains supported.
    func testNativeIdentityValidationAndDuplicateRows() {
        for value in ["", "../escape", "id/child", "bad%2Fid", "bad?query", "bad#fragment", "bad\0value"] {
            XCTAssertFalse(WorkBuddyNativeSession.isValidID(value))
        }
        for value in [identifier, "task-1", "local:task_2.1", "task..part"] { XCTAssertTrue(WorkBuddyNativeSession.isValidID(value)) }
        XCTAssertTrue(WorkBuddyInboxProjection.select([session(), session()], maximum: 10).isEmpty)
    }

    /// Revoked access exits before application discovery, native profile reads or queue callbacks.
    func testDeniedSourceDoesNotObserveOrEmit() async {
        let source = WorkBuddyDesktopNotificationSource(home: URL(fileURLWithPath: "/unavailable-workbuddy-fixture"),
            accessCheck: { false })
        await source.run { _ in XCTFail("A denied source must not emit native session data") }
    }

    /// New native limits survive configuration round trips and reject unsupported identity or timing values.
    func testNativeConfigurationBoundsAndRoundTrip() throws {
        let configuration = AgentNotificationConfiguration()
        let decoded = try JSONDecoder().decode(AgentNotificationConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(configuration, decoded)
        XCTAssertNoThrow(try decoded.validate())
        var invalid = configuration
        invalid.workBuddyDatabaseQueryTimeoutSeconds = 0
        XCTAssertThrowsError(try invalid.validate())
        invalid = configuration
        invalid.workBuddySigningTeamIdentifier = "unverified"
        XCTAssertThrowsError(try invalid.validate())
    }

    /// Provides synthetic native metadata without touching the WorkBuddy profile.
    private func session(_ status: String = "completed", title: String = "Same title", unread: Bool? = true,
                         activity: Double = 10) -> WorkBuddyNativeSession {
        .init(id: identifier, title: title, status: status, unread: unread,
              updatedAt: start.addingTimeInterval(activity), lastActivityAt: start.addingTimeInterval(activity), workspacePath: nil)
    }

    /// Constructs a current native request and its strictly visible assistant outcome.
    private func evidence(request: String = "request", message: String = "reply", userAt: Double = 1,
                          replyAt: Double = 10, status: String = "completed", reply: Bool = true,
                          requests: [AgentInboxRequest] = [], unsettled: Bool = false,
                          complete: Bool = true) -> WorkBuddyTranscriptEvidence {
        .init(requestID: request, userMessageID: "user-" + request, userTimestamp: start.addingTimeInterval(userAt),
              assistantMessageID: reply ? message : nil, assistantTimestamp: reply ? start.addingTimeInterval(replyAt) : nil,
              text: reply ? "Visible final reply" : "", assistantStatus: reply ? status : nil,
              pendingRequests: requests, hasUnsettledTools: unsettled, hasUserTurnBoundary: complete)
    }

    /// Uses immediate in-memory alerts to verify deduplication without wall-clock sleeps.
    private func store() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        return AgentInboxStore(configuration: configuration)
    }

    /// Applies an exact fixture snapshot using the same verified-runtime boundary as production.
    private func apply(_ row: WorkBuddyNativeSession, evidence: WorkBuddyTranscriptEvidence?,
                       to projection: inout WorkBuddyInboxProjection, runtime: String = "one") -> [AgentInboxUpdate] {
        projection.apply(sessions: [row], transcripts: evidence.map { [identifier: $0] } ?? [:],
            runtimeIdentity: runtime, runtimeStartedAt: start)
    }
}
