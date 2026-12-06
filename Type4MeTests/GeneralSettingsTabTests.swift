import XCTest
@testable import Type4Me

final class GeneralSettingsTabTests: XCTestCase {
    /// Half-second countdown boundaries never display zero before the final valid audio frame.
    func testNoiseCalibrationRemainingAudioUsesSharedFrameDuration() {
        for (frames, expected) in [(150, 1.5), (76, 1.5), (75, 1.5), (51, 1.5),
                                   (50, 1.0), (26, 1.0), (25, 0.5), (1, 0.5), (0, 0.0), (-1, 0.0)] {
            XCTAssertEqual(Double(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: frames)), expected)
        }
    }

    /// A retained pause reason translates at display time instead of retaining stale language.
    func testNoiseCalibrationPauseReasonsRenderBothLanguages() {
        let speech = NoiseFloorCalibrationPauseReason.speech
        XCTAssertEqual(speech.message(english: false), "检测到说话，请保持安静以完成校准")
        XCTAssertEqual(speech.message(english: true), "Speech detected. Stay quiet to finish calibration.")
        XCTAssertEqual(speech.message(english: false), "检测到说话，请保持安静以完成校准")

        let unavailable = NoiseFloorCalibrationPauseReason.audioUnavailable
        XCTAssertEqual(unavailable.message(english: false), "正在等待麦克风音频，收到后继续校准")
        XCTAssertEqual(unavailable.message(english: true),
                       "Waiting for microphone audio. Calibration will resume when audio arrives.")
    }

    /// Guards the UI boundary without opening hardware or changing real preferences.
    ///
    /// Direct keep-alive calls bypass the app-owned wait for Focus microphone release.
    func testSettingsCannotBypassCoordinatedMicrophoneHandoff() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Type4Me/UI/Settings/GeneralSettingsTab.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertFalse(
            source.contains("AudioKeepAliveManager."),
            "Settings must notify the app coordinator so Focus releases the microphone first."
        )
    }

    func testEnablingMicKeepAliveDisablesFocusWakeup() {
        let resolved = GeneralSettingsTab.resolvedAudioFeatureSettings(
            micKeepAlive: false,
            focusWakeupEnabled: true,
            changedFeature: .micKeepAlive,
            enabled: true
        )

        XCTAssertTrue(resolved.micKeepAlive)
        XCTAssertFalse(resolved.focusWakeupEnabled)
    }

    func testEnablingFocusWakeupDisablesMicKeepAlive() {
        let resolved = GeneralSettingsTab.resolvedAudioFeatureSettings(
            micKeepAlive: true,
            focusWakeupEnabled: false,
            changedFeature: .focusWakeup,
            enabled: true
        )

        XCTAssertFalse(resolved.micKeepAlive)
        XCTAssertTrue(resolved.focusWakeupEnabled)
    }

    func testDisablingMicKeepAliveDoesNotEnableFocusWakeup() {
        let resolved = GeneralSettingsTab.resolvedAudioFeatureSettings(
            micKeepAlive: true,
            focusWakeupEnabled: false,
            changedFeature: .micKeepAlive,
            enabled: false
        )

        XCTAssertFalse(resolved.micKeepAlive)
        XCTAssertFalse(resolved.focusWakeupEnabled)
    }

    func testDisablingFocusWakeupDoesNotEnableMicKeepAlive() {
        let resolved = GeneralSettingsTab.resolvedAudioFeatureSettings(
            micKeepAlive: false,
            focusWakeupEnabled: true,
            changedFeature: .focusWakeup,
            enabled: false
        )

        XCTAssertFalse(resolved.micKeepAlive)
        XCTAssertFalse(resolved.focusWakeupEnabled)
    }
}
