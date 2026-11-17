import AVFoundation
import XCTest
@testable import Type4Me

/// Replays timing metadata and synthetic PCM without acquiring a microphone or camera.
final class AudioCaptureClockTests: XCTestCase {
    /// Reproduces the exact historical failure when host corrections are treated as PCM gaps.
    func testRealTraceReproducesFiftyEightUnknownFramesInHostDomain() {
        let times = replay(useSourcePTS: false)
        XCTAssertEqual(times.count, 603)
        XCTAssertEqual(times.filter { $0 == nil }.count, 58)
    }

    /// The same 377 real packets are entirely continuous on their original source clock.
    func testRealTraceHasNoMissingFramesInSourceDomain() {
        let times = replay(useSourcePTS: true)
        XCTAssertEqual(times.count, 603)
        XCTAssertTrue(times.allSatisfy { $0 != nil })
        for pair in zip(times, times.dropFirst()) {
            XCTAssertEqual(pair.1!.time - pair.0!.time, 0.02, accuracy: 1e-7)
        }
    }

    /// Production format-only conversion preserves all PCM and attaches valid source-clock metadata.
    func testRealTraceThroughProductionConverterKeepsPCMAndClockCorrections() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16,
            sampleRate: 16_000, channels: 1, interleaved: true))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        let engine = AudioCaptureEngine()
        let id = AudioCaptureClockID(capture: UUID(), epoch: 1)
        var frames: [CapturedAudioFrameTiming?] = []
        var original = Data()
        engine.onTimestampedAudioFrame = { _, timing in frames.append(timing) }
        for (index, time) in CompanionCaptureClockTrace.times.enumerated() {
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            input.frameLength = 512
            let samples = try XCTUnwrap(input.int16ChannelData)[0]
            for sample in 0..<512 { samples[sample] = Int16(truncatingIfNeeded: index * 512 + sample) }
            original.append(Data(bytes: samples, count: 512 * MemoryLayout<Int16>.size))
            let clock = AudioCaptureClockSnapshot(id: id, sourceAnchor: time.source,
                                                 uptimeAnchor: time.uptime, relativeRate: 1)
            XCTAssertTrue(engine.convertCapturedAudio(input, using: converter,
                sourceTimestamp: time.source, sourceClock: clock))
        }
        XCTAssertEqual(frames.count, 603)
        XCTAssertTrue(frames.allSatisfy { $0 != nil && $0?.clock.id == id })
        XCTAssertEqual(engine.getRecordedAudio(), original)
        let last = try XCTUnwrap(frames.last ?? nil)
        XCTAssertGreaterThan(last.sourceStartedAt - (try XCTUnwrap(last.capturedAt)), 0.039)
        // A window reprojects older samples with one correlation, not their older packet offsets.
        let first = try XCTUnwrap(frames[0])
        let reprojected = try XCTUnwrap(first.capturedAt(using: last.clock))
        XCTAssertEqual(reprojected, last.clock.uptimeAnchor
            + first.sourceStartedAt - last.clock.sourceAnchor, accuracy: 1e-7)
        XCTAssertGreaterThan((try XCTUnwrap(first.capturedAt)) - reprojected, 0.039)
    }

    /// A genuine source gap, missing PTS, or clock replacement still revokes affected frames.
    func testRealSourceDiscontinuitiesAreNotHiddenByHostCalibration() {
        for failure in ["gap", "unknown", "clock"] {
            let times = replay(useSourcePTS: true, failure: failure)
            XCTAssertTrue(times[235..<255].contains { $0 == nil }, failure)
            XCTAssertTrue(times.suffix(40).allSatisfy { $0 != nil }, failure)
        }
    }

    /// A late packet cannot replace a newer epoch even after its media window was revoked.
    func testOlderClockEpochCannotReviveAfterReplacement() {
        let capture = UUID()
        let old = AudioCaptureClockID(capture: capture, epoch: 1)
        let current = AudioCaptureClockID(capture: capture, epoch: 2)
        var tracker = AudioCaptureClockEpochTracker()
        XCTAssertEqual(tracker.observe(old), .initial)
        XCTAssertEqual(tracker.observe(current), .changed)
        XCTAssertEqual(tracker.observe(old), .obsolete)
        XCTAssertEqual(tracker.observe(current), .unchanged)
        XCTAssertEqual(tracker.observe(old), .obsolete)
        // A measured-rate/anchor correction keeps the same clock ID and media ownership.
        XCTAssertEqual(tracker.observe(current), .unchanged)
    }

    /// A 20 ms frame crossing packet/clock boundaries cannot inherit the newest packet's identity.
    func testPartialFramesAcrossUnknownPTSAndEpochChangesStayUnknown() {
        for changesClock in [false, true] {
            var timeline = AudioFrameTimestampTimeline()
            let capture = UUID()
            let first = AudioCaptureClockID(capture: capture, epoch: 1)
            let next = AudioCaptureClockID(capture: capture, epoch: changesClock ? 2 : 1)
            timeline.appendInput(sampleCount: 512, sampleRate: 16_000, capturedAt: 60_000,
                                 historyDuration: 0, clockID: first)
            timeline.appendOutput(sampleCount: 512)
            XCTAssertNotNil(timeline.takeFrame(byteCount: 640))
            timeline.appendInput(sampleCount: 512, sampleRate: 16_000,
                capturedAt: changesClock ? 60_000.032 : nil, historyDuration: 0, clockID: next)
            timeline.appendOutput(sampleCount: 512)
            XCTAssertNil(timeline.takeFrame(byteCount: 640))
            XCTAssertNil(timeline.takeFrame(byteCount: 640))
        }
    }

    /// Resampler history and a partial 20 ms frame must not cross a replaced source clock.
    func testResamplingAcrossClockChangeRevokesHistoryThenRecovers() throws {
        for rate in [44_100.0, 48_000.0] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: rate, channels: 2, interleaved: false))
            let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
            let engine = AudioCaptureEngine()
            let capture = UUID()
            var times: [CapturedAudioFrameTiming?] = []
            engine.onTimestampedAudioFrame = { _, time in times.append(time) }
            for packet in 0..<300 {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
                buffer.frameLength = 512
                let channels = try XCTUnwrap(buffer.floatChannelData)
                for channel in 0..<2 {
                    for sample in 0..<512 { channels[channel][sample] = 0.01 }
                }
                let source = 60_000 + Double(packet * 512) / rate
                let clock = AudioCaptureClockSnapshot(
                    id: AudioCaptureClockID(capture: capture, epoch: packet < 150 ? 1 : 2),
                    sourceAnchor: source, uptimeAnchor: source - 0.04, relativeRate: 1)
                XCTAssertTrue(engine.convertCapturedAudio(buffer, using: converter,
                    sourceTimestamp: source, sourceClock: clock))
            }
            XCTAssertTrue(times.contains { $0 == nil }, "Old filter history must lose time authorization")
            XCTAssertTrue(times.prefix(40).allSatisfy { $0?.clock.id.epoch == 1 })
            XCTAssertTrue(times.suffix(40).allSatisfy { $0?.clock.id.epoch == 2 })
        }
    }

    /// Core Media's relative rate is source per host, so source durations must be divided by it.
    func testRelativeRateMatchesCoreMediaAnchorConversion() throws {
        let host = CMClockGetHostTimeClock()
        var created: CMTimebase?
        XCTAssertEqual(CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
            sourceClock: host, timebaseOut: &created), noErr)
        let source = try XCTUnwrap(created)
        XCTAssertEqual(CMTimebaseSetTime(source, time: CMTime(seconds: 500, preferredTimescale: 1_000_000)), noErr)
        XCTAssertEqual(CMTimebaseSetRate(source, rate: 2), noErr)
        var rate = 0.0
        var sourceAnchor = CMTime.invalid
        var hostAnchor = CMTime.invalid
        XCTAssertEqual(CMSyncGetRelativeRateAndAnchorTime(source, relativeTo: host,
            relativeRateOut: &rate, anchorTimeOut: &sourceAnchor,
            relativeToAnchorTimeOut: &hostAnchor), noErr)
        let clock = AudioCaptureClockSnapshot(id: .uptime,
            sourceAnchor: sourceAnchor.seconds, uptimeAnchor: hostAnchor.seconds, relativeRate: rate)
        let target = CMTimeAdd(sourceAnchor, CMTime(seconds: 3, preferredTimescale: 1_000_000))
        let expected = CMSyncConvertTime(target, from: source, to: host).seconds
        XCTAssertEqual(rate, 2)
        XCTAssertEqual(try XCTUnwrap(clock.uptime(for: target.seconds)), expected, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(clock.uptimeDuration(0.04)), 0.02, accuracy: 1e-12)
    }

    /// Mapping preserves age/future evidence instead of assigning a queue-delivery timestamp.
    func testProjectionPreservesAgeRejectsBadClocksAndCannotCrossEpochs() throws {
        let id = AudioCaptureClockID(capture: UUID(), epoch: 3)
        let clock = AudioCaptureClockSnapshot(id: id, sourceAnchor: 900_000,
            uptimeAnchor: 899_999.96, relativeRate: 1.0002)
        let delayed = CapturedAudioFrameTiming(sourceStartedAt: 899_998, clock: clock)
        XCTAssertLessThan(try XCTUnwrap(delayed.capturedAt), 899_999)
        let future = CapturedAudioFrameTiming(sourceStartedAt: 900_001, clock: clock)
        XCTAssertGreaterThan(try XCTUnwrap(future.capturedAt), 900_000)
        let replacement = AudioCaptureClockSnapshot(
            id: AudioCaptureClockID(capture: id.capture, epoch: 4), sourceAnchor: clock.sourceAnchor,
            uptimeAnchor: clock.uptimeAnchor, relativeRate: clock.relativeRate)
        XCTAssertNil(delayed.capturedAt(using: replacement))
        for invalidRate in [0.0, -1, .nan, .infinity] {
            let invalid = AudioCaptureClockSnapshot(id: id, sourceAnchor: 1,
                uptimeAnchor: 1, relativeRate: invalidRate)
            XCTAssertNil(invalid.uptime(for: 1))
            XCTAssertNil(invalid.uptimeDuration(0.02))
        }
        XCTAssertNil(clock.uptime(for: .nan))
        XCTAssertNil(clock.uptime(for: -1))
    }

    /// Evidence cadence and retained PCM use the same clock rate without modifying samples.
    func testWindowProjectionKeepsVideoAndPreRollInOneClockDomain() throws {
        let clock = AudioCaptureClockSnapshot(id: .uptime, sourceAnchor: 60_000,
            uptimeAnchor: 59_999.96, relativeRate: 1.001)
        let start = try XCTUnwrap(clock.uptime(for: 60_000))
        let interval = try XCTUnwrap(clock.uptimeDuration(0.04))
        let video = (0..<10).map { start + Double($0) * interval }
        let configuration = ActiveSpeakerInputSelection.VideoConfiguration(frameCount: 10,
            frameInterval: interval, maximumDeviation: 0.026, maximumBufferedFrames: 128)
        XCTAssertEqual(ActiveSpeakerInputSelection.videoFrameIndices(timestamps: video,
            windowStartedAt: start, configuration: configuration), Array(0..<10))
        let data = [Int16](repeating: 100, count: 640).withUnsafeBufferPointer { Data(buffer: $0) }
        let trimmed = try XCTUnwrap(ActiveSpeakerAudioPreRoll.audio(data, startedAt: start,
            notBefore: start + 0.02 / clock.relativeRate,
            samplesPerSecond: 16_000 * clock.relativeRate))
        XCTAssertLessThanOrEqual(abs(trimmed.count / 2 - 320), 1)
        var gate = ActiveSpeakerEvidenceGate(expectedWindow: .responsive)
        let prediction = ActiveSpeakerPrediction(windowStartedAt: start,
            avSpeaking: Array(repeating: 1, count: 10), visualSpeaking: Array(repeating: 1, count: 10),
            analyzedAt: start + 0.38, sourceEpoch: 1, window: .responsive, captureFrameInterval: interval)
        gate.consume(prediction, now: start + 0.39)
        let evidence = try XCTUnwrap(gate.speechEvidenceInterval(now: start + 0.39, notBefore: start))
        XCTAssertEqual(evidence.lowerBound, start, accuracy: 1e-7)
        XCTAssertEqual(evidence.upperBound, video.last!, accuracy: 1e-7)
    }

    /// Feeds the observed source/host pairs through the actual production metadata timeline.
    ///
    /// Args:
    ///   useSourcePTS: Whether continuity uses original PTS or the historical host-domain mistake.
    ///   failure: Optional source discontinuity inserted at packet 150, independently of host drift.
    /// Returns:
    ///   Complete 20 ms source timestamps, including nil at genuine unsafe boundaries.
    private func replay(useSourcePTS: Bool, failure: String? = nil) -> [AudioSourceTimestamp?] {
        var timeline = AudioFrameTimestampTimeline()
        var pending = 0
        var frames: [AudioSourceTimestamp?] = []
        let capture = UUID()
        for (index, pair) in CompanionCaptureClockTrace.times.enumerated() {
            var time: Double? = useSourcePTS ? pair.source : pair.uptime
            if failure == "gap", index >= 150 { time = time.map { $0 + 0.025 } }
            if failure == "unknown", index == 150 { time = nil }
            let epoch: UInt64 = failure == "clock" && index >= 150 ? 2 : 1
            timeline.appendInput(sampleCount: 512, sampleRate: 16_000, capturedAt: time,
                historyDuration: 0, clockID: AudioCaptureClockID(capture: capture, epoch: epoch))
            timeline.appendOutput(sampleCount: 512)
            pending += 512
            while pending >= 320 {
                frames.append(timeline.takeFrame(byteCount: 640))
                pending -= 320
            }
        }
        return frames
    }
}
