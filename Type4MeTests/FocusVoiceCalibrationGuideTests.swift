import XCTest
@testable import Type4Me

@MainActor
final class FocusVoiceCalibrationGuideTests: XCTestCase {
    func testOnlyTheConfirmedMicrophoneIsCalibrated() throws {
        let suite = "VoiceGuide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mic = AudioInputDevice(uid: "usb-a", name: "USB", category: .external)
        let other = AudioInputDevice(uid: "usb-b", name: "USB", category: .external)
        XCTAssertNil(FocusVoiceCalibration.resolve(microphone: nil, defaults: defaults))
        XCTAssertEqual(FocusVoiceCalibration.resolve(microphone: mic, defaults: defaults)?.calibrated, false)
        XCTAssertTrue(FocusVoiceStandard.record(.init(deviceUID: mic.uid, rms: 250), defaults: defaults))
        XCTAssertEqual(FocusVoiceCalibration.resolve(microphone: mic, defaults: defaults)?.calibrated, true)
        XCTAssertEqual(FocusVoiceCalibration.resolve(microphone: other, defaults: defaults)?.calibrated, false)
    }

    func testGuideFollowsCustomBindingsAndNeverSuggestsAgentOrManualInput() {
        var quick = ProcessingMode.direct
        let custom = HotkeyBinding(keyCode: 120, style: .hold)
        quick.hotkeyBindings = [custom]
        let alternatives: [ProcessingMode] = [.agentRouterMode, .selectionAsk, .formalWriting]
        let chosen = FocusVoiceCalibration.dictationMode(in: alternatives + [quick])
        XCTAssertEqual(chosen?.hotkeyBindings.first, custom)
        quick.hotkeyBindings = []
        quick.manualInputHotkey = custom
        XCTAssertEqual(FocusVoiceCalibration.dictationMode(in: alternatives + [quick])?.id, ProcessingMode.formalWritingId)
        XCTAssertTrue(FocusVoiceCalibration.dictationMode(in: [.agentRouterMode, quick])?.hotkeyBindings.isEmpty == true)
        XCTAssertNil(FocusVoiceCalibration.dictationMode(in: [.agentRouterMode, .selectionAsk, .macAction]))
    }

    func testBothShortcutStylesAndReturnInstructionsLocalize() {
        for language in [AppLanguage.zh, .en, .zh] {
            let hold = FocusVoiceCalibration.recordingStep(key: "F2", style: .hold, language: language)
            let toggle = FocusVoiceCalibration.recordingStep(key: "F2", style: .toggle, language: language)
            XCTAssertTrue(hold.contains("F2") && hold.contains(language == .zh ? "松开" : "release"))
            XCTAssertTrue(toggle.contains("F2") && toggle.contains(language == .zh ? "再按一次" : "press it again"))
            let send = FocusVoiceCalibration.submissionStep(language: language)
            XCTAssertTrue(send.contains(String(FocusVoiceSubmissionMonitor.confirmationSeconds)))
            XCTAssertTrue(send.contains(language == .zh ? "回车发送" : "Return to send"))
            XCTAssertTrue(send.contains(language == .zh ? "输入框清空" : "field clears"))
        }
    }

    func testVisibleHintAndConfirmationFollowLanguageWithoutReplacingActiveRecording() {
        let state = AppState()
        state.barPhase = .recording
        state.showVoiceCalibrationNotice(.submissionHint)
        XCTAssertEqual(state.barPhase, .recording)
        state.cancel()
        XCTAssertEqual(state.barPhase, .done)
        XCTAssertEqual(state.feedbackMessage(for: .zh), "回车发送时可校准说话音量")
        XCTAssertEqual(state.feedbackMessage(for: .en), "Send with Return to calibrate your volume")
        state.showVoiceCalibrationNotice(.calibrated)
        XCTAssertEqual(state.feedbackMessage(for: .en), "Speaking volume calibrated")
        XCTAssertEqual(state.feedbackMessage(for: .zh), "说话音量已校准")
        state.showError("other")
        XCTAssertEqual(state.feedbackMessage(for: .zh), "other")
    }

    func testImmediateConfirmationSupersedesDeferredHintButNotADeviceNotice() {
        let state = AppState()
        state.barPhase = .processing
        state.showVoiceCalibrationNotice(.submissionHint)
        state.showVoiceCalibrationNotice(.calibrated)
        state.cancel()
        XCTAssertEqual(state.feedbackMessage(for: .zh), "说话音量已校准")
        state.barPhase = .recording
        state.showTransientNotification("Device disconnected")
        state.showVoiceCalibrationNotice(.submissionHint)
        state.cancel()
        XCTAssertEqual(state.feedbackMessage(for: .en), "Device disconnected")
    }
}
