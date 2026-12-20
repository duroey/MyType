import XCTest
@testable import Type4Me

final class AntigravityInboxProjectionTests: XCTestCase {
    private let identifier = "00000000-0000-4000-8000-000000000001"
    private let start = Date(timeIntervalSince1970: 2_000_000_000)

    /// Builds a native summary without reading a real desktop conversation.
    ///
    /// Args:
    ///   status: Native execution state.
    ///   reason: Native loop termination reason.
    ///   extra: Additional synthetic native fields.
    /// Returns:
    ///   Decoded native summary using the same parser as production.
    private func summary(_ status: String = "IDLE", reason: String = "NO_TOOL_CALL",
                         extra: [String: Any] = [:]) throws -> AntigravityNativeSummary {
        var fields: [String: Any] = [
            "summary": "Same title", "stepCount": 5, "lastUserInputStepIndex": 0,
            "lastUserInputTime": "2033-05-18T03:33:10Z", "lastModifiedTime": "2033-05-18T03:33:30Z",
            "status": "CASCADE_RUN_STATUS_" + status,
            "latestExecutorTerminationReason": "EXECUTOR_TERMINATION_REASON_" + reason,
        ]
        fields.merge(extra) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: ["trajectorySummaries": [identifier: fields]])
        return try AntigravityInboxProjection.decodeSummaries(data)[identifier]!
    }

    /// Shows a user-started root in a full snapshot that also includes its running automatic child.
    @MainActor
    func testFullSnapshotEnqueuesRunningRootAndHidesChild() throws {
        let childID = "00000000-0000-4000-8000-000000000002"
        let root = try summary("RUNNING", extra: ["trajectoryMetadata": ["rootConversationId": identifier]])
        let child = try summary("RUNNING", extra: ["trajectoryMetadata": [
            "rootConversationId": identifier, "parentConversationId": identifier,
        ]])
        let summaries = [identifier: root, childID: child]
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let inbox = AgentInboxStore()

        let updates = projection.apply(summaries: summaries, tails: [:], runtimeIdentity: "one")
        updates.forEach { inbox.apply($0) }

        XCTAssertEqual(updates.map(\.session.sessionID), [identifier])
        XCTAssertEqual(inbox.items.map(\.status), [.running])
        XCTAssertTrue(AntigravityDesktopNavigator.confirmsMembership(sessionID: identifier, summaries: summaries))
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsMembership(sessionID: childID, summaries: summaries))
    }

    /// Enqueues an unread reply when a newly observed root already finished between polls.
    @MainActor
    func testFullSnapshotEnqueuesRootCompletedBetweenPolls() throws {
        let root = try summary(extra: [
            "trajectoryMetadata": ["rootConversationId": identifier],
            "lastUserInputTime": "2033-05-18T03:33:25Z",
            "lastUserInputStepIndex": 58,
            "stepCount": 60,
        ])
        let reply = AntigravityTranscriptTail(stepIndex: 59, date: start.addingTimeInterval(7), text: "Final reply")
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let inbox = AgentInboxStore()

        let update = try XCTUnwrap(projection.apply(summaries: [identifier: root], tails: [identifier: reply],
                                                    runtimeIdentity: "one").first)
        inbox.apply(update)

        XCTAssertEqual(inbox.items.map(\.status), [.completed])
        XCTAssertEqual(inbox.items.first?.isUnread, true)
        XCTAssertNotNil(update.completionID)
    }

    /// Historical idle snapshots are quiet; one observed successful turn alerts exactly once.
    func testHistoryAndRepeatedCompletionStayQuiet() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let idle = try summary()
        let tail = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Done")
        XCTAssertNil(projection.apply(summaries: [identifier: idle], tails: [identifier: tail], runtimeIdentity: "one").first?.completionID)
        let running = try summary("RUNNING")
        XCTAssertEqual(projection.apply(summaries: [identifier: running], tails: [:], runtimeIdentity: "one").first?.status, .running)
        let completed = projection.apply(summaries: [identifier: idle], tails: [identifier: tail], runtimeIdentity: "one")
        XCTAssertEqual(completed.first?.status, .completed)
        XCTAssertNotNil(completed.first?.completionID)
        XCTAssertNil(projection.apply(summaries: [identifier: idle], tails: [identifier: tail], runtimeIdentity: "one").first?.completionID)
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: idle))
    }

    /// Keeps the existing inbox row active through a timer and requires a fresh result after wake-up.
    @MainActor
    func testActiveSingleTimerKeepsInboxRunningUntilNewReply() throws {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        var projection = AntigravityInboxProjection(configuration: configuration, startedAt: start)
        let inbox = AgentInboxStore(configuration: configuration)
        var alerts = [String]()
        inbox.onCompletion = { alerts.append($0.id) }
        let idle = try summary()
        let interim = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Checking again soon")

        let waiting = try XCTUnwrap(projection.apply(summaries: [identifier: idle], tails: [identifier: interim],
                                                     background: [identifier: .activeTimer], runtimeIdentity: "one").first)
        inbox.apply(waiting)
        XCTAssertEqual(waiting.status, .running)
        XCTAssertEqual(inbox.items.map(\.status), [.running])
        XCTAssertNil(waiting.completionID)

        let wakeUp = try XCTUnwrap(projection.apply(summaries: [identifier: idle], tails: [identifier: interim],
                                                    runtimeIdentity: "one").first)
        inbox.apply(wakeUp)
        XCTAssertNil(wakeUp.completionID)
        XCTAssertEqual(inbox.items.map(\.id), [waiting.session.id])
        XCTAssertTrue(alerts.isEmpty)

        let finished = try summary(extra: ["stepCount": 8, "lastModifiedTime": "2033-05-18T03:33:41Z"])
        let final = AntigravityTranscriptTail(stepIndex: 7, date: start.addingTimeInterval(20), text: "Final result")
        let withoutTimerList = projection.apply(summaries: [identifier: finished], tails: [identifier: final],
                                                background: nil, runtimeIdentity: "one").first
        XCTAssertNil(withoutTimerList?.completionID)

        let complete = try XCTUnwrap(projection.apply(summaries: [identifier: finished], tails: [identifier: final],
                                                      runtimeIdentity: "one").first)
        inbox.apply(complete)
        XCTAssertEqual(complete.status, .completed)
        XCTAssertNotNil(complete.completionID)
        let repeated = try XCTUnwrap(projection.apply(summaries: [identifier: finished], tails: [identifier: final],
                                                      runtimeIdentity: "one").first)
        inbox.apply(repeated)
        XCTAssertNil(repeated.completionID)
        XCTAssertEqual(inbox.items.map(\.id), [waiting.session.id])
        XCTAssertEqual(alerts, [waiting.session.id])
    }

    /// Holds a foreground turn's finished-looking reply while its attached timer is still live.
    func testTimerSuppressesCompletionOfPreviouslyRunningTurn() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "one")
        let idle = try summary(extra: ["annotations": ["lastUserViewTime": "2033-05-18T03:33:31Z"]])
        let progress = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Checking again soon")
        let update = projection.apply(summaries: [identifier: idle], tails: [identifier: progress],
                                      background: [identifier: .activeTimer], runtimeIdentity: "one").first
        XCTAssertEqual(update?.status, .running)
        XCTAssertNil(update?.completionID)
        XCTAssertNil(update?.nativeHasUnreadTurn)
    }

    /// The native executor goes idle as soon as it has replied, even with commands still listed.
    @MainActor
    func testIdleSessionStaysInInboxUntilLastBackgroundCommandExits() throws {
        let native = try summary(extra: ["annotations": ["lastUserViewTime": "2033-05-18T03:33:31Z"]])
        let summaries = [identifier: native]
        let progress = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Started")
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let inbox = AgentInboxStore()
        for steps in [[1, 3], [3], [3]] {
            let entries: [[String: Any]] = steps.map { index in
                ["conversationId": identifier, "task": ["taskId": "job-\(index)", "toolName": "run_command", "stepIndex": index]]
            }
            let data = try JSONSerialization.data(withJSONObject: ["tasks": entries])
            let tasks = try AntigravityBackgroundTasks(data: data, summaries: summaries)
            XCTAssertTrue(tasks.schedules.isEmpty)
            let active = tasks.statuses(classifications: [:])
            let updates = projection.apply(summaries: summaries, tails: [identifier: progress],
                                           background: active, runtimeIdentity: "one")
            updates.forEach { inbox.apply($0) }
            XCTAssertEqual(inbox.items.map(\.session.sessionID), [identifier])
            XCTAssertEqual(inbox.items.map(\.status), [.running])
            XCTAssertNil(updates.first?.completionID)
            XCTAssertNil(updates.first?.nativeHasUnreadTurn)
        }
        let unavailable = try XCTUnwrap(projection.apply(summaries: summaries, tails: [identifier: progress],
                                                        background: nil, runtimeIdentity: "one").first)
        inbox.apply(unavailable)
        XCTAssertNil(unavailable.completionID)
        XCTAssertEqual(inbox.items.map(\.status), [.unknown])

        let ended = try XCTUnwrap(projection.apply(summaries: summaries, tails: [identifier: progress],
                                                  background: [:], runtimeIdentity: "one").first)
        inbox.apply(ended)
        XCTAssertEqual(ended.status, .idle)
        XCTAssertNil(ended.completionID)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: native))

        // The response can arrive a poll after the command has disappeared, on the same turn.
        let advanced = try summary(extra: ["stepCount": 8, "lastModifiedTime": "2033-05-18T03:33:41Z"])
        XCTAssertTrue(projection.needsTail(sessionID: identifier, summary: advanced))
        let reply = AntigravityTranscriptTail(stepIndex: 7, date: start.addingTimeInterval(20), text: "Done")
        let late = try XCTUnwrap(projection.apply(summaries: [identifier: advanced], tails: [identifier: reply],
                                                 runtimeIdentity: "one").first)
        inbox.apply(late)
        XCTAssertEqual(inbox.items.map(\.status), [.completed])
        XCTAssertNotNil(late.completionID)
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: advanced))
    }

    func testTimerWakesWhileCommandIsStillRunning() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let active = projection.apply(summaries: [identifier: try summary()], tails: [:],
                                      background: [identifier: .activeTimer], runtimeIdentity: "one")
        XCTAssertEqual(active.first?.status, .running)
        let advanced = try summary(extra: ["stepCount": 8, "lastModifiedTime": "2033-05-18T03:33:41Z"])
        let reply = AntigravityTranscriptTail(stepIndex: 7, date: start.addingTimeInterval(20), text: "Progress")
        let command = projection.apply(summaries: [identifier: advanced], tails: [identifier: reply],
                                       background: [identifier: .runningTask], runtimeIdentity: "one")
        XCTAssertEqual(command.first?.status, .running)
        XCTAssertNil(command.first?.completionID)
        let ended = projection.apply(summaries: [identifier: advanced], tails: [identifier: reply], runtimeIdentity: "one")
        XCTAssertEqual(ended.first?.status, .idle)
        XCTAssertNil(ended.first?.completionID)
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: advanced))
    }

    func testBackgroundTasksIgnoreDaemonsAndUnrelatedOwners() throws {
        let child = "00000000-0000-4000-8000-000000000002"
        let cloud = "00000000-0000-4000-8000-000000000003"
        let sidecar = "00000000-0000-4000-8000-000000000004"
        let summaries = [
            identifier: try summary(),
            child: try summary(extra: ["trajectoryMetadata": ["parentConversationId": identifier]]),
            cloud: try summary(extra: ["cloud": true]),
            sidecar: try summary(extra: ["trajectoryMetadata": ["sourceMetadata": ["sidecar": [:]]]]),
        ]
        let data = Data("""
            {"tasks":[
              {"conversationId":"\(identifier)","task":{"taskId":"daemon","stepIndex":1,"toolName":"run_command","isDaemon":true}},
              {"conversationId":"\(identifier)","task":{"stepIndex":1,"toolName":"run_command"}},
              {"conversationId":"\(child)","task":{"taskId":"a","stepIndex":1,"toolName":"run_command"}},
              {"conversationId":"\(cloud)","task":{"taskId":"b","stepIndex":1,"toolName":"run_command"}},
              {"conversationId":"\(sidecar)","task":{"taskId":"c","stepIndex":1,"toolName":"run_command"}},
              {"conversationId":"00000000-0000-4000-8000-000000000005","task":{"taskId":"d","stepIndex":1,"toolName":"run_command"}}
            ]}
            """.utf8)
        let tasks = try AntigravityBackgroundTasks(data: data, summaries: summaries)
        XCTAssertTrue(tasks.statuses(classifications: [:]).isEmpty)
    }

    func testBackgroundCommandPrioritizesOlderSessionAndOnlyCompletesWithNewReply() throws {
        let newer = "00000000-0000-4000-8000-000000000002"
        let idle = try summary()
        let recent = try summary(extra: ["lastModifiedTime": "2033-05-18T03:33:35Z"])
        let foreground = try summary("RUNNING")
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: foreground], tails: [:], runtimeIdentity: "one")
        let background = [identifier: AntigravityBackgroundStatus.runningTask]
        let selected = AntigravityInboxProjection.select([newer: recent, identifier: idle], maximum: 1,
                                                        background: background)
        XCTAssertEqual(selected.map(\.key), [identifier])
        let progress = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Started")
        let running = projection.apply(summaries: [identifier: idle], tails: [identifier: progress],
                                       background: background, runtimeIdentity: "one")
        XCTAssertEqual(running.first?.status, .running)
        XCTAssertNil(running.first?.completionID)

        let finished = try summary(extra: ["stepCount": 8, "lastModifiedTime": "2033-05-18T03:33:41Z"])
        let final = AntigravityTranscriptTail(stepIndex: 7, date: start.addingTimeInterval(20), text: "Result")
        let complete = projection.apply(summaries: [identifier: finished], tails: [identifier: final], runtimeIdentity: "one")
        XCTAssertEqual(complete.first?.status, .completed)
        XCTAssertNotNil(complete.first?.completionID)
        let repeated = projection.apply(summaries: [identifier: finished], tails: [identifier: final], runtimeIdentity: "one")
        XCTAssertNil(repeated.first?.completionID)
    }

    func testBackgroundTasksRespectPendingRequestsAndCancellation() throws {
        let waiting = try summary(extra: ["waitingSteps": [["stepIndex": 2, "step": ["status": "CORTEX_STEP_STATUS_WAITING"]]]])
        let canceled = try summary(reason: "USER_CANCELED")
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let pending = projection.apply(summaries: [identifier: waiting], tails: [:],
                                       background: [identifier: .runningTask], runtimeIdentity: "one")
        XCTAssertEqual(pending.first?.status, .waiting)
        XCTAssertEqual(pending.first?.pendingRequests?.count, 1)
        let interrupted = projection.apply(summaries: [identifier: canceled], tails: [:],
                                           background: [identifier: .runningTask], runtimeIdentity: "one")
        XCTAssertEqual(interrupted.first?.status, .interrupted)
        XCTAssertNil(interrupted.first?.completionID)
    }

    /// A schedule needs independent step verification even when its owner also has a live command.
    func testBackgroundCommandsAndSchedulesShareOneOwner() throws {
        let automatedID = "00000000-0000-4000-8000-000000000002"
        let childID = "00000000-0000-4000-8000-000000000003"
        let automated = try summary(extra: ["trajectoryMetadata": ["sourceMetadata": [
            "sidecar": ["sidecarId": "scheduled-fixture"],
        ]]])
        let child = try summary(extra: ["trajectoryMetadata": ["parentConversationId": identifier]])

        let data = Data("""
            {"tasks":[
              {"conversationId":"\(identifier)","task":{"taskId":"timer","stepIndex":3,"toolName":"schedule"}},
              {"conversationId":"\(identifier)","task":{"taskId":"cron","stepIndex":3,"toolName":"schedule","isDaemon":true}},
              {"conversationId":"\(identifier)","task":{"taskId":"shell","stepIndex":3,"toolName":"run_command"}},
              {"conversationId":"\(automatedID)","task":{"taskId":"auto","stepIndex":3,"toolName":"schedule"}},
              {"conversationId":"\(childID)","task":{"taskId":"child","stepIndex":3,"toolName":"schedule"}}
            ]}
            """.utf8)
        let tasks = try AntigravityBackgroundTasks(data: data, summaries: [
            identifier: try summary(), automatedID: automated, childID: child,
        ])
        XCTAssertEqual(tasks.schedules, [.init(sessionID: identifier, taskID: "timer", stepIndex: 3)])
        XCTAssertEqual(tasks.statuses(classifications: [:]), [identifier: .runningTask])
        let timer = try XCTUnwrap(tasks.schedules.first)
        XCTAssertEqual(tasks.statuses(classifications: [timer: true]), [identifier: .activeTimer])
        XCTAssertEqual(tasks.statuses(classifications: [timer: false]), [identifier: .runningTask])
        let empty = try AntigravityBackgroundTasks(data: Data("{}".utf8), summaries: [:])
        XCTAssertTrue(empty.statuses(classifications: [:]).isEmpty)
    }

    /// Requires the exact task identity and distinguishes duration from a non-daemon cron schedule.
    func testTimerStepUsesNativeTaskIdentityAndDuration() throws {
        let schedule = AntigravityLiveSchedule(sessionID: identifier, taskID: "timer", stepIndex: 3)
        let periodic = Data("""
            {"steps":[{"type":"CORTEX_STEP_TYPE_GENERIC","taskDetails":{"id":"timer"},
             "generic":{"args":{"CronExpression":"0 9 * * *"}}}]}
            """.utf8)
        let duration = Data("""
            {"steps":[{"type":"CORTEX_STEP_TYPE_GENERIC","taskDetails":{"id":"timer"},
             "generic":{"args":{"DurationSeconds":"60","Prompt":"Ignored fixture"}}}]}
            """.utf8)
        let wrongStep = Data("""
            {"steps":[{"type":"CORTEX_STEP_TYPE_GENERIC","taskDetails":{"id":"another-task"},
             "generic":{"args":{"DurationSeconds":"60"}}}]}
            """.utf8)
        XCTAssertEqual(try schedule.isSingleTimer(in: periodic), false)
        XCTAssertEqual(try schedule.isSingleTimer(in: duration), true)
        XCTAssertNil(try schedule.isSingleTimer(in: wrongStep))
    }

    /// Terminal errors, cancellation and background work cannot become successful completions.
    func testTerminalFailuresAndBackgroundWorkDoNotComplete() throws {
        let tail = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Earlier reply")
        for (reason, expected) in [("ERROR", AgentInboxStatus.failed), ("USER_CANCELED", .interrupted),
                                   ("MAX_TOKEN_BUDGET_EXCEEDED", .failed)] {
            var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
            _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "one")
            let update = projection.apply(summaries: [identifier: try summary(reason: reason)], tails: [identifier: tail], runtimeIdentity: "one").first
            XCTAssertEqual(update?.status, expected)
            XCTAssertNil(update?.completionID)
        }
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "one")
        let pending = try summary(extra: ["notFullyIdle": true])
        XCTAssertEqual(projection.apply(summaries: [identifier: pending], tails: [identifier: tail], runtimeIdentity: "one").first?.status, .running)
    }

    /// Native waiting steps preserve exact request identity and distinguish questions from permissions.
    func testRequestsAreIndependentOfIdleAndCompletion() throws {
        let waiting: [[String: Any]] = [
            ["stepIndex": 2, "step": ["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["askQuestion": ["questions": [["question": "Which branch?"]]]]]],
            ["stepIndex": 3, "step": ["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["permission": ["actionDescription": "Run the requested build"]]]],
        ]
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let native = try summary(extra: ["waitingSteps": waiting])
        let update = projection.apply(summaries: [identifier: native], tails: [:], runtimeIdentity: "one").first
        XCTAssertEqual(update?.status, .waiting)
        XCTAssertEqual(update?.pendingRequests?.map(\.kind), [.input, .approval])
        XCTAssertEqual(update?.pendingRequests?.first?.text, "Which branch?")
        XCTAssertNil(update?.completionID)
    }

    /// A new process and a missing or stale reply cannot manufacture completion evidence.
    func testProcessRestartAndStaleTailAreNotCompletions() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "one")
        let tail = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Done")
        XCTAssertNil(projection.apply(summaries: [identifier: try summary()], tails: [identifier: tail], runtimeIdentity: "two").first?.completionID)
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "two")
        let stale = AntigravityTranscriptTail(stepIndex: 0, date: start.addingTimeInterval(-60), text: "Old reply")
        XCTAssertNil(projection.apply(summaries: [identifier: try summary()], tails: [identifier: stale], runtimeIdentity: "two").first?.completionID)
    }

    /// Transcript previews never include thinking, tool arguments, errors, or an unfinished line.
    func testTranscriptOnlyAcceptsFinishedVisibleReplies() throws {
        let rows: [[String: Any]] = [
            ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "thinking": "private"],
            ["step_index": 2, "type": "GENERIC", "source": "MODEL", "status": "ERROR", "content": "tool secret"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "created_at": "2033-05-18T03:33:30Z", "content": "Visible answer"],
        ]
        var data = Data()
        for row in rows { data.append(try JSONSerialization.data(withJSONObject: row)); data.append(10) }
        data.append(Data("{\"content\":\"unfinished".utf8))
        let tail = AntigravityTranscriptTail.parse(data, maximumCharacters: 1_000)
        XCTAssertEqual(tail?.text, "Visible answer")
        XCTAssertEqual(tail?.stepIndex, 3)
    }

    /// A task completed between polls is new work only when the native user-turn identity changed.
    func testFastTurnBetweenPollsAndNativeReadReceipt() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary()], tails: [:], runtimeIdentity: "one")
        let next = try summary(extra: ["stepCount": 9, "lastUserInputStepIndex": 5,
                                      "lastUserInputTime": "2033-05-18T03:33:25Z",
                                      "annotations": ["lastUserViewTime": "2033-05-18T03:33:31Z"]])
        let tail = AntigravityTranscriptTail(stepIndex: 8, date: start.addingTimeInterval(10), text: "New reply")
        let update = projection.apply(summaries: [identifier: next], tails: [identifier: tail], runtimeIdentity: "one").first
        XCTAssertEqual(update?.status, .completed)
        XCTAssertNotNil(update?.completionID)
        XCTAssertEqual(update?.nativeHasUnreadTurn, false)
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: next))
    }

    /// A read receipt for an older reply cannot consume a newly pending user question.
    func testOldReadReceiptDoesNotConsumeQuestion() throws {
        let waiting: [[String: Any]] = [["stepIndex": 3, "step": ["status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["askQuestion": ["questions": [["question": "Continue?"]]]]]]]
        let native = try summary(extra: ["waitingSteps": waiting,
                                        "annotations": ["lastUserViewTime": "2033-05-18T03:33:22Z"]])
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let old = AntigravityTranscriptTail(stepIndex: 1, date: start, text: "Old reply")
        let update = projection.apply(summaries: [identifier: native], tails: [identifier: old], runtimeIdentity: "one").first
        XCTAssertNil(update?.nativeHasUnreadTurn)
        XCTAssertEqual(update?.pendingRequests?.count, 1)
    }

    /// Denied access exits before discovery, filesystem reads or callbacks.
    func testDeniedSourceReturnsWithoutObserving() async {
        let source = AntigravityDesktopNotificationSource(home: URL(fileURLWithPath: "/nonexistent-antigravity-fixture"), accessCheck: { false })
        await source.run { _ in XCTFail("A denied observer must never emit session data") }
    }

    /// Cached progress text cannot stand in for a final reply that has not reached the transcript yet.
    func testSameTurnProgressCannotCompleteOrConsumeFinalReply() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let progress = AntigravityTranscriptTail(stepIndex: 1, date: start.addingTimeInterval(1), text: "Working")
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [identifier: progress], runtimeIdentity: "one")
        let idle = try summary(extra: ["annotations": ["lastUserViewTime": "2033-05-18T03:33:22Z"]])
        let pending = projection.apply(summaries: [identifier: idle], tails: [identifier: progress], runtimeIdentity: "one").first
        XCTAssertEqual(pending?.status, .unknown)
        XCTAssertNil(pending?.completionID)
        XCTAssertNil(pending?.nativeHasUnreadTurn)
        let final = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Final result")
        let complete = projection.apply(summaries: [identifier: idle], tails: [identifier: final], runtimeIdentity: "one").first
        XCTAssertEqual(complete?.status, .completed)
        XCTAssertNotNil(complete?.completionID)
        XCTAssertNil(complete?.nativeHasUnreadTurn)
    }

    /// A daemon restart cannot leave a now-absent conversation permanently displayed as running.
    func testRestartMarksMissingOldConversationsUnknown() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary("RUNNING")], tails: [:], runtimeIdentity: "one")
        let updates = projection.apply(summaries: [:], tails: [:], runtimeIdentity: "two")
        XCTAssertEqual(updates.map(\.session.sessionID), [identifier])
        XCTAssertEqual(updates.first?.status, .unknown)
        XCTAssertNil(updates.first?.completionID)
    }

    /// A previous loop's cancellation reason cannot override the next loop's native running state.
    func testPreviousCancellationDoesNotInterruptNewRunningTurn() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        _ = projection.apply(summaries: [identifier: try summary(reason: "USER_CANCELED")], tails: [:], runtimeIdentity: "one")
        let running = try summary("RUNNING", reason: "USER_CANCELED", extra: ["lastUserInputStepIndex": 5,
            "lastUserInputTime": "2033-05-18T03:33:25Z", "stepCount": 6])
        let update = projection.apply(summaries: [identifier: running], tails: [:], runtimeIdentity: "one").first
        XCTAssertEqual(update?.status, .running)
        XCTAssertNil(update?.completionID)
    }

    /// Restart baselines stay quiet even for a conversation created after this observer started.
    func testRestartDoesNotReplayRecentCompletedConversation() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let extra: [String: Any] = ["lastUserInputTime": "2033-05-18T03:33:25Z"]
        _ = projection.apply(summaries: [identifier: try summary("RUNNING", extra: extra)], tails: [:], runtimeIdentity: "one")
        let final = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(10), text: "Final reply")
        let restarted = projection.apply(summaries: [identifier: try summary(extra: extra)], tails: [identifier: final], runtimeIdentity: "two")
        XCTAssertTrue(restarted.allSatisfy { $0.completionID == nil })
        XCTAssertFalse(projection.needsTail(sessionID: identifier, summary: try summary(extra: extra)))
    }

    /// JSONL timestamps lose fractional seconds even when a reply starts in the input's same second.
    func testSecondResolutionReplyCompletesFractionalNativeTurn() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let fields: [String: Any] = ["lastUserInputTime": "2033-05-18T03:33:25.843774Z",
                                     "lastModifiedTime": "2033-05-18T03:33:32.845420Z"]
        _ = projection.apply(summaries: [identifier: try summary("RUNNING", extra: fields)], tails: [:], runtimeIdentity: "one")
        let reply = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(5), text: "Final result")
        let completed = projection.apply(summaries: [identifier: try summary(extra: fields)], tails: [identifier: reply], runtimeIdentity: "one").first
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertNotNil(completed?.completionID)
        XCTAssertNil(completed?.nativeHasUnreadTurn)
    }

    /// Precision normalization cannot make a reply from an earlier whole second part of a new turn.
    func testEarlierSecondReplyCannotCompleteNewTurn() throws {
        var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
        let fields: [String: Any] = ["lastUserInputTime": "2033-05-18T03:33:25.843774Z",
                                     "lastModifiedTime": "2033-05-18T03:33:32.845420Z"]
        _ = projection.apply(summaries: [identifier: try summary("RUNNING", extra: fields)], tails: [:], runtimeIdentity: "one")
        let stale = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(4), text: "Old result")
        let update = projection.apply(summaries: [identifier: try summary(extra: fields)], tails: [identifier: stale], runtimeIdentity: "one").first
        XCTAssertEqual(update?.status, .unknown)
        XCTAssertNil(update?.completionID)
    }

    /// Viewing the page during generation is not evidence of having read its eventual final result.
    func testReadReceiptMustFollowNativeCompletionBoundary() throws {
        for (viewed, expectedRead) in [("2033-05-18T03:33:26.500Z", false), ("2033-05-18T03:33:33.100Z", true)] {
            var projection = AntigravityInboxProjection(configuration: .init(), startedAt: start)
            let fields: [String: Any] = ["lastUserInputTime": "2033-05-18T03:33:23.100Z",
                "lastModifiedTime": "2033-05-18T03:33:32.845420Z", "annotations": ["lastUserViewTime": viewed]]
            _ = projection.apply(summaries: [identifier: try summary("RUNNING", extra: fields)], tails: [:], runtimeIdentity: "one")
            let reply = AntigravityTranscriptTail(stepIndex: 4, date: start.addingTimeInterval(5), text: "Final result")
            let update = projection.apply(summaries: [identifier: try summary(extra: fields)], tails: [identifier: reply], runtimeIdentity: "one").first
            XCTAssertEqual(update?.status, .completed)
            XCTAssertEqual(update?.nativeHasUnreadTurn == false, expectedRead)
        }
    }
}
