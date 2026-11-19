import Foundation
import XCTest
import os
@testable import Type4Me

@MainActor
final class FocusWirelessMonitoringTests: XCTestCase {
    /// Catch-up and uncorrelated PCM cannot become a new nonvisual RMS wakeup.
    func testWirelessWaitingRejectsDelayedUnknownAndFutureCaptureTimes() {
        for capturedAt in [98.5, .nan, 100.03] {
            let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
            controller.configureWaitingFocusForTesting(beganAt: 99, wireless: true)
            controller.consumeNonvisualWaitingAudioForTesting(rms: 2_000, startedAt: capturedAt, now: 100.02)
            XCTAssertEqual(controller.preRollFrameCountForTesting, 0, "Rejected audio must not enter new-utterance pre-roll")
        }
    }

    /// Having a quiet-room threshold must not bypass wireless capture-time admission.
    func testCalibratedQuietWirelessWaitingRejectsRecoveredSpeech() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        controller.configureWaitingFocusForTesting(beganAt: 90, wireless: true,
            mode: .quiet, calibratedThreshold: 50)
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
        controller.consumeNonvisualWaitingAudioForTesting(rms: 2_000, startedAt: 98.5, now: 100.02)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 0)
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0, "Admission must preserve a valid calibration")
        controller.consumeNonvisualWaitingAudioForTesting(rms: 20, startedAt: 100.01, now: 100.03)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 1)
    }

    /// Switching receivers clears pre-roll and rejects even fresh PCM captured for the previous focus.
    func testWirelessFocusChangeDropsPreviousReceiverAudio() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        controller.configureWaitingFocusForTesting(beganAt: 100, wireless: true)
        controller.consumeNonvisualWaitingAudioForTesting(rms: 20, startedAt: 100.1, now: 100.12)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 1)
        controller.configureWaitingFocusForTesting(beganAt: 100.2, wireless: true)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 0)
        controller.consumeNonvisualWaitingAudioForTesting(rms: 2_000, startedAt: 100.19, now: 100.22)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 0)
        controller.consumeNonvisualWaitingAudioForTesting(rms: 20, startedAt: 100.21, now: 100.23)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 1)
    }

    /// The wireless-specific admission does not tighten existing USB/built-in nonvisual behavior.
    func testLocalWaitingRetainsExistingUntimedAudioBehavior() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        controller.configureWaitingFocusForTesting(beganAt: 100, wireless: false)
        controller.consumeNonvisualWaitingAudioForTesting(rms: 20, startedAt: .nan, now: 100.02)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 1)
    }

    /// Once a sentence owns capture, late real PCM continues into that sentence rather than admission.
    func testClaimedRecordingKeepsRecoveredAndUntimedWirelessFrames() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        let now = ProcessInfo.processInfo.systemUptime
        controller.configureWaitingFocusForTesting(beganAt: now, wireless: true)
        let data = Data(repeating: 1, count: AudioCaptureEngine.frameByteSize)
        let delayed = CapturedAudioFrameTiming(sourceStartedAt: now - 2, clock: .uptime)
        XCTAssertEqual(controller.receiveClaimedMonitorAudioForTesting(data, timing: delayed), data)
        XCTAssertEqual(controller.receiveClaimedMonitorAudioForTesting(data, timing: nil), data)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 0)
    }

    /// A wireless first frame at 1.5 seconds retains its original lease; USB still reopens at one second.
    func testDelayedWirelessFirstFrameDoesNotReopenCapture() async {
        let driver = WirelessFocusDriver()
        let monitor = driver.makeMonitor()
        let ready = expectation(description: "capture ready")
        let frame = expectation(description: "delayed first frame")
        XCTAssertTrue(monitor.start(deviceUID: "fake-wireless", onFrame: { _ in frame.fulfill() },
            onReady: { ready.fulfill() }, onFailure: { _ in XCTFail("unexpected failure") }))
        await fulfillment(of: [ready], timeout: 1)
        let began = Date(timeIntervalSinceReferenceDate: 100)
        for offset in [1.05, 1.4, 1.5] {
            XCTAssertFalse(FocusWakeupController.shouldReopenAudioMonitor(isMonitoringAudio: true,
                noFrameReopen: 1, lastFrameAt: nil, monitorStartedAt: began,
                now: began.addingTimeInterval(offset), usesWirelessPet: true))
        }
        driver.emitFrame()
        await fulfillment(of: [frame], timeout: 1)
        XCTAssertEqual(driver.starts, 1)
        XCTAssertEqual(driver.stops, 0)
        XCTAssertTrue(FocusWakeupController.shouldReopenAudioMonitor(isMonitoringAudio: true,
            noFrameReopen: 1, lastFrameAt: nil, monitorStartedAt: began,
            now: began.addingTimeInterval(1.5), usesWirelessPet: false))
        monitor.stop()
        let released = await monitor.waitUntilStopped()
        XCTAssertTrue(released)
    }

    /// The transport's two-second no-sample callback can re-arm a failed monitor after real cleanup.
    func testTransportFailureRecoversWithoutWaitingForAnotherConnectionNotification() async {
        let driver = WirelessFocusDriver()
        let monitor = driver.makeMonitor()
        let ready = expectation(description: "first capture ready")
        let failed = expectation(description: "transport no-sample failure")
        var recovery = FocusWirelessMonitoringRecovery()
        var now: TimeInterval = 100
        XCTAssertTrue(monitor.start(deviceUID: "fake-wireless", onReady: { ready.fulfill() }, onFailure: { error in
            recovery.captureFailed(error, usesWirelessPet: true, now: now)
            failed.fulfill()
        }))
        await fulfillment(of: [ready], timeout: 1)
        now = 102
        driver.fail()
        await fulfillment(of: [failed], timeout: 1)
        XCTAssertEqual(monitor.state, .failed)
        let released = await monitor.waitUntilStopped()
        XCTAssertTrue(released)
        XCTAssertFalse(recovery.takeRetry(now: 102.9, canRetry: true))
        XCTAssertTrue(recovery.takeRetry(now: 103, canRetry: true))
        var lifecycle = FocusMonitoringRecoveryPolicy()
        lifecycle.request()
        XCTAssertTrue(lifecycle.beginIfPossible(recordingOwnsAudio: false))
        XCTAssertTrue(lifecycle.completeIfReleased(resetFailure: { monitor.resetFailure() }))
        let recovered = expectation(description: "capture restarted once")
        XCTAssertTrue(monitor.start(deviceUID: "fake-wireless", onReady: { recovered.fulfill() },
            onFailure: { _ in XCTFail("unexpected second failure") }))
        await fulfillment(of: [recovered], timeout: 1)
        XCTAssertEqual(driver.starts, 2)
        XCTAssertEqual(driver.stops, 1)
        XCTAssertFalse(recovery.takeRetry(now: 200, canRetry: true))
        monitor.stop()
        let stopped = await monitor.waitUntilStopped()
        XCTAssertTrue(stopped)
    }

    /// Offline, disabled or occupied capture cannot consume a retry; recovery stays available later.
    func testRecoveryWaitsForEligibilityAndUsesBoundedBackoff() {
        var recovery = FocusWirelessMonitoringRecovery()
        recovery.captureFailed(AudioCaptureError.hardwareCompanionUnavailable, usesWirelessPet: true, now: 0)
        XCTAssertFalse(recovery.takeRetry(now: 50, canRetry: false))
        XCTAssertTrue(recovery.takeRetry(now: 50, canRetry: true))
        for (failedAt, due) in [(50.0, 52.0), (52.0, 56.0), (56.0, 60.0)] {
            recovery.captureFailed(AudioCaptureError.hardwareCompanionUnavailable, usesWirelessPet: true, now: failedAt)
            XCTAssertFalse(recovery.takeRetry(now: due - 0.01, canRetry: true))
            XCTAssertTrue(recovery.takeRetry(now: due, canRetry: true))
        }
        recovery.reset()
        recovery.captureFailed(AudioCaptureError.hardwareCompanionUnavailable, usesWirelessPet: true, now: 60)
        XCTAssertTrue(recovery.takeRetry(now: 61, canRetry: true))
        recovery.captureFailed(AudioCaptureError.hardwareCompanionUnavailable, usesWirelessPet: true, now: 61)
        recovery.reset()
        XCTAssertFalse(recovery.takeRetry(now: 100, canRetry: true))
    }

    /// Ordinary sources and permission failures retain their existing explicit recovery rules.
    func testOnlyAnActualWirelessCaptureFailureSchedulesRetry() {
        var recovery = FocusWirelessMonitoringRecovery()
        XCTAssertFalse(recovery.takeRetry(now: 5, canRetry: true))
        recovery.captureFailed(AudioCaptureError.hardwareCompanionUnavailable, usesWirelessPet: false, now: 5)
        recovery.captureFailed(AudioCaptureError.microphonePermissionDenied, usesWirelessPet: true, now: 5)
        recovery.captureFailed(FocusAudioMonitor.Failure.startTimedOut, usesWirelessPet: true, now: 5)
        XCTAssertFalse(recovery.takeRetry(now: 100, canRetry: true))
    }
}

/// Uses synthetic callbacks and counters; no microphone, camera, socket or settings are touched.
private final class WirelessFocusDriver: @unchecked Sendable {
    private struct State {
        var starts = 0
        var stops = 0
        var receive: FocusAudioMonitor.TimestampedFrameHandler?
        var failure: FocusAudioMonitor.CaptureFailureHandler?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }

    /// Creates the production lifecycle owner with only its physical operations replaced.
    @MainActor
    func makeMonitor() -> FocusAudioMonitor {
        FocusAudioMonitor(configuration: .init(operationTimeout: 1), startTimestampedCapture: { _, receive in
            self.state.withLock { $0.starts += 1; $0.receive = receive }
        }, stopCapture: {
            self.state.withLock { $0.stops += 1; $0.receive = nil }
        }, setCaptureFailureHandler: { failure in
            self.state.withLock { $0.failure = failure }
        })
    }

    /// Delivers one generated silent frame on the current lease.
    func emitFrame() { state.withLock { $0.receive }?(Data(repeating: 0, count: 640), nil) }

    /// Simulates the already-existing terminal callback from wireless transport supervision.
    func fail() { state.withLock { $0.failure }?(.hardwareCompanionUnavailable) }
}
