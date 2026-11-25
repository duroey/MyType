import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class AgentInboxViewingTests: XCTestCase {
    /// Builds memory-only messages with explicit provider and native engine identities.
    private func session(_ app: AgentDesktopApplication = .claudeCode, id: String = "fixture") -> AgentSessionDescriptor {
        .init(sessionID: id, application: app, title: "Fixture", workspacePath: nil,
              updatedAt: 1, matchTexts: [], openCapability: .claudeNativeDeepLink, engineSessionID: "engine")
    }

    /// Uses a short injected grace period; production timing stays in the bundled config.
    private func store() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0.03
        return AgentInboxStore(configuration: configuration)
    }

    /// A stable currently viewed Claude completion is removed before its popup is presented.
    func testViewedClaudeCompletionCancelsPopupAndDoesNotReappear() async throws {
        let inbox = store()
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        let now = Date()
        inbox.apply(.init(session: session(), status: .completed, completionID: "turn-1", observedAt: now))
        XCTAssertEqual(popups, 0)
        inbox.applyViewedSession(.init(sessionID: "fixture", engineSessionID: "engine", observedAt: now), now: now)
        XCTAssertTrue(inbox.items.isEmpty)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 0)
        inbox.apply(.init(session: session(), status: .completed, completionID: "turn-1"))
        XCTAssertTrue(inbox.items.isEmpty)
        inbox.apply(.init(session: session(), status: .running))
        inbox.apply(.init(session: session(), status: .completed, completionID: "turn-2"))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 1)
        XCTAssertEqual(inbox.items.count, 1)
    }

    /// Native Codex read evidence arriving after completion prevents a transient popup.
    func testCodexNativeReadDuringGraceCancelsPopup() async throws {
        let inbox = store()
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        inbox.apply(.init(session: session(.codex), status: .completed, completionID: "turn"))
        XCTAssertEqual(popups, 0)
        inbox.apply(.init(session: session(.codex), status: .completed, nativeHasUnreadTurn: false))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 0)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// A read receipt consumes the exact rollout-only result before its popup and survives replays.
    func testCodexReadReceiptConsumesRolloutCompletionWithoutDesktopOwner() async throws {
        let inbox = store()
        let thread = session(.codex)
        let turn = CodexInboxTurn(id: "finished-turn", startedAt: Date())
        let completion = AgentInboxUpdate(session: thread, status: .completed, preview: "Finished",
                                         completionID: turn.id, codexTurn: turn)
        let snapshot = CodexRolloutActivity.Snapshot(settled: [thread.id], terminalUpdates: [completion])
        var activity = CodexInboxActivity()
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        activity.receiveRollouts(snapshot).forEach(inbox.apply)
        let candidates = inbox.unreadCodexCompletionTurns
        XCTAssertEqual(candidates, [thread.sessionID: turn.id])
        inbox.acknowledgeCodexReadReceipts(["other-session": turn.id, thread.sessionID: "other-turn"])
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)

        inbox.acknowledgeCodexReadReceipts(candidates)
        inbox.acknowledgeCodexReadReceipts(candidates)
        activity.receiveRollouts(snapshot).forEach(inbox.apply)
        inbox.apply(.init(session: thread, status: .completed, codexTurn: turn))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 0)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
    }

    /// A completion ID remains exact even if the UI still carries an older turn's preview.
    func testCodexReadReceiptForEarlierCompletionPreservesNewerTurn() throws {
        let inbox = store()
        defer { inbox.cancelCompletionAlerts() }
        let thread = session(.codex)
        let oldTurn = CodexInboxTurn(id: "old-turn", startedAt: Date())
        inbox.apply(.init(session: thread, status: .completed, completionID: oldTurn.id, codexTurn: oldTurn))
        let readingOldTurn = inbox.unreadCodexCompletionTurns

        inbox.apply(.init(session: thread, status: .completed, completionID: "new-turn"))
        inbox.apply(.init(session: thread, status: .completed))
        inbox.acknowledgeCodexReadReceipts(readingOldTurn)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        XCTAssertEqual(inbox.unreadCodexCompletionTurns, [thread.sessionID: "new-turn"])
        inbox.acknowledgeCodexReadReceipts([thread.sessionID: "new-turn"])
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Missing or contradictory identities cannot bind an unread completion to an older preview.
    func testCodexReadReceiptRequiresAnUnambiguousCompletedTurn() throws {
        let inbox = store()
        defer { inbox.cancelCompletionAlerts() }
        let thread = session(.codex)
        let oldTurn = CodexInboxTurn(id: "old-turn", startedAt: Date())
        inbox.apply(.init(session: thread, status: .completed, completionID: oldTurn.id, codexTurn: oldTurn))
        inbox.apply(.init(session: thread, status: .running))
        inbox.apply(.init(session: thread, status: .completed))
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
        inbox.apply(.init(session: thread, status: .completed, completionID: "new-turn", codexTurn: oldTurn))
        for turnID in [oldTurn.id, "new-turn"] {
            inbox.acknowledgeCodexReadReceipts([thread.sessionID: turnID])
        }
        XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
    }

    /// A delayed receipt leaves other providers, active work, failures, seen rows and new requests intact.
    func testCodexReadReceiptPreservesActionsOtherProvidersAndAlreadyReadRows() {
        let inbox = store()
        defer { inbox.cancelCompletionAlerts() }
        let states: [(String, AgentInboxStatus, [AgentInboxRequest])] = [
            ("running", .running, []), ("failed", .failed, []),
            ("question", .completed, [.init(id: "q", kind: .input, text: "Reply?")]),
            ("approval", .waiting, [.init(id: "a", kind: .approval, text: "Allow?")])
        ]
        for (id, _, _) in states {
            inbox.apply(.init(session: session(.codex, id: id), status: .completed, completionID: "turn"))
        }
        let seen = session(.codex, id: "seen")
        inbox.apply(.init(session: seen, status: .completed, completionID: "turn"))
        let stale = inbox.unreadCodexCompletionTurns
        for (id, status, requests) in states {
            inbox.apply(.init(session: session(.codex, id: id), status: status, pendingRequests: requests))
        }
        inbox.markRead(seen.id)
        inbox.apply(.init(session: session(.claudeCode, id: "question"), status: .completed, completionID: "turn"))
        let retained = inbox.items
        XCTAssertEqual(retained.count, states.count + 2)
        XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
        inbox.acknowledgeCodexReadReceipts(stale)
        XCTAssertEqual(inbox.items, retained)
    }

    /// A previously verified completion regains its read eligibility when the same turn settles again.
    func testCodexReadReceiptSurvivesSameTurnReconnectAndPendingRequest() throws {
        let thread = session(.codex)
        let turn = CodexInboxTurn(id: "completed-turn", startedAt: Date())
        let pending = AgentInboxRequest(id: "approval", kind: .approval, text: "Allow?")
        for state: AgentInboxStatus in [.running, .waiting] {
            for repeatedCompletionID in [turn.id, nil] {
                let inbox = store()
                inbox.apply(.init(session: thread, status: .completed, completionID: turn.id, codexTurn: turn))
                let receipt = inbox.unreadCodexCompletionTurns
                inbox.apply(.init(session: thread, status: state, pendingRequests: state == .waiting ? [pending] : [],
                                  codexTurn: turn))
                XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
                inbox.acknowledgeCodexReadReceipts(receipt)
                XCTAssertEqual(try XCTUnwrap(inbox.items.first).status, state)

                inbox.apply(.init(session: thread, status: .completed, pendingRequests: [],
                                  completionID: repeatedCompletionID, codexTurn: turn))
                XCTAssertEqual(inbox.unreadCodexCompletionTurns, [thread.sessionID: turn.id])
                inbox.acknowledgeCodexReadReceipts(receipt)
                XCTAssertTrue(inbox.items.isEmpty)
            }
        }
    }

    /// Acknowledged results stay hidden across reconnects and only a fresh completion makes the next turn unread.
    func testConsumedCodexCompletionDoesNotReappearOrMarkNextRunningTurnUnread() throws {
        let inbox = store()
        defer { inbox.cancelCompletionAlerts() }
        let thread = session(.codex)
        let first = CodexInboxTurn(id: "first", startedAt: Date())
        let second = CodexInboxTurn(id: "second", startedAt: Date().addingTimeInterval(1))
        inbox.apply(.init(session: thread, status: .completed, completionID: first.id, codexTurn: first))
        inbox.acknowledgeCodexReadReceipts([thread.sessionID: first.id])
        inbox.apply(.init(session: thread, status: .running, codexTurn: first))
        XCTAssertFalse(inbox.items.contains(where: \.isUnread))
        inbox.apply(.init(session: thread, status: .completed, codexTurn: first))
        XCTAssertTrue(inbox.items.isEmpty)
        inbox.apply(.init(session: thread, status: .completed, completionID: first.id, codexTurn: first))
        XCTAssertTrue(inbox.items.isEmpty)

        inbox.apply(.init(session: thread, status: .running, codexTurn: second))
        let running = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual(running.status, .running)
        XCTAssertFalse(running.isUnread)
        inbox.apply(.init(session: thread, status: .completed, completionID: second.id, codexTurn: second))
        inbox.acknowledgeCodexReadReceipts([thread.sessionID: first.id])
        XCTAssertEqual(inbox.unreadCodexCompletionTurns, [thread.sessionID: second.id])
    }

    /// Hiding a notification alone preserves its unread state when its original turn becomes visible again.
    func testHidingCodexCompletionDoesNotAcknowledgeIt() throws {
        let inbox = store()
        defer { inbox.cancelCompletionAlerts() }
        let thread = session(.codex)
        let turn = CodexInboxTurn(id: "hidden-turn", startedAt: Date())
        inbox.apply(.init(session: thread, status: .completed, completionID: turn.id, codexTurn: turn))
        inbox.dismiss(thread.id)
        inbox.apply(.init(session: thread, status: .running, codexTurn: turn))
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        inbox.apply(.init(session: thread, status: .completed, codexTurn: turn))
        XCTAssertEqual(inbox.unreadCodexCompletionTurns, [thread.sessionID: turn.id])
    }

    /// A hidden result loses its unread badge only after native read evidence for that exact Codex turn.
    func testHiddenCodexCompletionAcceptsExactNativeReadBeforeNextTurn() throws {
        let thread = session(.codex)
        let first = CodexInboxTurn(id: "first", startedAt: Date())
        let second = CodexInboxTurn(id: "second", startedAt: Date().addingTimeInterval(1))
        for readTurn: CodexInboxTurn? in [first, nil, second] {
            let inbox = store()
            inbox.apply(.init(session: thread, status: .completed, completionID: first.id, codexTurn: first))
            inbox.dismiss(thread.id)
            inbox.apply(.init(session: thread, status: .completed, preview: "Refreshed",
                              nativeHasUnreadTurn: false, codexTurn: readTurn))
            XCTAssertTrue(inbox.items.isEmpty)
            inbox.apply(.init(session: thread, status: .running, codexTurn: second))
            XCTAssertEqual(try XCTUnwrap(inbox.items.first).isUnread, readTurn != first)
        }
    }

    /// No reliable read/view evidence means the completion is retained and still alerts.
    func testUnknownViewRetainsBothProvidersAndAlertsOnce() async throws {
        let inbox = store()
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        for app: AgentDesktopApplication in [.codex, .claudeCode] {
            inbox.apply(.init(session: session(app), status: .completed, completionID: "turn"))
            inbox.apply(.init(session: session(app), status: .completed, completionID: "turn"))
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 2)
        XCTAssertEqual(inbox.items.count, 2)
    }

    /// Old, future, foreign-engine and pre-completion observations cannot consume a row.
    func testStaleOrMismatchedEvidenceIsNotReused() {
        let inbox = store()
        let now = Date()
        inbox.apply(.init(session: session(), status: .completed, completionID: "turn", observedAt: now))
        for time in [now.addingTimeInterval(-2), now.addingTimeInterval(-0.1), now.addingTimeInterval(1)] {
            inbox.applyViewedSession(.init(sessionID: "fixture", engineSessionID: "engine", observedAt: time), now: now)
            XCTAssertEqual(inbox.items.count, 1)
        }
        inbox.applyViewedSession(.init(sessionID: "fixture", engineSessionID: "other", observedAt: now), now: now)
        XCTAssertEqual(inbox.items.count, 1)
        inbox.cancelCompletionAlerts()
    }

    /// Viewing a question or approval does not resolve it or consume another provider's result.
    func testViewingPreservesRequestsRunningAndOtherSessions() {
        let inbox = store()
        let now = Date()
        inbox.apply(.init(session: session(.codex), status: .completed, completionID: "codex", observedAt: now))
        for kind: AgentInboxRequest.Kind in [.input, .approval] {
            let request = AgentInboxRequest(id: kind.rawValue, kind: kind, text: "Please respond")
            inbox.apply(.init(session: session(), status: .completed, pendingRequests: [request],
                              completionID: kind.rawValue, observedAt: now))
            inbox.applyViewedSession(.init(sessionID: "fixture", engineSessionID: "engine", observedAt: now), now: now)
            XCTAssertEqual(inbox.items.count, 2)
            XCTAssertEqual(inbox.items.first(where: { $0.session.application == .claudeCode })?.pendingRequests, [request])
        }
        inbox.apply(.init(session: session(), status: .running, pendingRequests: [], observedAt: now))
        inbox.applyViewedSession(.init(sessionID: "fixture", engineSessionID: "engine", observedAt: now), now: now)
        XCTAssertEqual(inbox.items.count, 2)
        inbox.cancelCompletionAlerts()
    }

    /// Later requests, new work, shutdown and explicit row opening cancel obsolete popups.
    func testPendingPopupDoesNotSurviveChangedAttention() async throws {
        for action in ["running", "request", "read", "stop"] {
            let inbox = store()
            var popups = 0
            inbox.onCompletion = { _ in popups += 1 }
            inbox.apply(.init(session: session(), status: .completed, completionID: "turn"))
            switch action {
            case "running": inbox.apply(.init(session: session(), status: .running))
            case "request": inbox.apply(.init(session: session(), status: .completed,
                 pendingRequests: [.init(id: "approval", kind: .approval, text: "Approve?")]))
            case "read": inbox.markRead(session().id)
            default: inbox.cancelCompletionAlerts()
            }
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(popups, 0)
            XCTAssertEqual(inbox.items.count, 1)
        }
    }
}
