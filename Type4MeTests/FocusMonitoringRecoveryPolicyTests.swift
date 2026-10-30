import XCTest
@testable import Type4Me

final class FocusMonitoringRecoveryPolicyTests: XCTestCase {
    /// Ordinary focus polls do not reset a driver suspended after a hardware fault.
    func testNoRequestCannotResetOrRestart() {
        var policy = FocusMonitoringRecoveryPolicy()
        XCTAssertFalse(policy.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertFalse(policy.completeIfReleased {
            XCTFail("An ordinary poll must not reset a failed driver")
            return true
        })
        XCTAssertFalse(policy.isPending)
    }

    /// Device changes and explicit retries wait for the current sentence without cutting audio.
    func testRecordingOwnershipDefersOneCoalescedRecovery() {
        var policy = FocusMonitoringRecoveryPolicy()
        policy.request()
        policy.request()
        XCTAssertTrue(policy.isPending)
        XCTAssertFalse(policy.beginIfPossible(recordingOwnsAudio: true))
        XCTAssertFalse(policy.completeIfReleased {
            XCTFail("The current recording still owns its original capture")
            return true
        })
        XCTAssertTrue(policy.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertFalse(policy.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertTrue(policy.completeIfReleased { true })
        XCTAssertFalse(policy.isPending)
    }

    /// Cleanup may finish after the explicit request; readiness grants exactly one retry.
    func testBusyCleanupRetainsRequestUntilReleased() {
        var policy = FocusMonitoringRecoveryPolicy()
        policy.request()
        XCTAssertTrue(policy.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertFalse(policy.completeIfReleased { false })
        XCTAssertTrue(policy.isPending)
        policy.request()
        XCTAssertFalse(policy.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertTrue(policy.completeIfReleased { true })
        XCTAssertFalse(policy.completeIfReleased {
            XCTFail("A failed retry requires another explicit request")
            return true
        })
    }

    /// Turning Auto Focus off cancels a previously deferred recovery.
    func testStopCancelsDeferredRequest() {
        var policy = FocusMonitoringRecoveryPolicy()
        policy.request()
        policy.cancel()
        XCTAssertFalse(policy.isPending)
        XCTAssertFalse(policy.beginIfPossible(recordingOwnsAudio: false))
    }
}
