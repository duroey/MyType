import XCTest
@testable import Type4Me

final class QuietWakeupGateTests: XCTestCase {
    func testConfirmedSpeakerUsesOnlyAvailableAmbientSamplesDuringWarmup() {
        var gate = QuietWakeupGate()
        XCTAssertEqual(gate.confirmedSpeakerThreshold(before: 0), 50)
        for index in 0..<8 {
            _ = gate.consume(index < 4 ? 20 : 800, startedAt: Double(index) * 0.02)
        }
        XCTAssertEqual(gate.confirmedSpeakerThreshold(before: 0.2), 2_000)
        XCTAssertEqual(gate.confirmedSpeakerThreshold(before: 0.08), 50)
        XCTAssertTrue(gate.excludeSpeech(startedAt: 0.08, endedAt: 0.16))
        XCTAssertEqual(gate.confirmedSpeakerThreshold(before: 0.2), 50)
        XCTAssertNil(gate.threshold)
        XCTAssertEqual(gate.calibrationRemaining, QuietWakeupConfiguration.calibrationFrames - 4)
    }

    /// Automatic calibration accepts exactly one and a half seconds of valid ambient audio without triggering speech.
    func testAutomaticCalibrationRequiresOneAndHalfSecondsOfValidAudio() {
        var gate = QuietWakeupGate()
        XCTAssertEqual(gate.calibrationRemaining, 75)
        for _ in 0..<74 { XCTAssertFalse(gate.consume(20)) }
        XCTAssertNil(gate.threshold, "1.48 seconds must not become a completed baseline")
        XCTAssertEqual(gate.calibrationRemaining, 1)
        for invalid in [Float.nan, .infinity, -1] { XCTAssertFalse(gate.consume(invalid)) }
        XCTAssertNil(gate.threshold)
        XCTAssertEqual(gate.calibrationRemaining, 1, "Invalid audio must not fill the missing frame")
        XCTAssertFalse(gate.consume(20), "Completing ambient calibration must not count as speech")
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertEqual(gate.calibrationRemaining, 0)
    }

    /// A full ambient window establishes the threshold while isolated spikes remain below onset duration.
    func testQuietCalibrationAndSpikeRejection() {
        var gate = QuietWakeupGate()
        for _ in 0..<NoiseFloorCalibrationConfiguration.requiredFrames { XCTAssertFalse(gate.consume(20)) }
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertFalse(gate.consume(10_000))
        for _ in 0..<30 { XCTAssertFalse(gate.consume(20)) }
        for _ in 0..<6 { XCTAssertFalse(gate.consume(110)) }
        XCTAssertTrue(gate.consume(110))
        gate.rearm()
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertFalse(gate.consume(110))
    }

    func testReleaseHysteresisAndScatteredDips() {
        var gate = endGate(seconds: 0.8)
        XCTAssertEqual(gate.releaseThreshold, 30, accuracy: 0.0001)
        for _ in 0..<100 { XCTAssertFalse(gate.consumeFrame(40)) }
        for index in 0..<400 { XCTAssertFalse(gate.consumeFrame(index % 20 < 3 ? 10 : 110)) }
        for _ in 0..<30 { XCTAssertFalse(gate.consumeFrame(20)) }
        for _ in 0..<5 { XCTAssertFalse(gate.consumeFrame(110)) }
        for _ in 0..<36 { XCTAssertFalse(gate.consumeFrame(20)) }
        XCTAssertTrue(gate.consumeFrame(20))
    }

    /// A replacement gate needs its own complete calibration and preserves the legacy mode default.
    func testIndependentCalibrationAndLegacyDefault() {
        var first = QuietWakeupGate()
        for _ in 0..<NoiseFloorCalibrationConfiguration.requiredFrames { _ = first.consume(100) }
        XCTAssertEqual(first.threshold, 250)
        let replacement = QuietWakeupGate()
        XCTAssertNil(replacement.threshold)
        XCTAssertEqual(FocusAcousticMode.resolve(nil), .noisy)
        XCTAssertEqual(FocusAcousticMode.resolve("unknown"), .noisy)
        XCTAssertEqual(FocusAcousticMode.quiet.label(english: false), "安静模式")
        XCTAssertEqual(FocusAcousticMode.quiet.label(english: true), "Quiet Mode")
        XCTAssertEqual(FocusAcousticMode.noisy.label(english: false), "嘈杂模式")
    }

    func testSharedDelayControlsRelease() {
        for seconds in [0.1, 0.8, 1.0, 2.0] {
            var gate = endGate(seconds: seconds)
            let frames = Int(ceil(seconds * 50))
            for _ in 0..<(frames - 1) { XCTAssertFalse(gate.consumeFrame(0)) }
            XCTAssertTrue(gate.consumeFrame(0))
        }
    }

    private func endGate(seconds: Double) -> BufferedRecordingEndGate {
        BufferedRecordingEndGate(
            policy: .freeze(autoStopEnabled: true, acousticMode: .quiet, calibratedQuietThreshold: 50,
                            isAutomaticTrigger: true),
            configuration: .init(silenceSeconds: seconds, noisyThreshold: 500), hadSpeech: true)
    }

    /// Both calibration entry points use the same full ambient window and threshold calculation.
    func testSharedCalibrationMatchesAutomaticCalibration() {
        let samples = Array(repeating: Float(20), count: NoiseFloorCalibrationConfiguration.requiredFrames)
        let calibrated = QuietWakeupGate.calibratedThreshold(samples: samples)
        var gate = QuietWakeupGate(calibratedThreshold: calibrated)
        XCTAssertEqual(gate.threshold, 50)
        for _ in 0..<5 { XCTAssertFalse(gate.consume(110)) }
        XCTAssertTrue(gate.consume(110))
    }

    /// Late audiovisual confirmation revokes speech samples even after they froze a bad threshold.
    func testLateSpeechEvidenceCorrectsCompletedAutomaticCalibration() {
        var gate = QuietWakeupGate()
        for index in 0..<75 {
            _ = gate.consume(index < 65 ? 20 : 800, startedAt: Double(index) * 0.02)
        }
        XCTAssertEqual(gate.threshold, 2_000)
        XCTAssertTrue(gate.excludeSpeech(startedAt: 1.3, endedAt: 1.7))
        XCTAssertNil(gate.threshold)
        XCTAssertGreaterThanOrEqual(gate.calibrationRemaining, 10)
        let remaining = gate.calibrationRemaining
        for index in 0..<remaining {
            XCTAssertFalse(gate.consume(20, startedAt: 4 + Double(index) * 0.02))
        }
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertFalse(gate.excludeSpeech(startedAt: 1.3, endedAt: 1.7))
        XCTAssertEqual(gate.threshold, 50)
        for _ in 0..<5 { XCTAssertFalse(gate.consume(110)) }
        XCTAssertTrue(gate.consume(110))
    }

    /// Confirmed speech removed during collection cannot become the persistent ambient baseline.
    func testSpeechExclusionDuringCalibrationPreservesOnlyAmbientFrames() {
        var gate = QuietWakeupGate()
        for index in 0..<50 { _ = gate.consume(800, startedAt: Double(index) * 0.02) }
        XCTAssertTrue(gate.excludeSpeech(startedAt: 0, endedAt: 2))
        XCTAssertEqual(gate.calibrationRemaining, NoiseFloorCalibrationConfiguration.requiredFrames)
        for index in 0..<NoiseFloorCalibrationConfiguration.requiredFrames {
            _ = gate.consume(20, startedAt: 3 + Double(index) * 0.02)
        }
        XCTAssertEqual(gate.threshold, 50)
    }

    /// An existing explicit same-device threshold is not reinterpreted as automatic calibration.
    func testSpeechCannotInvalidateExplicitCalibration() {
        var gate = QuietWakeupGate(calibratedThreshold: 250)
        for index in 0..<8 { _ = gate.consume(800, startedAt: Double(index) * 0.02) }
        XCTAssertFalse(gate.excludeSpeech(startedAt: 0, endedAt: 1))
        XCTAssertEqual(gate.threshold, 250)
        XCTAssertEqual(gate.calibrationRemaining, 0)
        gate.rearm()
        XCTAssertEqual(gate.threshold, 250)
    }

    /// Old or invalid evidence cannot discard a non-overlapping valid ambient measurement.
    func testUnrelatedAndInvalidSpeechIntervalsPreserveAutomaticCalibration() {
        var gate = QuietWakeupGate()
        for index in 0..<NoiseFloorCalibrationConfiguration.requiredFrames {
            _ = gate.consume(20, startedAt: 5 + Double(index) * 0.02)
        }
        XCTAssertFalse(gate.excludeSpeech(startedAt: 1, endedAt: 2))
        XCTAssertFalse(gate.excludeSpeech(startedAt: .nan, endedAt: 8))
        XCTAssertFalse(gate.excludeSpeech(startedAt: 8, endedAt: 7))
        XCTAssertEqual(gate.threshold, 50)
    }

    /// Speech after calibration must not revoke clean ambient merely because audio pre-roll overlaps it.
    func testRecordingLeadInDoesNotEraseEarlierAmbientBaseline() {
        var gate = QuietWakeupGate()
        for index in 0..<75 { _ = gate.consume(20, startedAt: Double(index) * 0.02) }
        let onset = LookToSpeakMonitor.confirmedSpeechOnset(
            mouthStartedAt: 1.7, firstPositiveAt: 1.74, notBefore: 0
        )
        XCTAssertEqual(onset, 1.7)
        XCTAssertLessThan(onset - ActiveSpeakerTiming.audioLeadIn, 1.5)
        XCTAssertFalse(gate.excludeSpeech(startedAt: onset, endedAt: 2.6))
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertEqual(gate.calibrationRemaining, 0)
        XCTAssertFalse(gate.excludeSpeech(startedAt: onset, endedAt: 2.8))
        XCTAssertEqual(gate.threshold, 50)
    }
}
