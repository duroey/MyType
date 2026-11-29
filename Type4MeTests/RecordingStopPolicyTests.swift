import Foundation
import XCTest
@testable import Type4Me

final class RecordingStopPolicyTests: XCTestCase {
    /// Verifies a manual Agent command inherits the calibrated quiet gate without false-start cancellation.
    func testManualQuietRecordingUsesSharedCalibration() {
        let policy = RecordingStopPolicy.freeze(
            autoStopEnabled: true, acousticMode: .quiet,
            calibratedQuietThreshold: 50, isAutomaticTrigger: false
        )
        XCTAssertTrue(policy.enabled)
        XCTAssertEqual(policy.quietThreshold, 50)
        XCTAssertFalse(policy.allowsFalseStartCancellation)
    }

    /// Verifies missing or invalid quiet calibration cannot silently select the noisy gate.
    func testAutomaticQuietRecordingWithoutUsableCalibrationRequiresManualStop() {
        let thresholds: [Float?] = [nil, 0, -1, .nan, .infinity]
        for threshold in thresholds {
            let policy = RecordingStopPolicy.freeze(
                autoStopEnabled: true, acousticMode: .quiet,
                calibratedQuietThreshold: threshold, isAutomaticTrigger: true
            )
            XCTAssertFalse(policy.enabled)
            XCTAssertNil(policy.quietThreshold)
            XCTAssertFalse(policy.allowsFalseStartCancellation)
            XCTAssertFalse(policy.usesUncalibratedQuietFallback)
        }
    }

    /// An explicit start can end generically without claiming an unmeasured quiet calibration.
    func testExplicitQuietStartWithoutCalibrationUsesDeclaredGenericFallback() {
        for threshold: Float? in [nil, 0, -1, .nan, .infinity] {
            let policy = RecordingStopPolicy.freeze(
                autoStopEnabled: true, acousticMode: .quiet,
                calibratedQuietThreshold: threshold, isAutomaticTrigger: false
            )
            XCTAssertTrue(policy.enabled)
            XCTAssertNil(policy.quietThreshold)
            XCTAssertTrue(policy.usesUncalibratedQuietFallback)
            XCTAssertFalse(policy.allowsFalseStartCancellation)
        }
    }

    /// Verifies only an enabled automatic noisy trigger permits legacy false-start cancellation.
    func testFalseStartCancellationIsRestrictedToAutomaticNoisyTriggers() {
        for automatic in [false, true] {
            let policy = RecordingStopPolicy.freeze(
                autoStopEnabled: true, acousticMode: .noisy,
                calibratedQuietThreshold: 50, isAutomaticTrigger: automatic
            )
            XCTAssertTrue(policy.enabled)
            XCTAssertNil(policy.quietThreshold)
            XCTAssertEqual(policy.allowsFalseStartCancellation, automatic)
        }
        let quiet = RecordingStopPolicy.freeze(
            autoStopEnabled: true, acousticMode: .quiet,
            calibratedQuietThreshold: 50, isAutomaticTrigger: true
        )
        XCTAssertFalse(quiet.allowsFalseStartCancellation)
        XCTAssertFalse(quiet.usesUncalibratedQuietFallback)
    }

    /// Verifies an explicit disabled setting wins over mode, calibration, and trigger type.
    func testDisabledAutoStopNeverEndsBufferedAudio() {
        for mode in FocusAcousticMode.allCases {
            let policy = RecordingStopPolicy.freeze(
                autoStopEnabled: false, acousticMode: mode,
                calibratedQuietThreshold: 50, isAutomaticTrigger: true
            )
            XCTAssertFalse(policy.enabled)
            XCTAssertNil(policy.quietThreshold)
            XCTAssertFalse(policy.allowsFalseStartCancellation)
            var gate = BufferedRecordingEndGate(policy: policy, configuration: configuration, hadSpeech: true)
            XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 150)))
        }
    }

    /// Replays the low-amplitude continuous speech that the old 183 RMS gate incorrectly stopped.
    func testQuietGateKeepsContinuousLowVolumeSpeechAndEndsRealSilence() {
        var gate = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration)
        XCTAssertFalse(gate.hasDetectedSpeech)
        XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 100)))
        XCTAssertFalse(gate.hasDetectedSpeech)
        XCTAssertFalse(gate.consume(waveform(amplitude: 93, frames: 100)))
        XCTAssertTrue(gate.hasDetectedSpeech)
        XCTAssertFalse(gate.consume(waveform(amplitude: 123, frames: 100)))
        XCTAssertTrue(gate.hasDetectedSpeech)
        XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 36)))
        XCTAssertTrue(gate.consume(waveform(amplitude: 0, frames: 1)))
        XCTAssertTrue(gate.hasDetectedSpeech)
        XCTAssertTrue(gate.consume(waveform(amplitude: 100, frames: 1)))
    }

    func testSlidingWindowAllowsThreeScatteredLoudFramesOutOfForty() {
        for loud in [[1, 19, 39], [0, 10, 20, 30]] {
            var gate = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration, hadSpeech: true)
            let threshold = gate.releaseThreshold
            for index in 0..<40 {
                let ended = gate.consumeFrame(loud.contains(index) ? threshold : 0)
                XCTAssertEqual(ended, index == 39 && loud.count == 3)
            }
            // With four loud frames, the oldest loud reading falls out on the next frame.
            XCTAssertTrue(gate.consumeFrame(0))
        }
    }

    /// Verifies manual starts can wait for speech, while an already-triggered capture can end in silence.
    func testInitialSpeechOwnershipDistinguishesManualAndAutomaticCapture() {
        var manual = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration)
        XCTAssertFalse(manual.consume(waveform(amplitude: 0, frames: 200)))
        XCTAssertFalse(manual.consume(waveform(amplitude: 100, frames: 10)))
        XCTAssertTrue(manual.consume(waveform(amplitude: 0, frames: 50)))
        var automatic = BufferedRecordingEndGate(
            policy: quietPolicy, configuration: configuration, hadSpeech: true
        )
        XCTAssertFalse(automatic.consume(waveform(amplitude: 0, frames: 39)))
        XCTAssertTrue(automatic.consume(waveform(amplitude: 0, frames: 1)))
    }

    /// Verifies chunk size, nonzero Data indices, and partial PCM samples cannot change the end boundary.
    func testPCMFramingSurvivesLargeChunksDataSlicesAndOddByteBoundaries() {
        let audio = waveform(amplitude: 93, frames: 10) + waveform(amplitude: 0, frames: 50)
        var whole = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration)
        XCTAssertTrue(whole.consume(audio))

        var split = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration)
        let prefixBytes = 17
        let wrapped = Data(repeating: 0xff, count: prefixBytes) + audio + Data([0xff])
        var offset = prefixBytes
        var endedAt: Int?
        while offset < prefixBytes + audio.count {
            let end = min(offset + 317, prefixBytes + audio.count)
            if split.consume(wrapped[offset..<end]), endedAt == nil { endedAt = end - prefixBytes }
            offset = end
        }
        XCTAssertNotNil(endedAt)
        XCTAssertTrue(split.consume(Data()))

        var incomplete = BufferedRecordingEndGate(
            policy: quietPolicy, configuration: configuration, hadSpeech: true
        )
        let silence = waveform(amplitude: 0, frames: 40)
        XCTAssertFalse(incomplete.consume(silence.dropLast()))
        XCTAssertTrue(incomplete.consume(silence.suffix(1)))
    }

    /// Noisy-mode onset still requires speech. Its endpoint uses the same per-frame fraction.
    func testNoisyGatePreservesOnsetAndCountsIndividualQuietFrames() {
        let policy = RecordingStopPolicy.freeze(
            autoStopEnabled: true, acousticMode: .noisy,
            calibratedQuietThreshold: nil, isAutomaticTrigger: false
        )
        let tuning = BufferedRecordingEndGate.Configuration(
            silenceSeconds: 0.8, noisyThreshold: 183, noisyWindowFrames: 2
        )
        var gate = BufferedRecordingEndGate(policy: policy, configuration: tuning)
        XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 100)))
        XCTAssertFalse(gate.consume(waveform(amplitude: 220, frames: 20)))
        XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 36)))
        XCTAssertTrue(gate.consume(waveform(amplitude: 0, frames: 1)))
    }

    /// Arrival of an ASR result cannot erase observed media time.
    func testTranscriptUpdatesPreserveTheMeasuredWindow() {
        for mode in FocusAcousticMode.allCases {
            let policy = RecordingStopPolicy.freeze(
                autoStopEnabled: true, acousticMode: mode,
                calibratedQuietThreshold: 50, isAutomaticTrigger: false
            )
            var gate = BufferedRecordingEndGate(policy: policy, configuration: configuration, hadSpeech: true)
            XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 30)))
            gate.markSpeech()
            XCTAssertFalse(gate.consume(waveform(amplitude: 0, frames: 9)))
            XCTAssertTrue(gate.consume(waveform(amplitude: 0, frames: 1)))
        }
    }

    func testTimeWeightedFaceAbsenceCanEndLoudSpeech() {
        for presentSeconds in [0.060, 0.061] {
            var gate = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration,
                                                hadSpeech: true, startedAt: 100)
            XCTAssertFalse(gate.consume(waveform(amplitude: 500, frames: 40)))
            func face(_ present: Bool, _ offset: Double) -> Bool {
                gate.consumeFace(present: present, at: 100 + offset, now: 100 + offset, maximumAge: 0.45)
            }
            XCTAssertFalse(face(true, 0))
            for offset in [presentSeconds, 0.15, 0.39, 0.61, 0.79] { XCTAssertFalse(face(false, offset)) }
            // The frame count is identical. Only the run with 740 ms of face absence qualifies.
            XCTAssertEqual(face(true, 0.8), presentSeconds == 0.060)
        }
    }

    func testQuietCanEndWithAVisibleFaceAndCameraInterruptionsCannotEndSpeech() {
        var gate = BufferedRecordingEndGate(policy: quietPolicy, configuration: configuration,
                                            hadSpeech: true, startedAt: 10)
        func face(_ present: Bool?, _ time: Double, deliveredAt: Double? = nil) -> Bool {
            gate.consumeFace(present: present, at: time, now: deliveredAt ?? time, maximumAge: 0.3)
        }
        XCTAssertFalse(face(false, 9.9))
        for t in [10.0, 10.2, 10.4] { XCTAssertFalse(face(false, t)) }
        XCTAssertFalse(face(nil, 10.5))
        XCTAssertFalse(face(false, 10.45))
        XCTAssertFalse(face(false, 10.6, deliveredAt: 11.1))
        for t in [11.2, 11.4, 12.0, 12.2, 12.4] { XCTAssertFalse(face(false, t)) }
        for t in [12.5, 12.7, 12.9, 13.1, 13.3] { XCTAssertFalse(face(true, t)) }
        XCTAssertTrue(gate.consume(waveform(amplitude: 0, frames: 40)))
    }

    private var quietPolicy: RecordingStopPolicy {
        RecordingStopPolicy.freeze(
            autoStopEnabled: true, acousticMode: .quiet,
            calibratedQuietThreshold: 50, isAutomaticTrigger: false
        )
    }

    private var configuration: BufferedRecordingEndGate.Configuration {
        .init(silenceSeconds: 0.8, noisyThreshold: 183, noisyWindowFrames: 50)
    }

    /// Produces signed PCM16 alternating samples with an exact, nonzero RMS and no DC bias.
    ///
    /// Args:
    ///   amplitude: Absolute PCM16 sample amplitude; zero produces silence.
    ///   frames: Number of complete capture frames.
    /// Returns:
    ///   Little-endian mono PCM at the capture engine's sample rate.
    private func waveform(amplitude: Int16, frames: Int) -> Data {
        let samplesPerFrame = Int(AudioCaptureEngine.sampleRate) * AudioCaptureEngine.frameDurationMs / 1_000
        var result = Data(capacity: samplesPerFrame * frames * MemoryLayout<Int16>.size)
        for index in 0..<(samplesPerFrame * frames) {
            let value = UInt16(bitPattern: index.isMultiple(of: 2) ? amplitude : -amplitude)
            result.append(UInt8(truncatingIfNeeded: value))
            result.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        return result
    }
}
