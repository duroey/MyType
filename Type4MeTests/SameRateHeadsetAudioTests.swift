import AVFoundation
import os
import XCTest
@testable import Type4Me

final class SameRateHeadsetAudioTests: XCTestCase {
    private enum HardwareProbe {
        static let deviceNameKey = "MYTYPE_HEADSET_TIMING_DEVICE"
        static let minimumFrames = 300
        static let timeout: TimeInterval = 12
        static let minimumValidFraction = 0.99
    }

    private struct CaptureStatistics {
        var frames = 0
        var validTimes = 0
        var futureTimes = 0
        var maximumAge: TimeInterval = 0
        var maximumRMS: Float = 0
    }

    /// Exact 16 kHz headset packets retain their capture timestamps through PCM format conversion.
    func testHeadsetFormatKeepsEveryFrameTimeAndSample() throws {
        for commonFormat in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16] {
            for interleaved in [false, true] {
                let result = try convertPackets(format: commonFormat, interleaved: interleaved,
                                                sizes: Array(repeating: 320, count: 100))
                XCTAssertEqual(result.times.count, 100)
                XCTAssertTrue(result.times.allSatisfy { $0 != nil })
                XCTAssertEqual(result.audio, expectedPCM(count: 32_000))
                for (index, time) in result.times.enumerated() {
                    if let time { XCTAssertEqual(time, 1_000 + Double(index) * 0.02, accuracy: 1e-8) }
                }
            }
        }
    }

    /// Short and coalesced same-rate packets must not lose original sample order or timing.
    func testVaryingSameRatePacketsKeepPCMAndTimes() throws {
        let sizes = Array(repeating: [120, 160, 240, 320, 480], count: 40).flatMap { $0 }
        for commonFormat in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16] {
            for interleaved in [false, true] {
                let result = try convertPackets(format: commonFormat, interleaved: interleaved, sizes: sizes)
                XCTAssertEqual(result.times.count, sizes.reduce(0, +) / 320)
                XCTAssertTrue(result.times.allSatisfy { $0 != nil })
                XCTAssertEqual(result.audio, expectedPCM(count: sizes.reduce(0, +)))
            }
        }
    }

    /// Same-rate conversion must still revoke genuinely missing or discontinuous capture evidence.
    func testUnknownTimesAndRealGapsStayUnknownThenRecover() throws {
        for unknown in [false, true] {
            let result = try convertPackets(format: .pcmFormatFloat32, interleaved: false,
                                            sizes: Array(repeating: 160, count: 200),
                                            discontinuityAt: 80, missingTime: unknown)
            XCTAssertTrue(result.times.contains { $0 == nil })
            XCTAssertTrue(result.times.prefix(30).allSatisfy { $0 != nil })
            XCTAssertTrue(result.times.suffix(40).allSatisfy { $0 != nil })
        }
    }

    /// A real sample-rate converter using unsupported priming must continue to revoke time evidence.
    func testNonNormalResamplingStillRejectsFrameTimes() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               channels: 1, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        converter.primeMethod = .none
        let engine = AudioCaptureEngine()
        var times: [TimeInterval?] = []
        engine.onTimestampedAudioFrame = { _, time in times.append(time?.capturedAt) }
        for index in 0..<30 {
            let input = try buffer(format: format, count: 960, start: index * 960)
            XCTAssertTrue(engine.convertCapturedAudio(input, using: converter,
                sourceTimestamp: 1_000 + Double(index) * 0.02))
        }
        XCTAssertFalse(times.isEmpty)
        XCTAssertTrue(times.allSatisfy { $0 == nil })
    }

    /// Explicitly tests connected hardware without retaining audio or changing microphone preferences.
    ///
    /// Raises:
    ///   XCTSkip: Hardware capture was not explicitly requested or is not authorized.
    ///   Error: The requested device or capture pipeline is unavailable.
    func testOptInConnectedHeadsetKeepsCaptureTiming() throws {
        guard let name = ProcessInfo.processInfo.environment[HardwareProbe.deviceNameKey], !name.isEmpty else {
            throw XCTSkip("A connected-headset capture requires an explicit device name")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Connected-headset capture requires existing microphone authorization")
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                                         position: .unspecified)
        let device = try XCTUnwrap(discovery.devices.first(where: { $0.localizedName.contains(name) }))
        let statistics = OSAllocatedUnfairLock(initialState: CaptureStatistics())
        let enoughFrames = expectation(description: "Connected headset supplies timestamped frames")
        let engine = AudioCaptureEngine()
        engine.selectedDeviceUID = device.uniqueID
        engine.retainsRecordedAudio = false
        engine.onTimestampedAudioFrame = { data, time in
            let level = AudioCaptureEngine.pcm16FrameStats(from: data).rms
            let now = ProcessInfo.processInfo.systemUptime
            let complete = statistics.withLock { state in
                state.frames += 1
                state.maximumRMS = max(state.maximumRMS, level)
                if let time = time?.capturedAt, time.isFinite, time >= 0 {
                    if time > now {
                        state.futureTimes += 1
                    } else {
                        state.validTimes += 1
                        state.maximumAge = max(state.maximumAge, now - time)
                    }
                }
                return state.frames == HardwareProbe.minimumFrames
            }
            if complete { enoughFrames.fulfill() }
        }
        defer { engine.stop() }
        try engine.start()
        wait(for: [enoughFrames], timeout: HardwareProbe.timeout)
        let result = statistics.withLock { $0 }
        XCTAssertGreaterThanOrEqual(result.frames, HardwareProbe.minimumFrames)
        XCTAssertGreaterThanOrEqual(Double(result.validTimes) / Double(max(1, result.frames)),
                                    HardwareProbe.minimumValidFraction)
        XCTAssertEqual(result.futureTimes, 0)
        XCTAssertLessThan(result.maximumAge, LookToSpeakSettings.Configuration().audioMaximumAge)
        XCTAssertTrue(engine.getRecordedAudio().isEmpty)
        print("Headset timing: device=\(device.localizedName) frames=\(result.frames) "
              + "validTimes=\(result.validTimes) futureTimes=\(result.futureTimes) maxAgeMs=\(result.maximumAge * 1_000) "
              + "maxRMS=\(result.maximumRMS) audioRetained=false")
    }

    /// Converts synthetic PCM through the production engine without opening any capture device.
    ///
    /// Args:
    ///   commonFormat: Floating-point or signed integer source samples.
    ///   interleaved: Source layout reported by the capture device.
    ///   sizes: Actual source samples in each packet.
    ///   discontinuityAt: Optional packet whose source clock becomes discontinuous.
    ///   missingTime: Whether that packet lacks a timestamp instead of introducing a real gap.
    /// Returns:
    ///   Production converted bytes and the exact delivered 20 ms frame timestamps.
    /// Raises:
    ///   Error: A synthetic format or buffer could not be allocated.
    private func convertPackets(format commonFormat: AVAudioCommonFormat, interleaved: Bool, sizes: [Int],
                                discontinuityAt: Int? = nil, missingTime: Bool = false)
        throws -> (audio: Data, times: [TimeInterval?]) {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: commonFormat, sampleRate: 16_000,
                                               channels: 1, interleaved: interleaved))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioCaptureEngine.targetFormat))
        let engine = AudioCaptureEngine()
        var times: [TimeInterval?] = []
        engine.onTimestampedAudioFrame = { _, time in times.append(time?.capturedAt) }
        var position = 0
        for (index, size) in sizes.enumerated() {
            let input = try buffer(format: format, count: size, start: position)
            let gap = !missingTime && discontinuityAt.map { index >= $0 } == true ? 0.08 : 0
            let time: TimeInterval? = missingTime && index == discontinuityAt
                ? nil : 1_000 + Double(position) / format.sampleRate + gap
            XCTAssertTrue(engine.convertCapturedAudio(input, using: converter, sourceTimestamp: time))
            position += size
        }
        return (engine.getRecordedAudio(), times)
    }

    /// Builds exact representable PCM so format conversion can be checked byte for byte.
    ///
    /// Args:
    ///   format: Single-channel PCM format.
    ///   count: Samples in this packet.
    ///   start: Offset within the deterministic source sequence.
    /// Returns:
    ///   Original unmodified samples with no capture or model dependencies.
    /// Raises:
    ///   Error: The source buffer or channel pointer is unavailable.
    private func buffer(format: AVAudioFormat, count: Int, start: Int) throws -> AVAudioPCMBuffer {
        let result = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        result.frameLength = AVAudioFrameCount(count)
        if format.commonFormat == .pcmFormatFloat32 {
            let channel = try XCTUnwrap(result.floatChannelData?.pointee)
            for index in 0..<count { channel[index] = Float((start + index) % 2_048 - 1_024) / 32_768 }
        } else {
            let channel = try XCTUnwrap(result.int16ChannelData?.pointee)
            for index in 0..<count { channel[index] = Int16((start + index) % 2_048 - 1_024) }
        }
        return result
    }

    /// Returns the original integer source sequence independently of converter internals.
    ///
    /// Args:
    ///   count: Number of input samples expected after a lossless same-rate conversion.
    /// Returns:
    ///   Signed PCM16 source bytes used to detect dropped, repeated or modified audio.
    private func expectedPCM(count: Int) -> Data {
        let samples = (0..<count).map { Int16($0 % 2_048 - 1_024) }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
