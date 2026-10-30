import XCTest
@testable import Type4Me

final class QuietWakeupGateTests: XCTestCase {
    func testQuietCalibrationAndSpikeRejection() {
        var gate = QuietWakeupGate()
        for _ in 0..<150 { XCTAssertFalse(gate.consume(20)) }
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
        var gate = QuietWakeupEndGate(onsetThreshold: 50, silenceSeconds: 0.8)
        XCTAssertEqual(gate.threshold, 30, accuracy: 0.0001)
        for _ in 0..<100 { XCTAssertFalse(gate.consume(40)) }
        for index in 0..<400 { XCTAssertFalse(gate.consume(index % 20 < 3 ? 10 : 110)) }
        for _ in 0..<30 { XCTAssertFalse(gate.consume(20)) }
        for _ in 0..<5 { XCTAssertFalse(gate.consume(110)) }
        for _ in 0..<43 { XCTAssertFalse(gate.consume(20)) }
        XCTAssertTrue(gate.consume(20))
    }

    func testIndependentCalibrationAndLegacyDefault() {
        var first = QuietWakeupGate()
        for _ in 0..<150 { _ = first.consume(100) }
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
            var gate = QuietWakeupEndGate(onsetThreshold: 50, silenceSeconds: seconds)
            let frames = Int(ceil(seconds * 50))
            for _ in 0..<(frames - 1) { XCTAssertFalse(gate.consume(0)) }
            XCTAssertTrue(gate.consume(0))
        }
    }

    func testSharedCalibrationMatchesAutomaticCalibration() {
        let samples = Array(repeating: Float(20), count: 150)
        let calibrated = QuietWakeupGate.calibratedThreshold(samples: samples)
        var gate = QuietWakeupGate(calibratedThreshold: calibrated)
        XCTAssertEqual(gate.threshold, 50)
        for _ in 0..<5 { XCTAssertFalse(gate.consume(110)) }
        XCTAssertTrue(gate.consume(110))
    }

    /// Late audiovisual confirmation revokes speech samples even after they froze a bad threshold.
    func testLateSpeechEvidenceCorrectsCompletedAutomaticCalibration() {
        var gate = QuietWakeupGate()
        for index in 0..<150 {
            _ = gate.consume(index < 140 ? 20 : 800, startedAt: Double(index) * 0.02)
        }
        XCTAssertEqual(gate.threshold, 2_000)
        XCTAssertTrue(gate.excludeSpeech(startedAt: 2.8, endedAt: 3.2))
        XCTAssertNil(gate.threshold)
        XCTAssertGreaterThanOrEqual(gate.calibrationRemaining, 10)
        let remaining = gate.calibrationRemaining
        for index in 0..<remaining {
            XCTAssertFalse(gate.consume(20, startedAt: 4 + Double(index) * 0.02))
        }
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertFalse(gate.excludeSpeech(startedAt: 2.8, endedAt: 3.2))
        XCTAssertEqual(gate.threshold, 50)
        for _ in 0..<5 { XCTAssertFalse(gate.consume(110)) }
        XCTAssertTrue(gate.consume(110))
    }

    /// Confirmed speech removed during collection cannot become the persistent ambient baseline.
    func testSpeechExclusionDuringCalibrationPreservesOnlyAmbientFrames() {
        var gate = QuietWakeupGate()
        for index in 0..<100 { _ = gate.consume(800, startedAt: Double(index) * 0.02) }
        XCTAssertTrue(gate.excludeSpeech(startedAt: 0, endedAt: 2))
        XCTAssertEqual(gate.calibrationRemaining, 150)
        for index in 0..<150 { _ = gate.consume(20, startedAt: 3 + Double(index) * 0.02) }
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
        for index in 0..<150 { _ = gate.consume(20, startedAt: 5 + Double(index) * 0.02) }
        XCTAssertFalse(gate.excludeSpeech(startedAt: 1, endedAt: 2))
        XCTAssertFalse(gate.excludeSpeech(startedAt: .nan, endedAt: 8))
        XCTAssertFalse(gate.excludeSpeech(startedAt: 8, endedAt: 7))
        XCTAssertEqual(gate.threshold, 50)
    }

    /// Speech after calibration must not revoke clean ambient merely because audio pre-roll overlaps it.
    func testRecordingLeadInDoesNotEraseEarlierAmbientBaseline() {
        var gate = QuietWakeupGate()
        for index in 0..<150 { _ = gate.consume(20, startedAt: Double(index) * 0.02) }
        let onset = LookToSpeakMonitor.confirmedSpeechOnset(
            mouthStartedAt: 3.2, firstPositiveAt: 3.24, notBefore: 0
        )
        XCTAssertEqual(onset, 3.2)
        XCTAssertLessThan(onset - ActiveSpeakerTiming.audioLeadIn, 3)
        XCTAssertFalse(gate.excludeSpeech(startedAt: onset, endedAt: 3.6))
        XCTAssertEqual(gate.threshold, 50)
        XCTAssertEqual(gate.calibrationRemaining, 0)
        XCTAssertFalse(gate.excludeSpeech(startedAt: onset, endedAt: 3.8))
        XCTAssertEqual(gate.threshold, 50)
    }
}
