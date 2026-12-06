import XCTest
@testable import Type4Me

final class FocusVoiceStandardTests: XCTestCase {
    @MainActor
    func testFirstConfirmedSpeakingLevelStaysFixedForItsMicrophone() throws {
        let suite = "FocusVoiceStandardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(FocusVoiceStandard.record(.init(deviceUID: "a", rms: 400), defaults: defaults))
        XCTAssertFalse(FocusVoiceStandard.record(.init(deviceUID: "a", rms: 200), defaults: defaults))
        XCTAssertFalse(FocusVoiceStandard.record(.init(deviceUID: "a", rms: 800), defaults: defaults))
        let first = try XCTUnwrap(FocusVoiceStandard.openingThreshold(deviceUID: "a", acousticMode: .noisy, defaults: defaults))
        XCTAssertEqual(first, 240, accuracy: 0.001)
        XCTAssertNil(FocusVoiceStandard.openingThreshold(deviceUID: "b", acousticMode: .quiet, defaults: defaults))

        XCTAssertTrue(FocusVoiceStandard.record(.init(deviceUID: "b", rms: 150), defaults: defaults))
        let second = try XCTUnwrap(FocusVoiceStandard.openingThreshold(deviceUID: "b", acousticMode: .quiet, defaults: defaults))
        XCTAssertEqual(second, 90, accuracy: 0.001)
    }

    func testSpeechLevelCountsVoicedFramesAcrossChunkBoundaries() throws {
        let samples = Array(repeating: Int16(20), count: 20 * AudioCaptureEngine.samplesPerFrame)
            + Array(repeating: Int16(400), count: 30 * AudioCaptureEngine.samplesPerFrame)
            + Array(repeating: Int16(20), count: 45 * AudioCaptureEngine.samplesPerFrame)
        let pcm = samples.withUnsafeBytes { Data($0) }
        let split = AudioCaptureEngine.frameByteSize * 25 + 8
        let level = try XCTUnwrap(FocusVoiceStandard.speechLevel(in: [pcm.prefix(split), pcm.dropFirst(split)]))
        XCTAssertEqual(level, 400, accuracy: 0.001)
    }

    func testAOneFrameClickDoesNotEstablishTheVoiceStandard() {
        let samples = Array(repeating: Int16(800), count: AudioCaptureEngine.samplesPerFrame)
            + Array(repeating: Int16(20), count: 24 * AudioCaptureEngine.samplesPerFrame)
        let pcm = samples.withUnsafeBytes { Data($0) }
        XCTAssertNil(FocusVoiceStandard.speechLevel(in: [pcm]))
    }

    func testQuietGateUsesTheFixedThresholdBeforeAmbientCalibration() {
        var gate = QuietWakeupGate()
        for _ in 1..<QuietWakeupConfiguration.onsetFrames {
            XCTAssertFalse(gate.consume(180, openingThreshold: 160))
        }
        XCTAssertTrue(gate.consume(180, openingThreshold: 160))
        XCTAssertNil(gate.threshold)
    }
}
