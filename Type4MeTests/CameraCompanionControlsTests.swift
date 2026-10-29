import AppKit
import XCTest
@testable import Type4Me

final class CameraCompanionControlsTests: XCTestCase {
    /// Preserves the original countdown priority without inventing unread-message counts.
    func testBadgeUsesQuietCalibrationBeforeWorkingSessions() {
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 4, sessionCount: 2), .quietCalibration(4))
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 0, sessionCount: 2), .sessions(2))
        XCTAssertEqual(CameraCompanionBadge.resolve(calibrationSeconds: 0, sessionCount: 0), .none)
        XCTAssertEqual(CameraCompanionBadge.sessions(140).text(language: .en), "99+")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(4).text(language: .zh), "4秒")
        XCTAssertEqual(CameraCompanionBadge.quietCalibration(4).text(language: .en), "4s")
    }

    /// Refreshes visible semantics for both product languages without restarting the app.
    func testBadgeDescriptionsFollowTheSuppliedLanguage() {
        for badge in [CameraCompanionBadge.quietCalibration(4), .sessions(2)] {
            let zh = badge.accessibilityLabel(language: .zh)
            let en = badge.accessibilityLabel(language: .en)
            XCTAssertFalse(zh.isEmpty)
            XCTAssertFalse(en.isEmpty)
            XCTAssertNotEqual(zh, en)
            XCTAssertEqual(zh, badge.accessibilityLabel(language: .zh))
        }
        XCTAssertTrue(CameraCompanionBadge.sessions(2).accessibilityLabel(language: .zh).contains("会话"))
        XCTAssertFalse(CameraCompanionBadge.sessions(2).accessibilityLabel(language: .en).contains("unread"))
        XCTAssertTrue(CameraCompanionBadge.sessions(1).accessibilityLabel(language: .en).contains("1 Agent conversation "))
        XCTAssertTrue(CameraCompanionBadge.quietCalibration(1).accessibilityLabel(language: .en).contains("1 second remaining"))
    }

    /// Adding a count must not move the actual gaze target beside the camera.
    func testBadgeLeavesPhysicalPuppyAnchorUnchanged() {
        let puppy = NSRect(x: 719, y: 1076.5, width: 36, height: 28)
        let sized = CameraCompanionSurfaceLayout.panelSize(puppySize: puppy.size, badge: .sessions(2))
        let panel = NSRect(x: puppy.maxX - sized.width, y: puppy.minY, width: sized.width, height: sized.height)
        XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: panel, badge: .sessions(2)), puppy)
        XCTAssertEqual(CameraCompanionSurfaceLayout.puppyFrame(panelFrame: puppy, badge: .none), puppy)
        XCTAssertEqual(sized.height, puppy.height)
    }

    /// An external display's shorter menu strip must also constrain the hosted native view.
    func testExternalMenuHeightIsPreservedByThePuppySurface() throws {
        let screen = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let badge = CameraCompanionBadge.sessions(2)
        let layout = try XCTUnwrap(CameraCompanionGeometry.layout(
            preferredSize: CameraCompanionSurfaceLayout.panelSize(
                puppySize: CameraCompanionPuppyStyle.preferredSize, badge: badge),
            compactSize: CameraCompanionSurfaceLayout.panelSize(
                puppySize: CameraCompanionPuppyStyle.compactSize, badge: badge),
            screenFrame: screen, visibleFrame: NSRect(x: -1920, y: 0, width: 1920, height: 1056),
            safeAreaTop: 0, menuBarHeight: 24, auxiliaryLeftArea: nil, auxiliaryRightArea: nil,
            occupiedMenuFrames: [], backingScale: 2
        ))
        let puppySize = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: layout.frame, badge: badge).size
        XCTAssertEqual(puppySize.height, 20)
        XCTAssertEqual(CameraCompanionSurfaceLayout.panelSize(puppySize: puppySize, badge: badge), layout.frame.size)
    }

    /// The anchored queue stays below the companion and within any display's usable area.
    func testQueueAnchorClampsToDisplayAndKeepsItsTopDuringResize() {
        let layout = AgentInboxPanelLayout()
        let screen = NSRect(x: -1200, y: 100, width: 1200, height: 800)
        let anchor = NSRect(x: -80, y: 905, width: 36, height: 28)
        let one = layout.frame(contentHeight: 200, visibleFrame: screen, companionAnchor: anchor)
        let many = layout.frame(contentHeight: 2000, visibleFrame: screen, currentFrame: one,
                                companionAnchor: anchor)
        XCTAssertTrue(screen.contains(one))
        XCTAssertTrue(screen.contains(many))
        XCTAssertLessThanOrEqual(one.maxY, anchor.minY - layout.companionGap)
        XCTAssertEqual(one.maxY, many.maxY)
        let small = NSRect(x: 0, y: 0, width: 320, height: 480)
        XCTAssertTrue(small.contains(layout.frame(contentHeight: 700, visibleFrame: small,
                                                companionAnchor: NSRect(x: 12, y: 480, width: 36, height: 28))))
    }

    /// Explicit puppy clicks reveal or hide the same queue without requesting editor focus.
    @MainActor
    func testCompanionToggleIsPersistentNonactivatingAndDoesNotConsumeMessages() {
        let store = AgentInboxStore()
        var reasons: [AgentInboxPresentation] = []
        var closes = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { reasons.append($0) }, dismiss: { closes += 1 }
        )
        let anchor = NSRect(x: 719, y: 1076.5, width: 36, height: 28)
        controller.toggleFromCompanion(anchor: anchor)
        XCTAssertEqual(reasons, [.companionRequested])
        XCTAssertEqual(controller.companionAnchor, anchor)
        XCTAssertFalse(AgentInboxPresentation.companionRequested.requestsKeyboardFocus)
        XCTAssertFalse(AgentInboxPresentation.companionRequested.shouldHideWhenQuiet(items: []))
        controller.toggleFromCompanion(anchor: anchor)
        XCTAssertNil(controller.presentation)
        XCTAssertNil(controller.companionAnchor)
        XCTAssertEqual(closes, 1)
        XCTAssertTrue(store.items.isEmpty)
    }

    /// A temporary menu-layout gap must not dismiss a queue the user explicitly opened.
    @MainActor
    func testLosingCompanionAnchorKeepsExplicitQueuesVisible() {
        let controller = AgentInboxPanelController(
            storeProvider: { AgentInboxStore() }, present: { _ in }, dismiss: {}
        )
        controller.show()
        controller.updateCompanionAnchor(nil)
        XCTAssertEqual(controller.presentation, .userRequested)
        controller.toggleFromCompanion(anchor: NSRect(x: 100, y: 200, width: 36, height: 28))
        controller.updateCompanionAnchor(nil)
        XCTAssertEqual(controller.presentation, .companionRequested)
        XCTAssertEqual(controller.companionAnchor, NSRect(x: 100, y: 200, width: 36, height: 28))
    }
}
