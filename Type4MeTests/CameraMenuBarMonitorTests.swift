import AppKit
import XCTest
@testable import Type4Me

/// Pure rectangle fixtures do not read a real menu, camera or microphone.
final class CameraMenuBarMonitorTests: XCTestCase {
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
