import Foundation
import XCTest
@testable import Type4Me

final class CodexDesktopNotificationTests: XCTestCase {
    private let sessionID = "11111111-1111-4111-8111-111111111111"
    private let ownerID = "22222222-2222-4222-8222-222222222222"

    @MainActor
    func testNewOptionalPromptSupersedesSkippedQuestionsAcrossBothSources() throws {
        var reducer = CodexInboxStateReducer()
        var sources = CodexInboxActivity()
        let inbox = AgentInboxStore()
        let progress: [String: Any] = ["type": "agentMessage", "id": "progress", "text": "Working"]
        let first = asyncQuestion(id: "first")
        let second = asyncQuestion(id: "second")
        func observe(_ items: [[String: Any]], revision: Int) throws {
            let packet = snapshot(turns: [turn(status: "inProgress", items: items)], active: true, revision: revision)
            inbox.apply(sources.receiveNative(try reducer.accept(packet: packet, ownerID: ownerID, session: session())))
        }
        try observe([progress, first], revision: 1)
        let previous = try XCTUnwrap(inbox.items.first)
        let active = CodexRolloutActivity.Running(session: session(), turn: try XCTUnwrap(previous.previewTurn),
                                                 preview: nil, questions: previous.pendingRequests)
        sources.receiveRollouts(.init(running: [previous.id: active])).forEach(inbox.apply)
        try observe([progress, first, second], revision: 2)
        XCTAssertEqual(inbox.items.first?.pendingRequests.map(\.id), ["async:second:0"])
        let reply: [String: Any] = ["type": "userMessage", "id": "reply",
                                    "content": try questionReply(sourceID: "second", indexes: [0])]
        try observe([progress, first, second, reply], revision: 3)
        XCTAssertEqual(inbox.items.first?.pendingRequests, [])
        XCTAssertEqual(inbox.items.first?.preview, "Working")
        XCTAssertEqual(inbox.items.first?.needsAttention, false)
    }

    @MainActor
    func testOptionalQuestionExpiryPreservesBlockingFlagAndApproval() throws {
        var reducer = CodexInboxStateReducer()
        var sources = CodexInboxActivity()
        let inbox = AgentInboxStore()
        let approval: [String: Any] = ["id": 7, "method": "item/commandExecution/requestApproval",
                                       "params": ["threadId": sessionID, "reason": "Allow?"]]
        let initial = snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion()])],
                               requests: [approval], active: true)
        inbox.apply(sources.receiveNative(try reducer.accept(packet: initial, ownerID: ownerID, session: session())))
        let row = try XCTUnwrap(inbox.items.first)
        let active = CodexRolloutActivity.Running(session: session(), turn: try XCTUnwrap(row.previewTurn),
            preview: nil, questions: row.pendingRequests.filter(CodexAsyncInput.isQuestion))
        sources.receiveRollouts(.init(running: [row.id: active])).forEach(inbox.apply)
        let flag = patches(base: 1, next: 2, values: [
            ["op": "add", "path": ["threadRuntimeStatus", "activeFlags"], "value": ["waitingOnUserInput"]],
        ])
        inbox.apply(sources.receiveNative(try reducer.accept(packet: flag, ownerID: ownerID, session: session())))
        inbox.quietQuestions(in: row.id, matching: ["async:question-1:0"])
        let current = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual(current.pendingRequests.map(\.id), ["request:7", CodexAsyncInput.waitingFlagPrefix + "turn-1"])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: current), [.approval, .input])
        XCTAssertTrue(current.needsAttention)
    }

    @MainActor
    func testNativeWaitingOnUserInputFlagSurfacesBeforeThePromptAndAlertsOnce() throws {
        var reducer = CodexInboxStateReducer()
        let inbox = AgentInboxStore()
        var alerts = 0
        inbox.onRequest = { _ in alerts += 1 }
        inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true),
                                       ownerID: ownerID, session: session()))
        let flag = patches(base: 1, next: 2, values: [
            ["op": "add", "path": ["threadRuntimeStatus", "activeFlags"], "value": ["waitingOnUserInput"]],
        ])
        inbox.apply(try reducer.accept(packet: flag, ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.pendingRequests.map(\.kind), [.input])
        XCTAssertEqual(alerts, 1)
        let details = patches(base: 2, next: 3, values: [
            ["op": "add", "path": ["requests", 0], "value": ["id": 3, "method": "item/tool/requestUserInput",
             "params": ["threadId": sessionID, "questions": [["question": "Choose a file"]]]]],
        ])
        inbox.apply(try reducer.accept(packet: details, ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.pendingRequests.map(\.text), ["Choose a file"])
        XCTAssertEqual(alerts, 1)
        let done = patches(base: 3, next: 4, values: [
            ["op": "remove", "path": ["requests", 0]],
            ["op": "replace", "path": ["threadRuntimeStatus", "activeFlags"], "value": []],
        ])
        inbox.apply(try reducer.accept(packet: done, ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.pendingRequests.count, 0)
    }

    /// Compatible future envelopes preserve running, request, completion, and read semantics.
    @MainActor
    func testCompatibleFutureVersionsFollowTheWholeConversation() throws {
        for version in [11, 13, 99] {
            var reducer = CodexInboxStateReducer()
            let inbox = AgentInboxStore()
            var initial = snapshot(turns: [turn(status: "inProgress")], active: true)
            initial["version"] = version
            initial["futureEnvelopeMetadata"] = ["enabled": true]
            inbox.apply(try reducer.accept(packet: initial, ownerID: ownerID, session: session()))
            XCTAssertEqual(inbox.items.first?.status, .running)
            let request: [String: Any] = ["id": 17, "method": "item/tool/requestUserInput",
                "params": ["threadId": sessionID, "questions": [["question": "Fixture question"]]]]
            var pending = patches(base: 1, next: 2, values: [
                ["op": "add", "path": ["futureMetadata"], "value": ["counter": 1]],
                ["op": "add", "path": ["requests", 0], "value": request],
            ])
            pending["version"] = version
            inbox.apply(try reducer.accept(packet: pending, ownerID: ownerID, session: session()))
            XCTAssertEqual(inbox.items.first?.pendingRequests.first?.kind, .input)
            var done = patches(base: 2, next: 3, values: [
                ["op": "replace", "path": ["futureMetadata", "counter"], "value": 2],
                ["op": "remove", "path": ["requests", 0]],
                ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
                ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
                ["op": "add", "path": ["hasUnreadTurn"], "value": true],
            ])
            done["version"] = version
            let completed = try reducer.accept(packet: done, ownerID: ownerID, session: session())
            XCTAssertEqual(completed.completionID, "turn-1")
            inbox.apply(completed)
            XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
            var read = patches(base: 3, next: 4, values: [
                ["op": "replace", "path": ["hasUnreadTurn"], "value": false],
            ])
            read["version"] = version
            inbox.apply(try reducer.accept(packet: read, ownerID: ownerID, session: session()))
            XCTAssertTrue(inbox.items.isEmpty)
            reducer.invalidateRevision()
            var reconnect = snapshot(turns: [turn(status: "completed")], revision: 4, unread: false)
            reconnect["version"] = version
            let baseline = try reducer.accept(packet: reconnect, ownerID: ownerID, session: session())
            XCTAssertNil(baseline.completionID, "Reconnect must not replay a historical completion")
            inbox.apply(baseline)
            XCTAssertTrue(inbox.items.isEmpty)
            inbox.cancelCompletionAlerts()
        }
    }

    /// Replaces the previous turn's text and updates the active preview from native live items.
    @MainActor
    func testNativePreviewIsScopedToNewestTurnAndRefreshesLiveText() throws {
        var reducer = CodexInboxStateReducer()
        let inbox = AgentInboxStore()
        let previous = turn(status: "inProgress", items: [
            ["type": "agentMessage", "id": "previous", "text": "Previous reply"],
        ])
        inbox.apply(try reducer.accept(packet: snapshot(turns: [previous], active: true),
                                       ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.preview, "Previous reply")

        var ended = previous
        ended["status"] = "completed"
        let current = turn(id: "turn-2", status: "inProgress", time: 2)
        inbox.apply(try reducer.accept(packet: snapshot(turns: [ended, current], active: true, revision: 2),
                                       ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.preview, "")
        XCTAssertEqual(inbox.items.first?.status, .running)

        var live = current
        live["items"] = [
            ["type": "reasoning", "id": "private", "text": "Private trace"],
            ["type": "agentMessage", "id": "progress", "text": "Current progress", "phase": "commentary"],
        ]
        var packet = snapshot(turns: [ended, live], active: true, revision: 3)
        var params = packet["params"] as! [String: Any]
        var change = params["change"] as! [String: Any]
        var state = change["conversationState"] as! [String: Any]
        state["turnHistory"] = ["history": ["entitiesByKey": ["turn-2": current]]]
        change["conversationState"] = state
        params["change"] = change
        packet["params"] = params
        inbox.apply(try reducer.accept(packet: packet, ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.preview, "Current progress")
    }

    /// New protocol numbers are hints, while malformed envelopes remain rejected atomically.
    func testVersionMetadataMustBeAnIntegerRatherThanABoolean() throws {
        for value in [true, -1, "13", 13.5, NSNull()] as [Any] {
            var reducer = CodexInboxStateReducer()
            var packet = snapshot(turns: [turn(status: "inProgress")])
            packet["version"] = value
            XCTAssertThrowsError(try reducer.accept(packet: packet, ownerID: ownerID, session: session()))
            XCTAssertNil(reducer.state)
        }
    }

    /// Unknown critical states and broken collection shapes cannot fabricate completion or reading.
    func testIncompatibleCriticalFieldsPreserveTheLastAcceptedRevision() throws {
        let changes: [[String: Any]] = [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "futureRuntime"]],
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": [:]],
            ["op": "replace", "path": ["turns", 0, "status"], "value": "futureTurnStatus"],
            ["op": "replace", "path": ["turns"], "value": "new format"],
            ["op": "replace", "path": ["requests"], "value": ["new format"]],
            ["op": "add", "path": ["requests", 0], "value": ["id": 18, "method": "future/request",
                                                                  "params": ["threadId": sessionID]]],
        ]
        for change in changes {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion()])]),
                                   ownerID: ownerID, session: session())
            let packet = patches(base: 1, next: 2, values: [change,
                ["op": "add", "path": ["hasUnreadTurn"], "value": false],
            ])
            XCTAssertThrowsError(try reducer.accept(packet: packet, ownerID: ownerID, session: session()))
            XCTAssertEqual(reducer.revision, 1)
            XCTAssertNil(reducer.state?["hasUnreadTurn"])
        }
    }

    /// Future read-hint envelopes trigger owner refresh without proving that anything was read.
    func testCompatibleFutureReadHintsRemainUsable() {
        for version in [3, 4, 99] {
            let packet: [String: Any] = ["type": "broadcast", "method": "thread-read-state-changed",
                "version": version, "futureMetadata": true,
                "params": ["hostId": "local", "conversationId": sessionID, "hasUnreadTurn": false]]
            XCTAssertEqual(CodexInboxStateReducer.readStateRefreshSessionID(packet: packet), sessionID)
        }
    }

    /// Current desktop terminal receipts and auxiliary text deltas cannot suppress or duplicate completion.
    func testCurrentDesktopTerminalSubmissionsAndTextChanges() throws {
        for submission in [["terminal": true], ["terminal": false], [:], ["terminal": 1]] as [[String: Any]] {
            var reducer = CodexInboxStateReducer()
            var initial = snapshot(turns: [turn(status: "inProgress", items: [
                ["type": "agentMessage", "id": "answer", "text": "Before"],
            ])], active: true)
            initial["version"] = 13
            _ = try reducer.accept(packet: initial, ownerID: ownerID, session: session())
            var change: [String: Any] = ["type": "patches", "baseRevision": 1, "revision": 2,
                "patches": [
                    ["op": "replace", "path": ["turns", 0, "items", 0, "text"], "value": "Before after"],
                    ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
                    ["op": "add", "path": ["unconfirmedTurnSubmissions"], "value": [submission]],
                ], "acceptedTextChanges": [["itemId": "answer", "delta": " after"]]]
            var packet = envelope(change); packet["version"] = 13
            let update = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
            XCTAssertEqual(update.preview, "Before after")
            let terminal = submission["terminal"] as? NSNumber
            let isTerminal = terminal.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            XCTAssertEqual(update.completionID, isTerminal ? "turn-1" : nil)
            XCTAssertEqual(update.status, isTerminal ? .completed : .running)
            change["baseRevision"] = 2; change["revision"] = 3; change["patches"] = []
            packet = envelope(change); packet["version"] = 13
            XCTAssertNil(try reducer.accept(packet: packet, ownerID: ownerID, session: session()).completionID)
        }
    }

    /// Nullable loading fields and extra item/flag data remain compatible without claiming completion.
    func testNativeNullableAndAdditiveFieldsRemainCompatible() throws {
        for runtime in [NSNull(), ["type": "notLoaded"], ["type": "systemError"]] as [Any] {
            var reducer = CodexInboxStateReducer()
            var packet = snapshot(turns: [turn(status: "completed")], unread: false)
            var params = packet["params"] as! [String: Any]
            var change = params["change"] as! [String: Any]
            var state = change["conversationState"] as! [String: Any]
            state["threadRuntimeStatus"] = runtime
            state["turnHistory"] = ["history": ["entitiesByKey": ["tail:0": ["turnId": NSNull(),
                "status": NSNull(), "items": [["type": "agentMessage", "questions": NSNull()]]]]]]
            change["conversationState"] = state; params["change"] = change; packet["params"] = params
            packet["version"] = 99
            let update = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
            XCTAssertEqual(update.status, .unknown)
            XCTAssertNil(update.completionID)
            XCTAssertNil(update.nativeHasUnreadTurn)
        }
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [], active: true), ownerID: ownerID, session: session())
        let update = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns"], "value": NSNull()],
            ["op": "add", "path": ["threadRuntimeStatus", "activeFlags"], "value": ["futureInformationalFlag"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(update.status, .running)
        XCTAssertNil(update.completionID)
    }

    /// One recovered owner cannot hide another incompatible owner, including across a connection reset.
    func testCompatibilityHealthRetainsFailuresUntilTheirOwnRecovery() {
        var health = CodexInboxCompatibilityHealth()
        XCTAssertFalse(health.recordFailure(.disconnected, sessionID: "a"))
        XCTAssertNil(health.issue)
        XCTAssertTrue(health.recordFailure(.unsupportedState, sessionID: "a"))
        XCTAssertFalse(health.recordFailure(.unsupportedState, sessionID: "a"))
        XCTAssertTrue(health.recordFailure(.protocolMismatch, sessionID: "b"))
        health.recordSuccess(sessionID: "a")
        health.recordSuccess()
        XCTAssertEqual(health.issue, .incompatibleFormat)
        health.recordSuccess(sessionID: "b")
        XCTAssertNil(health.issue)
        XCTAssertTrue(health.recordFailure(.invalidPatch, sessionID: "a"))
        health.retainSessions(["b"])
        XCTAssertNil(health.issue)
        XCTAssertTrue(health.recordFailure(.protocolMismatch))
        health.reset()
        XCTAssertNil(health.issue)
    }

    /// Broken update shapes are visible format errors, while a valid revision gap only requests recovery.
    func testFutureChangeShapesAreNotHiddenAsRevisionGaps() throws {
        for change in [
            ["type": "futureDelta", "revision": 2],
            ["type": "patches", "revision": 2, "baseRevision": 1, "patches": "new format"],
            ["type": "patches", "revision": 2, "baseRevision": true, "patches": []],
            ["type": "patches", "revision": true, "baseRevision": 1, "patches": []],
        ] as [[String: Any]] {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")]),
                                   ownerID: ownerID, session: session())
            var packet = envelope(change); packet["version"] = 99
            XCTAssertThrowsError(try reducer.accept(packet: packet, ownerID: ownerID, session: session())) { error in
                var health = CodexInboxCompatibilityHealth()
                XCTAssertTrue(health.recordFailure(error as? CodexInboxError, sessionID: self.sessionID))
                XCTAssertEqual(health.issue, .incompatibleFormat)
            }
            XCTAssertEqual(reducer.revision, 1)
        }
    }

    /// Loading or unknown turn lifecycles cannot apply a read flag to an earlier completed message.
    @MainActor
    func testUnknownTurnLifecycleCannotConsumePreviousCompletion() throws {
        for lifecycle in [nil, NSNull(), "unknown"] as [Any?] {
            var reducer = CodexInboxStateReducer()
            let inbox = AgentInboxStore()
            inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true),
                                           ownerID: ownerID, session: session()))
            inbox.apply(try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ]), ownerID: ownerID, session: session()))
            var uncertain = turn(id: "next", status: "unknown", time: 2)
            uncertain["status"] = lifecycle
            let update = try reducer.accept(packet: snapshot(turns: [uncertain], revision: 3, unread: false),
                                            ownerID: ownerID, session: session())
            XCTAssertEqual(update.status, .unknown)
            XCTAssertNil(update.nativeHasUnreadTurn)
            XCTAssertNil(update.completionID)
            inbox.apply(update)
            XCTAssertEqual(inbox.items.count, 1)
            XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
            inbox.cancelCompletionAlerts()
        }
    }

    /// A terminal receipt arriving later releases exactly the observed completion, never historical work.
    func testDelayedTerminalReceiptReleasesOnlyTheSameLiveCompletion() throws {
        for endOperation in ["replace", "remove"] {
            for initialStatus in ["inProgress", "completed"] {
                var reducer = CodexInboxStateReducer()
                _ = try reducer.accept(packet: snapshot(turns: [turn(status: initialStatus)], active: true),
                                       ownerID: ownerID, session: session())
                let held = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                    ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
                    ["op": "add", "path": ["unconfirmedTurnSubmissions"], "value": [["terminal": false]]],
                ]), ownerID: ownerID, session: session())
                XCTAssertNil(held.completionID)
                let end: [String: Any] = endOperation == "replace"
                    ? ["op": "replace", "path": ["unconfirmedTurnSubmissions", 0, "terminal"], "value": true]
                    : ["op": "remove", "path": ["unconfirmedTurnSubmissions", 0]]
                let finished = try reducer.accept(packet: patches(base: 2, next: 3, values: [end]),
                                                 ownerID: ownerID, session: session())
                XCTAssertEqual(finished.completionID, initialStatus == "inProgress" ? "turn-1" : nil)
                XCTAssertNil(try reducer.accept(packet: patches(base: 3, next: 4, values: []),
                                               ownerID: ownerID, session: session()).completionID)
            }
        }
    }

    /// New active flags remain parseable but cannot prematurely release a completion or a read receipt.
    @MainActor
    func testUnknownActiveFlagDefersCompletionAndReadingUntilCleared() throws {
        var reducer = CodexInboxStateReducer()
        let inbox = AgentInboxStore()
        inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true),
                                       ownerID: ownerID, session: session()))
        let held = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ["op": "add", "path": ["threadRuntimeStatus", "activeFlags"], "value": ["futureBlockingFlag"]],
            ["op": "add", "path": ["hasUnreadTurn"], "value": false],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(held.status, .running)
        XCTAssertNil(held.completionID)
        XCTAssertNil(held.nativeHasUnreadTurn)
        inbox.apply(held)
        XCTAssertEqual(inbox.items.count, 1)
        let released = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["threadRuntimeStatus", "activeFlags"], "value": []],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(released.completionID, "turn-1")
        XCTAssertNil(released.nativeHasUnreadTurn, "The flag batch's read state must not be reused")
        inbox.apply(released)
        XCTAssertTrue(try XCTUnwrap(inbox.items.first).isUnread)
        inbox.cancelCompletionAlerts()
    }

    /// New work, interruption, and reconnection invalidate deferred completion evidence.
    func testDeferredCompletionDoesNotSurviveSupersessionOrReconnect() throws {
        for replacement in ["newTurn", "interrupted", "reconnect"] {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true),
                                   ownerID: ownerID, session: session())
            _ = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
                ["op": "add", "path": ["unconfirmedTurnSubmissions"], "value": [["terminal": false]]],
            ]), ownerID: ownerID, session: session())
            if replacement == "reconnect" {
                reducer.invalidateRevision()
                XCTAssertNil(try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], revision: 3),
                                               ownerID: ownerID, session: session()).completionID)
            } else {
                let change: [String: Any] = replacement == "newTurn"
                    ? ["op": "add", "path": ["turns", 1], "value": turn(id: "new", status: "inProgress", time: 2)]
                    : ["op": "replace", "path": ["turns", 0, "status"], "value": "interrupted"]
                XCTAssertNil(try reducer.accept(packet: patches(base: 2, next: 3, values: [change]),
                                               ownerID: ownerID, session: session()).completionID)
            }
            let cleared = try reducer.accept(packet: patches(base: 3, next: 4, values: [
                ["op": "add", "path": ["unconfirmedTurnSubmissions"], "value": []],
            ]), ownerID: ownerID, session: session())
            XCTAssertNil(cleared.completionID)
        }
    }

    /// A finished conversation must not request a reply to a question asked before its final result.
    @MainActor
    func testCompletedConversationDoesNotRequestReplyToMidTurnQuestion() throws {
        var reducer = CodexInboxStateReducer()
        let inbox = AgentInboxStore()
        let final: [String: Any] = ["type": "agentMessage", "id": "result", "phase": "final_answer",
                                    "text": "The inspection is complete."]
        let update = try reducer.accept(packet: snapshot(turns: [turn(status: "completed", items: [
            asyncQuestion(id: "earlier-unlock-prompt"), final,
        ])], unread: false), ownerID: ownerID, session: session())
        XCTAssertEqual(update.status, .completed)
        XCTAssertEqual(update.pendingRequests, [])
        inbox.apply(update)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// An old ended prompt must not mask accepted answers and active work in a later turn.
    @MainActor
    func testEndedHistoricalPromptDoesNotKeepCurrentConversationWaiting() throws {
        let inbox = AgentInboxStore()
        var reducer = CodexInboxStateReducer()
        let old = turn(id: "old", status: "completed", time: 1, items: [asyncQuestion(id: "old-install")])
        inbox.apply(try reducer.accept(packet: snapshot(turns: [old]), ownerID: ownerID, session: session()))
        XCTAssertTrue(inbox.items.isEmpty)
        let current = turn(id: "current", status: "inProgress", time: 2, items: [
            asyncQuestion(id: "current-question"),
            ["type": "steeringUserMessage", "id": "reply", "status": "accepted",
             "input": try questionReply(sourceID: "current-question", indexes: [0])],
        ])
        let update = try reducer.accept(packet: snapshot(turns: [old, current], active: true, revision: 2),
                                        ownerID: ownerID, session: session())
        inbox.apply(update)
        XCTAssertEqual(update.pendingRequests, [])
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertFalse(inbox.items.first?.needsAttention ?? true)
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: try XCTUnwrap(inbox.items.first)), [.running])
    }

    /// Live and canonical representations both contribute accepted receipts and visible questions.
    func testCanonicalHistoryDoesNotOverwriteLiveAnswerReceipts() throws {
        for acceptedInLive in [false, true] {
            var reducer = CodexInboxStateReducer()
            let unanswered = turn(status: "inProgress", items: [asyncQuestion()])
            let answered = turn(status: "inProgress", items: [
                asyncQuestion(),
                ["type": "steeringUserMessage", "id": "reply", "status": "accepted",
                 "input": try questionReply(sourceID: "question-1", indexes: [0])],
            ])
            let packet = overlappingSnapshot(live: acceptedInLive ? answered : unanswered,
                                             canonical: acceptedInLive ? unanswered : answered)
            let update = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests, [])
            XCTAssertEqual(update.status, .running)
        }
    }

    /// A pending copy of the same steering item cannot replace its accepted state.
    func testAcceptedReplyWinsOverPendingCopyInEitherRepresentation() throws {
        for acceptedInLive in [false, true] {
            var reducer = CodexInboxStateReducer()
            let input = try questionReply(sourceID: "question-1", indexes: [0])
            let accepted = turn(status: "inProgress", items: [asyncQuestion(),
                ["type": "steeringUserMessage", "id": "reply", "status": "accepted", "input": input]])
            let pending = turn(status: "inProgress", items: [asyncQuestion(),
                ["type": "steeringUserMessage", "id": "reply", "status": "pending", "input": input]])
            let update = try reducer.accept(packet: overlappingSnapshot(live: acceptedInLive ? accepted : pending,
                                                                        canonical: acceptedInLive ? pending : accepted),
                                            ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests, [])
        }
    }

    /// An unanswered live card remains visible even when canonical history has not received it.
    func testCanonicalHistoryDoesNotHideLiveQuestion() throws {
        var reducer = CodexInboxStateReducer()
        let update = try reducer.accept(packet: overlappingSnapshot(
            live: turn(status: "inProgress", items: [asyncQuestion()]),
            canonical: turn(status: "inProgress", items: [["type": "agentMessage", "id": "newer", "text": "Current progress"]])),
            ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests?.map(\.id), ["async:question-1:0"])
        XCTAssertEqual(update.preview, "Current progress")
    }

    /// Retired prompts remain retired across partial snapshots, stale turn states and reconnects.
    func testSupersededQuestionsDoNotReturnAfterPartialHistoryReplay() throws {
        for status in ["completed", "failed", "interrupted"] {
            var reducer = CodexInboxStateReducer()
            let old = turn(id: "old", status: status, items: [asyncQuestion()])
            let later = turn(id: "later", status: "inProgress", time: 2)
            let update = try reducer.accept(packet: snapshot(turns: [old, later]), ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests, [])
            reducer.invalidateRevision()
            let recovered = try reducer.accept(packet: snapshot(turns: [
                turn(id: "old", status: "inProgress", items: [asyncQuestion()]),
            ]), ownerID: ownerID, session: session())
            XCTAssertEqual(recovered.pendingRequests, [])
        }
    }

    /// A terminal status can arrive separately from question items or the following turn.
    func testTerminalEvidenceSurvivesPartialSnapshots() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion()])]),
                               ownerID: ownerID, session: session())
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], revision: 2),
                               ownerID: ownerID, session: session())
        reducer.invalidateRevision()
        let update = try reducer.accept(packet: snapshot(turns: [turn(id: "later", status: "inProgress", time: 2)]),
                                        ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests, [])
    }

    /// Unrelated later work cannot dismiss questions whose source has not explicitly ended.
    func testActiveOrUnknownQuestionSourceRemainsPending() throws {
        for source in [turn(status: "inProgress", items: [asyncQuestion()]),
                       turn(status: "unknown", items: [asyncQuestion()]),
                       turn(status: "inProgress", time: 0, items: [asyncQuestion()]),
                       turn(status: "unknown", time: 2, items: [asyncQuestion()])] {
            var reducer = CodexInboxStateReducer()
            let later = turn(id: "later", status: "inProgress", time: 2,
                             items: [["type": "userMessage", "id": "ordinary", "content": [["type": "text", "text": "Continue"]]]])
            let update = try reducer.accept(packet: snapshot(turns: [source, later]), ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests?.map(\.id), ["async:question-1:0"])
        }
    }

    /// Explicit terminal states retire async cards even without a later turn or usable timestamp.
    func testEndedQuestionSourceDoesNotRequireNewerTurnOrTimestamp() throws {
        for status in ["completed", "interrupted", "failed"] {
            for time in [0.0, 1.0] {
                var reducer = CodexInboxStateReducer()
                let update = try reducer.accept(packet: snapshot(turns: [
                    turn(status: status, time: time, items: [asyncQuestion()]),
                ]), ownerID: ownerID, session: session())
                XCTAssertEqual(update.pendingRequests, [])
                reducer.invalidateRevision()
                let recovered = try reducer.accept(packet: snapshot(turns: [
                    turn(status: "inProgress", time: time, items: [asyncQuestion()]),
                ]), ownerID: ownerID, session: session())
                XCTAssertEqual(recovered.pendingRequests, [])
            }
        }
    }

    /// Ending an async source cannot consume separately reported input or approval requests.
    func testEndedAsyncQuestionPreservesNativeInputAndApproval() throws {
        var reducer = CodexInboxStateReducer()
        let requests: [[String: Any]] = [
            ["id": 42, "method": "item/tool/requestUserInput",
             "params": ["threadId": sessionID, "questions": [["question": "Choose an option"]]]],
            ["id": 43, "method": "item/commandExecution/requestApproval",
             "params": ["threadId": sessionID, "reason": "Approve this operation"]],
        ]
        let update = try reducer.accept(packet: snapshot(turns: [turn(status: "completed", items: [
            asyncQuestion(),
        ])], requests: requests), ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests?.map(\.id), ["request:42", "request:43"])
        XCTAssertEqual(update.pendingRequests?.map(\.kind), [.input, .approval])
    }

    /// Retiring an obsolete async question cannot remove native blocking approvals or current questions.
    func testSupersessionPreservesCurrentQuestionsAndApprovals() throws {
        var reducer = CodexInboxStateReducer()
        let approval: [String: Any] = ["id": 42, "method": "item/commandExecution/requestApproval",
                                      "params": ["threadId": sessionID, "reason": "Fixture approval"]]
        let update = try reducer.accept(packet: snapshot(turns: [
            turn(status: "completed", items: [asyncQuestion()]),
            turn(id: "later", status: "inProgress", time: 2, items: [asyncQuestion(id: "current")]),
        ], requests: [approval]), ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests?.map(\.id), ["request:42", "async:current:0"])
    }

    /// Historical completion and runtime idle must never create new completion alerts.
    func testInitialSnapshotAndIdleAreQuiet() throws {
        var reducer = CodexInboxStateReducer()
        let initial = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")]), ownerID: ownerID, session: session())
        XCTAssertEqual(initial.status, .completed)
        XCTAssertNil(initial.completionID)
        let idle = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertNil(idle.completionID)
    }

    /// A live completed turn alerts exactly once, independently of a preceding idle update.
    func testExplicitCompletedTransitionIsRequired() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true), ownerID: ownerID, session: session())
        let idle = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertNil(idle.completionID)
        let completed = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(completed.completionID, "turn-1")
        let unchanged = try reducer.accept(packet: patches(base: 3, next: 4, values: []), ownerID: ownerID, session: session())
        XCTAssertNil(unchanged.completionID)
    }

    /// Never applies a previous turn's read state to a fresh completion patch.
    func testReadStateRequiresFreshOwnerEvidence() throws {
        var reducer = CodexInboxStateReducer()
        var packet = snapshot(turns: [turn(status: "inProgress")], active: true)
        var params = packet["params"] as! [String: Any]
        var change = params["change"] as! [String: Any]
        var state = change["conversationState"] as! [String: Any]
        state["hasUnreadTurn"] = false
        change["conversationState"] = state; params["change"] = change; packet["params"] = params
        let initial = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
        XCTAssertEqual(initial.nativeHasUnreadTurn, false)
        let completion = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertNil(completion.nativeHasUnreadTurn)
        let read = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["hasUnreadTurn"], "value": false],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(read.nativeHasUnreadTurn, false)
    }

    /// A native read hint can require a same-revision owner snapshot because read changes omit patches.
    func testReadRefreshSnapshotAtSameRevisionRemovesUnreadWithoutReplayingCompletion() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], unread: false),
                               ownerID: ownerID, session: session())
        let completed = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ["op": "replace", "path": ["hasUnreadTurn"], "value": true],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(completed.completionID, "turn-1")
        XCTAssertEqual(completed.nativeHasUnreadTurn, true)

        let read = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], revision: 2, unread: false),
                                     ownerID: ownerID, session: session())
        XCTAssertEqual(reducer.revision, 2)
        XCTAssertEqual(read.status, .completed)
        XCTAssertEqual(read.nativeHasUnreadTurn, false)
        XCTAssertNil(read.completionID)
        let laterPatch = try reducer.accept(packet: patches(base: 2, next: 3, values: []),
                                           ownerID: ownerID, session: session())
        XCTAssertNil(laterPatch.nativeHasUnreadTurn)
        XCTAssertNil(laterPatch.completionID)
    }

    /// A read snapshot between completion and idle must consume that exact completed result.
    @MainActor
    func testReadSnapshotBeforeRuntimeIdleConsumesOnlyCompletedTurn() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        let inbox = AgentInboxStore(configuration: configuration)
        var reducer = CodexInboxStateReducer()
        inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true, unread: false),
                                       ownerID: ownerID, session: session()))
        inbox.apply(try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(reducer.readReconciliationTurnID, "turn-1")

        let read = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true,
                                                       revision: 2, unread: false), ownerID: ownerID, session: session())
        inbox.apply(read)
        XCTAssertEqual(read.status, .completed)
        XCTAssertEqual(read.nativeHasUnreadTurn, false)
        XCTAssertNil(reducer.readReconciliationTurnID)
        XCTAssertTrue(inbox.items.isEmpty)
        let idle = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(idle.status, .completed)
        XCTAssertNil(idle.nativeHasUnreadTurn)
        XCTAssertNil(idle.completionID)
        inbox.apply(idle)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    /// Periodic snapshots between completion and idle must not cancel an unread result's popup.
    @MainActor
    func testUnreadCompletionAlertSurvivesActiveReconciliationSnapshot() async throws {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0.03
        let inbox = AgentInboxStore(configuration: configuration)
        var popups = 0
        inbox.onCompletion = { _ in popups += 1 }
        var reducer = CodexInboxStateReducer()
        inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true, unread: false),
                                       ownerID: ownerID, session: session()))
        inbox.apply(try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ["op": "replace", "path": ["hasUnreadTurn"], "value": true],
        ]), ownerID: ownerID, session: session()))
        let refreshed = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true,
                                                            revision: 2, unread: true), ownerID: ownerID, session: session())
        XCTAssertEqual(refreshed.status, .completed)
        XCTAssertNil(refreshed.completionID)
        inbox.apply(refreshed)
        inbox.apply(try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session()))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(popups, 1)
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(inbox.items.first?.isUnread, true)
    }

    /// A preserved completion cannot hide a genuine new turn, resumed work, request or submission.
    func testConfirmedCompletionYieldsToNewWorkAndRequests() throws {
        let request: [String: Any] = ["id": 42, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": sessionID, "reason": "Approval needed"]]
        let cases: [(patch: [String: Any], status: AgentInboxStatus)] = [
            (["op": "add", "path": ["turns", 1], "value": turn(id: "turn-2", status: "inProgress", time: 2)], .running),
            (["op": "replace", "path": ["turns", 0, "status"], "value": "inProgress"], .running),
            (["op": "add", "path": ["requests", 0], "value": request], .waiting),
            (["op": "add", "path": ["unconfirmedTurnSubmissions"], "value": [["id": "next-submission"]]], .running),
        ]
        for example in cases {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true, unread: false),
                                   ownerID: ownerID, session: session())
            _ = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ]), ownerID: ownerID, session: session())
            let next = try reducer.accept(packet: patches(base: 2, next: 3, values: [example.patch]),
                                          ownerID: ownerID, session: session())
            XCTAssertEqual(next.status, example.status)
            XCTAssertNil(next.nativeHasUnreadTurn)
            XCTAssertNil(reducer.readReconciliationTurnID)
        }
    }

    /// Read evidence for a completed turn cannot consume another turn starting before native idle.
    func testPendingCompletedReadDoesNotTransferToNextTurn() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true, unread: false),
                               ownerID: ownerID, session: session())
        let running = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "add", "path": ["turns", 1], "value": turn(id: "turn-2", status: "inProgress", time: 2)],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(running.status, .running)
        XCTAssertNil(running.nativeHasUnreadTurn)
        XCTAssertNil(reducer.readReconciliationTurnID)
        let completed = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["turns", 1, "status"], "value": "completed"],
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(completed.completionID, "turn-2")
        XCTAssertNil(completed.nativeHasUnreadTurn)
        XCTAssertEqual(reducer.readReconciliationTurnID, "turn-2")
    }

    /// Unread, missing, malformed and recovered native states invalidate an earlier read receipt.
    func testUncertainSnapshotsAndRequestsDoNotReuseCompletedRead() throws {
        for unread in [nil, true as Any?, "false" as Any?] {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true, unread: false),
                                   ownerID: ownerID, session: session())
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true,
                                                   revision: 2, unread: unread), ownerID: ownerID, session: session())
            XCTAssertEqual(reducer.readReconciliationTurnID, "turn-1")
            let idle = try reducer.accept(packet: patches(base: 2, next: 3, values: [
                ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
            ]), ownerID: ownerID, session: session())
            XCTAssertNil(idle.nativeHasUnreadTurn)
        }
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true, unread: false),
                               ownerID: ownerID, session: session())
        reducer.invalidateRevision()
        let recovered = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], revision: 2),
                                            ownerID: ownerID, session: session())
        XCTAssertNil(recovered.nativeHasUnreadTurn)
        XCTAssertEqual(reducer.readReconciliationTurnID, "turn-1")
        let request: [String: Any] = ["id": 42, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": sessionID, "reason": "Approval needed"]]
        let waiting = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], requests: [request],
                                                          active: true, revision: 3, unread: false),
                                         ownerID: ownerID, session: session())
        XCTAssertEqual(waiting.pendingRequests?.count, 1)
        XCTAssertNil(reducer.readReconciliationTurnID)

        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], active: true,
                                               revision: 4, unread: false), ownerID: ownerID, session: session())
        let removedReadField = try reducer.accept(packet: patches(base: 4, next: 5, values: [
            ["op": "remove", "path": ["hasUnreadTurn"]],
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertNil(removedReadField.nativeHasUnreadTurn)
        XCTAssertEqual(reducer.readReconciliationTurnID, "turn-1")
    }

    func testReceiptBurstsCannotTriggerDiscoveryOrConsumeDeferredCatalogChanges() {
        let changes = CodexInboxInvalidations()
        for _ in 0..<100 { changes.invalidateReceipts() }
        let receipts = changes.take(allowDiscovery: true)
        XCTAssertTrue(receipts.receipts)
        XCTAssertFalse(receipts.discovery)
        XCTAssertFalse(changes.take(allowDiscovery: true).receipts)

        changes.invalidateDiscovery()
        changes.invalidateDiscovery()
        changes.invalidateReceipts()
        let deferred = changes.take(allowDiscovery: false)
        XCTAssertFalse(deferred.discovery)
        XCTAssertTrue(deferred.receipts)
        XCTAssertTrue(changes.take(allowDiscovery: true).discovery)
        XCTAssertFalse(changes.take(allowDiscovery: true).discovery)
    }

    func testSharedSessionCatalogAndActiveTurnsCoalesceIndependently() {
        let signals = CodexInboxInvalidations()
        let old = session()
        let recent = AgentSessionDescriptor(sessionID: UUID().uuidString, application: .codex, title: "Recent",
            workspacePath: nil, updatedAt: 3, matchTexts: [], openCapability: .codexDeepLink)
        signals.publishSessions([old])
        let first = signals.sessionSnapshot()
        signals.publishSessions([recent, old])
        signals.activeTurnsChanged([old])
        let turn = signals.take(allowDiscovery: false)
        XCTAssertFalse(turn.discovery)
        XCTAssertEqual(turn.active, [old])
        XCTAssertEqual(first, [old])
        XCTAssertEqual(signals.sessionSnapshot(), [recent, old])
        let reload = signals.take(allowDiscovery: true)
        XCTAssertTrue(reload.discovery)
        XCTAssertEqual(reload.active, [old])
        XCTAssertNil(signals.take(allowDiscovery: true).active)
        signals.activeTurnsChanged([])
        let ended = signals.take(allowDiscovery: true)
        XCTAssertFalse(ended.discovery)
        XCTAssertEqual(ended.active, [])
    }

    func testResumedOlderThreadTakesPriorityAndDoesNotReprobeSubscribedOwners() {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumSessions = 2
        var discovery = CodexInboxOwnerDiscovery(configuration: configuration)
        let old = session()
        let recent = AgentSessionDescriptor(sessionID: UUID().uuidString, application: .codex, title: "Recent",
            workspacePath: nil, updatedAt: 3, matchTexts: [], openCapability: .codexDeepLink)
        let second = AgentSessionDescriptor(sessionID: UUID().uuidString, application: .codex, title: "Second",
            workspacePath: nil, updatedAt: 2, matchTexts: [], openCapability: .codexDeepLink)
        let catalog = [old, second, recent]
        var reconnect = CodexInboxOwnerDiscovery(configuration: configuration)
        reconnect.replaceSessions(catalog, active: [old])
        XCTAssertEqual(reconnect.requests(now: 0).map { $0.sessionID }, [old.sessionID, recent.sessionID])
        discovery.replaceSessions(catalog)
        let initial = discovery.requests(now: 0)
        XCTAssertEqual(initial.map { $0.sessionID }, [recent.sessionID, second.sessionID])
        for probe in initial { XCTAssertNotNil(discovery.resolve(probe.requestID)) }

        // A turn change alone must promote the older thread, even with stale timestamps.
        discovery.replaceSessions(nil, active: [old, recent])
        let promoted = discovery.requests(now: 10)
        XCTAssertEqual(Set(discovery.sessions.keys), [old.sessionID, recent.sessionID])
        XCTAssertEqual(promoted.map { $0.sessionID }, [recent.sessionID, old.sessionID])
        for probe in promoted { XCTAssertNotNil(discovery.resolve(probe.requestID)) }
        let verified = [old.sessionID: ownerID, recent.sessionID: ownerID]
        discovery.replaceSessions(nil, active: [old], owners: verified)
        discovery.replaceSessions(catalog, active: [old], owners: verified)
        XCTAssertTrue(discovery.requests(now: 100).isEmpty)
        discovery.replaceSessions(nil, active: [], owners: verified)
        XCTAssertEqual(discovery.requests(now: 101).map { $0.sessionID }, [second.sessionID])
        XCTAssertNil(discovery.sessions[old.sessionID])
    }

    func testOwnerDiscoveryOnlyProbesChangedOrExplicitlySignalledSessions() throws {
        var discovery = CodexInboxOwnerDiscovery(configuration: .init())
        let original = session()
        let other = AgentSessionDescriptor(sessionID: UUID().uuidString, application: .codex, title: "Second",
            workspacePath: nil, updatedAt: 2, matchTexts: [], openCapability: .codexDeepLink)
        discovery.replaceSessions([original, other])
        let initial = discovery.requests(now: 0)
        XCTAssertEqual(initial.map { $0.sessionID }, [other.sessionID, sessionID])
        for request in initial { XCTAssertNotNil(discovery.resolve(request.requestID)) }
        discovery.replaceSessions([other, original])
        XCTAssertTrue(discovery.requests(now: 600).isEmpty)

        let renamed = AgentSessionDescriptor(sessionID: sessionID, application: .codex, title: "New title",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
        discovery.replaceSessions([renamed, other])
        let changed = discovery.requests(now: 601)
        XCTAssertEqual(changed.map { $0.sessionID }, [sessionID])
        let probe = try XCTUnwrap(changed.first)
        discovery.retry(sessionID, after: 604)
        XCTAssertNil(discovery.resolve(probe.requestID))
        for _ in 0..<100 { discovery.request(sessionID) }
        XCTAssertTrue(discovery.requests(now: 603).isEmpty)
        let transfer = discovery.requests(now: 604)
        XCTAssertEqual(transfer.map { $0.sessionID }, [sessionID])
        discovery.replaceSessions([other])
        XCTAssertNil(discovery.resolve(try XCTUnwrap(transfer.first).requestID))
        discovery.request(sessionID)
        XCTAssertTrue(discovery.requests(now: 900).isEmpty)
    }

    func testTimedOutDiscoveryRetriesOnlyThatSessionAndEventuallyStops() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumSubscriptionAttempts = 2
        configuration.ioTimeoutSeconds = 3
        configuration.reconnectDelaySeconds = 1
        var discovery = CodexInboxOwnerDiscovery(configuration: configuration)
        discovery.replaceSessions([session()])
        let first = try XCTUnwrap(discovery.requests(now: 0).first)
        XCTAssertTrue(discovery.requests(now: 3).isEmpty)
        XCTAssertNil(discovery.resolve(first.requestID))
        XCTAssertEqual(discovery.requests(now: 4).count, 1)
        XCTAssertTrue(discovery.requests(now: 7).isEmpty)
        XCTAssertTrue(discovery.requests(now: 600).isEmpty)
        discovery.request(sessionID)
        XCTAssertEqual(discovery.requests(now: 601).count, 1)
    }

    /// One event drains a bounded pass, skips in-flight work and stops without another event.
    func testReadReconciliationCadenceCapacityAndFairness() {
        var configuration = AgentNotificationConfiguration()
        configuration.codexReadReconcileIntervalSeconds = 2
        configuration.maximumCodexReadRefreshes = 2
        var schedule = CodexReadReconciliationSchedule(configuration: configuration)
        let candidates: Set<String> = ["a", "b", "c", "d"]
        XCTAssertFalse(schedule.isDue(now: 0))
        for _ in 0..<100 { schedule.invalidate() }
        XCTAssertEqual(schedule.dueSessionIDs(candidates: candidates, inFlight: ["b"], now: 0), ["a"])
        XCTAssertTrue(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 1).isEmpty)
        XCTAssertTrue(schedule.dueSessionIDs(candidates: candidates, inFlight: ["a", "b"], now: 2).isEmpty)
        XCTAssertEqual(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 4), ["b", "c"])
        XCTAssertEqual(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 6), ["d"])
        XCTAssertTrue(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 600).isEmpty)
        schedule.invalidate()
        XCTAssertEqual(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 601), ["a", "b"])
        schedule.invalidate()
        XCTAssertTrue(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 602).isEmpty)
        XCTAssertEqual(schedule.dueSessionIDs(candidates: candidates, inFlight: [], now: 603), ["c", "d"])
        XCTAssertTrue(schedule.dueSessionIDs(candidates: [], inFlight: [], now: 605).isEmpty)
        XCTAssertFalse(schedule.isDue(now: 607))
    }

    /// Unknown and wrongly typed read fields retain the completion instead of silently marking it read.
    func testMalformedAndMissingNativeReadStateIsUnknown() throws {
        for unread in [0 as Any, 1 as Any, "false" as Any, NSNull()] {
            var reducer = CodexInboxStateReducer()
            let update = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], unread: unread),
                                            ownerID: ownerID, session: session())
            XCTAssertNil(update.nativeHasUnreadTurn)
            let malformedPatch = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": ["hasUnreadTurn"], "value": unread],
            ]), ownerID: ownerID, session: session())
            XCTAssertNil(malformedPatch.nativeHasUnreadTurn)
        }
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], unread: false),
                               ownerID: ownerID, session: session())
        let removed = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "remove", "path": ["hasUnreadTurn"]],
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(removed.completionID, "turn-1")
        XCTAssertNil(removed.nativeHasUnreadTurn)
    }

    /// Refreshes both native read transitions, excluding remote and malformed events.
    func testReadRefreshHintValidation() {
        let params: [String: Any] = ["hostId": "local", "conversationId": sessionID, "hasUnreadTurn": false]
        let packet: [String: Any] = ["type": "broadcast", "method": "thread-read-state-changed", "version": 3, "params": params]
        XCTAssertEqual(CodexInboxStateReducer.readStateRefreshSessionID(packet: packet), sessionID)
        var unreadPacket = packet
        var unreadParams = params; unreadParams["hasUnreadTurn"] = true; unreadPacket["params"] = unreadParams
        XCTAssertEqual(CodexInboxStateReducer.readStateRefreshSessionID(packet: unreadPacket), sessionID)
        for (key, value) in [("hostId", "remote" as Any), ("conversationId", "invalid" as Any),
                             ("hasUnreadTurn", 0 as Any)] {
            var bad = packet
            var changed = params; changed[key] = value; bad["params"] = changed
            XCTAssertNil(CodexInboxStateReducer.readStateRefreshSessionID(packet: bad))
        }
        for (key, value) in [("type", "request" as Any), ("method", "unrelated" as Any), ("version", true as Any)] {
            var bad = packet; bad[key] = value
            XCTAssertNil(CodexInboxStateReducer.readStateRefreshSessionID(packet: bad))
        }
        for key in ["hostId", "conversationId", "hasUnreadTurn"] {
            var bad = packet
            var changed = params; changed.removeValue(forKey: key); bad["params"] = changed
            XCTAssertNil(CodexInboxStateReducer.readStateRefreshSessionID(packet: bad))
        }
    }

    /// The turn-completed event can precede native idle without losing or duplicating its popup receipt.
    func testCompletedThenIdleInSeparateFrames() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")], active: true), ownerID: ownerID, session: session())
        let completed = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.completionID, "turn-1")
        let idle = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "replace", "path": ["threadRuntimeStatus"], "value": ["type": "idle"]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(idle.status, .completed)
        XCTAssertNil(idle.completionID)
    }

    /// Errors and user interruptions do not become successful completions.
    func testFailureAndInterruptionNeverAlert() throws {
        for terminal in ["failed", "interrupted"] {
            var reducer = CodexInboxStateReducer()
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")]), ownerID: ownerID, session: session())
            let update = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": ["turns", 0, "status"], "value": terminal],
            ]), ownerID: ownerID, session: session())
            XCTAssertNil(update.completionID)
            XCTAssertEqual(update.status.rawValue, terminal)
        }
    }

    /// Ending the latest turn retires its async card while retaining the completion notification.
    func testLatestAsyncQuestionRetiresOnCompletion() throws {
        var reducer = CodexInboxStateReducer()
        let question: [String: Any] = ["type": "agentMessage", "id": "question-1", "text": "Which language?",
                                       "delivery": "async", "phase": "final_answer",
                                       "questions": [["title": "Language", "options": ["中文", "English"]]]]
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [question])]), ownerID: ownerID, session: session())
        let completed = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.pendingRequests, [])
        XCTAssertEqual(completed.completionID, "turn-1")
        let nextTurn = turn(id: "turn-2", status: "inProgress", time: 2, items: [])
        let assistantOnly = try reducer.accept(packet: patches(base: 2, next: 3, values: [
            ["op": "add", "path": ["turns", 1], "value": nextTurn],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(assistantOnly.pendingRequests, [])
        let replied = try reducer.accept(packet: patches(base: 3, next: 4, values: [
            ["op": "add", "path": ["turns", 1, "items", 0], "value": ["type": "userMessage", "id": "reply", "content": []]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(replied.pendingRequests, [])
    }

    /// Card submission can update an existing steering item without adding a userMessage.
    func testAcceptedSteeringReplyClearsTheQuestion() throws {
        var reducer = CodexInboxStateReducer()
        let reply = try questionReply(sourceID: "question-1", indexes: [0])
        let pending = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            asyncQuestion(), ["type": "steeringUserMessage", "id": "reply", "status": "pending", "input": reply],
        ])], active: true), ownerID: ownerID, session: session())
        XCTAssertEqual(pending.pendingRequests?.count, 1)
        let accepted = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "items", 1, "status"], "value": "accepted"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(accepted.pendingRequests, [])
        XCTAssertEqual(accepted.status, .running)
    }

    /// Partial card answers remove only the matching question, not its unanswered siblings.
    func testPartialCardReplyKeepsUnansweredQuestions() throws {
        var reducer = CodexInboxStateReducer()
        let reply = try questionReply(sourceID: "question-1", indexes: [0])
        let update = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            asyncQuestion(count: 2), ["type": "userMessage", "id": "reply", "content": reply],
        ])]), ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests?.map(\.id), ["async:question-1:1"])
    }

    /// A full snapshot already containing an accepted reply must not resurrect an answered card.
    func testSnapshotWithAcceptedReplyHasNoOutstandingQuestion() throws {
        var reducer = CodexInboxStateReducer()
        let update = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            asyncQuestion(), ["type": "steeringUserMessage", "id": "reply", "status": "accepted",
                              "input": try questionReply(sourceID: "question-1", indexes: [0])],
        ])]), ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests, [])
    }

    /// Pagination can expose the answer before its source card; both orders survive reconnects.
    func testAnswerReceiptSurvivesPartialHistoryAndRevisionInvalidation() throws {
        for includesQuestion in [false, true] {
            var reducer = CodexInboxStateReducer()
            var items: [[String: Any]] = includesQuestion ? [asyncQuestion()] : []
            items.append(["type": "steeringUserMessage", "id": "reply", "status": "accepted",
                          "input": try questionReply(sourceID: "question-1", indexes: [0])])
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: items)]),
                                   ownerID: ownerID, session: session())
            reducer.invalidateRevision()
            let recovered = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion()])]),
                                                ownerID: ownerID, session: session())
            XCTAssertEqual(recovered.pendingRequests, [])
        }
    }

    /// Invalid IDs cannot consume the bounded receipt cache and resurrect a real answered card.
    func testInvalidReplyIdentitiesCannotEvictAcceptedReceipt() throws {
        let oversized = String(repeating: "x", count: AgentSessionMetadataValidation.maximumIdentifierCharacters + 1)
        let invalidIDs: [Any] = ["question-1", ["other", "question-1", 0],
                                ["request_user_input_async", "", 0], ["request_user_input_async", oversized, 0],
                                ["request_user_input_async", "question-1", -1],
                                ["request_user_input_async", "question-1", true],
                                ["request_user_input_async", "question-1", 0.5]]
        for invalid in invalidIDs {
            var configuration = AgentNotificationConfiguration()
            configuration.maximumCompletionReceipts = 1
            var reducer = CodexInboxStateReducer(configuration: configuration)
            let identity: String
            if let value = invalid as? String { identity = value }
            else { identity = String(decoding: try JSONSerialization.data(withJSONObject: invalid), as: UTF8.self) }
            let body = try JSONSerialization.data(withJSONObject: ["questionItemId": identity, "question": "Q", "answer": "A"])
            let invalidText = "<send_user_message_question_reply>" + String(decoding: body, as: UTF8.self)
                + "</send_user_message_question_reply>"
            _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
                ["type": "userMessage", "id": "valid", "content": try questionReply(sourceID: "question-1", indexes: [0])],
                ["type": "userMessage", "id": "invalid", "content": [["type": "text", "text": invalidText]]],
            ])]), ownerID: ownerID, session: session())
            reducer.invalidateRevision()
            let recovered = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion()])]),
                                                ownerID: ownerID, session: session())
            XCTAssertEqual(recovered.pendingRequests, [])
        }
    }

    /// Replaying old history must not push the newest answer out of a full receipt cache.
    func testHistoryReplayKeepsMostRecentAcceptedReceipt() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumCompletionReceipts = 1
        var reducer = CodexInboxStateReducer(configuration: configuration)
        let items: [[String: Any]] = [
            asyncQuestion(id: "older"),
            ["type": "userMessage", "id": "first", "content": try questionReply(sourceID: "older", indexes: [0])],
            asyncQuestion(id: "newer"),
            ["type": "userMessage", "id": "second", "content": try questionReply(sourceID: "newer", indexes: [0])],
        ]
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: items)]),
                               ownerID: ownerID, session: session())
        _ = try reducer.accept(packet: patches(base: 1, next: 2, values: []), ownerID: ownerID, session: session())
        reducer.invalidateRevision()
        let recovered = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion(id: "newer")])]),
                                            ownerID: ownerID, session: session())
        XCTAssertEqual(recovered.pendingRequests, [])
    }

    /// Pending or failed submissions are not accepted answers even when their text is valid.
    func testUnacceptedSteeringDoesNotClearQuestions() throws {
        for status in [nil, "pending", "failed"] as [String?] {
            var reducer = CodexInboxStateReducer()
            var reply: [String: Any] = ["type": "steeringUserMessage", "id": "reply",
                                       "input": try questionReply(sourceID: "question-1", indexes: [0])]
            if let status { reply["status"] = status }
            let update = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [asyncQuestion(), reply])]),
                                            ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests?.count, 1)
        }
    }

    /// Only the native single-text envelope and exact question identity can resolve a card.
    func testMalformedOrUnrelatedRepliesDoNotClearQuestions() throws {
        let valid = try questionReply(sourceID: "question-1", indexes: [0])
        let validText = valid[0]["text"] as! String
        let rejected: [[[String: Any]]] = [
            valid + [["type": "text", "text": "extra"]],
            [["type": "image", "text": validText]],
            [["type": "text", "text": "prefix " + validText]],
            [["type": "text", "text": validText + " suffix"]],
            [["type": "text", "text": validText.replacingOccurrences(of: "\"answer\":\"A\"", with: "\"answer\":null")]],
            [["type": "text", "text": validText.replacingOccurrences(of: "\"answer\":\"A\"", with: "\"other\":\"A\"")]],
            [["type": "text", "text": "<send_user_message_question_reply>[]</send_user_message_question_reply>"]],
            [["type": "text", "text": "<send_user_message_question_reply>{</send_user_message_question_reply>"]],
            try questionReply(sourceID: "other-card", indexes: [0]),
            try questionReply(sourceID: "question-1", indexes: [1]),
            [["type": "text", "text": "<send_user_message_question_reply>{\"questionItemId\":\"question-1\",\"question\":\"Q\",\"answer\":\"A\"}</send_user_message_question_reply>"]],
        ]
        for content in rejected {
            var reducer = CodexInboxStateReducer()
            let update = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
                asyncQuestion(), ["type": "userMessage", "id": "reply", "content": content],
            ])]), ownerID: ownerID, session: session())
            XCTAssertEqual(update.pendingRequests?.count, 1)
        }
    }

    /// The native parser also permits a single reply object, empty strings and outer whitespace.
    func testSingleReplyObjectMatchesNativeParser() throws {
        var reducer = CodexInboxStateReducer()
        let identity = try JSONSerialization.data(withJSONObject: ["request_user_input_async", "question-1", 0])
        let object = try JSONSerialization.data(withJSONObject: [
            "questionItemId": String(decoding: identity, as: UTF8.self), "question": "", "answer": "",
        ])
        let text = " \n<send_user_message_question_reply>" + String(decoding: object, as: UTF8.self)
            + "</send_user_message_question_reply>\n "
        let update = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            ["type": "userMessage", "id": "reply", "content": [["type": "text", "text": text]]], asyncQuestion(),
        ])]), ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests, [])
    }

    /// Completing one card must clear inbox attention only when no other input or approval remains.
    @MainActor
    func testAcceptedAnswersReconcileInboxWithoutClearingOtherRequests() throws {
        let inbox = AgentInboxStore()
        var reducer = CodexInboxStateReducer()
        let approval: [String: Any] = ["id": 42, "method": "item/commandExecution/requestApproval",
                                      "params": ["threadId": sessionID, "reason": "Fixture approval"]]
        inbox.apply(try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            asyncQuestion(count: 2), asyncQuestion(id: "other-card"),
        ])], requests: [approval], active: true), ownerID: ownerID, session: session()))
        let opened = try XCTUnwrap(inbox.items.first)
        inbox.acknowledgeOpened(opened)
        XCTAssertEqual(inbox.items.first?.pendingRequests.count, 4)
        for index in 0..<2 {
            let reply: [String: Any] = ["type": "steeringUserMessage", "id": "reply-\(index)", "status": "accepted",
                                       "input": try questionReply(sourceID: "question-1", indexes: [index])]
            inbox.apply(try reducer.accept(packet: patches(base: index + 1, next: index + 2, values: [
                ["op": "add", "path": ["turns", 0, "items", index + 2], "value": reply],
            ]), ownerID: ownerID, session: session()))
            XCTAssertEqual(inbox.items.first?.pendingRequests.count, 3 - index)
            XCTAssertTrue(inbox.items.first?.needsAttention == true)
        }
        let reply = try questionReply(sourceID: "other-card", indexes: [0])
        inbox.apply(try reducer.accept(packet: patches(base: 3, next: 4, values: [
            ["op": "replace", "path": ["requests"], "value": []],
            ["op": "add", "path": ["turns", 0, "items", 4], "value": ["type": "userMessage", "id": "last", "content": reply]],
        ]), ownerID: ownerID, session: session()))
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.pendingRequests, [])
        XCTAssertFalse(inbox.items.first?.needsAttention ?? true)
    }

    /// Blocking request removal is authoritative; no tool execution details enter the visible preview.
    func testBlockingApprovalIsSeparateFromVisibleDialogue() throws {
        var reducer = CodexInboxStateReducer()
        let request: [String: Any] = ["id": 370, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": sessionID, "reason": "Approval needed", "command": "SECRET TOOL PAYLOAD"]]
        let response: [String: Any] = ["type": "agentMessage", "id": "answer", "text": "Visible answer", "phase": "final_answer"]
        let tool: [String: Any] = ["type": "commandExecution", "id": "tool", "aggregatedOutput": "SECRET TOOL OUTPUT"]
        let first = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [response, tool])], requests: [request]), ownerID: ownerID, session: session())
        XCTAssertEqual(first.pendingRequests?.first?.kind, .approval)
        XCTAssertEqual(first.pendingRequests?.first?.text, "Approval needed")
        XCTAssertEqual(first.preview, "Visible answer")
        let removed = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "remove", "path": ["requests", 0]],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(removed.pendingRequests, [])
    }

    /// Wrong owner, host, session, and malformed version metadata do not commit any state.
    func testSenderIdentityAndSchemaAreRequired() throws {
        var reducer = CodexInboxStateReducer()
        let valid = snapshot(turns: [turn(status: "inProgress")])
        _ = try reducer.accept(packet: valid, ownerID: ownerID, session: session())
        for field in ["owner", "host", "session", "version"] {
            var packet = snapshot(turns: [turn(status: "completed")], revision: 2)
            if field == "owner" { packet["sourceClientId"] = "wrong-owner" }
            if field == "version" { packet["version"] = -1 }
            if field == "host" || field == "session" {
                var params = packet["params"] as! [String: Any]
                params[field == "host" ? "hostId" : "conversationId"] = "wrong"
                packet["params"] = params
            }
            XCTAssertThrowsError(try reducer.accept(packet: packet, ownerID: ownerID, session: session()))
            XCTAssertEqual(reducer.revision, 1)
        }
    }

    /// Gaps cannot fabricate completion, and the recovery snapshot remains quiet.
    func testRevisionGapAndRecoverySnapshot() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")]), ownerID: ownerID, session: session())
        XCTAssertThrowsError(try reducer.accept(packet: patches(base: 2, next: 3, values: []), ownerID: ownerID, session: session())) {
            XCTAssertEqual($0 as? CodexInboxError, .revisionGap)
        }
        reducer.invalidateRevision()
        let recovered = try reducer.accept(packet: snapshot(turns: [turn(status: "completed")], revision: 3), ownerID: ownerID, session: session())
        XCTAssertNil(recovered.completionID)
        XCTAssertThrowsError(try reducer.accept(packet: snapshot(turns: [], revision: 2), ownerID: ownerID, session: session()))
    }

    /// A malformed late patch must not retain successful earlier patches from the same transaction.
    func testPatchSetIsAtomicAndArrayBoundsAreStrict() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress")]), ownerID: ownerID, session: session())
        XCTAssertThrowsError(try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
            ["op": "remove", "path": ["turns", 5]],
        ]), ownerID: ownerID, session: session()))
        XCTAssertEqual(reducer.revision, 1)
        XCTAssertEqual((reducer.state?["turns"] as? [[String: Any]])?.first?["status"] as? String, "inProgress")
        let json = try JSONSerialization.jsonObject(with: Data("{\"path\":[\"turns\",0,\"status\"]}".utf8)) as! [String: Any]
        let result = try CodexInboxStateReducer.patch(["turns": [["status": "inProgress"]]],
                                                      path: ArraySlice(json["path"] as! [Any]), operation: "replace", value: "completed")
        XCTAssertEqual(((result as? [String: Any])?["turns"] as? [[String: Any]])?.first?["status"] as? String, "completed")
        XCTAssertThrowsError(try CodexInboxStateReducer.patch(["x"], path: ArraySlice([true] as [Any]), operation: "remove", value: nil))
    }

    /// Native paginated history is supported even when the legacy turns array is empty.
    func testTurnHistoryAndPreviewBounds() throws {
        var config = AgentNotificationConfiguration()
        config.maximumPreviewCharacters = 8
        var reducer = CodexInboxStateReducer(configuration: config)
        var packet = snapshot(turns: [])
        var params = packet["params"] as! [String: Any]
        var change = params["change"] as! [String: Any]
        var state = change["conversationState"] as! [String: Any]
        state["turnHistory"] = ["history": ["entitiesByKey": ["tail:0:fixture": turn(status: "completed", items: [
            ["type": "agentMessage", "id": "a", "text": "123456789abcdef", "phase": "final_answer"],
        ])]]]
        change["conversationState"] = state; params["change"] = change; packet["params"] = params
        let update = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
        XCTAssertEqual(update.status, .completed)
        XCTAssertEqual(update.preview, "12345678")
        XCTAssertNil(update.completionID)
    }

    /// Fragmented headers and coalesced frames preserve boundaries without premature JSON parsing.
    func testFrameDecoderHandlesFragmentationAndCoalescing() throws {
        let first = Data("{\"id\":1}".utf8), second = Data("{\"id\":2}".utf8)
        var buffer = Data([UInt8(first.count), 0])
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024))
        buffer.append(contentsOf: [0, 0]); buffer.append(first.prefix(2))
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024))
        buffer.append(first.dropFirst(2)); buffer.append(contentsOf: [UInt8(second.count), 0, 0, 0]); buffer.append(second)
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024)?["id"] as? Int, 1)
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024)?["id"] as? Int, 2)
        XCTAssertTrue(buffer.isEmpty)
        var oversized = Data([1, 4, 0, 0])
        XCTAssertThrowsError(try CodexInboxSocket.decodeFrame(from: &oversized, maximumBytes: 1_024))
        XCTAssertEqual(oversized.count, 4)
    }

    /// A state exceeding its configured memory budget is rejected before it can replace known state.
    func testOversizedSnapshotDoesNotCommit() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumCodexStateBytes = 512
        var reducer = CodexInboxStateReducer(configuration: configuration)
        _ = try reducer.accept(packet: snapshot(turns: []), ownerID: ownerID, session: session())
        let oversized = snapshot(turns: [turn(status: "completed", items: [
            ["type": "agentMessage", "id": "large", "text": String(repeating: "x", count: 1_024)],
        ])], revision: 2)
        XCTAssertThrowsError(try reducer.accept(packet: oversized, ownerID: ownerID, session: session())) {
            XCTAssertEqual($0 as? CodexInboxError, .capacityExceeded)
        }
        XCTAssertEqual(reducer.revision, 1)
    }

    /// A native image-bearing history must fit the configured frame budget without changing the total budget.
    func testNativeImageHistoryFitsFrameBudget() throws {
        let configuration = try AgentNotificationConfiguration.bundled()
        XCTAssertGreaterThanOrEqual(configuration.maximumFrameBytes, 29_325_010)
        XCTAssertEqual(configuration.maximumCodexStateBytes, 67_108_864)
    }

    /// Notification state keeps turn identity and visible progress but never retains generated image bytes.
    func testGeneratedImagesDoNotConsumeNotificationStateBudget() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumCodexStateBytes = 2_048
        var reducer = CodexInboxStateReducer(configuration: configuration)
        let image: [String: Any] = ["type": "imageGeneration", "id": "image-1", "status": "inProgress",
                                    "result": String(repeating: "base64", count: 8_192)]
        let initial = snapshot(turns: [turn(status: "inProgress", items: [image,
            ["type": "agentMessage", "id": "visible", "text": "Working"]])], active: true)
        let first = try reducer.accept(packet: initial, ownerID: ownerID, session: session())
        XCTAssertEqual(first.status, .running)
        XCTAssertEqual(first.preview, "Working")
        XCTAssertLessThan(reducer.estimatedBytes, 2_048)
        let progress = envelope(["type": "patches", "baseRevision": 1, "revision": 2, "patches": [
            ["op": "replace", "path": ["turns", 0, "items", 0, "result"],
             "value": String(repeating: "new-image", count: 8_192)],
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]])
        let completed = try reducer.accept(packet: progress, ownerID: ownerID, session: session())
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.completionID, "turn-1")
        XCTAssertLessThan(reducer.estimatedBytes, 2_048)
    }

    /// Removing an image item must preserve array indices for a subsequent visible question.
    func testGeneratedImageRemovalPreservesFollowingQuestionPatch() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.maximumCodexStateBytes = 2_048
        var reducer = CodexInboxStateReducer(configuration: configuration)
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            ["type": "imageGeneration", "id": "image-1", "result": String(repeating: "x", count: 8_192)],
            ["type": "agentMessage", "id": "visible", "text": "Working"],
        ])], active: true), ownerID: ownerID, session: session())
        let packet = envelope(["type": "patches", "baseRevision": 1, "revision": 2, "patches": [
            ["op": "remove", "path": ["turns", 0, "items", 0]],
            ["op": "add", "path": ["turns", 0, "items", 1], "value": asyncQuestion()],
        ]])
        let update = try reducer.accept(packet: packet, ownerID: ownerID, session: session())
        XCTAssertEqual(update.pendingRequests?.map(\.id), ["async:question-1:0"])
        XCTAssertEqual(update.preview, "Choose options")
    }

    /// Canonical history and whole-subtree replacements apply the same image minimization as live turns.
    func testCanonicalImageSubtreeReplacementsStayWithinBudget() throws {
        let image: [String: Any] = ["type": "imageGeneration", "id": "image", "result": String(repeating: "x", count: 8_192)]
        let imageTurn = turn(status: "inProgress", items: [image])
        let base: [Any] = ["turnHistory", "history", "entitiesByKey", "turn-1"]
        for (path, replacement) in [(base, imageTurn as Any), (base + ["items"], [image] as Any),
                                    (base + ["items", 0], image as Any)] {
            var configuration = AgentNotificationConfiguration()
            configuration.maximumCodexStateBytes = 2_048
            var reducer = CodexInboxStateReducer(configuration: configuration)
            _ = try reducer.accept(packet: overlappingSnapshot(live: turn(status: "inProgress"), canonical: imageTurn),
                                   ownerID: ownerID, session: session())
            let update = try reducer.accept(packet: patches(base: 1, next: 2, values: [
                ["op": "replace", "path": path, "value": replacement],
                ["op": "add", "path": base + ["items", 1], "value": asyncQuestion()],
            ]), ownerID: ownerID, session: session())
            XCTAssertEqual(update.status, .running)
            XCTAssertEqual(update.pendingRequests?.count, 1)
            XCTAssertLessThan(reducer.estimatedBytes, 2_048)
        }
    }

    /// An opaque nested image update cannot disrupt a later completion in the same patch batch.
    func testNestedImageResultPatchStillAdvancesCompletion() throws {
        var reducer = CodexInboxStateReducer()
        _ = try reducer.accept(packet: snapshot(turns: [turn(status: "inProgress", items: [
            ["type": "imageGeneration", "id": "image", "result": ["data": "opaque"]],
        ])], active: true), ownerID: ownerID, session: session())
        let update = try reducer.accept(packet: patches(base: 1, next: 2, values: [
            ["op": "replace", "path": ["turns", 0, "items", 0, "result", "data"], "value": "ignored"],
            ["op": "replace", "path": ["turns", 0, "status"], "value": "completed"],
        ]), ownerID: ownerID, session: session())
        XCTAssertEqual(reducer.revision, 2)
        XCTAssertEqual(update.status, .completed)
        XCTAssertEqual(update.completionID, "turn-1")
    }

    /// An oversized fragmented frame cannot disconnect or consume the following healthy session's packet.
    func testOversizedFrameDrainsAcrossReadsAndPreservesHealthyFrame() throws {
        var buffer = Data([0, 8, 0, 0])
        var remaining = 0
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                     discardRemainingBytes: &remaining))
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(remaining, 2_048)
        buffer.append(Data(repeating: 120, count: 1_024))
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                     discardRemainingBytes: &remaining))
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(remaining, 1_024)
        let healthy = Data("{\"id\":1}".utf8)
        buffer.append(Data(repeating: 120, count: 1_024))
        buffer.append(contentsOf: [UInt8(healthy.count), 0, 0, 0])
        buffer.append(healthy)
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                      discardRemainingBytes: &remaining)?["id"] as? Int, 1)
        XCTAssertEqual(remaining, 0)
        XCTAssertTrue(buffer.isEmpty)
    }

    /// Consecutive rejected payloads are drained without allocating their declared lengths.
    func testOversizedFramesPreservePartialFollowingHeader() throws {
        var buffer = Data([1, 4, 0, 0]) + Data(repeating: 120, count: 1_025)
        buffer.append(contentsOf: [2, 4, 0, 0])
        buffer.append(Data(repeating: 120, count: 1_026))
        buffer.append(contentsOf: [8, 0])
        var remaining = 0
        XCTAssertNil(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                     discardRemainingBytes: &remaining))
        XCTAssertEqual(buffer, Data([8, 0]))
        XCTAssertEqual(remaining, 0)
        buffer.append(contentsOf: [0, 0])
        buffer.append(Data("{\"id\":2}".utf8))
        XCTAssertEqual(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                      discardRemainingBytes: &remaining)?["id"] as? Int, 2)
        buffer = Data([0, 0, 0, 0])
        XCTAssertThrowsError(try CodexInboxSocket.decodeFrame(from: &buffer, maximumBytes: 1_024,
                                                             discardRemainingBytes: &remaining))
    }

    /// Replays an explicitly supplied private trace without checking dialogue into the repository.
    func testOptInRecordedDesktopTrace() throws {
        guard let tracePath = ProcessInfo.processInfo.environment["MYTYPE_CODEX_TRACE_PATH"] else {
            throw XCTSkip("Private recorded trace requires an explicit path")
        }
        let rows = try String(contentsOfFile: tracePath, encoding: .utf8).split(separator: "\n")
        var owner: String?
        var target: AgentSessionDescriptor?
        var reducer = CodexInboxStateReducer()
        var count = 0
        var completions = 0
        var questions = 0
        var approvals = 0
        for row in rows {
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any])
            let packet = try XCTUnwrap(record["message"] as? [String: Any])
            if packet["method"] as? String == "thread-owner-discovery", packet["resultType"] as? String == "success" {
                owner = packet["handledByClientId"] as? String
            }
            guard packet["method"] as? String == "thread-stream-state-changed" else { continue }
            let params = try XCTUnwrap(packet["params"] as? [String: Any])
            let id = try XCTUnwrap(params["conversationId"] as? String)
            if target == nil { target = .init(sessionID: id, application: .codex, title: "Private fixture", workspacePath: nil,
                                              updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink) }
            let update = try reducer.accept(packet: packet, ownerID: XCTUnwrap(owner), session: XCTUnwrap(target))
            count += 1
            if update.completionID != nil { completions += 1 }
            if update.pendingRequests?.contains(where: { $0.kind == .input }) == true { questions += 1 }
            if update.pendingRequests?.contains(where: { $0.kind == .approval }) == true { approvals += 1 }
        }
        XCTAssertGreaterThan(count, 0)
        XCTAssertGreaterThan(completions, 0)
        XCTAssertGreaterThan(questions, 0)
        XCTAssertGreaterThan(approvals, 0)
    }

    /// Checks one explicitly selected live conversation through the production observer, without sending input.
    func testOptInResolvedCurrentDesktopConversation() async throws {
        guard let id = ProcessInfo.processInfo.environment["MYTYPE_CODEX_EXPECT_NO_PENDING_SESSION_ID"],
              UUID(uuidString: id) != nil else {
            throw XCTSkip("Resolved-conversation probe requires an explicit native session ID")
        }
        let target = AgentSessionDescriptor(sessionID: id, application: .codex, title: "Explicit passive probe",
                                            workspacePath: nil, updatedAt: Date().timeIntervalSince1970,
                                            matchTexts: [], openCapability: .codexDeepLink)
        let expectedRaw = ProcessInfo.processInfo.environment["MYTYPE_CODEX_EXPECT_RESOLVED_STATUS"] ?? "running"
        let expected = try XCTUnwrap(AgentInboxStatus(rawValue: expectedRaw))
        let received = expectation(description: "Selected desktop owner emitted the expected resolved state")
        received.assertForOverFulfill = false
        let source = CodexDesktopNotificationSource(loadSessions: { [target] })
        let task = Task {
            await source.run { update in
                guard update.status != .unknown else { return }
                XCTAssertEqual(update.session.sessionID, id)
                XCTAssertEqual(update.pendingRequests?.count, 0)
                XCTAssertEqual(update.status, expected)
                print("PASSIVE_CURRENT_SESSION status=\(update.status.rawValue) pending=\(update.pendingRequests?.count ?? -1)")
                received.fulfill()
            }
        }
        await fulfillment(of: [received], timeout: 15)
        task.cancel()
        await task.value
    }

    /// Opt-in smoke probe only subscribes to existing owners; it sends no task, input, or approval.
    func testOptInPassiveDesktopSubscription() async throws {
        guard ProcessInfo.processInfo.environment["MYTYPE_RUN_CODEX_OBSERVER_LIVE"] == "1" else {
            throw XCTSkip("Live desktop subscription requires explicit opt-in")
        }
        var config = AgentNotificationConfiguration()
        config.maximumSessions = 3
        let received = expectation(description: "Existing signed desktop owner emitted a native snapshot")
        received.assertForOverFulfill = false
        let source = CodexDesktopNotificationSource(configuration: config)
        let task = Task {
            await source.run { update in
                if update.status != .unknown { received.fulfill() }
            }
        }
        await fulfillment(of: [received], timeout: 15)
        task.cancel()
        await task.value
    }

    /// Keeps the real all-session observer alive across rediscovery and checks an explicitly selected active thread.
    @MainActor
    func testOptInStableDesktopInboxWithImageHistory() async throws {
        guard let id = ProcessInfo.processInfo.environment["MYTYPE_CODEX_EXPECT_STABLE_SESSION_ID"],
              UUID(uuidString: id) != nil else {
            throw XCTSkip("Stable passive inbox verification requires an explicit active desktop session")
        }
        let inbox = AgentInboxStore()
        let source = CodexDesktopNotificationSource()
        var unavailableCount = 0
        let task = Task {
            await source.run { update in
                await MainActor.run {
                    inbox.apply(update)
                    if update.session.sessionID == id, update.status == .unknown { unavailableCount += 1 }
                }
            }
        }
        defer { task.cancel() }
        try await Task.sleep(for: .seconds(35))
        let current = inbox.items.first { $0.session.sessionID == id }
        XCTAssertEqual(current?.status, .running)
        XCTAssertEqual(unavailableCount, 0)
        print("PASSIVE_INBOX_STABILITY duration=35 status=\(current?.status.rawValue ?? "missing") "
            + "unavailable=\(unavailableCount) items=\(inbox.items.count)")
        task.cancel()
        await task.value
    }

    /// Builds a stable native session identity for protocol fixtures.
    private func session() -> AgentSessionDescriptor {
        .init(sessionID: sessionID, application: .codex, title: "Fixture", workspacePath: nil,
              updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
    }

    /// Builds the native asynchronous card shape using only synthetic visible questions.
    private func asyncQuestion(id: String = "question-1", count: Int = 1) -> [String: Any] {
        ["type": "agentMessage", "id": id, "delivery": "async", "text": "Choose options",
         "questions": (0..<count).map { ["title": "Question \($0)", "options": ["A", "B"]] }]
    }

    /// Encodes the desktop's structured answer envelope without interacting with a real session.
    private func questionReply(sourceID: String, indexes: [Int]) throws -> [[String: Any]] {
        let replies = try indexes.map { index -> [String: String] in
            let identity = try JSONSerialization.data(withJSONObject: ["request_user_input_async", sourceID, index])
            return ["questionItemId": String(decoding: identity, as: UTF8.self), "question": "Fixture?", "answer": "A"]
        }
        let body = try JSONSerialization.data(withJSONObject: replies)
        return [["type": "text", "text": "<send_user_message_question_reply>\n"
                 + String(decoding: body, as: UTF8.self) + "\n</send_user_message_question_reply>"]]
    }

    /// Builds one minimal native turn with ordered visible and tool items.
    private func turn(id: String = "turn-1", status: String, time: Double = 1, items: [[String: Any]] = []) -> [String: Any] {
        ["turnId": id, "status": status, "turnStartedAtMs": time, "items": items]
    }

    /// Builds a versioned owner snapshot without reading a real transcript.
    private func snapshot(turns: [[String: Any]], requests: [[String: Any]] = [], active: Bool = false,
                          revision: Int = 1, unread: Any? = nil) -> [String: Any] {
        var state: [String: Any] = [
            "id": sessionID, "hostId": "local", "turns": turns, "requests": requests,
            "threadRuntimeStatus": ["type": active ? "active" : "idle"],
        ]
        if let unread { state["hasUnreadTurn"] = unread }
        return envelope(["type": "snapshot", "revision": revision, "conversationState": state])
    }

    /// Builds overlapping native representations of one turn for receipt-merge regression coverage.
    ///
    /// Args:
    ///   live: Live turn representation.
    ///   canonical: Canonical history representation of the same turn.
    /// Returns:
    ///   An active conversation snapshot containing both representations.
    private func overlappingSnapshot(live: [String: Any], canonical: [String: Any]) -> [String: Any] {
        var change = (snapshot(turns: [live], active: true)["params"] as! [String: Any])["change"] as! [String: Any]
        var conversation = change["conversationState"] as! [String: Any]
        conversation["turnHistory"] = ["history": ["entitiesByKey": ["turn-1": canonical]]]
        change["conversationState"] = conversation
        return envelope(change)
    }

    /// Builds one atomic native patch batch for exact revision-boundary tests.
    private func patches(base: Int, next: Int, values: [[String: Any]]) -> [String: Any] {
        envelope(["type": "patches", "baseRevision": base, "revision": next, "patches": values])
    }

    /// Wraps a fixture in the desktop's current stream schema and exact source identity.
    private func envelope(_ change: [String: Any]) -> [String: Any] {
        ["type": "broadcast", "method": "thread-stream-state-changed", "version": 11,
         "sourceClientId": ownerID, "params": ["hostId": "local", "conversationId": sessionID, "change": change]]
    }
}
