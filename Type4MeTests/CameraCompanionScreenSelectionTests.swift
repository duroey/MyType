import XCTest
@testable import Type4Me

final class CameraCompanionScreenSelectionTests: XCTestCase {
    private typealias Candidate = CameraCompanionScreenSelection.Candidate

    /// A non-notched built-in display remains preferred over focused and notched external displays.
    func testBuiltInDisplayHasPriority() {
        let selected = CameraCompanionScreenSelection.displayID(
            candidates: [
                Candidate(displayID: 1, isBuiltIn: false, hasNotch: true),
                Candidate(displayID: 2, isBuiltIn: true, hasNotch: false),
                Candidate(displayID: 3, isBuiltIn: false, hasNotch: false),
            ], previousDisplayID: 1, mainDisplayID: 3
        )
        XCTAssertEqual(selected, 2)
    }

    /// Notch geometry is the next camera hint when no built-in display is available.
    func testNotchedDisplayPrecedesExternalFallback() {
        let selected = CameraCompanionScreenSelection.displayID(
            candidates: [
                Candidate(displayID: 1, isBuiltIn: false, hasNotch: false),
                Candidate(displayID: 2, isBuiltIn: false, hasNotch: true),
            ], previousDisplayID: 1, mainDisplayID: 1
        )
        XCTAssertEqual(selected, 2)
    }

    /// Ordinary external screens keep the last valid placement when keyboard focus moves.
    func testPreviousExternalDisplaySurvivesMainWindowChanges() {
        let selected = CameraCompanionScreenSelection.displayID(
            candidates: [
                Candidate(displayID: 1, isBuiltIn: false, hasNotch: false),
                Candidate(displayID: 2, isBuiltIn: false, hasNotch: false),
            ], previousDisplayID: 1, mainDisplayID: 2
        )
        XCTAssertEqual(selected, 1)
    }

    /// Disconnecting the selected screen chooses the currently available main screen.
    func testDisconnectedPreviousDisplayFallsBackToMain() {
        let selected = CameraCompanionScreenSelection.displayID(
            candidates: [
                Candidate(displayID: 2, isBuiltIn: false, hasNotch: false),
                Candidate(displayID: 3, isBuiltIn: false, hasNotch: false),
            ], previousDisplayID: 1, mainDisplayID: 3
        )
        XCTAssertEqual(selected, 3)
    }

    /// A missing main or previous identifier cannot select a disconnected display.
    func testUnavailableIdentifiersFallBackToFirstConnectedDisplay() {
        let selected = CameraCompanionScreenSelection.displayID(
            candidates: [Candidate(displayID: 2, isBuiltIn: false, hasNotch: false)],
            previousDisplayID: 1, mainDisplayID: 3
        )
        XCTAssertEqual(selected, 2)
    }

    /// A temporarily empty display inventory has no unsafe stale fallback.
    func testNoDisplaysReturnsNoSelection() {
        XCTAssertNil(CameraCompanionScreenSelection.displayID(
            candidates: [], previousDisplayID: 1, mainDisplayID: 2
        ))
    }
}
