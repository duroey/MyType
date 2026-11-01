import XCTest
@testable import Type4Me

final class NoiseFloorCalibrationRunTests: XCTestCase {
    /// Turning Auto Focus off revokes an old run even after the feature is enabled again.
    func testCancelledRunCannotCommitAfterAnotherRunStarts() {
        let old = NoiseFloorCalibrationRun()
        old.cancel()
        let current = NoiseFloorCalibrationRun()
        var writes = 0
        XCTAssertFalse(old.commitIfActive { writes += 1 })
        XCTAssertTrue(current.commitIfActive { writes += 1 })
        XCTAssertEqual(writes, 1)
    }

    /// A completed measurement can commit while it still owns its result.
    func testActiveRunCanCommitAndCancellationIsIdempotent() {
        let run = NoiseFloorCalibrationRun()
        var writes = 0
        XCTAssertTrue(run.commitIfActive { writes += 1 })
        run.cancel()
        run.cancel()
        XCTAssertFalse(run.isActive)
        XCTAssertFalse(run.commitIfActive { writes += 1 })
        XCTAssertEqual(writes, 1)
    }

    /// Cancelling before the sampling wait cannot leave a delayed child task running.
    func testCancelBeforeWaitDoesNotCollectSamples() async {
        let run = NoiseFloorCalibrationRun()
        run.cancel()
        let completed = await run.wait(duration: 1)
        XCTAssertFalse(completed)
    }

    /// Parent task cancellation wakes the measurement without touching any hardware.
    func testParentCancellationRevokesWaitAndResult() async {
        let run = NoiseFloorCalibrationRun()
        let task = Task { await run.wait(duration: 1) }
        task.cancel()
        let completed = await task.value
        XCTAssertFalse(completed)
        XCTAssertFalse(run.commitIfActive { XCTFail("A cancelled wait cannot publish a result") })
    }

    /// Disabling the parent after measurement still invalidates a queued UI result.
    func testCompletedWaitCanBeRevokedBeforeResultDelivery() async {
        let run = NoiseFloorCalibrationRun()
        let completed = await run.wait(duration: 0.001)
        XCTAssertTrue(completed)
        run.cancel()
        XCTAssertFalse(run.commitIfActive { XCTFail("A completed old result must remain revoked") })
    }
}
