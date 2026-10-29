import XCTest
@testable import Type4Me

/// Pure presentation coverage; no camera, audio, preference or session is opened.
final class GazeAgentPresentationTests: XCTestCase {
    /// Keeps ordinary screen attention from acknowledging an Agent-directed look.
    func testOnlyAnAgentRecipientAcknowledgesEyeContact() {
        for status in [GazeAgentStatus.dictation, .uncertain, .needsCalibration, .ready] {
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
                state: .attentive, preparing: false, gazeStatus: status
            ), .waiting)
        }
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .waitingForAttention, preparing: false, gazeStatus: .agent
        ), .agentReady)
    }

    /// Preserves actual capture feedback when a claimed sentence outlives eye contact.
    func testRecordingAndProcessingTakePrecedenceOverRecipientFeedback() {
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .disabled, preparing: false, recording: true, gazeStatus: .uncertain
        ), .listening)
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .disabled, preparing: false, processing: true, gazeStatus: .needsCalibration
        ), .thinking)
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
            state: .attentive, preparing: false, lookEnabled: false, gazeStatus: .agent
        ), .minimal)
    }

    /// Renders every persistent recipient status in both first-class product languages.
    func testRecipientStatusRendersBothLanguagesOnDemand() {
        let statuses: [GazeAgentStatus] = [
            .off, .needsCalibration, .calibrating, .ready, .agent, .dictation,
            .uncertain, .failed(.targetsOverlap), .failed(.interrupted), .unavailable,
        ]
        for status in statuses {
            XCTAssertFalse(status.title(english: false).isEmpty)
            XCTAssertFalse(status.title(english: true).isEmpty)
            XCTAssertNotEqual(status.title(english: false), status.title(english: true))
            XCTAssertNotEqual(status.help(english: false), status.help(english: true))
        }
    }

    /// Uses the Personal Agent name and a clear mode acknowledgment in both languages.
    func testPersonalAgentNamingAndModeFeedbackAreBilingual() {
        let namedStatuses: [GazeAgentStatus] = [
            .off, .needsCalibration, .failed(.targetsOverlap), .unavailable,
        ]
        for english in [false, true] {
            for status in namedStatuses {
                XCTAssertTrue(status.title(english: english).contains("Personal Agent"))
            }
            for issue in [GazeAgentCalibrationLaunchIssue.gazeAgentDisabled, .companionUnavailable] {
                XCTAssertTrue(issue.help(english: english).contains("Personal Agent"))
            }
        }
        XCTAssertEqual(GazeAgentStatus.agent.title(english: false), "已进入 Agent 模式，可以开口")
        XCTAssertEqual(GazeAgentStatus.agent.title(english: true), "Agent mode is active. You can speak.")
    }

    /// Preserves the session-only calibration and fixed destination after speech begins.
    func testGuidanceKeepsSessionAndUtteranceBoundariesInBothLanguages() {
        XCTAssertTrue(GazeAgentStatus.needsCalibration.help(english: false).contains("本次运行"))
        XCTAssertTrue(GazeAgentStatus.needsCalibration.help(english: true).contains("this app session"))
        for status in [GazeAgentStatus.ready, .agent, .dictation] {
            let chinese = status.help(english: false)
            let english = status.help(english: true)
            XCTAssertTrue(chinese.contains("Personal Agent"))
            XCTAssertTrue(english.contains("Personal Agent"))
            XCTAssertTrue(chinese.contains("移开视线"))
            XCTAssertTrue(chinese.contains("去向保持不变"))
            XCTAssertTrue(english.contains("look away"))
            XCTAssertTrue(english.contains("keeps its initial destination"))
        }
    }

    /// Keeps every refused launch actionable without presenting false gaze readiness.
    func testLaunchIssuesOfferBilingualRecoveryGuidance() {
        for issue in GazeAgentCalibrationLaunchIssue.allCases {
            let status = GazeAgentStatus.launchBlocked(issue)
            XCTAssertFalse(status.help(english: false).isEmpty)
            XCTAssertFalse(status.help(english: true).isEmpty)
            XCTAssertNotEqual(status.help(english: false), status.help(english: true))
            XCTAssertNotEqual(status.title(english: false), status.title(english: true))
            XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(
                state: .attentive, preparing: false, gazeStatus: status
            ), .waiting)
        }
    }
}
