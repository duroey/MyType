import XCTest
import AVFoundation
@testable import Type4Me

final class AudioCaptureEngineTests: XCTestCase {

    func testAudioChunkSize() {
        XCTAssertEqual(AudioCaptureEngine.chunkByteSize, 6400)
    }

    func testSamplesPerChunk() {
        XCTAssertEqual(AudioCaptureEngine.samplesPerChunk, 3200)
    }

    func testTargetAudioFormat() {
        let format = AudioCaptureEngine.targetFormat
        XCTAssertEqual(format.sampleRate, 16000)
        XCTAssertEqual(format.channelCount, 1)
        XCTAssertEqual(format.commonFormat, .pcmFormatInt16)
    }

    func testPCM16FrameStatsReportsAmplitudeAndZeroRatio() {
        let samples: [Int16] = [0, 100, -200, 0]
        let data = samples.withUnsafeBufferPointer { pointer in
            Data(buffer: pointer)
        }

        let stats = AudioCaptureEngine.pcm16FrameStats(from: data)

        XCTAssertEqual(stats.sampleCount, 4)
        XCTAssertEqual(stats.minSample, -200)
        XCTAssertEqual(stats.maxSample, 100)
        XCTAssertEqual(stats.zeroRatio, 0.5, accuracy: 0.001)
        let expectedRMS = sqrt(Float(50_000) / 4)
        XCTAssertEqual(stats.rms, expectedRMS, accuracy: 0.001)
    }

    func testVoiceMovingToTheRightChannelKeepsASRAudioAndRecordingActive() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                     channels: 2, interleaved: interleaved))
            let engine = AudioCaptureEngine()
            var asrChunks: [Data] = []
            var meter: Float = 0
            var gate = BufferedRecordingEndGate(
                policy: .freeze(autoStopEnabled: true, acousticMode: .quiet, calibratedQuietThreshold: 50,
                                isAutomaticTrigger: true),
                configuration: .init(silenceSeconds: 0.8, noisyThreshold: 500), hadSpeech: true
            )
            var stopped = false
            engine.onAudioChunk = { asrChunks.append($0) }
            engine.onAudioLevel = { meter = $0 }
            engine.onAudioFrame = { stopped = gate.consume($0) }

            for channel in 0..<2 {
                let packet = try microphonePacket(format: format, activeChannel: channel)
                asrChunks.removeAll()
                meter = 0
                for _ in 0..<50 { engine.appendMicrophoneAudio(packet, timing: nil) }
                let lastChunk = try XCTUnwrap(asrChunks.last)
                let mixedRMS = (0.1 / 2) * Float(Int16.max) / sqrt(2)
                XCTAssertEqual(AudioCaptureEngine.pcm16FrameStats(from: lastChunk).rms, mixedRMS, accuracy: 10)
                XCTAssertGreaterThan(meter, 0)
                XCTAssertFalse(stopped)
            }
            let silence = try microphonePacket(format: format, activeChannel: nil)
            for _ in 0..<50 { engine.appendMicrophoneAudio(silence, timing: nil) }
            XCTAssertEqual(meter, 0)
            XCTAssertTrue(stopped)
        }
    }

    func testMicrophonePCMContainsTheMeanOfAllChannelsAtEachFrame() throws {
        for tag in [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo,
                    kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_MPEG_5_1_A] {
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            let count = Int(layout.channelCount)
            var frames: [[Int16]] = (0..<count).map { active in
                (0..<count).map { $0 == active ? 10_000 : 0 }
            }
            frames += [Array(repeating: 10_000, count: count), Array(repeating: .max, count: count),
                       Array(repeating: .min, count: count), Array(repeating: 0, count: count),
                       (0..<count).map { $0.isMultiple(of: 2) ? 10_000 : -10_000 },
                       (0..<count).map { Int16(1_000 * ($0 + 1)) }]

            for interleaved in [false, true] {
                let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                           interleaved: interleaved, channelLayout: layout)
                let frameCount = AVAudioFrameCount(frames.count)
                let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
                pcm.frameLength = pcm.frameCapacity
                let channels = try XCTUnwrap(pcm.int16ChannelData)
                for (index, frame) in frames.enumerated() {
                    for (channel, value) in frame.enumerated() {
                        channels[channel][index * pcm.stride] = value
                    }
                }
                let engine = AudioCaptureEngine()
                engine.appendMicrophoneAudio(try capturePacket(pcm), timing: nil)
                let samples = engine.getRecordedAudio().withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                XCTAssertEqual(samples.count, frames.count)
                for (frame, sample) in zip(frames, samples) {
                    let mean = Double(frame.reduce(0) { $0 + Int($1) }) / Double(count)
                    XCTAssertEqual(Double(sample), mean, accuracy: 1, "Channels \(frame), interleaved \(interleaved)")
                }
            }
        }
    }

    /// One 20 ms capture packet with a 1 kHz tone on the specified microphone channel.
    private func microphonePacket(format: AVAudioFormat, activeChannel: Int?) throws -> CMSampleBuffer {
        let frameCount = 960
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<frameCount {
                channels[channel][frame * buffer.stride] = channel == activeChannel
                    ? 0.1 * sin(2 * .pi * Float(frame) / 48) : 0
            }
        }
        return try capturePacket(buffer)
    }

    private func capturePacket(_ buffer: AVAudioPCMBuffer) throws -> CMSampleBuffer {
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(buffer.format.sampleRate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let packet = try CMSampleBuffer(dataBuffer: nil, formatDescription: buffer.format.formatDescription,
                                        numSamples: Int(buffer.frameLength), sampleTimings: [timing], sampleSizes: [])
        try packet.setDataBuffer(fromAudioBufferList: buffer.audioBufferList)
        return packet
    }

    /// Fractional rate conversion must retain every packet and its original sample order.
    func testFractionalRateConversionKeepsContinuousCaptureTimes() throws {
        for rate in [48_000.0, 44_100.0] {
            let sizes = Array(repeating: 512, count: 500)
            let result = try convertPackets(sampleRate: rate, packetSizes: sizes)
            XCTAssertGreaterThan(result.times.count, 200)
            XCTAssertTrue(result.times.allSatisfy { $0 != nil })
            let reference = try referenceAudio(sampleRate: rate, sampleCount: sizes.reduce(0, +))
            XCTAssertEqual(result.audio, Data(reference.prefix(result.audio.count)))
        }
    }

    /// A small callback after a large packet must not be dropped behind old converter output.
    func testVaryingPacketSizesKeepAllSamplesAndTimes() throws {
        let sizes = Array(repeating: [4_096, 16, 512, 64, 2_048, 8, 480], count: 60).flatMap { $0 }
        for rate in [48_000.0, 44_100.0] {
            let result = try convertPackets(sampleRate: rate, packetSizes: sizes)
            XCTAssertGreaterThan(result.times.count, 400)
            XCTAssertTrue(result.times.allSatisfy { $0 != nil })
            let reference = try referenceAudio(sampleRate: rate, sampleCount: sizes.reduce(0, +))
            XCTAssertEqual(result.audio, Data(reference.prefix(result.audio.count)))
        }
    }

    /// Draining real PCM must still mark an actual capture gap as unknown and then recover.
    func testRealCaptureGapStillRevokesFrameTimes() throws {
        let result = try convertPackets(sampleRate: 48_000, packetSizes: Array(repeating: 512, count: 300), gapAt: 150)
        XCTAssertTrue(result.times.contains { $0 == nil })
        XCTAssertTrue(result.times.suffix(40).allSatisfy { $0 != nil })
    }

    /// An unknown PTS must not be replaced with a guessed timestamp during converter drain.
    func testUnknownCaptureTimeStillRevokesFrameTimes() throws {
        let result = try convertPackets(sampleRate: 48_000, packetSizes: Array(repeating: 512, count: 300), unknownAt: 150)
        XCTAssertTrue(result.times.contains { $0 == nil })
        XCTAssertTrue(result.times.suffix(40).allSatisfy { $0 != nil })
    }

    /// Replacing a failed converter with no partial PCM must still revoke the next frame.
    func testFailedConversionRevokesEvidenceAcrossAnEmptyBufferBoundary() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               channels: 2, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        let engine = AudioCaptureEngine()
        var times: [TimeInterval?] = []
        let handler: (Data, CapturedAudioFrameTiming?) -> Void = { _, time in times.append(time?.capturedAt) }
        engine.onTimestampedAudioFrame = handler
        // At 48 kHz, this normal-primed source packet emits exactly one complete frame.
        let initialSamples = 976
        let first = try sineBuffer(format: format, sampleCount: initialSamples, start: 0)
        XCTAssertTrue(engine.convertCapturedAudio(first, using: converter, sourceTimestamp: 1_000))
        XCTAssertEqual(times.count, 1)
        XCTAssertNotNil(times.first ?? nil)
        XCTAssertEqual(engine.getRecordedAudio().count, AudioCaptureEngine.frameByteSize)

        let empty = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        XCTAssertFalse(engine.convertCapturedAudio(empty, using: converter, sourceTimestamp: 1_000.02))
        // Reattaching resets the timeline, just as capture does when replacing the converter.
        engine.onTimestampedAudioFrame = handler
        let replacement = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        var sourcePosition = initialSamples
        for size in [initialSamples, 960] {
            let input = try sineBuffer(format: format, sampleCount: size, start: sourcePosition)
            XCTAssertTrue(engine.convertCapturedAudio(input, using: replacement,
                sourceTimestamp: 1_000 + Double(sourcePosition) / format.sampleRate))
            sourcePosition += size
        }
        XCTAssertEqual(times.count, 3)
        guard times.count == 3 else { return }
        XCTAssertNil(times[1])
        XCTAssertNotNil(times[2])
    }

    /// Feeds synthetic PCM through the production conversion path without opening a device.
    ///
    /// Args:
    ///   sampleRate: Source PCM rate before resampling to 16 kHz.
    ///   packetSizes: Number of stereo samples supplied in each callback.
    ///   gapAt: Optional packet whose real capture time jumps forward by 25 ms.
    ///   unknownAt: Optional packet with an unavailable capture timestamp.
    /// Returns:
    ///   Unmodified converted PCM and the timestamps attached to complete 20 ms frames.
    private func convertPackets(sampleRate: Double, packetSizes: [Int], gapAt: Int? = nil,
                                unknownAt: Int? = nil) throws -> (audio: Data, times: [TimeInterval?]) {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 2, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        let engine = AudioCaptureEngine()
        var times: [TimeInterval?] = []
        engine.onTimestampedAudioFrame = { _, time in times.append(time?.capturedAt) }
        var position = 0
        var gap: TimeInterval = 0
        for (packet, size) in packetSizes.enumerated() {
            if packet == gapAt { gap += 0.025 }
            let input = try sineBuffer(format: format, sampleCount: size, start: position)
            let time: TimeInterval? = packet == unknownAt ? nil : 1_000 + Double(position) / sampleRate + gap
            XCTAssertTrue(engine.convertCapturedAudio(input, using: converter, sourceTimestamp: time))
            position += size
        }
        return (engine.getRecordedAudio(), times)
    }

    /// Builds deterministic stereo samples whose changing phase exposes dropped or repeated input.
    ///
    /// Args:
    ///   format: Noninterleaved Float32 format used by the synthetic source.
    ///   sampleCount: Number of samples in this packet.
    ///   start: Position of its first sample in the full source stream.
    /// Returns:
    ///   A self-contained source buffer independent of capture hardware.
    private func sineBuffer(format: AVAudioFormat, sampleCount: Int, start: Int) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)))
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for sample in 0..<sampleCount {
                channels[channel][sample] = 0.05 * sin(Float(start + sample) * 0.04)
            }
        }
        return buffer
    }

    /// Converts one complete reference stream and flushes only its end-of-stream filter tail.
    ///
    /// Args:
    ///   sampleRate: Same source rate used by the packetized control.
    ///   sampleCount: Complete stream length before resampling.
    /// Returns:
    ///   Reference PCM whose prefix must exactly match all streaming output.
    private func referenceAudio(sampleRate: Double, sampleCount: Int) throws -> Data {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 2, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        let input = try sineBuffer(format: format, sampleCount: sampleCount, start: 0)
        let capacity = AVAudioFrameCount(ceil(Double(sampleCount) * AudioCaptureEngine.sampleRate / sampleRate))
            + AVAudioFrameCount(AudioCaptureEngine.samplesPerFrame)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioCaptureEngine.targetFormat, frameCapacity: capacity))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if !supplied {
                supplied = true
                outStatus.pointee = .haveData
                return input
            }
            outStatus.pointee = .endOfStream
            return nil
        }
        XCTAssertNotEqual(status, .error)
        XCTAssertNil(error)
        let bytes = try XCTUnwrap(output.audioBufferList.pointee.mBuffers.mData)
        return Data(bytes: bytes, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }
}
