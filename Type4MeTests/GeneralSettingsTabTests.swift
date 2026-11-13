import XCTest
@testable import Type4Me

final class GeneralSettingsTabTests: XCTestCase {
    /// One retained calibration result must render in the language selected at display time.
    func testNoiseCalibrationFeedbackRendersBothLanguagesFromTheSameState() {
        let progress = GeneralSettingsTab.NoiseCalibrationFeedback.calibrating(duration: 1.5)
        XCTAssertEqual(progress.message(english: false), "请保持安静 1.5 秒")
        XCTAssertEqual(progress.message(english: true), "Keep quiet for 1.5 seconds")

        let result = GeneralSettingsTab.NoiseCalibrationFeedback.calibrated(noiseFloor: 12, threshold: 50)
        XCTAssertEqual(result.message(english: false), "底噪 12，触发阈值 50")
        XCTAssertEqual(result.message(english: true), "Noise 12, trigger threshold 50")
    }

    /// The shared calibration window displays whole seconds without a trailing decimal.
    func testSharedNoiseCalibrationDurationRendersBothLanguages() {
        let progress = GeneralSettingsTab.NoiseCalibrationFeedback.calibrating(
            duration: NoiseFloorCalibrationConfiguration.duration
        )
        XCTAssertEqual(progress.message(english: false), "请保持安静 3 秒")
        XCTAssertEqual(progress.message(english: true), "Keep quiet for 3 seconds")
        XCTAssertEqual(progress.message(english: false), "请保持安静 3 秒")
    }

    /// Remaining audio uses whole-second boundaries without counting invalid negative frames.
    func testNoiseCalibrationRemainingAudioUsesSharedFrameDuration() {
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 150), 3)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 101), 3)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 100), 2)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 51), 2)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 50), 1)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 1), 1)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: 0), 0)
        XCTAssertEqual(NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: -1), 0)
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

    /// Disabled, blocked, and failed feedback must not retain a previously selected UI language.
    func testNoiseCalibrationFailureFeedbackIsSemantic() {
        XCTAssertNil(GeneralSettingsTab.NoiseCalibrationFeedback.idle.message(english: false))
        XCTAssertNil(GeneralSettingsTab.NoiseCalibrationFeedback.idle.message(english: true))
        let blocked = GeneralSettingsTab.NoiseCalibrationFeedback.recordingActive
        XCTAssertEqual(blocked.message(english: false), "正在录音，不能重新校准底噪")
        XCTAssertEqual(blocked.message(english: true), "Recording is active; cannot recalibrate")
        let failed = GeneralSettingsTab.NoiseCalibrationFeedback.failed
        XCTAssertEqual(failed.message(english: false), "底噪校准失败，请检查麦克风后重试")
        XCTAssertEqual(failed.message(english: true), "Calibration failed. Check your microphone and try again.")
    }

    /// Turning the parent off or cancelling the task must prevent a late calibration result from applying.
    func testCancelledOrDisabledNoiseCalibrationCannotApply() {
        let request = UUID()
        XCTAssertTrue(GeneralSettingsTab.shouldApplyNoiseCalibrationResult(
            requestID: request, currentRequestID: request, parentEnabled: true, isCancelled: false
        ))
        XCTAssertFalse(GeneralSettingsTab.shouldApplyNoiseCalibrationResult(
            requestID: request, currentRequestID: request, parentEnabled: false, isCancelled: false
        ))
        XCTAssertFalse(GeneralSettingsTab.shouldApplyNoiseCalibrationResult(
            requestID: request, currentRequestID: request, parentEnabled: true, isCancelled: true
        ))
    }

    /// Re-enabling the parent cannot revive a cancelled or superseded request token.
    func testReenabledParentCannotReviveAnOldNoiseCalibration() {
        let previous = UUID()
        XCTAssertFalse(GeneralSettingsTab.shouldApplyNoiseCalibrationResult(
            requestID: previous, currentRequestID: nil, parentEnabled: true, isCancelled: false
        ))
        XCTAssertFalse(GeneralSettingsTab.shouldApplyNoiseCalibrationResult(
            requestID: previous, currentRequestID: UUID(), parentEnabled: true, isCancelled: false
        ))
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
