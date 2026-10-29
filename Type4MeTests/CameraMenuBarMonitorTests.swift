import AppKit
import XCTest
@testable import Type4Me

/// Pure rectangle fixtures do not read a real menu, camera or microphone.
final class CameraMenuBarMonitorTests: XCTestCase {
    /// A ready local menu snapshot replaces the old owner without hiding the gaze target.
    func testImmediateSnapshotDoesNotPublishATransientMissingAnchor() {
        for requested in [false, true] {
            XCTAssertFalse(CameraMenuBarMonitor.shouldInvalidateSnapshot(
                requested: requested, currentOwner: 1, incomingOwner: 2, hasImmediateGeometry: true))
        }
    }

    /// Unknown foreign menu geometry still revokes placement when ownership changes.
    func testUnknownChangedOwnerStillInvalidatesOldMetadata() {
        XCTAssertTrue(CameraMenuBarMonitor.shouldInvalidateSnapshot(
            requested: false, currentOwner: 1, incomingOwner: 2, hasImmediateGeometry: false))
        XCTAssertTrue(CameraMenuBarMonitor.shouldInvalidateSnapshot(
            requested: true, currentOwner: 1, incomingOwner: 1, hasImmediateGeometry: false))
    }

    /// A quiet recheck of the same owner may retain its last reliable snapshot.
    func testSameOwnerQuietRefreshRetainsReliableMetadata() {
        XCTAssertFalse(CameraMenuBarMonitor.shouldInvalidateSnapshot(
            requested: false, currentOwner: 1, incomingOwner: 1, hasImmediateGeometry: false))
    }

    /// An explicitly empty menu differs from items whose positions are unavailable.
    func testInvisibleItemsDoNotBecomeAnEmptyMenu() {
        XCTAssertEqual(CameraMenuBarMonitor.reliableMenuFrames([]), [])
        XCTAssertNil(CameraMenuBarMonitor.reliableMenuFrames([.zero]))
    }

    /// A valid visible item survives a hidden neighboring item.
    func testVisibleMenuGeometryIsRetained() {
        let visible = NSRect(x: 10, y: 100, width: 45, height: 24)
        XCTAssertEqual(CameraMenuBarMonitor.reliableMenuFrames([.zero, visible]), [visible])
    }

    /// Corrupt or unbounded metadata must not authorize drawing over an unknown menu.
    func testInvalidAndOversizedSnapshotsAreRejected() {
        XCTAssertNil(CameraMenuBarMonitor.reliableMenuFrames([
            NSRect(x: CGFloat.infinity, y: 0, width: 10, height: 24),
        ]))
        XCTAssertNil(CameraMenuBarMonitor.reliableMenuFrames([
            NSRect(x: 0, y: 0, width: -10, height: 24),
        ]))
        XCTAssertNil(CameraMenuBarMonitor.reliableMenuFrames(
            Array(repeating: NSRect(x: 0, y: 0, width: 10, height: 24), count: 25)
        ))
    }
}
