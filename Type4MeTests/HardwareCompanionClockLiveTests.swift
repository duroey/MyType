import AVFoundation
import Foundation
import XCTest
import os
@testable import Type4Me

/// Explicitly opted-in hardware check; ordinary test runs never open a microphone.
@MainActor
final class HardwareCompanionClockLiveTests: XCTestCase {
    private enum Configuration {
        static let optInEnvironmentKey = "MYTYPE_RUN_COMPANION_CAPTURE"
        static let captureFrames = 500
        static let settlingFrames = 50
        static let timeoutSeconds: TimeInterval = 15
        static let microphoneName = "MyType Companion Microphone"
    }

    private struct Measurements {
        var frames = 0
        var validTiming = 0
        var unknownTiming = 0
        var invalidPCM = 0
        var peak = 0
        var squaredRMS = 0.0
        var firstSourceTime: TimeInterval?
        var lastSourceTime: TimeInterval?
        var maximumSourceGap = 0.0
    }

    /// Checks the production timestamp path against the actual companion, without storing media.
    ///
    /// Requires MYTYPE_RUN_COMPANION_CAPTURE=1, an attached companion and previously
    /// granted microphone permission. No preferences, ASR sessions or output targets change.
    func testRealCompanionPreservesContinuousSourceTimes() async throws {
        guard ProcessInfo.processInfo.environment[Configuration.optInEnvironmentKey] == "1" else {
            throw XCTSkip("Manual hardware capture is disabled by default")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("The test runner does not already have microphone permission")
        }
        let inputs = AudioCaptureEngine.availableAudioInputDevices().filter {
            $0.name == Configuration.microphoneName
        }
        XCTAssertEqual(inputs.count, 1, "Exactly one companion microphone is required")
        let input = try XCTUnwrap(inputs.first)
        let engine = AudioCaptureEngine()
        engine.selectedDeviceUID = input.uid
        engine.retainsRecordedAudio = false
        let measurements = OSAllocatedUnfairLock(initialState: Measurements())
        let captured = expectation(description: "bounded companion capture")
        engine.onTimestampedAudioFrame = { data, timing in
            let shouldFinish = measurements.withLock { state -> Bool in
                state.frames += 1
                if data.count != AudioCaptureEngine.frameByteSize { state.invalidPCM += 1 }
                let levels = AudioCaptureEngine.pcm16FrameStats(from: data)
                state.peak = max(state.peak, abs(levels.minSample), abs(levels.maxSample))
                state.squaredRMS += Double(levels.rms) * Double(levels.rms)
                if state.frames > Configuration.settlingFrames {
                    if let timing, timing.capturedAt != nil {
                        state.validTiming += 1
                        if state.firstSourceTime == nil { state.firstSourceTime = timing.sourceStartedAt }
                        if let previous = state.lastSourceTime {
                            let expectedInterval = Double(AudioCaptureEngine.frameDurationMs) / 1_000
                            state.maximumSourceGap = max(state.maximumSourceGap,
                                abs(timing.sourceStartedAt - previous - expectedInterval))
                        }
                        state.lastSourceTime = timing.sourceStartedAt
                    } else { state.unknownTiming += 1 }
                }
                return state.frames == Configuration.captureFrames
            }
            if shouldFinish { captured.fulfill() }
        }
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(engine.capturedDeviceUID, input.uid)
        await fulfillment(of: [captured], timeout: Configuration.timeoutSeconds)
        engine.stop()
        let result = measurements.withLock { $0 }
        print("companion clock live: frames=\(result.frames) valid=\(result.validTiming) "
            + "unknown=\(result.unknownTiming) invalidPCM=\(result.invalidPCM) "
            + "maximumSourceGapMs=\(result.maximumSourceGap * 1_000) "
            + "rmsPCM16=\(sqrt(result.squaredRMS / Double(max(1, result.frames)))) peakPCM16=\(result.peak)")
        XCTAssertGreaterThanOrEqual(result.frames, Configuration.captureFrames)
        XCTAssertEqual(result.unknownTiming, 0)
        XCTAssertEqual(result.invalidPCM, 0)
        XCTAssertLessThanOrEqual(result.maximumSourceGap, 2 / AudioCaptureEngine.sampleRate)
        XCTAssertTrue(engine.getRecordedAudio().isEmpty, "Hardware verification must not retain recordings")
    }
}
