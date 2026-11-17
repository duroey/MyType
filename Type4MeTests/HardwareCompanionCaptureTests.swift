import XCTest
import os
@testable import Type4Me

@MainActor
final class HardwareCompanionCaptureTests: XCTestCase {
    /// Verifies a source change cancels only live capture and stale input failures preserve its successor.
    func testSourceChangePreservesSealedAudioAndPolishing() async throws {
        let session = RecognitionSession()
        await session.prepareBufferedPipelineForTesting(processor: { _ in })
        let audio = Data(repeating: 1, count: AudioCaptureEngine.frameByteSize)
        let firstStarted = await session.startBufferedRecording(
            mode: .direct, initialAudioChunks: [audio], externalAudioInput: true
        )
        XCTAssertTrue(firstStarted)
        let firstSnapshot = await session.bufferedSnapshotForTesting()
        let first = try XCTUnwrap(firstSnapshot.activeID)
        await session.stopRecording()
        let sealed = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(sealed.pendingIDs, [first])
        let cancelledSealed = await session.cancelLiveCaptureForInputChange()
        XCTAssertFalse(cancelledSealed)

        let secondStarted = await session.startBufferedRecording(
            mode: .direct, initialAudioChunks: [audio], externalAudioInput: true
        )
        XCTAssertTrue(secondStarted)
        let secondSnapshot = await session.bufferedSnapshotForTesting()
        let second = try XCTUnwrap(secondSnapshot.activeID)
        await session.externalAudioInputDidFail(.hardwareCompanionUnavailable, expectedGeneration: first)
        let afterStaleFailure = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(afterStaleFailure.activeID, second)
        let cancelledLive = await session.cancelLiveCaptureForInputChange()
        XCTAssertTrue(cancelledLive)
        let afterSwitch = await session.bufferedSnapshotForTesting()
        XCTAssertNil(afterSwitch.activeID)
        XCTAssertEqual(afterSwitch.pendingIDs, [first])
        let workerState = await session.state
        XCTAssertEqual(workerState, .postProcessing)

        let thirdStarted = await session.startBufferedRecording(
            mode: .direct, initialAudioChunks: [audio], externalAudioInput: true
        )
        XCTAssertTrue(thirdStarted)
        let thirdSnapshot = await session.bufferedSnapshotForTesting()
        let third = try XCTUnwrap(thirdSnapshot.activeID)
        await session.externalAudioInputDidFail(.hardwareCompanionUnavailable, expectedGeneration: third)
        let afterCurrentFailure = await session.bufferedSnapshotForTesting()
        XCTAssertNil(afterCurrentFailure.activeID)
        XCTAssertEqual(afterCurrentFailure.pendingIDs, [first])
    }

    /// Verifies runtime failure cleanup and rejects a delayed failure after a new source owns capture.
    func testRuntimeFailureIsIsolatedToItsCaptureGeneration() async {
        let failures = OSAllocatedUnfairLock(initialState: [FocusAudioMonitor.CaptureFailureHandler]())
        let frames = OSAllocatedUnfairLock(initialState: [FocusAudioMonitor.TimestampedFrameHandler]())
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let monitor = FocusAudioMonitor(
            configuration: .init(operationTimeout: 1),
            startTimestampedCapture: { _, handler in frames.withLock { $0.append(handler) } },
            stopCapture: { stops.withLock { $0 += 1 } },
            setCaptureFailureHandler: { handler in failures.withLock { $0.append(handler) } }
        )
        let firstReady = expectation(description: "first fake capture ready")
        let firstFailure = expectation(description: "first capture failed")
        XCTAssertTrue(monitor.start(deviceUID: "first", onReady: { firstReady.fulfill() }, onFailure: {
            XCTAssertNotNil($0 as? AudioCaptureError)
            firstFailure.fulfill()
        }))
        await fulfillment(of: [firstReady], timeout: 1)
        let oldFailure = failures.withLock { $0[0] }
        oldFailure(.hardwareCompanionUnavailable)
        await fulfillment(of: [firstFailure], timeout: 1)
        let firstReleased = await monitor.waitUntilStopped()
        XCTAssertTrue(firstReleased)
        XCTAssertEqual(monitor.state, .failed)
        XCTAssertEqual(stops.withLock { $0 }, 1)
        XCTAssertTrue(monitor.resetFailure())

        let secondReady = expectation(description: "replacement fake capture ready")
        let secondFrame = expectation(description: "replacement capture frame")
        var received: [Data] = []
        XCTAssertTrue(monitor.start(deviceUID: "second", onTimestampedFrame: { data, startedAt in
            received.append(data)
            XCTAssertEqual(startedAt?.capturedAt, 2)
            secondFrame.fulfill()
        }, onReady: { secondReady.fulfill() }, onFailure: { _ in
            XCTFail("Old capture failure must not stop the replacement")
        }))
        await fulfillment(of: [secondReady], timeout: 1)
        oldFailure(.hardwareCompanionUnavailable)
        // An old queued frame cannot be remapped onto the replacement capture's clock.
        frames.withLock { $0[0] }(Data([1]), CapturedAudioFrameTiming(sourceStartedAt: 1, clock: .uptime))
        frames.withLock { $0[1] }(Data([2]), CapturedAudioFrameTiming(sourceStartedAt: 2, clock: .uptime))
        await fulfillment(of: [secondFrame], timeout: 1)
        XCTAssertEqual(monitor.state, .running)
        XCTAssertEqual(received, [Data([2])])
        XCTAssertEqual(stops.withLock { $0 }, 1)
        monitor.stop()
        let secondReleased = await monitor.waitUntilStopped()
        XCTAssertTrue(secondReleased)
        XCTAssertEqual(stops.withLock { $0 }, 2)
    }
}
