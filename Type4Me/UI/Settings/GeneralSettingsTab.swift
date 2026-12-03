import SwiftUI
import ServiceManagement
import AVFoundation
import AppKit
import ApplicationServices
import Type4MeReviseCore

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// MARK: - General Settings Tab
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

struct GeneralSettingsTab: View, SettingsCardHelpers {

    @Environment(AppState.self) private var appState
    var showsHeader = true

    // MARK: - Global

    @AppStorage("tf_startSound") private var startSound = StartSoundStyle.chime.rawValue
    @AppStorage("tf_launchAtLogin") private var launchAtLogin = true
    @AppStorage(SystemVolumeManager.volumeReductionKey) private var volumeReduction = -1
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(ClipboardOutputPolicy.storageKey)
    private var clipboardOutputPolicyRaw = ClipboardOutputPolicy.defaultValue.rawValue
    @AppStorage("tf_showDockIcon") private var showDockIcon = true
    @AppStorage("tf_bypassProxy") private var bypassProxy = "off"

    /// Reports the newest snapshot, so the user can tell the backup is actually
    /// running rather than having to trust that it is.
    private var backupSubtitle: String {
        let snapshots = DataBackupManager.snapshots()
        guard let newest = snapshots.last?.lastPathComponent,
              let date = DataBackupManager.date(fromSnapshotName: newest)
        else {
            return L("每天自动保留最近几份识别历史与配置的副本",
                     "Keeps a few recent copies of your history and settings, once a day")
        }
        let formatted = date.formatted(date: .abbreviated, time: .shortened)
        return L("最近备份 \(formatted)，共 \(snapshots.count) 份",
                 "Last backup \(formatted), \(snapshots.count) kept")
    }
    @AppStorage("tf_micKeepAlive") private var micKeepAlive = false
    @AppStorage(FocusWakeupSettings.enabledKey) private var focusWakeupEnabled = FocusWakeupSettings.enabledDefault
    @AppStorage(LookToSpeakSettings.enabledKey) private var lookToSpeakEnabled = LookToSpeakSettings.enabledDefault
    @AppStorage(LookToSpeakSettings.standbyKey) private var lookToSpeakStandby = LookToSpeakSettings.standbyDefault
    @State private var isConfirmingForgetOwner = false
    @AppStorage(FocusAcousticMode.storageKey) private var focusAcousticMode = FocusAcousticMode.noisy.rawValue
    @AppStorage(FocusAutoStopSilenceSetting.storageKey) private var focusAutoStopSilenceSeconds = FocusAutoStopSilenceSetting.defaultSeconds
    @AppStorage(FocusWakeupController.focusWakeupModeIdKey) private var focusWakeupModeId = ""
    @AppStorage(CrossModeFinishPreference.storageKey) private var allowCrossModeFinish = CrossModeFinishPreference.defaultValue
    @AppStorage(AudioInputDevicePreferenceStore.modeKey) private var microphonePreferenceMode = AudioInputDevicePreferenceMode.systemDefault.rawValue
    @AppStorage(HardwareCompanionConfiguration.preferenceKey) private var hardwareCompanionEnabled = false
    @AppStorage(AudioInputDevicePreferenceStore.priorityEntriesKey) private var microphonePriorityEntriesStorage = ""
    @AppStorage("tf_selectedSpeakerUID") private var selectedSpeakerUID = ""

    @State private var hasMic = false
    @State private var hasAccessibility = false
    @State private var inputPermissions = PermissionManager.StatusSnapshot(
        microphoneGranted: false, accessibilityGranted: false, speechGranted: false, canPostEvents: false
    )
    @State private var inputDiagnostics = InputDeliveryDiagnostics.shared.snapshot()
    @State private var automaticMonitoringStatus = FocusWakeupDiagnosticStatus.disabled
    @State private var keyboardEventMonitorState = "stopped"
    @State private var cameraAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isRequestingCameraPermission = false
    @State private var availableMicrophones: [AudioInputDevice] = []
    @State private var availableSpeakers: [(uid: String, name: String)] = []
    @State private var noiseCalibrationTask: Task<Void, Never>?
    @State private var noiseCalibrationRequestID: UUID?
    @State private var noiseCalibrationStatus: NoiseCalibrationFeedback = .idle
    @State private var focusAutoStopSilenceText = FocusAutoStopSilenceSetting.formatted(FocusAutoStopSilenceSetting.defaultSeconds)
    @State private var launcherModes: [ProcessingMode] = ModeStorage().load()
    @State private var launcherHotkeyRecordingTarget: RecordingTarget?
    @State private var launcherInstallations: [AgentDesktopInstallation] = []
    @State private var isBrowsingAgentActivities = false
    @State private var agentBrowseResult: AgentRouterResult?
    @State private var showMicrophonePrioritySheet = false
    @State private var draftMicrophonePriorityEntries: [AudioInputDevicePreferenceEntry] = []

    @State private var reviseHotkeyConflict = false
    @State private var reviseSettings: ReviseSettings = ReviseSettingsStore.shared.load()
    @State private var reviseKeyCode: Int? = ReviseSettingsStore.shared.load().hotkey?.keyCode
    @State private var reviseModifiers: UInt64? = ReviseSettingsStore.shared.load().hotkey?.modifiers

    typealias TestStatus = SettingsTestStatus

    enum AudioFeatureSetting {
        case micKeepAlive
        case focusWakeup
    }

    /// Retains calibration meaning so an existing result can follow live language changes.
    enum NoiseCalibrationFeedback: Equatable {
        case idle
        case calibrating(duration: TimeInterval)
        case calibrated(noiseFloor: Int, threshold: Int)
        case recordingActive
        case failed

        /// Renders this feedback using the language currently selected in Settings.
        ///
        /// Args:
        ///   english: Whether the current interface language is English.
        /// Returns:
        ///   Localized progress or result, or nil when no calibration feedback is visible.
        func message(english: Bool) -> String? {
            switch self {
            case .idle: return nil
            case .calibrating(let duration):
                let seconds = NoiseFloorCalibrationConfiguration.formattedSeconds(duration)
                return english ? "Keep quiet for \(seconds) seconds" : "请保持安静 \(seconds) 秒"
            case .calibrated(let noiseFloor, let threshold):
                return english ? "Noise \(noiseFloor), trigger threshold \(threshold)" : "底噪 \(noiseFloor)，触发阈值 \(threshold)"
            case .recordingActive:
                return english ? "Recording is active; cannot recalibrate" : "正在录音，不能重新校准底噪"
            case .failed:
                return english ? "Calibration failed. Check your microphone and try again." : "底噪校准失败，请检查麦克风后重试"
            }
        }
    }

    /// Rejects completed calibration work after cancellation, replacement, or parent shutdown.
    ///
    /// Args:
    ///   requestID: Token captured when the UI started this calibration.
    ///   currentRequestID: Token still owned by the visible settings operation.
    ///   parentEnabled: Current Auto Focus master preference.
    ///   isCancelled: Whether the asynchronous task has been cancelled.
    /// Returns:
    ///   True only when the same active request can still apply its result.
    nonisolated static func shouldApplyNoiseCalibrationResult(
        requestID: UUID, currentRequestID: UUID?, parentEnabled: Bool, isCancelled: Bool
    ) -> Bool {
        requestID == currentRequestID && parentEnabled && !isCancelled
    }

    private static let focusChildIndent: CGFloat = 18
    private var isCalibratingNoise: Bool { noiseCalibrationTask != nil }

    /// Resolves mutually exclusive microphone-owning feature preferences.
    ///
    /// Args:
    ///   micKeepAlive: Current microphone keep-alive preference.
    ///   focusWakeupEnabled: Current focus wakeup preference.
    ///   changedFeature: Feature whose setting was just changed.
    ///   enabled: New enabled state for the changed feature.
    ///
    /// Returns:
    ///   Updated preferences with at most one microphone-owning feature enabled.
    nonisolated static func resolvedAudioFeatureSettings(
        micKeepAlive: Bool,
        focusWakeupEnabled: Bool,
        changedFeature: AudioFeatureSetting,
        enabled: Bool
    ) -> (micKeepAlive: Bool, focusWakeupEnabled: Bool) {
        switch changedFeature {
        case .micKeepAlive:
            return (enabled, enabled ? false : focusWakeupEnabled)
        case .focusWakeup:
            return (enabled ? false : micKeepAlive, enabled)
        }
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                SettingsSectionHeader(
                    label: L("通用", "GENERAL"),
                    title: L("通用设置", "General Settings"),
                    description: L("输入方式、快捷键与系统权限。", "Input, shortcuts, and system permissions.")
                )
            }

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD 1: 录音设置
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            HardwareCompanionSettingsSection()
            Spacer().frame(height: 16)

            settingsGroupCard(L("录音设置", "Recording"), icon: "mic.fill") {
                microphoneSelectionRow
                SettingsDivider()
                volumeReductionRow
                SettingsDivider()
                startSoundRow
                SettingsDivider()
                speakerSelectionRow
                SettingsDivider()
                micKeepAliveRow
                SettingsDivider()
                crossModeFinishRow
                SettingsDivider()
                focusWakeupSection
            }

            Spacer().frame(height: 16)

            ManualInputSettingsSection()
            Spacer().frame(height: 16)

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD: 改口设置
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            settingsGroupCard(L("改口设置", "Revise"), icon: "arrow.triangle.2.circlepath") {
                reviseToggleRow
                if reviseSettings.enabled {
                    SettingsDivider()
                    reviseHotkeyRow
                    SettingsDivider()
                    reviseHotkeyStyleRow
                }
            }

            Spacer().frame(height: 16)

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD 3: 系统集成
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            settingsGroupCard(L("系统集成", "System Integration"), icon: "gearshape.2") {
                launchAtLoginRow
                SettingsDivider()
                dockIconRow
                SettingsDivider()
                keepOnNormalInputRow
                SettingsDivider()
                cancellationRetentionRow
                SettingsDivider()
                languageRow
            }

            Spacer().frame(height: 16)

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD 3: Agent 事项
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            settingsGroupCard(L("Agent 事项", "Agent Activities"), icon: "macwindow") {
                HStack(spacing: 12) {
                    Text(AgentInboxCopy.text(.entryDetail, language: AppLanguage(rawValue: language) ?? .en))
                        .font(.system(size: 12))
                        .foregroundStyle(TF.settingsTextSecondary)
                    Spacer()
                    Button {
                        guard AgentSessionPrivacy.requestAccess() else { return }
                        AgentInboxPanelController.shared.show()
                    } label: {
                        Label(AgentInboxCopy.text(.showInbox, language: AppLanguage(rawValue: language) ?? .en),
                              systemImage: "tray")
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TF.settingsAccentBlue)
                }
                SettingsDivider()
                HStack(alignment: .top, spacing: 16) {
                    launcherHotkeyRow
                        .frame(maxWidth: .infinity)
                    launcherApplicationRow
                        .frame(maxWidth: .infinity)
                }
                HStack(spacing: 12) {
                    Text(L("查看会话，为事项起一个常用称呼", "View sessions and give activities familiar names"))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                    Spacer()
                    Button(L("查看事情", "View activities")) {
                        browseAgentActivities()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TF.settingsAccentBlue)
                    .disabled(isBrowsingAgentActivities)
                }
                if let agentBrowseResult {
                    Text(agentBrowseResult.message(language: AppLanguage(rawValue: language) ?? .en))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer().frame(height: 16)

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD 4: 系统权限
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            PrivateVaultSettingsSection()
            Spacer().frame(height: 16)

            settingsGroupCard(
                L("系统权限", "Permissions"),
                icon: "lock.shield.fill",
                trailing: AnyView(
                    HStack(spacing: 12) {
                        Button(L("设置引导", "Setup guide")) {
                            AppDelegate.presentSetupWizard()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TF.settingsTextSecondary)
                        Button {
                            checkPermissions()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11))
                                .foregroundStyle(TF.settingsTextTertiary)
                        }
                        .buttonStyle(.plain)
                        .settingsTooltip(L("刷新权限状态", "Refresh permission status"))
                    }
                )
            ) {
                permissionRow(
                    name: L("麦克风", "Microphone"), granted: hasMic
                ) {
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        Task { @MainActor in
                            hasMic = granted
                            if !granted {
                                NSWorkspace.shared.open(
                                    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
                                )
                            }
                        }
                    }
                }

                SettingsDivider()

                permissionRow(
                    name: L("辅助功能", "Accessibility"), granted: hasAccessibility
                ) {
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    hasAccessibility = AXIsProcessTrustedWithOptions(options)
                }

                SettingsDivider()
                inputReadinessSection
            }

            Spacer().frame(height: 16)

            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            // CARD 5: 高级设置
            // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            settingsGroupCard(L("高级设置", "Advanced"), icon: "wrench.and.screwdriver") {
                settingsOptionRow(
                    L("绕过系统代理", "Bypass System Proxy"),
                    subtitle: L("不经过代理软件，直连对应服务器", "Connect directly to servers, bypassing proxy")
                ) {
                    settingsDropdown(
                        selection: $bypassProxy,
                        options: [
                            ("off", L("关闭", "Off")),
                            ("all", L("全局绕过", "All Connections")),
                            ("asr", L("语音识别绕过", "ASR Only")),
                            ("llm", L("文本处理 LLM 绕过", "LLM Only")),
                        ]
                    )
                }

                SettingsDivider()

                settingsOptionRow(
                    L("本地数据备份", "Local Data Backup"),
                    subtitle: backupSubtitle
                ) {
                    Button(L("在 Finder 中显示", "Show in Finder")) {
                        DataBackupManager.revealInFinder()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TF.settingsAccentBlue)
                }
            }

        }
        .task {
            checkPermissions()
            syncLoginItemState()
            refreshMicrophones()
            refreshSpeakers()
            reloadLauncherModes()
            refreshLauncherApplications()
        }
        .onChange(of: launchAtLogin) { _, newValue in
            setLoginItem(enabled: newValue)
        }
        .onChange(of: micKeepAlive) { _, _ in
            NotificationCenter.default.post(name: .focusWakeupSettingDidChange, object: nil)
        }
        .onChange(of: focusWakeupEnabled) { _, enabled in
            if !enabled {
                cancelSettingsCalibrations()
            } else if lookToSpeakEnabled {
                requestLookToSpeakCameraPermissionIfNeeded()
            }
            NotificationCenter.default.post(name: .focusWakeupSettingDidChange, object: nil)
        }
        .onDisappear {
            cancelSettingsCalibrations()
        }
        .onReceive(NotificationCenter.default.publisher(for: .modesDidChange)) { _ in
            reloadLauncherModes()
        }
        .onReceive(NotificationCenter.default.publisher(for: .audioInputDevicesDidChange)) { _ in
            refreshMicrophones()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checkPermissions()
            refreshLauncherApplications()
            refreshLookToSpeakCameraAuthorization()
        }
        .onReceive(Timer.publish(every: InputReadinessReport.refreshInterval, on: .main, in: .common).autoconnect()) { _ in
            refreshInputReadiness()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentActivityRoutingFinished)) { notification in
            if let result = notification.object as? AgentRouterResult {
                agentBrowseResult = result
            }
        }
        .sheet(item: $launcherHotkeyRecordingTarget) { target in
            HotkeyRecordingSheet(
                target: target,
                checkConflict: { code, mods in
                    launcherHotkeyConflict(for: target.modeId, code: code, modifiers: mods)
                },
                checkDuplicateInMode: { code, mods in
                    launcherHotkeyDuplicate(
                        for: target.modeId,
                        excluding: target.editingBindingId,
                        code: code,
                        modifiers: mods
                    )
                },
                checkPrefixConflict: { code, mods in
                    launcherHotkeyPrefixConflict(for: target.modeId, code: code, modifiers: mods)
                },
                onConfirm: { code, mods, style in
                    updateLauncherHotkey(code: code, modifiers: mods, style: style)
                    launcherHotkeyRecordingTarget = nil
                },
                onCancel: { launcherHotkeyRecordingTarget = nil }
            )
        }
        .sheet(isPresented: $showMicrophonePrioritySheet) {
            MicrophonePrioritySheet(
                devices: availableMicrophones,
                initialEntries: draftMicrophonePriorityEntries,
                onCancel: {
                    showMicrophonePrioritySheet = false
                },
                onSave: { entries in
                    saveMicrophonePriority(entries)
                    showMicrophonePrioritySheet = false
                }
            )
        }
    }

    // MARK: - Row Builders

    private var startSoundRow: some View {
        settingsOptionRow(L("提示音", "Start Sound")) {
            settingsDropdown(
                selection: $startSound,
                options: StartSoundStyle.allCases.map { ($0.rawValue, $0.displayName) }
            )
            .onChange(of: startSound) { _, newValue in
                if let style = StartSoundStyle(rawValue: newValue) {
                    SoundFeedback.previewStartSound(style)
                }
            }
        }
    }

    private var crossModeFinishRow: some View {
        settingsToggleRow(
            L("允许跨模式结束", "Allow Cross-Mode Finish"),
            subtitle: L(
                "开启后，使用结束快捷键所属的模式处理文本",
                "When enabled, process text with the mode whose shortcut ends recording"
            ),
            isOn: $allowCrossModeFinish
        )
    }

    private var launchAtLoginRow: some View {
        let isSupported = LoginItemRegistrationPolicy.supportsCurrentProcess
        return settingsToggleRow(
            L("开机自动启动", "Launch at Startup"),
            subtitle: isSupported ? nil : L(
                "仅在 \(AppIdentity.displayName) 以 App 形式运行时可用",
                "Available only when \(AppIdentity.displayName) runs as an app"
            ),
            isOn: $launchAtLogin,
            isEnabled: isSupported
        )
    }

    private var volumeReductionRow: some View {
        settingsOptionRow(L("录音时降低音量", "Lower System Volume")) {
            settingsDropdown(
                selection: Binding(
                    get: { String(volumeReduction) },
                    set: { volumeReduction = Int($0) ?? -1 }
                ),
                options: [
                    ("-1", L("不降低", "Off")),
                    ("50", "50%"),
                    ("40", "40%"),
                    ("30", "30%"),
                    ("20", "20%"),
                    ("10", "10%"),
                    ("0", L("静音", "Mute")),
                ]
            )
        }
    }

    private var microphoneSelectionRow: some View {
        settingsOptionRow(
            L("麦克风", "Microphone"),
            subtitle: L("选择音频输入设备", "Select audio input device"),
            controlWidth: SettingsControlWidth.provider
        ) {
            HStack(spacing: 8) {
                Button {
                    refreshMicrophones()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(TF.settingsTextTertiary)
                }
                .buttonStyle(.plain)
                .settingsTooltip(L("刷新麦克风列表", "Refresh microphone list"))
                if hardwareCompanionEnabled {
                    Text(HardwareCompanionConfiguration.productName)
                        .font(.system(size: 12))
                } else {
                    microphonePreferenceDropdown
                }
            }
        }
    }

    private func refreshMicrophones() {
        availableMicrophones = AudioInputDeviceMonitor.shared.refreshSynchronously()
    }

    private var microphonePreferenceDropdown: some View {
        Menu {
            Button {
                setMicrophoneSystemDefault()
            } label: {
                Label(
                    L("跟随系统", "Follow System"),
                    systemImage: microphonePreference == .systemDefault ? "checkmark" : "gearshape"
                )
            }

            if microphonePriorityEntries.isEmpty {
                Button {
                    openMicrophonePrioritySheet()
                } label: {
                    Label(L("指定优先级", "Set Priority"), systemImage: "list.number")
                }
            } else {
                Divider()
                Button {
                    activateMicrophonePriority()
                } label: {
                    Label(
                        microphonePriorityMenuLabel,
                        systemImage: microphonePreference == .priority ? "checkmark" : "list.number"
                    )
                }
                Button {
                    openMicrophonePrioritySheet()
                } label: {
                    Label(L("修改优先级", "Edit Priority"), systemImage: "slider.horizontal.3")
                }
            }
        } label: {
            settingsDropdownLabel(
                microphonePreferenceLabel,
                icon: microphonePreference == .priority ? "list.number" : "gearshape"
            )
        }
        .buttonStyle(.plain)
    }

    private var microphonePreference: AudioInputDevicePreferenceMode {
        AudioInputDevicePreferenceMode(rawValue: microphonePreferenceMode) ?? .systemDefault
    }

    private var microphonePriorityEntries: [AudioInputDevicePreferenceEntry] {
        AudioInputDevicePreferenceStore.priorityEntries(from: microphonePriorityEntriesStorage)
    }

    private var microphonePreferenceLabel: String {
        guard microphonePreference == .priority, !microphonePriorityEntries.isEmpty else {
            return L("跟随系统", "Follow System")
        }
        return L("当前优先级：\(microphonePrioritySummary)",
                 "Priority: \(microphonePrioritySummary)")
    }

    private var microphonePriorityMenuLabel: String {
        L("使用当前优先级", "Use Current Priority")
    }

    private var microphonePrioritySummary: String {
        let names = microphonePriorityEntries.map { displayName(for: $0) }
        let visibleNames = Array(names.prefix(2))
        let hiddenCount = max(0, names.count - visibleNames.count)
        let hiddenSummary = hiddenCount > 0 ? [L("另 \(hiddenCount) 个", "\(hiddenCount) more")] : []
        return (visibleNames + hiddenSummary + [L("跟随系统", "System")]).joined(separator: L("、", ", "))
    }

    private func openMicrophonePrioritySheet() {
        refreshMicrophones()
        let currentEntries = refreshedPriorityEntries(microphonePriorityEntries)
        draftMicrophonePriorityEntries = currentEntries.isEmpty
            ? availableMicrophones.map { AudioInputDevicePreferenceEntry(uid: $0.uid, name: $0.name) }
            : currentEntries
        showMicrophonePrioritySheet = true
    }

    private func refreshedPriorityEntries(
        _ entries: [AudioInputDevicePreferenceEntry]
    ) -> [AudioInputDevicePreferenceEntry] {
        entries.map { entry in
            guard let device = availableMicrophones.first(where: { $0.uid == entry.uid }) else {
                return entry
            }
            return AudioInputDevicePreferenceEntry(uid: entry.uid, name: device.name)
        }
    }

    private func displayName(for entry: AudioInputDevicePreferenceEntry) -> String {
        availableMicrophones.first(where: { $0.uid == entry.uid })?.name ?? entry.name
    }

    private func saveMicrophonePriority(_ entries: [AudioInputDevicePreferenceEntry]) {
        let storage = AudioInputDevicePreferenceStore.storageValue(for: entries)
        guard !storage.isEmpty else {
            setMicrophoneSystemDefault()
            return
        }
        AudioInputDevicePreferenceStore.savePriorityEntries(entries)
        microphonePreferenceMode = AudioInputDevicePreferenceMode.priority.rawValue
        microphonePriorityEntriesStorage = storage
        syncRememberedMicrophoneProfile(with: entries)
    }

    private func setMicrophoneSystemDefault() {
        AudioInputDevicePreferenceStore.resetToSystemDefault(clearPriority: true)
        microphonePreferenceMode = AudioInputDevicePreferenceMode.systemDefault.rawValue
        microphonePriorityEntriesStorage = ""
        RememberedMicrophoneProfileStore.clear()
        NotificationCenter.default.post(name: .rememberedMicrophoneProfileDidChange, object: nil)
    }

    /// Re-enables the saved microphone priority list and restarts dependent capture.
    ///
    /// Returns:
    ///   Nothing. Updates persisted preference state and broadcasts the change.
    private func activateMicrophonePriority() {
        let entries = microphonePriorityEntries
        guard !entries.isEmpty else { return }
        AudioInputDevicePreferenceStore.savePriorityEntries(entries)
        microphonePreferenceMode = AudioInputDevicePreferenceMode.priority.rawValue
        syncRememberedMicrophoneProfile(with: entries)
    }

    /// Synchronizes MyType's Auto Focus profile with the priority-list selection.
    ///
    /// Args:
    ///   entries: Ordered microphone preferences saved by the user.
    ///
    /// Returns:
    ///   Nothing. Stores the currently resolvable preference and broadcasts the change.
    private func syncRememberedMicrophoneProfile(
        with entries: [AudioInputDevicePreferenceEntry]
    ) {
        let preferredUID = AudioInputDevicePreferenceStore.resolvedDevice(
            devices: availableMicrophones,
            priorityEntries: entries
        )?.uid ?? entries.first?.uid
        guard let preferredUID else {
            RememberedMicrophoneProfileStore.clear()
            NotificationCenter.default.post(name: .rememberedMicrophoneProfileDidChange, object: nil)
            return
        }
        RememberedMicrophoneProfileStore.replace(
            deviceUID: preferredUID,
            focusWakeupEnabled: focusWakeupEnabled
        )
        NotificationCenter.default.post(name: .rememberedMicrophoneProfileDidChange, object: nil)
    }

    private var speakerSelectionRow: some View {
        settingsOptionRow(
            L("提示音输出", "Alert Output"),
            subtitle: L("选择提示音播放设备", "Select alert sound device"),
            controlWidth: SettingsControlWidth.provider
        ) {
            HStack(spacing: 8) {
                Button {
                    refreshSpeakers()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(TF.settingsTextTertiary)
                }
                .buttonStyle(.plain)
                .settingsTooltip(L("刷新输出设备列表", "Refresh output device list"))
                settingsDropdown(
                    selection: $selectedSpeakerUID,
                    options: [("", L("系统默认", "System Default"))] + availableSpeakers.map { ($0.uid, $0.name) }
                )
            }
        }
    }

    private func refreshSpeakers() {
        availableSpeakers = SoundFeedback.availableOutputDevices()
        if !selectedSpeakerUID.isEmpty,
           !availableSpeakers.contains(where: { $0.uid == selectedSpeakerUID }) {
            selectedSpeakerUID = ""
        }
    }

    private var micKeepAliveRow: some View {
        settingsToggleRow(
            L("麦克风保活", "Mic Keep-Alive"),
            subtitle: L("开启后防止蓝牙麦克风断开", "Prevent Bluetooth microphones from disconnecting"),
            isOn: Binding(
                get: { micKeepAlive },
                set: { applyAudioFeatureSetting(.micKeepAlive, enabled: $0) }
            )
        )
    }

    // MARK: - Revise Settings Rows

    private var reviseToggleRow: some View {
        settingsToggleRow(
            L("启用改口功能", "Enable Revise"),
            subtitle: L(
                "在刚输入的内容后按快捷键口述修改要求，直接原地修改",
                "Revise recent text in-place by speaking instructions with hotkey"
            ),
            isOn: Binding(
                get: { reviseSettings.enabled },
                set: { newValue in
                    reviseSettings.enabled = newValue
                    persistReviseSettings()
                }
            )
        )
    }

    private var reviseHotkeyRow: some View {
        settingsOptionRow(
            L("改口快捷键", "Revise Hotkey"),
            subtitle: L("默认 fn + R", "Default: fn + R"),
            controlWidth: SettingsControlWidth.provider
        ) {
            HotkeyRecorderView(
                keyCode: $reviseKeyCode, modifiers: $reviseModifiers,
                onCapture: { code, mods in
                    guard !ManualInputSettings.matches(keyCode: code, modifiers: mods, modes: ModeStorage().load()) else {
                        reviseHotkeyConflict = true
                        return
                    }
                    reviseKeyCode = code
                    reviseModifiers = mods
                    var key = reviseSettings.hotkey ?? ReviseSettings.defaultHotkey
                    key.keyCode = code
                    key.modifiers = mods
                    reviseSettings.hotkey = key
                    persistReviseSettings()
                },
                onClear: {
                    reviseKeyCode = nil
                    reviseModifiers = nil
                    reviseSettings.hotkey = nil
                    persistReviseSettings()
                }
            )
            .alert(L("快捷键已被占用", "Shortcut Already in Use"), isPresented: $reviseHotkeyConflict) {
                Button(L("好", "OK"), role: .cancel) { }
            } message: {
                Text(L("此组合用于手动输入，请为改口选择其他快捷键。",
                       "This combination opens manual input. Choose another shortcut for Revise."))
            }
        }
    }

    private var reviseHotkeyStyleRow: some View {
        settingsOptionRow(
            L("触发方式", "Trigger Style"),
            subtitle: L("长按松开结束，或单击开始/结束", "Hold to speak, or tap to toggle"),
            controlWidth: SettingsControlWidth.inlineSegmented
        ) {
            settingsInlineSegmentedPicker(
                selection: Binding(
                    get: { (reviseSettings.hotkey?.style ?? .hold).rawValue },
                    set: { rawValue in
                        guard let newStyle = HotkeyStyle(rawValue: rawValue) else { return }
                        var hk = reviseSettings.hotkey ?? ReviseSettings.defaultHotkey
                        hk.style = newStyle
                        reviseSettings.hotkey = hk
                        persistReviseSettings()
                    }
                ),
                options: [
                    (HotkeyStyle.hold.rawValue, L("长按", "Hold")),
                    (HotkeyStyle.toggle.rawValue, L("单击切换", "Toggle")),
                ]
            )
        }
    }

    private func persistReviseSettings() {
        _ = try? ReviseSettingsStore.shared.save(reviseSettings)
        NotificationCenter.default.post(name: .reviseSettingsDidChange, object: nil)
    }

    private var focusWakeupSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            focusWakeupRow
            if focusWakeupEnabled {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsDivider()
                    focusAcousticModeRow
                    SettingsDivider()
                    noiseCalibrationRow
                    SettingsDivider()
                    focusWakeupModeRow
                    SettingsDivider()
                    autoStopSilenceRow
                    SettingsDivider()
                    lookToSpeakRow
                }
                .padding(.leading, Self.focusChildIndent)
            }
        }
    }

    private var focusWakeupRow: some View {
        settingsToggleRow(
            L("自动聚焦听写", "Focus Auto Dictation"),
            subtitle: L(
                "总开关。聚焦文本框后开口开始，开启后可设置声音触发、停顿输入和注视启动。",
                "Master switch. Speak into a focused text field to begin. Turn on to configure sound triggers, pause-to-type and Look to Speak."
            ),
            isOn: Binding(
                get: { focusWakeupEnabled },
                set: { applyAudioFeatureSetting(.focusWakeup, enabled: $0) }
            )
        )
    }

    private var lookToSpeakRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsToggleRow(
                L("注视启动（实验）", "Look to Speak (Experimental)"),
                subtitle: L(
                    "点进输入框，看向屏幕，等 ✓ 亮起再开口。",
                    "Focus a text field, look at the screen and speak when ✓ appears."
                ),
                isOn: Binding(
                    get: { lookToSpeakEnabled },
                    set: { applyLookToSpeakSetting(enabled: $0) }
                ),
                isEnabled: focusWakeupEnabled
            )

            if focusWakeupEnabled && lookToSpeakEnabled {
                lookToSpeakDetails
                    .padding(.leading, Self.focusChildIndent)
            }
        }
        .padding(.vertical, 6)
    }

    private var lookToSpeakDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            settingsToggleRow(
                LookToSpeakSettings.standbyTitle(english: language == "en"),
                subtitle: LookToSpeakSettings.standbyHelp(english: language == "en"),
                isOn: $lookToSpeakStandby
            )
            .onChange(of: lookToSpeakStandby) { _, _ in
                NotificationCenter.default.post(name: .lookToSpeakStandbyDidChange, object: nil)
            }
            if isRequestingCameraPermission {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在请求摄像头权限…", "Requesting camera access…"))
                }
                .font(.system(size: 12))
            } else if cameraAuthorizationStatus != .authorized {
                Text(L(
                    "请允许摄像头访问，以识别你的面部。",
                    "Allow camera access to recognize your face."
                ))
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

                Button(L("打开摄像头设置", "Open Camera Settings")) {
                    openCameraPrivacySettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            } else {
                LookToSpeakCalibrationControl(
                    state: appState.lookToSpeakCalibration,
                    english: language == "en",
                    calibrationEnabled: focusWakeupEnabled && lookToSpeakEnabled,
                    onCalibrate: {
                        guard LookToSpeakSettings.isEnabled() else { return }
                        NotificationCenter.default.post(name: .lookToSpeakRecalibrationRequested, object: nil)
                    },
                    onCancel: {
                        NotificationCenter.default.post(name: .lookToSpeakCalibrationCancellationRequested, object: nil)
                    }
                )
                .tint(TF.settingsAccentBlue)
            }

            DisclosureGroup(L("隐私与面部数据", "Privacy & Face Data")) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L(
                        "在本机识别，不保存或上传画面。录入的面部信息在本机加密保存，可随时删除。",
                        "Recognition stays on this Mac. Camera images are never saved or uploaded. Enrolled face data is encrypted locally and can be deleted at any time."
                    ))
                    .fixedSize(horizontal: false, vertical: true)

                    Text(appState.lookToSpeakOwnerProfile.title(english: language == "en"))
                        .accessibilityIdentifier("lookToSpeakOwnerProfile")

                    if appState.lookToSpeakOwnerProfile != .notEnrolled {
                        Button(L("删除面部数据…", "Delete Face Data…")) {
                            isConfirmingForgetOwner = true
                        }
                        .buttonStyle(.borderless)
                        .disabled(appState.lookToSpeakCalibration.isRunning
                                  || appState.barPhase == .recording || appState.barPhase == .processing)
                        .confirmationDialog(
                            L("删除本机保存的面部数据？", "Delete your saved face data from this Mac?"),
                            isPresented: $isConfirmingForgetOwner
                        ) {
                            Button(L("删除面部数据", "Delete Face Data"), role: .destructive) {
                                NotificationCenter.default.post(name: .lookToSpeakForgetOwnerRequested, object: nil)
                            }
                            Button(L("取消", "Cancel"), role: .cancel) {}
                        } message: {
                            Text(L("删除后需要重新校准。", "You will need to calibrate again."))
                        }
                    }
                }
                .padding(.top, 8)
            }
            .font(.system(size: 12))
            .foregroundStyle(TF.settingsTextSecondary)
        }
        .onAppear {
            NotificationCenter.default.post(name: .lookToSpeakOwnerStatusRequested, object: nil)
        }
    }

    /// Updates attention gating and requests camera access only after the user enables it.
    ///
    /// Args:
    ///   enabled: New value chosen using the Look to Speak switch.
    private func applyLookToSpeakSetting(enabled: Bool) {
        guard focusWakeupEnabled else { return }
        lookToSpeakEnabled = enabled
        NotificationCenter.default.post(name: .lookToSpeakSettingDidChange, object: nil)
        guard enabled else {
            if appState.lookToSpeakCalibration.isRunning {
                NotificationCenter.default.post(name: .lookToSpeakCalibrationCancellationRequested, object: nil)
            }
            return
        }
        requestLookToSpeakCameraPermissionIfNeeded()
    }

    /// Requests camera permission only while the master and visual opt-in are both enabled.
    ///
    /// Late permission responses update permission metadata without reactivating a disabled feature.
    private func requestLookToSpeakCameraPermissionIfNeeded() {
        guard LookToSpeakSettings.isEnabled() else { return }
        cameraAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        guard cameraAuthorizationStatus == .notDetermined, !isRequestingCameraPermission else { return }

        isRequestingCameraPermission = true
        AVCaptureDevice.requestAccess(for: .video) { _ in
            Task { @MainActor in
                isRequestingCameraPermission = false
                cameraAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
                guard LookToSpeakSettings.isEnabled() else { return }
                NotificationCenter.default.post(name: .lookToSpeakSettingDidChange, object: nil)
            }
        }
    }

    /// Refreshes permission after returning from System Settings without opening the camera.
    private func refreshLookToSpeakCameraAuthorization() {
        let updatedStatus = AVCaptureDevice.authorizationStatus(for: .video)
        guard updatedStatus != cameraAuthorizationStatus else { return }
        cameraAuthorizationStatus = updatedStatus
        if LookToSpeakSettings.isEnabled() {
            NotificationCenter.default.post(name: .lookToSpeakSettingDidChange, object: nil)
        }
    }

    /// Opens the macOS privacy page where the user can grant camera access.
    private func openCameraPrivacySettings() {
        guard LookToSpeakSettings.isEnabled() else { return }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Selects the next focus recording's acoustic policy without interrupting audio.
    private var focusAcousticModeRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("声音触发模式", "Sound Trigger Mode"))
            Picker(L("声音触发模式", "Sound Trigger Mode"), selection: $focusAcousticMode) {
                Text(L("嘈杂模式", "Noisy Mode")).tag(FocusAcousticMode.noisy.rawValue)
                Text(L("安静模式", "Quiet Mode")).tag(FocusAcousticMode.quiet.rawValue)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(L("两种算法共用下方的底噪校准和自动提交延迟。",
                   "Both algorithms use the noise calibration and auto-submit delay below."))
                .font(.caption)
                .foregroundStyle(TF.settingsTextTertiary)
            if appState.quietCalibrationSecondsRemaining > 0 {
                if let reason = appState.quietCalibrationPauseReason {
                    Text(reason.message(english: language == "en"))
                } else {
                    let seconds = NoiseFloorCalibrationConfiguration.formattedSeconds(appState.quietCalibrationSecondsRemaining)
                    Text(L("请保持安静，校准剩余 \(seconds) 秒",
                           "Stay quiet: \(seconds)s of calibration remaining"))
                }
            }
        }
        .padding(.vertical, 6)
    }

    /// Applies a mutually exclusive microphone feature setting from the UI.
    ///
    /// Args:
    ///   changedFeature: Feature changed by the user.
    ///   enabled: New enabled state for the changed feature.
    private func applyAudioFeatureSetting(_ changedFeature: AudioFeatureSetting, enabled: Bool) {
        let resolved = Self.resolvedAudioFeatureSettings(
            micKeepAlive: micKeepAlive,
            focusWakeupEnabled: focusWakeupEnabled,
            changedFeature: changedFeature,
            enabled: enabled
        )
        micKeepAlive = resolved.micKeepAlive
        focusWakeupEnabled = resolved.focusWakeupEnabled
        if !resolved.focusWakeupEnabled {
            cancelSettingsCalibrations()
            // Explicit transitions cannot rely on a later, potentially coalesced AppStorage callback.
            NoiseFloorCalibrator.cancel()
        }
        RememberedMicrophoneProfileStore.updateFocusWakeupEnabled(resolved.focusWakeupEnabled)
        // The app coordinator waits for Focus teardown before enabling keep-alive,
        // including changes that leave Focus disabled throughout.
        NotificationCenter.default.post(name: .focusWakeupSettingDidChange, object: nil)
    }

    private var noiseCalibrationRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L("环境底噪", "Noise Floor").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(TF.settingsTextTertiary)
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary.opacity(0.5))
                Text(L("用于自动启动和判停", "For wake and stop thresholds"))
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
            }
            HStack(spacing: 8) {
                Button {
                    recalibrateNoiseFloor()
                } label: {
                    Text(isCalibratingNoise ? L("校准中...", "Calibrating...") : L("重新校准底噪", "Recalibrate"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isCalibratingNoise ? TF.settingsTextTertiary : TF.settingsText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(TF.settingsCardAlt)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!focusWakeupEnabled || isCalibratingNoise)
            }
            if let message = noiseCalibrationStatus.message(english: language == "en") {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 6)
    }

    private var autoStopSilenceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L("自动提交延迟", "Auto Submit Delay").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(TF.settingsTextTertiary)
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary.opacity(0.5))
                Text(L("说话停止后多久打字", "Silence before typing"))
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
            }
            HStack(spacing: 8) {
                FixedWidthTextField(
                    text: Binding(
                        get: { focusAutoStopSilenceText },
                        set: { updateAutoStopSilenceText($0) }
                    ),
                    placeholder: FocusAutoStopSilenceSetting.formatted(FocusAutoStopSilenceSetting.defaultSeconds),
                    commitOnReturnOrOutsideClick: true,
                    onEditingEnded: { commitAutoStopSilenceText($0) }
                )
                .frame(maxWidth: .infinity)
                .frame(height: 36)

                Text(L("秒", "sec"))
                    .font(.system(size: 12))
                    .foregroundStyle(TF.settingsTextSecondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TF.settingsCardAlt)
            )
        }
        .padding(.vertical, 6)
        .onAppear {
            syncAutoStopSilenceTextFromStoredValue()
        }
    }

    private var focusWakeupModeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L("自动聚焦模式", "Focus Mode").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(TF.settingsTextTertiary)
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary.opacity(0.5))
                Text(L("直接说话时使用", "Used when speaking directly"))
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
            }
            settingsDropdown(
                selection: focusWakeupModeSelection,
                options: focusWakeupModeOptions,
                icon: "wand.and.stars"
            )
        }
        .padding(.vertical, 6)
    }

    private var focusWakeupModeSelection: Binding<String> {
        Binding(
            get: { resolvedFocusWakeupModeId },
            set: { focusWakeupModeId = $0 }
        )
    }

    private var focusWakeupModeOptions: [(value: String, label: String)] {
        let textModes = launcherModes.filter(FocusWakeupController.isTextProducingFocusMode)
        let supportedModes = ASRProviderRegistry.supportedModes(
            from: textModes,
            for: KeychainService.selectedASRProvider
        )
        let selectableModes = supportedModes.isEmpty ? textModes : supportedModes
        return selectableModes.map { ($0.id.uuidString, $0.localizedDisplayName) }
    }

    private var resolvedFocusWakeupModeId: String {
        let storedId = focusWakeupModeId.isEmpty ? nil : focusWakeupModeId
        return FocusWakeupController.resolvedFocusWakeupMode(
            modes: launcherModes,
            storedModeId: storedId,
            provider: KeychainService.selectedASRProvider
        )
        .id
        .uuidString
    }

    private var launcherHotkeyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L("Agent 按键", "Agent Hotkey").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(TF.settingsTextTertiary)
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary.opacity(0.5))
                Text(L("找回会话或交接工作", "Find conversations or hand off work"))
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
            }

            HStack(spacing: 8) {
                Text(launcherHotkeyDisplay)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(TF.settingsText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))

                Button {
                    launcherHotkeyRecordingTarget = RecordingTarget(
                        modeId: ProcessingMode.agentRouterModeId,
                        modeName: L("启动器", "Launcher"),
                        editingBindingId: agentRouterBinding?.id,
                        initialKeyCode: agentRouterBinding?.keyCode,
                        initialModifiers: agentRouterBinding?.modifiers,
                        initialStyle: agentRouterBinding?.style ?? .toggle
                    )
                } label: {
                    Image(systemName: "record.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                }
                .buttonStyle(.plain)
                .help(L("录制启动器热键", "Record launcher hotkey"))
            }
        }
        .padding(.vertical, 6)
    }

    private var launcherApplicationRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L("应用", "App").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(TF.settingsTextTertiary)
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary.opacity(0.5))
                Text(L("桌面 Agent 安装状态", "Desktop agent availability"))
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
                Spacer()
                Button {
                    refreshLauncherApplications()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(TF.settingsTextTertiary)
                }
                .buttonStyle(.plain)
                .help(L("刷新应用安装状态", "Refresh app installation status"))
                .accessibilityLabel(L("刷新应用安装状态", "Refresh app installation status"))
            }
            Text(launcherInstallationSummary)
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 36, alignment: .leading)
        }
        .padding(.vertical, 6)
    }

    private var agentRouterMode: ProcessingMode {
        launcherModes.first { $0.id == ProcessingMode.agentRouterModeId } ?? ProcessingMode.agentRouterMode
    }

    private var agentRouterBinding: HotkeyBinding? {
        agentRouterMode.hotkeyBindings.first
    }

    private var launcherHotkeyDisplay: String {
        guard let binding = agentRouterBinding else {
            return L("未设置", "Not set")
        }
        return HotkeyRecorderView.keyDisplayName(
            keyCode: binding.keyCode,
            modifiers: binding.modifiers
        )
    }

    private var launcherInstallationSummary: String {
        Self.launcherInstallationSummary(
            language: AppLanguage(rawValue: language) ?? .en,
            installations: launcherInstallations
        )
    }

    /// Renders installed desktop agents without choosing one for every activity.
    ///
    /// Args:
    ///   language: Interface language observed by the settings view.
    ///   installations: Latest desktop-agent installation snapshot.
    ///
    /// Returns:
    ///   One localized status line, with installation guidance when none exist.
    nonisolated static func launcherInstallationSummary(
        language: AppLanguage,
        installations: [AgentDesktopInstallation]
    ) -> String {
        let names = AgentDesktopApplication.supportedNewTaskApplications.filter { application in
            installations.contains { $0.application == application && $0.isInstalled }
        }.map(\.displayName)
        guard !names.isEmpty else {
            return language == .zh
                ? "尚未检测到 Codex 或 Claude Code。安装桌面应用后点击刷新。"
                : "Codex and Claude Code were not found. Install a desktop app, then refresh."
        }
        return language == .zh
            ? "已安装：\(names.joined(separator: "、"))"
            : "Installed: \(names.joined(separator: ", "))"
    }

    private var keepOnNormalInputRow: some View {
        let policy = ClipboardOutputPolicy(rawValue: clipboardOutputPolicyRaw)
            ?? ClipboardOutputPolicy.defaultValue
        let isRetained = Binding<Bool>(
            get: { policy.retainsNormalResult },
            set: { newValue in
                let currentCancelMode = policy.cancellationMode
                let newPolicy = ClipboardOutputPolicy.policy(
                    retainsNormal: newValue,
                    cancellationMode: currentCancelMode
                )
                clipboardOutputPolicyRaw = newPolicy.rawValue
            }
        )
        return settingsToggleRow(
            L("输入完成后保留在剪贴板", "Keep in Clipboard on Input"),
            subtitle: L(
                "关闭时，打字完成后自动恢复录音前的剪贴板内容",
                "When off, original clipboard content is restored after typing"
            ),
            isOn: isRetained
        )
    }

    private var cancellationRetentionRow: some View {
        let policy = ClipboardOutputPolicy(rawValue: clipboardOutputPolicyRaw)
            ?? ClipboardOutputPolicy.defaultValue
        // When normal-completion retention is on the stored policy is `.alwaysCopy`,
        // which already implies "processed" on cancellation. Surface that coupling
        // instead of leaving a segmented control that silently ignores clicks.
        let isOverriddenByNormalRetention = policy.retainsNormalResult
        let cancelBinding = Binding<String>(
            get: { policy.cancellationMode.rawValue },
            set: { raw in
                guard let mode = ClipboardOutputPolicy.CancellationRetentionMode(rawValue: raw) else { return }
                let newPolicy = ClipboardOutputPolicy.policy(
                    retainsNormal: policy.retainsNormalResult,
                    cancellationMode: mode
                )
                clipboardOutputPolicyRaw = newPolicy.rawValue
            }
        )
        return settingsOptionRow(
            L("取消录音时留存策略", "Retention on Cancellation"),
            subtitle: isOverriddenByNormalRetention
                ? L(
                    "上方开关打开时，取消后同样会经 AI 润色并保留在剪贴板",
                    "While the switch above is on, cancelled results are AI processed and kept too"
                )
                : L(
                    "中途按 Esc 或点击取消时，是否将说过的语音留存在剪贴板",
                    "Whether to keep spoken text in clipboard when cancelled"
                ),
            controlWidth: SettingsControlWidth.standard
        ) {
            settingsInlineSegmentedPicker(
                selection: cancelBinding,
                options: ClipboardOutputPolicy.CancellationRetentionMode.allCases.map {
                    ($0.rawValue, $0.displayName)
                }
            )
            .disabled(isOverriddenByNormalRetention)
            .opacity(isOverriddenByNormalRetention ? 0.5 : 1.0)
        }
    }


    private var dockIconRow: some View {
        settingsToggleRow(
            L("显示 Dock 图标", "Show Dock Icon"),
            isOn: $showDockIcon
        )
    }

    private var languageRow: some View {
        settingsOptionRow(
            L("界面语言", "Primary Language"),
            controlWidth: SettingsControlWidth.inlineSegmented
        ) {
            settingsInlineSegmentedPicker(
                selection: $language,
                options: AppLanguage.allCases.map { ($0.rawValue, $0.displayName) }
            )
        }
    }

    /// Reloads persisted processing modes used by General settings rows.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Updates local settings state from `ModeStorage`.
    private func reloadLauncherModes() {
        launcherModes = ModeStorage().load()
    }

    /// Refreshes desktop-agent availability for the informational status line.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Updates the displayed snapshot without saving an app preference.
    private func refreshLauncherApplications() {
        launcherInstallations = AgentDesktopLauncherService.shared.detectInstallations()
    }

    /// Opens the shared activity picker for choosing sessions and naming activities.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Saves semantic feedback for rendering in the observed language.
    private func browseAgentActivities() {
        guard !isBrowsingAgentActivities else { return }
        isBrowsingAgentActivities = true
        Task { @MainActor in
            defer { isBrowsingAgentActivities = false }
            agentBrowseResult = await AgentRouterService.shared.browse()
        }
    }

    /// Finds an existing hotkey owner outside the launcher mode.
    ///
    /// Args:
    ///   targetId: Mode being edited.
    ///   code: Captured key code.
    ///   modifiers: Captured modifier mask.
    ///
    /// Returns:
    ///   The conflicting mode, or `nil` when the hotkey is available.
    private func launcherHotkeyConflict(for targetId: UUID, code: Int?, modifiers: UInt64?) -> ProcessingMode? {
        guard let code else { return nil }
        return launcherModes.first { mode in
            mode.id != targetId && mode.hotkeyBindings.contains { binding in
                ModeBinding.hotkeysAreEquivalent(
                    keyCode: code,
                    modifiers: modifiers,
                    otherKeyCode: binding.keyCode,
                    otherModifiers: binding.modifiers
                )
            }
        }
    }

    /// Checks whether another binding in the launcher mode uses the same hotkey.
    ///
    /// Args:
    ///   targetId: Mode being edited.
    ///   editingBindingId: Existing binding currently being replaced, if any.
    ///   code: Captured key code.
    ///   modifiers: Captured modifier mask.
    ///
    /// Returns:
    ///   `true` when another binding in the same mode is equivalent.
    private func launcherHotkeyDuplicate(
        for targetId: UUID,
        excluding editingBindingId: UUID?,
        code: Int?,
        modifiers: UInt64?
    ) -> Bool {
        guard let code,
              let mode = launcherModes.first(where: { $0.id == targetId })
        else { return false }
        return mode.hotkeyBindings.contains { binding in
            binding.id != editingBindingId && ModeBinding.hotkeysAreEquivalent(
                keyCode: code,
                modifiers: modifiers,
                otherKeyCode: binding.keyCode,
                otherModifiers: binding.modifiers
            )
        }
    }

    /// Finds a launcher hotkey that has a modifier-prefix conflict.
    ///
    /// Args:
    ///   targetId: Mode being edited.
    ///   code: Captured key code.
    ///   modifiers: Captured modifier mask.
    ///
    /// Returns:
    ///   The conflicting mode, or `nil` when no prefix conflict exists.
    private func launcherHotkeyPrefixConflict(
        for targetId: UUID,
        code: Int?,
        modifiers: UInt64?
    ) -> ProcessingMode? {
        guard let code else { return nil }
        return launcherModes.first { mode in
            mode.id != targetId && mode.hotkeyBindings.contains { binding in
                ModeBinding.hasModifierPrefixConflict(
                    keyCode: code,
                    modifiers: modifiers,
                    otherKeyCode: binding.keyCode,
                    otherModifiers: binding.modifiers
                )
            }
        }
    }

    /// Updates the Agent Router mode hotkey from the General settings page.
    ///
    /// Args:
    ///   code: Captured key code.
    ///   modifiers: Captured modifier mask.
    ///   style: Whether the hotkey is hold-to-record or toggle.
    ///
    /// Returns:
    ///   Nothing. Persists mode settings and broadcasts the hotkey change.
    private func updateLauncherHotkey(code: Int, modifiers: UInt64?, style: ProcessingMode.HotkeyStyle) {
        for index in launcherModes.indices where launcherModes[index].id != ProcessingMode.agentRouterModeId {
            launcherModes[index].hotkeyBindings.removeAll { binding in
                ModeBinding.hotkeysAreEquivalent(
                    keyCode: code,
                    modifiers: modifiers,
                    otherKeyCode: binding.keyCode,
                    otherModifiers: binding.modifiers
                )
            }
        }

        let launcherIdx = ensureAgentRouterModeIndex()
        if let bindingIndex = launcherModes[launcherIdx].hotkeyBindings.indices.first {
            let bindingId = launcherModes[launcherIdx].hotkeyBindings[bindingIndex].id
            launcherModes[launcherIdx].hotkeyBindings[bindingIndex] = HotkeyBinding(
                id: bindingId,
                keyCode: code,
                modifiers: modifiers,
                style: style
            )
        } else {
            launcherModes[launcherIdx].hotkeyBindings = [
                HotkeyBinding(keyCode: code, modifiers: modifiers, style: style),
            ]
        }
        persistLauncherModes()
    }

    /// Ensures the Agent Router mode exists before editing launcher settings.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Index of the Agent Router mode in the local mode array.
    private func ensureAgentRouterModeIndex() -> Int {
        if let idx = launcherModes.firstIndex(where: { $0.id == ProcessingMode.agentRouterModeId }) {
            return idx
        }
        launcherModes.append(ProcessingMode.agentRouterMode)
        return launcherModes.count - 1
    }

    /// Persists launcher mode edits and asks the app to re-register hotkeys.
    ///
    /// Args:
    ///   None.
    ///
    /// Returns:
    ///   Nothing. Logs write failures instead of silently swallowing them.
    private func persistLauncherModes() {
        do {
            try ModeStorage().save(launcherModes)
            appState.availableModes = launcherModes
            if appState.currentMode.id == ProcessingMode.agentRouterModeId,
               let updated = launcherModes.first(where: { $0.id == ProcessingMode.agentRouterModeId }) {
                appState.currentMode = updated
            }
            NotificationCenter.default.post(name: .modesDidChange, object: nil)
        } catch {
            DebugFileLogger.log("GeneralSettingsTab failed to save launcher hotkey: \(error.localizedDescription)")
        }
    }

    /// Runs a manual bottom-noise calibration from Settings.
    ///
    /// The behavior mirrors the Python MyType Web UI: reject active recordings,
    /// ask the user to stay quiet, pause focus listening, then show either the
    /// measured noise floor and stop threshold or the calibration error.
    private func recalibrateNoiseFloor() {
        guard FocusWakeupSettings.isEnabled(), !isCalibratingNoise else { return }
        if appState.barPhase == .recording || appState.barPhase == .preparing {
            noiseCalibrationStatus = .recordingActive
            return
        }

        let calibrationMode = FocusAcousticMode.resolve(focusAcousticMode)
        let calibrationDeviceUID = AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
        let duration = NoiseFloorCalibrationConfiguration.duration
        let requestID = UUID()
        noiseCalibrationRequestID = requestID
        noiseCalibrationStatus = .calibrating(duration: duration)
        NotificationCenter.default.post(name: .noiseFloorCalibrationWillStart, object: nil)

        noiseCalibrationTask = Task { @MainActor in
            var quietThreshold: Float?
            var acceptedResult: NoiseFloorCalibrationResult?
            defer {
                var userInfo: [String: Any]?
                if let acceptedResult {
                    userInfo = ["calibrationResult": acceptedResult]
                    if let quietThreshold { userInfo?["quietThreshold"] = quietThreshold }
                }
                // Every start releases the coordinator, including cancellation before capture opens.
                NotificationCenter.default.post(name: .noiseFloorCalibrationDidFinish, object: nil,
                    userInfo: userInfo)
                noiseCalibrationTask = nil
                if noiseCalibrationRequestID == requestID { noiseCalibrationRequestID = nil }
            }
            guard Self.shouldApplyNoiseCalibrationResult(
                requestID: requestID, currentRequestID: noiseCalibrationRequestID,
                parentEnabled: FocusWakeupSettings.isEnabled(), isCancelled: Task.isCancelled
            ) else { return }
            let result = await NoiseFloorCalibrator.calibrate(
                duration: duration,
                minSamples: NoiseFloorCalibrationConfiguration.requiredFrames,
                source: "settings",
                acousticMode: calibrationMode
            )
            guard Self.shouldApplyNoiseCalibrationResult(
                requestID: requestID, currentRequestID: noiseCalibrationRequestID,
                parentEnabled: FocusWakeupSettings.isEnabled(), isCancelled: Task.isCancelled
            ) else { return }
            let sameDevice = calibrationDeviceUID == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
            let sameMode = calibrationMode == FocusAcousticMode.resolve(focusAcousticMode)
            guard sameDevice && sameMode else {
                noiseCalibrationStatus = .idle
                return
            }
            if result.success {
                guard NoiseFloorCalibrator.canApply(result) else {
                    noiseCalibrationStatus = .idle
                    return
                }
                acceptedResult = result
                noiseCalibrationStatus = .calibrated(
                    noiseFloor: Int((result.noiseFloor ?? 0).rounded()), threshold: Int(result.threshold.rounded())
                )
                if calibrationMode == .quiet { quietThreshold = result.threshold }
            } else {
                noiseCalibrationStatus = .failed
            }
        }
    }

    /// Cancels only calibration work initiated by this settings page.
    ///
    /// The task handle remains owned until its cleanup finishes, preventing overlapping capture attempts.
    private func cancelSettingsCalibrations() {
        noiseCalibrationRequestID = nil
        noiseCalibrationStatus = .idle
        if let noiseCalibrationTask {
            noiseCalibrationTask.cancel()
            NoiseFloorCalibrator.cancel()
        }
        if appState.lookToSpeakCalibration.isRunning {
            NotificationCenter.default.post(name: .lookToSpeakCalibrationCancellationRequested, object: nil)
        }
    }

    /// Syncs the editable silence delay field from persisted settings.
    ///
    /// Migrates legacy fast values to the current default while keeping the UI
    /// text in one-decimal-place form.
    private func syncAutoStopSilenceTextFromStoredValue() {
        let normalized = FocusAutoStopSilenceSetting.normalized(focusAutoStopSilenceSeconds)
        focusAutoStopSilenceSeconds = normalized
        focusAutoStopSilenceText = FocusAutoStopSilenceSetting.formatted(normalized)
    }

    /// Updates the persisted silence delay from editable settings text.
    ///
    /// Args:
    ///   text: User-entered seconds text.
    private func updateAutoStopSilenceText(_ text: String) {
        focusAutoStopSilenceText = text
        focusAutoStopSilenceSeconds = FocusAutoStopSilenceSetting.parsed(text)
    }

    /// Commits the editable silence delay when text editing ends.
    ///
    /// Args:
    ///   text: Final user-entered seconds text.
    private func commitAutoStopSilenceText(_ text: String) {
        let normalized = FocusAutoStopSilenceSetting.parsed(text)
        focusAutoStopSilenceSeconds = normalized
        focusAutoStopSilenceText = FocusAutoStopSilenceSetting.formatted(normalized)
    }

    // MARK: - Permission Row

    private func permissionRow(
        name: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        settingsOptionRow(
            name,
            subtitle: granted ? L("已获得系统授权", "System permission granted") : L("需要系统授权", "System permission required"),
            controlWidth: 140
        ) {
            if granted {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(TF.settingsAccentGreen)
                    Text(L("已授权", "Authorized"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentGreen)
                }
            } else {
                Button { action() } label: {
                    Text(L("授权", "Grant"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsOnStrong)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(TF.settingsAccentAmber))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Permissions

    private var inputReadinessEnvironment: InputReadinessReport.Environment {
        InputReadinessReport.Environment(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            installationLocation: InputReadinessReport.installationLocation(
                applicationURL: Bundle.main.bundleURL, homeURL: FileManager.default.homeDirectoryForCurrentUser
            ),
            permissions: inputPermissions, eventMonitorState: keyboardEventMonitorState,
            automaticFocusEnabled: focusWakeupEnabled, lookEnabled: focusWakeupEnabled && lookToSpeakEnabled,
            lookState: appState.lookToSpeakState, cameraAuthorized: cameraAuthorizationStatus == .authorized,
            monitoringStatus: automaticMonitoringStatus,
            calibrationSeconds: appState.quietCalibrationSecondsRemaining,
            usesLocalCredentials: KeychainService.usesLocalCredentialStorage
        )
    }

    private var canRetryInputMonitoring: Bool {
        switch appState.barPhase {
        case .preparing, .recording, .processing, .recovering: return false
        default: return true
        }
    }

    private var inputReadinessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("输入与自动聚焦状态", "Typing and automatic dictation"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TF.settingsText)
            Text(InputReadinessReport.summary(
                environment: inputReadinessEnvironment,
                language: AppLanguage(rawValue: language) ?? .en
            ))
            .font(.system(size: 11))
            .foregroundStyle(TF.settingsTextSecondary)
            if let delivery = inputDiagnostics.lastDelivery {
                Text(L("最近一次输入：", "Last input: ") + InputReadinessReport.deliveryMessage(
                    delivery.reason, language: AppLanguage(rawValue: language) ?? .en
                ))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
            }
            HStack(spacing: 12) {
                Button(L("重新检查", "Check again")) {
                    AppDelegate.retryInputMonitoringAction?()
                    refreshInputReadiness()
                }
                .disabled(!canRetryInputMonitoring)
                Button(L("权限引导", "Permissions")) {
                    AppDelegate.presentPermissionGuide()
                }
                Button(L("复制输入诊断", "Copy input diagnostics")) {
                    refreshInputReadiness()
                    let report = InputReadinessReport.text(
                        environment: inputReadinessEnvironment, diagnostics: inputDiagnostics
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(TF.settingsAccentBlue)
            Text(L(
                "诊断只包含版本、权限和输入状态，不包含说话内容、输入框文字或密钥。",
                "Diagnostics contain only versions, permissions and input status, without speech, editor text or credentials."
            ))
            .font(.system(size: 10))
            .foregroundStyle(TF.settingsTextTertiary)
            Text(L(
                "API 密钥、登录令牌和面部特征由同一本机加密保险库保护，钥匙串只保管一把共用主密钥。",
                "API keys, sign-in tokens and face features share one encrypted vault on this Mac. Keychain holds only its shared master key."
            ))
            .font(.system(size: 10))
            .foregroundStyle(TF.settingsTextTertiary)
        }
        .padding(.vertical, 12)
    }

    /// Refreshes process grants and existing safe snapshots without querying the settings input field.
    private func refreshInputReadiness() {
        inputPermissions = PermissionManager.statusSnapshot()
        hasMic = inputPermissions.microphoneGranted
        hasAccessibility = inputPermissions.accessibilityGranted
        automaticMonitoringStatus = AppDelegate.inputMonitoringStatusProvider?() ?? .disabled
        keyboardEventMonitorState = AppDelegate.keyboardEventMonitorStateProvider?() ?? "stopped"
        inputDiagnostics = InputDeliveryDiagnostics.shared.snapshot()
        cameraAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    }

    /// Refreshes all input prerequisites, including keyboard-event posting readiness.
    private func checkPermissions() {
        refreshInputReadiness()
    }

    // MARK: - Login Item

    private func setLoginItem(enabled: Bool) {
        guard LoginItemRegistrationPolicy.supportsCurrentProcess else {
            launchAtLogin = false
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLogin = !enabled
        }
    }

    private func syncLoginItemState() {
        guard LoginItemRegistrationPolicy.supportsCurrentProcess else {
            launchAtLogin = false
            return
        }
        let status = SMAppService.mainApp.status
        if status == .notRegistered, !UserDefaults.standard.bool(forKey: "tf_didInitialLoginItemSetup") {
            // First launch: register login item by default
            UserDefaults.standard.set(true, forKey: "tf_didInitialLoginItemSetup")
            setLoginItem(enabled: true)
        } else {
            launchAtLogin = status == .enabled
        }
    }
}

private struct MicrophonePrioritySheet: View {
    let devices: [AudioInputDevice]
    let initialEntries: [AudioInputDevicePreferenceEntry]
    let onCancel: () -> Void
    let onSave: ([AudioInputDevicePreferenceEntry]) -> Void

    @State private var orderedEntries: [AudioInputDevicePreferenceEntry]

    init(
        devices: [AudioInputDevice],
        initialEntries: [AudioInputDevicePreferenceEntry],
        onCancel: @escaping () -> Void,
        onSave: @escaping ([AudioInputDevicePreferenceEntry]) -> Void
    ) {
        self.devices = devices
        self.initialEntries = initialEntries
        self.onCancel = onCancel
        self.onSave = onSave
        _orderedEntries = State(initialValue: initialEntries)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(L("麦克风优先级", "Microphone Priority"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TF.settingsText)
                    Spacer()
                    Label(L("末尾跟随系统", "System fallback"), systemImage: "gearshape")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TF.settingsTextTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(TF.settingsCardAlt.opacity(0.75)))
                }

                Text(L("点一行加入或移除，箭头调整顺序。",
                       "Click a row to add or remove it; use arrows to reorder."))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextTertiary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    if allEntries.isEmpty {
                        Text(L("当前没有可用输入设备。", "No input devices are currently available."))
                            .font(.system(size: 12))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    } else {
                        ForEach(allEntries) { entry in
                            deviceRow(entry)
                        }
                    }
                }
                .padding(6)
            }
            .frame(height: listHeight)
            .background(RoundedRectangle(cornerRadius: 10).fill(TF.settingsCardAlt.opacity(0.35)))

            HStack(spacing: 10) {
                Text(selectionFooterText)
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsTextTertiary)
                    .lineLimit(1)
                Spacer()
                Button(L("取消", "Cancel"), action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TF.settingsText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))

                Button {
                    onSave(orderedEntries)
                } label: {
                    Text(L("保存", "Save"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TF.settingsOnStrong)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(orderedEntries.isEmpty ? TF.settingsTextTertiary : TF.settingsAccentAmber)
                        )
                }
                .buttonStyle(.plain)
                .disabled(orderedEntries.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
        .background(TF.settingsBg)
    }

    private var allEntries: [AudioInputDevicePreferenceEntry] {
        var result = orderedEntries
        for device in devices where !result.contains(where: { $0.uid == device.uid }) {
            result.append(AudioInputDevicePreferenceEntry(uid: device.uid, name: device.name))
        }
        return result
    }

    private var listHeight: CGFloat {
        guard !allEntries.isEmpty else {
            return 52
        }
        let visibleRows = min(allEntries.count, 5)
        let rowHeight: CGFloat = 40
        let rowSpacing: CGFloat = 5
        let verticalPadding: CGFloat = 12
        return CGFloat(visibleRows) * rowHeight
            + CGFloat(max(visibleRows - 1, 0)) * rowSpacing
            + verticalPadding
    }

    private var selectionFooterText: String {
        L("已选 \(orderedEntries.count) 个，最后自动跟随系统",
          "\(orderedEntries.count) selected, then system fallback")
    }

    private func deviceRow(_ entry: AudioInputDevicePreferenceEntry) -> some View {
        let selectedIndex = orderedEntries.firstIndex(where: { $0.uid == entry.uid })
        let device = devices.first { $0.uid == entry.uid }
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                if let selectedIndex {
                    Text("\(selectedIndex + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(TF.settingsOnStrong)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(TF.settingsNavActive))
                } else {
                    Image(systemName: "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(TF.settingsTextTertiary)
                        .frame(width: 22, height: 22)
                }

                Text(device?.name ?? entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TF.settingsText)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text(device.map { $0.category.displayName } ?? L("未连接", "Offline"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TF.settingsTextTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(TF.settingsBg.opacity(0.72)))
            }
            .contentShape(Rectangle())
            .onTapGesture {
                toggleEntry(entry)
            }

            if let selectedIndex {
                HStack(spacing: 2) {
                    iconButton("chevron.up", disabled: selectedIndex == 0) {
                        moveEntry(from: selectedIndex, by: -1)
                    }
                    iconButton("chevron.down", disabled: selectedIndex == orderedEntries.count - 1) {
                        moveEntry(from: selectedIndex, by: 1)
                    }
                    iconButton("minus.circle", disabled: false) {
                        orderedEntries.remove(at: selectedIndex)
                    }
                }
            } else {
                iconButton("plus.circle", disabled: false) {
                    toggleEntry(entry)
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selectedIndex == nil ? TF.settingsCardAlt.opacity(0.72) : TF.settingsCardAlt)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(selectedIndex == nil ? Color.clear : TF.settingsNavActive.opacity(0.22), lineWidth: 1)
        )
    }

    private func iconButton(_ systemName: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(disabled ? TF.settingsTextTertiary.opacity(0.4) : TF.settingsTextTertiary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func moveEntry(from index: Int, by offset: Int) {
        let newIndex = index + offset
        guard orderedEntries.indices.contains(index), orderedEntries.indices.contains(newIndex) else {
            return
        }
        let entry = orderedEntries.remove(at: index)
        orderedEntries.insert(entry, at: newIndex)
    }

    private func toggleEntry(_ entry: AudioInputDevicePreferenceEntry) {
        if let index = orderedEntries.firstIndex(where: { $0.uid == entry.uid }) {
            orderedEntries.remove(at: index)
        } else {
            orderedEntries.append(entry)
        }
    }
}
