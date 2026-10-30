import XCTest
@testable import Type4Me

@MainActor
final class FocusMicrophonePermissionGateTests: XCTestCase {
    /// First launch waits for authorization without resetting or opening a driver.
    func testInitialMissingPermissionNeverRequestsAReset() {
        var gate = FocusMicrophonePermissionGate()
        var resetCalls = 0
        for _ in 0..<3 {
            XCTAssertFalse(gate.prepareForCapture(hasPermission: false) {
                resetCalls += 1
                return true
            })
        }
        XCTAssertEqual(resetCalls, 0)
        XCTAssertTrue(gate.isWaitingForPermission)
        XCTAssertFalse(gate.hasPendingPermissionFailure)
    }

    /// Granting permission after the preflight wait needs no failed-driver recovery.
    func testInitialGrantBecomesReadyWithoutResettingHardware() {
        var gate = FocusMicrophonePermissionGate()
        XCTAssertFalse(gate.prepareForCapture(hasPermission: false) {
            XCTFail("Unapproved capture must not reset hardware")
            return false
        })
        XCTAssertTrue(gate.prepareForCapture(hasPermission: true) {
            XCTFail("Preflight did not start a driver, so there is no failure to reset")
            return false
        })
        XCTAssertFalse(gate.isWaitingForPermission)
    }

    /// A real permission failure remains suspended while permission is still absent.
    func testPermissionFailureDoesNotResetBeforeAuthorization() {
        var gate = FocusMicrophonePermissionGate()
        gate.recordCaptureFailure(AudioCaptureError.microphonePermissionDenied)
        XCTAssertTrue(gate.hasPendingPermissionFailure)
        XCTAssertFalse(gate.prepareForCapture(hasPermission: false) {
            XCTFail("Missing permission cannot authorize recovery")
            return true
        })
        XCTAssertTrue(gate.hasPendingPermissionFailure)
    }

    /// Recovery waits for cleanup, clears its pending state once, and does not repeatedly reset.
    func testPermissionFailureWaitsForCleanupAndResetsOnce() {
        var gate = FocusMicrophonePermissionGate()
        gate.recordCaptureFailure(AudioCaptureError.microphonePermissionDenied)
        var resetCalls = 0
        XCTAssertFalse(gate.prepareForCapture(hasPermission: true) {
            resetCalls += 1
            return false
        })
        XCTAssertTrue(gate.hasPendingPermissionFailure)
        XCTAssertTrue(gate.isWaitingForPermission)
        XCTAssertTrue(gate.prepareForCapture(hasPermission: true) {
            resetCalls += 1
            return true
        })
        XCTAssertEqual(resetCalls, 2)
        XCTAssertFalse(gate.hasPendingPermissionFailure)
        XCTAssertFalse(gate.isWaitingForPermission)
        XCTAssertTrue(gate.prepareForCapture(hasPermission: true) {
            XCTFail("Completed permission recovery must not reset the next capture")
            return true
        })
    }

    /// Toggling authorization cannot re-arm a monitor suspended by an ordinary hardware fault.
    func testPermissionChangesNeverResetOrdinaryHardwareFailures() {
        let failures: [Error] = [
            AudioCaptureError.converterCreationFailed,
            AudioCaptureError.noInputDevice,
            AudioCaptureError.preferredInputDeviceUnavailable,
            FocusAudioMonitor.Failure.startTimedOut,
            FocusAudioMonitor.Failure.stopTimedOut,
        ]
        for failure in failures {
            var gate = FocusMicrophonePermissionGate()
            gate.recordCaptureFailure(failure)
            XCTAssertFalse(gate.prepareForCapture(hasPermission: false) {
                XCTFail("Authorization loss must not reset a failed driver")
                return true
            })
            XCTAssertTrue(gate.prepareForCapture(hasPermission: true) {
                XCTFail("An ordinary driver failure must remain suspended")
                return true
            })
            XCTAssertFalse(gate.hasPendingPermissionFailure)
        }
    }
}
