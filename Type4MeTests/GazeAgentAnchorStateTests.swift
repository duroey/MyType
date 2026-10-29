import AppKit
import XCTest
@testable import Type4Me

/// Uses only window rectangles and display identifiers, without opening a window.
final class GazeAgentAnchorStateTests: XCTestCase {
    private let displayID: UInt32 = 1
    private let screenFrame = NSRect(x: 0, y: 0, width: 1710, height: 1107)
    private let actualWindow = NSRect(x: 695, y: 1076, width: 60, height: 28)

    /// WindowServer rounding must not look like movement during repeated publication.
    func testRepeatedActualGeometryKeepsTheCalibrationVersionDespiteFractionalRequests() {
        var state = GazeAgentAnchorState()
        let actual = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: actualWindow, badge: .sessions(1))
        state.update(frame: actual, displayID: displayID, screenFrame: screenFrame)
        let frozenVersion = state.generation
        let frozenVisibility = state.visibilityGeneration

        for requestedY in [1076.5, 1076.25, 1076.75] {
            let requested = NSRect(x: actualWindow.minX, y: requestedY,
                                   width: actualWindow.width, height: actualWindow.height)
            XCTAssertNotEqual(requested, actualWindow)
            // Both the normal refresh and calibration entry publish the actual window.
            state.update(frame: actual, displayID: displayID, screenFrame: screenFrame)
            XCTAssertEqual(state.generation, frozenVersion)
            XCTAssertEqual(state.visibilityGeneration, frozenVisibility)
            XCTAssertEqual(state.frame, actual)
        }
    }

    /// A different badge may resize the panel while leaving its physical target fixed.
    func testBadgeChangesKeepThePhysicalCharacterVersion() {
        var state = GazeAgentAnchorState()
        let counted = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: actualWindow, badge: .sessions(1))
        state.update(frame: counted, displayID: displayID, screenFrame: screenFrame)
        let frozenVersion = state.generation
        let agentWindow = NSRect(x: 667, y: actualWindow.minY, width: 88, height: 28)
        let engaged = CameraCompanionSurfaceLayout.puppyFrame(panelFrame: agentWindow, badge: .agent(1))

        state.update(frame: engaged, displayID: displayID, screenFrame: screenFrame)

        XCTAssertEqual(engaged, counted)
        XCTAssertEqual(state.generation, frozenVersion)
    }

    /// Real movement, resize, display changes and screen geometry changes still revoke calibration.
    func testActualGeometryChangesAdvanceTheVersion() {
        let original = NSRect(x: 719, y: 1076, width: 36, height: 28)
        let changedFrames = [
            original.offsetBy(dx: 1, dy: 0), original.offsetBy(dx: 0, dy: 1),
            NSRect(x: original.minX, y: original.minY, width: 37, height: 28),
            NSRect(x: original.minX, y: original.minY, width: 36, height: 29),
        ]
        for changed in changedFrames {
            var state = GazeAgentAnchorState()
            state.update(frame: original, displayID: displayID, screenFrame: screenFrame)
            let frozenVersion = state.generation
            state.update(frame: changed, displayID: displayID, screenFrame: screenFrame)
            XCTAssertGreaterThan(state.generation, frozenVersion)
        }
        var state = GazeAgentAnchorState()
        state.update(frame: original, displayID: displayID, screenFrame: screenFrame)
        let firstVersion = state.generation
        state.update(frame: original, displayID: 2, screenFrame: screenFrame)
        XCTAssertGreaterThan(state.generation, firstVersion)
        let secondVersion = state.generation
        state.update(frame: original, displayID: 2,
                     screenFrame: NSRect(x: 0, y: 0, width: 1710, height: 1108))
        XCTAssertGreaterThan(state.generation, secondVersion)
    }

    /// Losing and regaining the same anchor still revokes an in-progress calibration.
    func testVisibilityLossCannotBeHiddenByReappearingAtTheSamePosition() {
        var state = GazeAgentAnchorState()
        let original = NSRect(x: 719, y: 1076, width: 36, height: 28)
        state.update(frame: original, displayID: displayID, screenFrame: screenFrame)
        let frozenVersion = state.generation
        let frozenVisibility = state.visibilityGeneration

        state.update(frame: nil, displayID: nil, screenFrame: nil)
        XCTAssertNil(state.frame)
        XCTAssertGreaterThan(state.visibilityGeneration, frozenVisibility)
        state.update(frame: original, displayID: displayID, screenFrame: screenFrame)

        XCTAssertEqual(state.generation, frozenVersion)
        XCTAssertEqual(state.visibilityGeneration, frozenVisibility + 2)
    }
}
