import AppKit
import XCTest
@testable import Type4Me

final class PersonalAgentInteractionTests: XCTestCase {
    /// Looking at the target gives immediate feedback only after the user opts in.
    func testIdleAgentFeedbackRequiresCalibratedAgentAttentionAndBothOptIns() {
        let normal = ProcessingMode.directId
        XCTAssertTrue(PersonalAgentEngagement.resolve(gazeStatus: .agent, phase: .focusWaiting,
            modeID: normal, lookEnabled: true, gazeEnabled: true))
        for status in [GazeAgentStatus.off, .needsCalibration, .calibrating, .ready, .dictation, .uncertain, .unavailable] {
            XCTAssertFalse(PersonalAgentEngagement.resolve(gazeStatus: status, phase: .focusWaiting,
                modeID: normal, lookEnabled: true, gazeEnabled: true))
        }
        XCTAssertFalse(PersonalAgentEngagement.resolve(gazeStatus: .agent, phase: .hidden,
            modeID: normal, lookEnabled: false, gazeEnabled: true))
        XCTAssertFalse(PersonalAgentEngagement.resolve(gazeStatus: .agent, phase: .hidden,
            modeID: normal, lookEnabled: true, gazeEnabled: false))
    }

    /// A captured sentence keeps its original recipient even when gaze changes mid-sentence.
    func testActiveSentenceOverridesLaterGazeInBothDirections() {
        for phase in [FloatingBarPhase.preparing, .recording, .processing, .recovering] {
            XCTAssertTrue(PersonalAgentEngagement.resolve(gazeStatus: .dictation, phase: phase,
                modeID: ProcessingMode.agentRouterModeId, lookEnabled: true, gazeEnabled: true))
            XCTAssertFalse(PersonalAgentEngagement.resolve(gazeStatus: .agent, phase: phase,
                modeID: ProcessingMode.directId, lookEnabled: true, gazeEnabled: true))
        }
    }

    /// The native tooltip and menu must not contradict a sentence whose route is locked.
    func testFeedbackUsesTheLockedModeInsteadOfLaterGaze() {
        for language in [AppLanguage.zh, .en] {
            let ordinary = PersonalAgentFeedback.resolve(gazeStatus: .agent, phase: .recording,
                modeName: "Original input", language: language)
            XCTAssertTrue(ordinary.title.contains("Original input"))
            XCTAssertFalse(ordinary.title.contains("可以开口"))
            XCTAssertFalse(ordinary.title.contains("You can speak"))
            let agent = PersonalAgentFeedback.resolve(gazeStatus: .dictation, phase: .processing,
                modeName: "Agent", language: language)
            XCTAssertTrue(agent.title.contains("Agent"))
            XCTAssertNotEqual(agent.title, GazeAgentStatus.dictation.title(english: language == .en))
            let idle = PersonalAgentFeedback.resolve(gazeStatus: .agent, phase: .focusWaiting,
                modeName: "Original input", language: language)
            XCTAssertEqual(idle.title, GazeAgentStatus.agent.title(english: language == .en))
        }
    }

    /// Mode text and the original queue count coexist without using a colored indicator.
    func testAgentBadgeRetainsCountAndCountdownPriority() {
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 0, sessionCount: 2,
                                                   agentEngaged: true), .agent(2))
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 4, sessionCount: 2,
                                                   agentEngaged: true), .quietCalibration(4))
        XCTAssertEqual(CameraCompanionBadge.agent(0).text(language: .zh), "Agent")
        XCTAssertTrue(CameraCompanionBadge.agent(2).text(language: .en).contains("2"))
        XCTAssertTrue(CameraCompanionBadge.agent(2).accessibilityLabel(language: .zh).contains("Agent 模式"))
        XCTAssertTrue(CameraCompanionBadge.agent(2).accessibilityLabel(language: .en).contains("Agent mode"))
    }

    /// A wider Agent label must not make the gaze target disappear in a crowded menu strip.
    func testStatusFallsBackBeforeMovingOrShrinkingThePersonalAgent() throws {
        let anchor = NSRect(x: 719, y: 1076.5, width: 36, height: 28)
        let narrow = try XCTUnwrap(CameraCompanionSurfaceLayout.placement(badge: .agent(2)) { preferred, _ in
            guard preferred.width <= 40 else { return nil }
            return CameraCompanionLayout(frame: anchor, compact: false)
        })
        XCTAssertEqual(narrow.layout.frame, anchor)
        XCTAssertEqual(narrow.badge, .none)
        let roomy = try XCTUnwrap(CameraCompanionSurfaceLayout.placement(badge: .agent(2)) { preferred, _ in
            CameraCompanionLayout(frame: NSRect(x: anchor.maxX - preferred.width, y: anchor.minY,
                                               width: preferred.width, height: anchor.height), compact: false)
        })
        XCTAssertEqual(roomy.badge, .agent(2))
        XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: roomy.layout.frame,
                                                               badge: roomy.badge), anchor)
    }

    /// Calibration is explicit and cannot silently enable a paused microphone or camera.
    func testSetupPreservesPrerequisiteOptInsAndCurrentRecording() {
        XCTAssertEqual(PersonalAgentSetupPolicy.issue(phase: .recording, automaticDictationEnabled: true,
                                                     lookEnabled: true, cameraState: .attentive), .recordingBusy)
        XCTAssertEqual(PersonalAgentSetupPolicy.issue(phase: .hidden, automaticDictationEnabled: false,
                                                     lookEnabled: true, cameraState: .attentive), .automaticDictationDisabled)
        XCTAssertEqual(PersonalAgentSetupPolicy.issue(phase: .hidden, automaticDictationEnabled: true,
                                                     lookEnabled: false, cameraState: .attentive), .lookToSpeakDisabled)
        XCTAssertEqual(PersonalAgentSetupPolicy.issue(phase: .hidden, automaticDictationEnabled: true,
                                                     lookEnabled: true, cameraState: .permissionDenied), .companionUnavailable)
        XCTAssertNil(PersonalAgentSetupPolicy.issue(phase: .focusWaiting, automaticDictationEnabled: true,
                                                   lookEnabled: true, cameraState: .attentive))
    }
}
