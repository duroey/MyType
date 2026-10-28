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
        ), .ready)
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
