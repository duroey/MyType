import AppKit
import XCTest
@testable import Type4Me

final class CameraCompanionGeometryTests: XCTestCase {
    /// Places the full character left of the physical notch and outside document space.
    func testCharacterFitsInsideMenuStripLeftOfNotch() {
        let layout = placement(menus: [])
        XCTAssertNotNil(layout)
        XCTAssertEqual(layout?.compact, false)
        XCTAssertEqual(layout?.frame.maxX, 692)
        XCTAssertGreaterThanOrEqual(layout?.frame.minY ?? 0, 962)
        XCTAssertLessThanOrEqual(layout?.frame.maxY ?? 0, 1000)
        XCTAssertEqual(layout?.frame.size, NSSize(width: 36, height: 28))
    }

    /// Preserves menu text by using a compact head when only a small gap remains.
    func testCrowdedMenusUseCompactPlacement() {
        let layout = placement(menus: [NSRect(x: 0, y: 962, width: 670, height: 38)])
        XCTAssertEqual(layout?.compact, true)
        XCTAssertEqual(layout?.frame.width, 14)
        XCTAssertGreaterThan(layout?.frame.minX ?? 0, 673)
    }

    /// Refuses to draw on menu text rather than falling into application content.
    func testCompletelyOccupiedGapHasNoPlacement() {
        XCTAssertNil(placement(menus: [NSRect(x: 0, y: 962, width: 700, height: 38)]))
    }

    /// Unknown menu occupancy cannot be treated as permission to cover possible text.
    func testUnknownMenuSnapshotWaitsForSafeGeometry() {
        XCTAssertNil(placement(menus: nil))
    }

    /// A display without a notch can use its visible menu strip near the virtual camera.
    func testExternalDisplayUsesItsOwnMenuStrip() {
        let screen = NSRect(x: -1920, y: -100, width: 1920, height: 1080)
        let layout = CameraCompanionGeometry.layout(
            preferredSize: CameraCompanionPuppyStyle.preferredSize, compactSize: CameraCompanionPuppyStyle.compactSize,
            screenFrame: screen, visibleFrame: NSRect(x: -1920, y: -100, width: 1920, height: 1056),
            safeAreaTop: 0, menuBarHeight: 24, auxiliaryLeftArea: nil, auxiliaryRightArea: nil,
            occupiedMenuFrames: [], backingScale: 1
        )
        XCTAssertNotNil(layout)
        XCTAssertLessThan(layout?.frame.maxX ?? 0, screen.midX)
        XCTAssertGreaterThanOrEqual(layout?.frame.minY ?? 0, screen.maxY - 24)
        XCTAssertTrue(screen.contains(layout?.frame ?? .zero))
        XCTAssertEqual(layout?.frame.height, 23)
        XCTAssertEqual(layout?.compact, false)
    }

    /// A short Retina menu strip keeps only half a point of outer padding per side.
    func testNonNotchedRetinaMenuUsesItsAvailableHeight() throws {
        for menuHeight: CGFloat in [22, 24] {
            let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
            let layout = try XCTUnwrap(CameraCompanionGeometry.layout(
                preferredSize: CameraCompanionPuppyStyle.preferredSize,
                compactSize: CameraCompanionPuppyStyle.compactSize,
                screenFrame: screen,
                visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900 - menuHeight),
                safeAreaTop: 0, menuBarHeight: menuHeight,
                auxiliaryLeftArea: nil, auxiliaryRightArea: nil,
                occupiedMenuFrames: [], backingScale: 2
            ))
            XCTAssertFalse(layout.compact)
            XCTAssertEqual(layout.frame.width, 36)
            XCTAssertEqual(layout.frame.height, menuHeight - 1)
            XCTAssertEqual(layout.frame.maxY, screen.maxY - 0.5)
            XCTAssertEqual(layout.frame.minY, screen.maxY - menuHeight + 0.5)
            XCTAssertEqual(layout.frame.maxX, screen.midX - 8)
        }
    }

    /// Auto-hiding a non-notched menu must not move the companion onto full-screen content.
    func testHiddenExternalMenuDoesNotCoverContent() {
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertNil(CameraCompanionGeometry.layout(
            preferredSize: CameraCompanionPuppyStyle.preferredSize, compactSize: CameraCompanionPuppyStyle.compactSize,
            screenFrame: screen, visibleFrame: screen, safeAreaTop: 0, menuBarHeight: 24,
            auxiliaryLeftArea: nil, auxiliaryRightArea: nil, occupiedMenuFrames: [], backingScale: 2
        ))
    }

    /// A larger face grows downward and leftward from the same camera edge, with its count intact.
    func testAttentionExpansionKeepsTheCameraEdgeAndCount() throws {
        let screen = NSRect(x: -1600, y: 100, width: 1600, height: 900)
        let visible = NSRect(x: -1600, y: 100, width: 1600, height: 876)
        let resting = CameraCompanionLayout(frame: NSRect(x: -868, y: 976.5, width: 60, height: 23), compact: false)
        let badge = CameraCompanionBadge.sessions(3)
        let expanded = try XCTUnwrap(CameraCompanionGeometry.expandedLayout(
            from: resting, badge: badge, screenFrame: screen, visibleFrame: visible,
            menuBarHeight: 24, occupiedMenuFrames: []
        ))
        let puppy = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: expanded.frame, badge: badge)
        XCTAssertEqual(puppy.size, NSSize(width: 56, height: 50))
        XCTAssertEqual(puppy.maxX, resting.frame.maxX)
        XCTAssertEqual(puppy.maxY, resting.frame.maxY)
        XCTAssertEqual(expanded.frame.width - puppy.width, CameraCompanionSurfaceLayout.statusWidth(for: badge))
        XCTAssertTrue(screen.contains(expanded.frame))
    }

    /// Compact, crowded, hidden or unknown menus never grant extra space below the menu strip.
    func testAttentionExpansionRequiresFreshSpaceForBothPuppyAndVisibleBadge() {
        let screen = NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let visible = NSRect(x: 0, y: 0, width: 1600, height: 962)
        let resting = NSRect(x: 632, y: 967, width: 60, height: 28)
        let menu = NSRect(x: 0, y: 962, width: 620, height: 38)
        func expansion(compact: Bool = false, visibleFrame: NSRect, menus: [NSRect]?) -> CameraCompanionLayout? {
            CameraCompanionGeometry.expandedLayout(
                from: CameraCompanionLayout(frame: resting, compact: compact), badge: .sessions(3),
                screenFrame: screen, visibleFrame: visibleFrame, menuBarHeight: 24, occupiedMenuFrames: menus
            )
        }
        XCTAssertNil(expansion(visibleFrame: visible, menus: [menu]))
        XCTAssertNil(expansion(compact: true, visibleFrame: visible, menus: []))
        XCTAssertNil(expansion(visibleFrame: visible, menus: nil))
        XCTAssertNil(expansion(visibleFrame: screen, menus: []))
    }

    /// Provides a fixed notched-display fixture without opening a native window.
    private func placement(menus: [NSRect]?) -> CameraCompanionLayout? {
        CameraCompanionGeometry.layout(
            preferredSize: CameraCompanionPuppyStyle.preferredSize, compactSize: CameraCompanionPuppyStyle.compactSize,
            screenFrame: NSRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: NSRect(x: 0, y: 40, width: 1600, height: 922),
            safeAreaTop: 38, menuBarHeight: 24,
            auxiliaryLeftArea: NSRect(x: 0, y: 962, width: 700, height: 38),
            auxiliaryRightArea: NSRect(x: 900, y: 962, width: 700, height: 38),
            occupiedMenuFrames: menus, backingScale: 2
        )
    }
}
