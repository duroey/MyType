import XCTest
@testable import Type4Me

/// Numerical and real-frame timing checks without capture devices or model inference.
final class ActiveSpeakerCompanionTimingTests: XCTestCase {
    /// Model cadence changes feature duration without changing tensor shape or USB request.
    func testProfilesKeepTensorShapeAndCaptureRequest() {
        XCTAssertEqual(ActiveSpeakerTiming.captureFramesPerSecond, 25)
        XCTAssertEqual(ActiveSpeakerWindow.responsive.audioFrameCount, 40)
        XCTAssertEqual(ActiveSpeakerInputTiming.standard25.sampleCount(for: .responsive), 6_640)
        XCTAssertEqual(ActiveSpeakerInputTiming.companion20.sampleCount(for: .responsive), 8_300)
        XCTAssertEqual(ActiveSpeakerInputTiming.companion20.audioFrameLength, 500)
        XCTAssertEqual(ActiveSpeakerInputTiming.companion20.audioFrameStep, 200)
        XCTAssertLessThanOrEqual(ActiveSpeakerInputTiming.companion20.audioFrameLength, 512)
        XCTAssertEqual(ActiveSpeakerInputTiming.standard25.videoFrameInterval, 0.04)
        XCTAssertEqual(ActiveSpeakerInputTiming.companion20.videoFrameInterval, 0.05)
        for timing in ActiveSpeakerInputTiming.allCases {
            let energy = ActiveSpeakerTiming.energySelection(for: timing)
            XCTAssertEqual(energy.frameSampleCount, 320)
            XCTAssertEqual(energy.minimumConsecutiveFrames, 3)
            XCTAssertEqual(energy.minimumFrameRMS, 60)
            XCTAssertTrue(ActiveSpeakerInputSelection.hasSustainedEnergy(
                Array(repeating: 60, count: timing.sampleCount(for: .responsive)), configuration: energy))
        }
    }

    /// All 520 legacy coefficients match the independent Python 0.6 float32 reference.
    func testStandard25MatchesPythonReference() throws {
        try assertReference(.standard25, expected: ActiveSpeakerMFCCReference.standard25)
        let implicit = try ActiveSpeakerMFCC(window: .responsive).extract(samples(count: 6_640))
        let explicit = try ActiveSpeakerMFCC(window: .responsive, inputTiming: .standard25)
            .extract(samples(count: 6_640))
        XCTAssertEqual(implicit, explicit)
    }

    /// The 500/200-sample frontend matches Python without FFT truncation or PCM resampling.
    func testCompanion20MatchesPythonReference() throws {
        try assertReference(.companion20, expected: ActiveSpeakerMFCCReference.companion20)
    }

    /// Immutable transforms cannot borrow a previous cadence's FFT tail or accept a partial window.
    func testCadenceSwitchAndExactSampleRequirements() throws {
        for timing in [ActiveSpeakerInputTiming.companion20, .standard25, .companion20] {
            let transform = try ActiveSpeakerMFCC(window: .responsive, inputTiming: timing)
            let count = timing.sampleCount(for: .responsive)
            let original = samples(count: count)
            let first = try transform.extract(original)
            _ = try transform.extract(Array(repeating: 0, count: count))
            XCTAssertEqual(try transform.extract(original), first)
            XCTAssertThrowsError(try transform.extract(Array(original.dropLast())))
            XCTAssertThrowsError(try transform.extract(original + [0]))
            let expected = timing == .standard25 ? ActiveSpeakerMFCCReference.standard25
                : ActiveSpeakerMFCCReference.companion20
            assertCoefficients(first, expected: expected)
        }
    }

    /// Twenty-two real frames per second fill 20 fps slots at every sampled phase without reuse.
    func testReal22FPSSelectsDistinct20FPSFramesAcrossPhases() throws {
        for phase in 0..<120 {
            let offset = Double(phase) / (120 * 22)
            let timestamps = (-2...14).map { 100 + offset + Double($0) / 22 }
            let indices = try XCTUnwrap(ActiveSpeakerInputSelection.videoFrameIndices(
                timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(.companion20)))
            XCTAssertEqual(indices.count, 10)
            XCTAssertEqual(Set(indices).count, 10)
            XCTAssertEqual(indices, indices.sorted())
            for (slot, index) in indices.enumerated() {
                XCTAssertLessThanOrEqual(abs(timestamps[index] - (100 + Double(slot) * 0.05)), 0.026)
            }
        }
        let timestamps = (-2...14).map { 100 + Double($0) / 22 }
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(.standard25)))
    }

    /// Missing or duplicated frames cannot be disguised as a complete companion model window.
    func testCompanionWindowRejectsMissingOrDuplicateRealFrames() {
        let configuration = videoConfiguration(.companion20)
        let missing = (0..<12).map { 100 + Double($0) / 22 }.filter { !(100.18...100.32).contains($0) }
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: missing, windowStartedAt: 100, configuration: configuration))
        let repeated = [100.0, 100.05, 100.1, 100.15, 100.2, 100.2, 100.3, 100.35, 100.4, 100.45]
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: repeated, windowStartedAt: 100, configuration: configuration))
    }

    /// Fifty-millisecond predictions retain the same joint three-frame admission quorum.
    func testCompanionEvidenceRetainsQuorumAndFreshness() {
        for positives in 0...3 {
            var gate = ActiveSpeakerEvidenceGate(expectedWindow: .responsive)
            let values = (0..<10).map { $0 < positives ? Float(0.99) : 0.01 }
            gate.consume(.init(windowStartedAt: 100, avSpeaking: values, visualSpeaking: values,
                analyzedAt: 100.52, sourceEpoch: 1, window: .responsive, captureFrameInterval: 0.05), now: 100.52)
            XCTAssertEqual(gate.speechEvidenceStart(now: 100.52) != nil, positives == 3)
            XCTAssertNil(gate.speechEvidenceStart(now: 100.98))
        }
    }

    /// Positive 20 fps intervals select original PCM on the same frozen capture clock.
    func testCompanionPreRollPreservesOriginalSamplesAndClockRate() throws {
        let clock = AudioCaptureClockSnapshot(id: .uptime, sourceAnchor: 100,
            uptimeAnchor: 99.96, relativeRate: 1.001)
        let start = try XCTUnwrap(clock.uptime(for: 100))
        let interval = try XCTUnwrap(clock.uptimeDuration(ActiveSpeakerInputTiming.companion20.videoFrameInterval))
        let original = (0..<4_800).map { Int16($0) }
        let selected = try XCTUnwrap(ActiveSpeakerAudioPreRoll.speakingAudio(
            original.withUnsafeBytes { Data($0) }, startedAt: start,
            speakingFrameTimes: [start, start + 2 * interval, start + 4 * interval],
            notBefore: start, now: start + 6 * interval, samplesPerSecond: 16_000 * clock.relativeRate,
            frameInterval: interval))
        let samples = selected.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertGreaterThanOrEqual(samples.count, 2_394)
        XCTAssertLessThanOrEqual(samples.count, 2_400)
        XCTAssertEqual(samples.count, Set(samples).count)
        XCTAssertTrue(samples.allSatisfy { (0..<800).contains(Int($0))
            || (1_600..<2_400).contains(Int($0)) || (3_200..<4_000).contains(Int($0)) })
    }

    /// Compares the entire feature tensor to an independent frozen numerical oracle.
    ///
    /// Args:
    ///   timing: Immutable production feature cadence.
    ///   expected: Python 0.6 coefficients for the same deterministic PCM.
    private func assertReference(_ timing: ActiveSpeakerInputTiming, expected: [Float]) throws {
        let actual = try ActiveSpeakerMFCC(window: .responsive, inputTiming: timing)
            .extract(samples(count: timing.sampleCount(for: .responsive)))
        assertCoefficients(actual, expected: expected)
    }

    /// Checks every coefficient with a float32-scale numerical tolerance.
    ///
    /// Args:
    ///   actual: Accelerate frontend output.
    ///   expected: Independent Python frontend output.
    private func assertCoefficients(_ actual: [Float], expected: [Float]) {
        XCTAssertEqual(actual.count, 520)
        XCTAssertEqual(actual.count, expected.count)
        for (index, pair) in zip(actual, expected).enumerated() {
            XCTAssertEqual(pair.0, pair.1, accuracy: 0.00002, "coefficient \(index)")
        }
    }

    /// Builds reproducible wide-band PCM using integer arithmetic in both reference languages.
    ///
    /// Args:
    ///   count: Number of original mono samples.
    /// Returns:
    ///   Deterministic PCM16 without captured speech.
    private func samples(count: Int) -> [Int16] {
        (0..<count).map { Int16(($0 * 73 + ($0 % 29) * 997) % 30_001 - 15_000) }
    }

    /// Reuses production matching limits with the selected model cadence.
    ///
    /// Args:
    ///   timing: Model cadence, independent of the real camera callback rate.
    /// Returns:
    ///   An ordered distinct-frame selection policy.
    private func videoConfiguration(_ timing: ActiveSpeakerInputTiming) -> ActiveSpeakerInputSelection.VideoConfiguration {
        .init(frameCount: 10, frameInterval: timing.videoFrameInterval,
              maximumDeviation: ActiveSpeakerTiming.videoMatchTolerance,
              maximumBufferedFrames: ActiveSpeakerTiming.maximumVideoFrames)
    }
}
