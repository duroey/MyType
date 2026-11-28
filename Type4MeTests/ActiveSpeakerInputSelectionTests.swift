import XCTest
@testable import Type4Me

/// Checks synchronized input selection without devices, model inference, or shared build state.
final class ActiveSpeakerInputSelectionTests: XCTestCase {
    /// A nearest-neighbor collision must not hide another complete assignment within tolerance.
    func testFindsDistinctFramesWhenIndependentNearestNeighborsCollide() {
        let timestamps = [99.975, 100.019, 100.065]
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(frameCount: 2)
        ), [1, 2])
    }

    /// A locally nearer first match must not consume the only valid match for a later target.
    func testEarlierAlternativePreservesTheEntireWindow() {
        let timestamps = [99.975, 100.019, 100.065]
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(frameCount: 3)
        ), [0, 1, 2])
    }

    /// Spare camera frames are skipped to minimize total error without duplicating input.
    func testChoosesClosestCompleteAssignment() {
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: [100, 100.034, 100.044, 100.08], windowStartedAt: 100,
            configuration: videoConfiguration(frameCount: 3)
        ), [0, 2, 3])
    }

    /// Real ten-frame cadence may jitter while remaining ordered and within the same bound.
    func testResponsiveWindowAcceptsBoundedCaptureJitter() {
        let offsets = [0.021, -0.001, 0.009, -0.018, 0.006, 0.014, -0.005, 0.002, -0.011, 0.008]
        let timestamps = offsets.enumerated().map { 100 + Double($0.offset) * 0.04 + $0.element }
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(frameCount: 10)
        ), Array(0..<10))
    }

    /// Missing capture cannot be replaced with a duplicate or an out-of-tolerance frame.
    func testIncompleteAndOutOfToleranceWindowsReject() {
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: [100, 100.04, 100.12], windowStartedAt: 100,
            configuration: videoConfiguration(frameCount: 3)
        ))
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: [0.026], windowStartedAt: 0, configuration: videoConfiguration(frameCount: 1)
        ), [0])
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: [0.0261], windowStartedAt: 0, configuration: videoConfiguration(frameCount: 1)
        ))
    }

    /// Malformed source clocks and oversized buffers never enter the assignment search.
    func testInvalidVideoInputsReject() {
        for timestamps in [[Double.nan], [.infinity], [-1], [100, 100], [100.04, 100]] {
            XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
                timestamps: timestamps, windowStartedAt: 100, configuration: videoConfiguration(frameCount: 1)
            ))
        }
        for start in [Double.nan, .infinity, -1] {
            XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
                timestamps: [100], windowStartedAt: start, configuration: videoConfiguration(frameCount: 1)
            ))
        }
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: (0..<129).map { 100 + Double($0) * 0.04 }, windowStartedAt: 100,
            configuration: videoConfiguration(frameCount: 10)
        ))
        XCTAssertNil(ActiveSpeakerInputSelection.videoFrameIndices(
            timestamps: [100], windowStartedAt: 100, configuration: videoConfiguration(frameCount: 0)
        ))
    }

    /// A 120 ms quiet phrase must reach the model even when surrounding silence dilutes its RMS.
    func testShortQuietSpeechSurvivesSurroundingSilence() {
        for offset in [0, 1, 159, 319, 320, 1_279] {
            var samples = Array(repeating: Int16(0), count: 6_640)
            samples.replaceSubrange(offset..<offset + 1_920, with: repeatElement(Int16(100), count: 1_920))
            let wholeWindowRMS = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
            XCTAssertLessThan(wholeWindowRMS, energyConfiguration.minimumFrameRMS)
            XCTAssertTrue(ActiveSpeakerInputSelection.hasSustainedEnergy(samples, configuration: energyConfiguration))
        }
    }

    /// Silence and continuous sub-threshold noise still avoid unnecessary model inference.
    func testSilenceAndLowNoiseReject() {
        for level: Int16 in [0, 20, 59] {
            XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(
                Array(repeating: level, count: 6_640), configuration: energyConfiguration
            ))
        }
    }

    /// A maximum-amplitude sample never creates several energetic subframes, including at boundaries.
    func testIsolatedSampleSpikeRejectsAcrossFrameBoundaries() {
        for offset in [0, 159, 319, 320, 639, 640, 6_639] {
            for value in [Int16.min, Int16.max] {
                var samples = Array(repeating: Int16(0), count: 6_640)
                samples[offset] = value
                XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(samples, configuration: energyConfiguration))
            }
        }
    }

    /// A single 20 ms transient cannot pass by straddling two analysis subframes.
    func testOneSubframeTransientAndSeparatedBurstsReject() {
        for offset in [0, 1, 159, 319] {
            var samples = Array(repeating: Int16(0), count: 6_640)
            samples.replaceSubrange(offset..<offset + 320, with: repeatElement(Int16.max, count: 320))
            XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(samples, configuration: energyConfiguration))
        }
        var separated = Array(repeating: Int16(0), count: 6_640)
        for start in [0, 640, 1_280] {
            separated.replaceSubrange(start..<start + 320, with: repeatElement(Int16(100), count: 320))
        }
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(separated, configuration: energyConfiguration))
    }

    /// Only complete consecutive subframes count, and the configured RMS boundary is inclusive.
    func testEnergyRequiresCompleteConsecutiveSubframes() {
        XCTAssertTrue(ActiveSpeakerInputSelection.hasSustainedEnergy(
            Array(repeating: Int16(60), count: 960), configuration: energyConfiguration
        ))
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(
            Array(repeating: Int16(100), count: 959), configuration: energyConfiguration
        ))
        var incompleteTail = Array(repeating: Int16(0), count: 6_640)
        incompleteTail.replaceSubrange(5_760..<6_640, with: repeatElement(Int16(100), count: 880))
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(incompleteTail, configuration: energyConfiguration))
    }

    func testEnergyUsesOnlyTheSuppliedAudioSlice() {
        let samples = Array(repeating: Int16(0), count: 7)
            + Array(repeating: Int16(100), count: 960)
            + Array(repeating: Int16(0), count: 960)
        XCTAssertTrue(ActiveSpeakerInputSelection.hasSustainedEnergy(
            samples[7..<967], configuration: energyConfiguration
        ))
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(
            samples.suffix(960), configuration: energyConfiguration
        ))
    }

    /// Invalid energy policies and windows stay bounded and cannot bypass the screen.
    func testInvalidEnergyInputsReject() {
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy([], configuration: energyConfiguration))
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy(
            Array(repeating: Int16(100), count: 6_641), configuration: energyConfiguration
        ))
        let invalid = ActiveSpeakerInputSelection.EnergyConfiguration(
            frameSampleCount: 0, minimumConsecutiveFrames: 3, minimumFrameRMS: 60, maximumSamples: 6_640
        )
        XCTAssertFalse(ActiveSpeakerInputSelection.hasSustainedEnergy([100], configuration: invalid))
    }

    /// Builds a small alignment policy with the production cadence and error limit.
    ///
    /// Args:
    ///   frameCount: Number of target frames needed by this fixture.
    /// Returns:
    ///   A bounded video-selection policy without device ownership.
    private func videoConfiguration(frameCount: Int) -> ActiveSpeakerInputSelection.VideoConfiguration {
        .init(frameCount: frameCount, frameInterval: 0.04, maximumDeviation: 0.026, maximumBufferedFrames: 128)
    }

    private var energyConfiguration: ActiveSpeakerInputSelection.EnergyConfiguration {
        .init(frameSampleCount: 320, minimumConsecutiveFrames: 3, minimumFrameRMS: 60, maximumSamples: 6_640)
    }
}
