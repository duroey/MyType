import AppKit
import XCTest
@testable import Type4Me

final class PersonalAgentInteractionTests: XCTestCase {
    /// An idle mode selection never claims an active Agent sentence or destination.
    func testInactivePhasesDoNotClaimAgentEngagementOrUtteranceFeedback() {
        for phase in [FloatingBarPhase.hidden, .focusWaiting, .done, .error] {
            for modeID in [ProcessingMode.directId, ProcessingMode.agentRouterModeId, ProcessingMode.agentModeId] {
                XCTAssertFalse(PersonalAgentEngagement.resolve(phase: phase, modeID: modeID))
            }
            for language in [AppLanguage.zh, .en] {
                XCTAssertNil(PersonalAgentFeedback.resolve(phase: phase, modeName: "Agent", language: language))
            }
        }
    }

    /// Only an active sentence captured in either Agent mode receives the Agent badge.
    func testActiveSentenceUsesItsCapturedMode() {
        for phase in [FloatingBarPhase.preparing, .recording, .processing, .recovering] {
            for modeID in [ProcessingMode.agentRouterModeId, ProcessingMode.agentModeId] {
                XCTAssertTrue(PersonalAgentEngagement.resolve(phase: phase, modeID: modeID))
            }
            XCTAssertFalse(PersonalAgentEngagement.resolve(phase: phase, modeID: ProcessingMode.directId))
        }
    }

    /// Destination feedback preserves custom names and distinguishes preparation from capture.
    func testFeedbackUsesTheCapturedModeInBothLanguages() throws {
        for language in [AppLanguage.zh, .en] {
            let ordinary = try XCTUnwrap(PersonalAgentFeedback.resolve(phase: .recording,
                modeName: "Original input", language: language))
            XCTAssertTrue(ordinary.title.contains("Original input"))
            XCTAssertFalse(ordinary.title.contains("可以开口"))
            XCTAssertFalse(ordinary.title.contains("You can speak"))
            XCTAssertTrue(ordinary.help.contains(language == .zh ? "已锁定" : "keeps its destination"))
            let agent = try XCTUnwrap(PersonalAgentFeedback.resolve(phase: .processing,
                modeName: "Agent", language: language))
            XCTAssertTrue(agent.title.contains("Agent"))
            let preparing = try XCTUnwrap(PersonalAgentFeedback.resolve(phase: .preparing,
                modeName: "Agent", language: language))
            XCTAssertTrue(preparing.help.contains(language == .zh ? "录音开始后" : "once recording starts"))
        }
        XCTAssertNotEqual(PersonalAgentFeedback.resolve(phase: .recording, modeName: "Agent", language: .zh),
                          PersonalAgentFeedback.resolve(phase: .recording, modeName: "Agent", language: .en))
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

    /// A wider Agent label must not move or hide the character in a crowded menu strip.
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
}
