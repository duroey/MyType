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
        XCTAssertEqual(layout?.frame.size, NSSize(width: 30, height: 24))
    }

    /// Preserves menu text by shrinking to a dot when only a small gap remains.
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
            preferredSize: NSSize(width: 30, height: 24), compactSize: NSSize(width: 14, height: 18),
            screenFrame: screen, visibleFrame: NSRect(x: -1920, y: -100, width: 1920, height: 1056),
            safeAreaTop: 0, menuBarHeight: 24, auxiliaryLeftArea: nil, auxiliaryRightArea: nil,
            occupiedMenuFrames: [], backingScale: 1
        )
        XCTAssertNotNil(layout)
        XCTAssertLessThan(layout?.frame.maxX ?? 0, screen.midX)
        XCTAssertGreaterThanOrEqual(layout?.frame.minY ?? 0, screen.maxY - 24)
        XCTAssertTrue(screen.contains(layout?.frame ?? .zero))
    }

    /// Auto-hiding a non-notched menu must not move the companion onto full-screen content.
    func testHiddenExternalMenuDoesNotCoverContent() {
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertNil(CameraCompanionGeometry.layout(
            preferredSize: NSSize(width: 30, height: 24), compactSize: NSSize(width: 14, height: 18),
            screenFrame: screen, visibleFrame: screen, safeAreaTop: 0, menuBarHeight: 24,
            auxiliaryLeftArea: nil, auxiliaryRightArea: nil, occupiedMenuFrames: [], backingScale: 2
        ))
    }

    /// Provides a fixed notched-display fixture without opening a native window.
    private func placement(menus: [NSRect]?) -> CameraCompanionLayout? {
        CameraCompanionGeometry.layout(
            preferredSize: NSSize(width: 30, height: 24), compactSize: NSSize(width: 14, height: 18),
            screenFrame: NSRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: NSRect(x: 0, y: 40, width: 1600, height: 922),
            safeAreaTop: 38, menuBarHeight: 24,
            auxiliaryLeftArea: NSRect(x: 0, y: 962, width: 700, height: 38),
            auxiliaryRightArea: NSRect(x: 900, y: 962, width: 700, height: 38),
            occupiedMenuFrames: menus, backingScale: 2
        )
    }
}
