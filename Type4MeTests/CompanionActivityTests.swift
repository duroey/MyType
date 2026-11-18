import XCTest
@testable import Type4Me

final class CompanionActivityTests: XCTestCase {
    /// Independent occurrences retain distinct identities while refreshes stay quiet.
    func testRepeatedTerminalOccurrencesReceiveDifferentSequences() {
        var reducer = CompanionActivityReducer(epoch: 42)
        let first = reducer.updateLifecycle(.success, newOccurrence: true)
        XCTAssertNil(reducer.updateLifecycle(.success))
        let second = reducer.updateLifecycle(.success, newOccurrence: true)
        XCTAssertEqual(first?.event, .success)
        XCTAssertEqual(first?.eventSequence, 1)
        XCTAssertEqual(second?.eventSequence, 2)
        XCTAssertEqual(reducer.snapshot.event, .none)
        XCTAssertEqual(reducer.snapshot.eventSequence, 0)
    }

    /// Agent events carry the latest capture state instead of replacing its priority.
    func testAgentCompletionCannotReplaceActualRecording() {
        var reducer = CompanionActivityReducer(epoch: 42)
        _ = reducer.updateLifecycle(.listening)
        let update = reducer.updateAgent(.init(state: .running, events: [.agentCompleted])).last!
        XCTAssertEqual(update.lifecycle, .listening)
        XCTAssertEqual(update.agent, .running)
        XCTAssertEqual(update.event, .agentCompleted)
        XCTAssertNil(CompanionSignal.resolve(activity: update, presentation: .listening))
        let approval = CompanionActivity(lifecycle: .listening, agent: .approval, event: .none, eventSequence: 0, hostEpoch: 42)
        XCTAssertEqual(approval.agentLabel(language: .zh), "Agent 等待你的批准")
        XCTAssertEqual(approval.agentLabel(language: .en), "Agent needs your approval")
    }

    /// Eventless baselines describe current work without celebrating startup history.
    func testAgentBaselineHasNoEventAndMultipleRequestsStayDistinct() {
        var reducer = CompanionActivityReducer(epoch: 42)
        let baseline = reducer.updateAgent(.init(state: .approval, events: []))
        XCTAssertEqual(baseline.count, 1)
        XCTAssertEqual(baseline[0].eventSequence, 0)
        let requests = reducer.updateAgent(.init(state: .approval, events: [.approval, .approval]))
        XCTAssertEqual(requests.map(\.eventSequence), [1, 2])
    }

    /// The optional payload never moves or renumbers the legacy report fields.
    func testExtendedGoldenBytesAndDisabledClearing() {
        let activity = CompanionActivity(lifecycle: .recovering, agent: .approval,
            event: .approval, eventSequence: 0x12345678, hostEpoch: 0x9abcdef0)
        let snapshot = HardwareCompanionSnapshot(presentation: .thinking, badge: .agent(2),
            language: .zh, reduceMotion: false, activity: activity)
        let report = snapshot.featureReport(enabled: true, stateRevision: 1, heartbeatSequence: 2)
        XCTAssertEqual(Array(report[19...31]), [80, 1, 4, 4, 11, 0x78, 0x56, 0x34, 0x12, 0xf0, 0xde, 0xbc, 0x9a])
        XCTAssertTrue(report.dropFirst(32).allSatisfy { $0 == 0 })
        let disabled = snapshot.featureReport(enabled: false, stateRevision: 1, heartbeatSequence: 3)
        XCTAssertTrue(disabled.dropFirst(19).allSatisfy { $0 == 0 })
    }

    /// Unsuccessful delivery cannot become success just because the floating bar says done.
    func testDeliveryOutcomesRemainEvidenceQualified() {
        XCTAssertEqual(CompanionActivity.Lifecycle.delivery(.inserted, llmFailed: false), .success)
        XCTAssertEqual(CompanionActivity.Lifecycle.delivery(.inputAttempted, llmFailed: false), .warning)
        XCTAssertEqual(CompanionActivity.Lifecycle.delivery(.inserted, llmFailed: true), .warning)
        XCTAssertEqual(CompanionActivity.Lifecycle.delivery(.actionFailed("fixture"), llmFailed: false), .failure)
        XCTAssertEqual(CompanionActivity.Lifecycle.delivery(.discarded, llmFailed: false), .neutral)
    }

    /// Every additional signal has readable feedback in either live product language.
    func testSignalsAreLocalizedAndActualCaptureKeepsPriority() {
        for signal in CompanionSignal.allCases {
            XCTAssertFalse(signal.label(language: .zh).isEmpty)
            XCTAssertFalse(signal.label(language: .en).isEmpty)
            XCTAssertNotEqual(signal.label(language: .zh), signal.label(language: .en))
        }
        let success = CompanionActivity(lifecycle: .neutral, agent: .none,
            event: .agentCompleted, eventSequence: 1, hostEpoch: 42)
        XCTAssertEqual(CompanionSignal.resolve(activity: success, presentation: .standby), .completed)
        XCTAssertNil(CompanionSignal.resolve(activity: success, presentation: .listening))
        XCTAssertNil(CompanionSignal.resolve(activity: success, presentation: .notice(.cameraUnavailable)))
    }
}
