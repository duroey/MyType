import XCTest
import os
@testable import Type4Me

final class NoiseFloorCalibrationRunTests: XCTestCase {
    /// Manual calibration needs all 24,000 PCM samples; startup time cannot replace the final frame.
    func testSampleWaitCompletesOnlyAfterAllFramesArrive() async {
        let run = NoiseFloorCalibrationRun()
        let requiredFrames = NoiseFloorCalibrationConfiguration.requiredFrames
        XCTAssertEqual(requiredFrames * AudioCaptureEngine.samplesPerFrame, 24_000)
        let samples = OSAllocatedUnfairLock(initialState: 74)
        let returned = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task {
            let result = await run.waitForSamples(
                requiredCount: requiredFrames, timeout: 1, sampleCount: { samples.withLock { $0 } }
            )
            returned.withLock { $0 = true }
            return result
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(returned.withLock { $0 }, "1.48 seconds of audio cannot complete a 1.5-second measurement")
        samples.withLock { $0 = 75 }
        let completed = await waiting.value
        XCTAssertTrue(completed)
        XCTAssertTrue(run.isActive)
    }

    /// A 1.48-second measurement times out without accepting a partial floor or cancelling ownership.
    func testSampleWaitTimesOutWithoutEnoughAudio() async {
        let run = NoiseFloorCalibrationRun()
        let completed = await run.waitForSamples(
            requiredCount: NoiseFloorCalibrationConfiguration.requiredFrames, timeout: 0.04, sampleCount: { 74 }
        )
        XCTAssertFalse(completed)
        XCTAssertTrue(run.isActive, "A sampling failure must remain distinguishable from user cancellation")
    }

    /// Switching off calibration promptly wakes a sample wait and prevents a late result.
    func testSampleWaitCancellationRejectsLaterFrames() async {
        let run = NoiseFloorCalibrationRun()
        let waiting = Task {
            await run.waitForSamples(
                requiredCount: NoiseFloorCalibrationConfiguration.requiredFrames, timeout: 1, sampleCount: { 0 }
            )
        }
        run.cancel()
        let completed = await waiting.value
        XCTAssertFalse(completed)
        XCTAssertFalse(run.commitIfActive { XCTFail("Cancelled calibration must not apply") })
    }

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
