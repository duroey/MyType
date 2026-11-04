import XCTest
@testable import Type4Me

final class ModifierTapStateTests: XCTestCase {
    func testModifierTapFiresWhenReleasedWithoutComboKey() {
        var state = ModifierTapState()

        state.pressTarget()

        XCTAssertTrue(state.releaseTarget())
    }

    func testModifierTapDoesNotFireAfterComboKey() {
        var state = ModifierTapState()

        state.pressTarget()
        state.markNonModifierKeyDown()

        XCTAssertFalse(state.releaseTarget())
    }

    func testEscapeDelegatesToAppEvenWithoutHotkeyRecordingState() {
        let manager = HotkeyManager()
        var callCount = 0
        manager.onESCAbort = {
            callCount += 1
            return true
        }

        XCTAssertTrue(manager.handleEscapeAbort())
        XCTAssertEqual(callCount, 1)
    }

    /// The global handler declines standby Escape while retaining cancellation after capture starts.
    func testEscapePassesThroughStandbyAndHandlesAnActiveCapture() {
        let manager = HotkeyManager()
        var phase = FloatingBarPhase.focusWaiting
        var cancellations = 0
        manager.onESCAbort = {
            guard EscapeAbortAction.action(for: phase) == .cancelActiveSession else { return false }
            cancellations += 1
            return true
        }

        XCTAssertFalse(manager.handleEscapeAbort())
        XCTAssertEqual(cancellations, 0)

        phase = .recording
        XCTAssertTrue(manager.handleEscapeAbort())
        XCTAssertEqual(cancellations, 1)
    }
}
