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
        let first = try XCTUnwrap(FocusVoiceStandard.openingThreshold(deviceUID: "a", defaults: defaults))
        XCTAssertEqual(first, 340, accuracy: 0.001)
        XCTAssertNil(FocusVoiceStandard.openingThreshold(deviceUID: "b", defaults: defaults))

        XCTAssertTrue(FocusVoiceStandard.record(.init(deviceUID: "b", rms: 150), defaults: defaults))
        let second = try XCTUnwrap(FocusVoiceStandard.openingThreshold(deviceUID: "b", defaults: defaults))
        XCTAssertEqual(second, 127.5, accuracy: 0.001)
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

    func testFixedOpeningThresholdBelowTheFallbackFloorIsRetainedForStop() {
        let threshold = RecognitionSession.resolveAutoStopEffectiveThreshold(
            noiseSnapshot: nil, fallbackThreshold: 500, triggerThreshold: 90
        )
        XCTAssertEqual(threshold, 90)
    }
}
