import SwiftUI

/// The voice level belongs to the effective microphone, independently of room noise and face calibration.
struct FocusVoiceCalibration: Equatable {
    let microphone: AudioInputDevice
    let calibrated: Bool

    static func resolve(microphone: AudioInputDevice?, defaults: UserDefaults = .standard) -> Self? {
        guard let microphone, !microphone.uid.isEmpty else { return nil }
        let threshold = FocusVoiceStandard.openingThreshold(deviceUID: microphone.uid, defaults: defaults)
        return Self(microphone: microphone, calibrated: threshold != nil)
    }

    /// Prefer plain dictation. Never suggest an action, agent, or manual text shortcut.
    static func dictationMode(in modes: [ProcessingMode]) -> ProcessingMode? {
        let candidates = [ProcessingMode.directId, ProcessingMode.formalWritingId, ProcessingMode.intelliSenseId]
            .compactMap { id in modes.first { $0.id == id } }
        return candidates.first { !$0.hotkeyBindings.isEmpty } ?? candidates.first
    }

    static func recordingStep(key: String, style: ProcessingMode.HotkeyStyle, language: AppLanguage) -> String {
        switch (style, language) {
        case (.hold, .zh): return "按住 \(key)，用平时的音量说一句话，说完松开。"
        case (.hold, .en): return "Hold \(key), say a sentence at your usual volume, then release."
        case (.toggle, .zh): return "按一下 \(key)，用平时的音量说一句话，再按一次结束。"
        case (.toggle, .en): return "Press \(key), say a sentence at your usual volume, then press it again to finish."
        }
    }

    static func submissionStep(language: AppLanguage) -> String {
        let seconds = FocusVoiceSubmissionMonitor.confirmationSeconds
        return language == .zh
            ? "核对文字，在 \(seconds) 秒内按回车发送。输入框清空后，MyType 会记住你的说话音量。"
            : "Check the text, then press Return to send within \(seconds) seconds. MyType saves your speaking volume when the field clears."
    }
}

extension FocusVoiceSubmissionMonitor.Notice {
    func message(language: AppLanguage) -> String {
        switch self {
        case .submissionHint:
            return language == .zh ? "回车发送时可校准说话音量" : "Send with Return to calibrate your volume"
        case .calibrated:
            return language == .zh ? "说话音量已校准" : "Speaking volume calibrated"
        }
    }
}

struct FocusVoiceCalibrationGuide: View {
    enum Placement {
        case home(addShortcut: (ProcessingMode) -> Void)
        case settings
    }

    let placement: Placement
    @Environment(AppState.self) private var appState
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(FocusWakeupSettings.enabledKey) private var enabled = FocusWakeupSettings.enabledDefault
    @AppStorage(HardwareCompanionInputConfiguration.enabledKey) private var companionEnabled = false
    @State private var calibration: FocusVoiceCalibration?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if enabled, let calibration {
                switch placement {
                case .home where calibration.calibrated:
                    EmptyView()
                case .home:
                    guide(calibration)
                        .padding(16)
                        .dashboardCard()
                        .padding(.bottom, 18)
                case .settings:
                    SettingsDivider()
                    guide(calibration)
                        .padding(.vertical, 12)
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: language) { refresh() }
        .onChange(of: enabled) { refresh() }
        .onChange(of: companionEnabled) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .petWirelessConnectionChanged)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .audioInputDevicesDidChange)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .audioInputDevicePreferenceDidChange)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: FocusVoiceSubmissionMonitor.noticePosted)) { _ in refresh() }
    }

    private func refresh() {
        calibration = .resolve(microphone: AudioInputDevicePreferenceStore.activeCachedInputDevice())
    }

    private func guide(_ calibration: FocusVoiceCalibration) -> some View {
        let locale = AppLanguage(rawValue: language) ?? .en
        let zh = locale == .zh
        let title = calibration.calibrated
            ? FocusVoiceSubmissionMonitor.Notice.calibrated.message(language: locale)
            : (zh ? "用一句话校准自动听写" : "Calibrate automatic dictation")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: calibration.calibrated ? "checkmark.circle.fill" : "waveform")
                    .foregroundStyle(calibration.calibrated ? TF.success : TF.settingsAccentBlue)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(TF.settingsText)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text(calibration.microphone.name)
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(calibration.microphone.name)
            }
            .accessibilityElement(children: .combine)

            if calibration.calibrated {
                Text(zh ? "自动听写会根据你的说话音量启动。换用新麦克风时，可用听写快捷键单独校准。"
                        : "Automatic dictation uses your usual speaking volume. Use your dictation shortcut to calibrate each new microphone.")
                    .fixedSize(horizontal: false, vertical: true)
            } else if let mode = FocusVoiceCalibration.dictationMode(in: appState.availableModes) {
                if let binding = mode.hotkeyBindings.first {
                    let key = HotkeyRecorderView.keyDisplayName(keyCode: binding.keyCode, modifiers: binding.modifiers)
                    step(1, zh ? "下次发消息时，点进支持回车发送的聊天框。"
                               : "Click a chat box where pressing Return sends the message.")
                    step(2, FocusVoiceCalibration.recordingStep(key: key, style: binding.style, language: locale))
                    step(3, FocusVoiceCalibration.submissionStep(language: locale))
                } else {
                    let name = mode.localizedDisplayName(for: locale)
                    Text(zh ? "先在首页为「\(name)」添加听写快捷键。" : "First, add a shortcut for \(name) on Home.")
                    if case .home(let addShortcut) = placement {
                        Button(zh ? "添加快捷键" : "Add shortcut") { addShortcut(mode) }
                    }
                }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(TF.settingsTextSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("focusVoiceCalibrationGuide")
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(String(number))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(TF.settingsAccentBlue)
                .frame(width: 18, height: 18)
                .background(TF.settingsAccentBlue.opacity(0.1), in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
