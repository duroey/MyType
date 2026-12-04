import Foundation

/// Describes input readiness using permissions and bounded metadata, never editor contents.
enum InputReadinessReport {
    static let refreshInterval: TimeInterval = 1

    enum InstallationLocation: String, Sendable {
        case applications, userApplications, temporary, other
    }

    struct Environment {
        let version: String
        let build: String
        let operatingSystem: String
        let installationLocation: InstallationLocation
        let permissions: PermissionManager.StatusSnapshot
        let eventMonitorState: String
        let automaticFocusEnabled: Bool
        let lookEnabled: Bool
        let lookState: LookToSpeakState
        let cameraAuthorized: Bool
        let monitoringStatus: FocusWakeupDiagnosticStatus
        let calibrationSeconds: TimeInterval
        let usesLocalCredentials: Bool
    }

    /// Classifies the install path without including a user name or absolute path in a report.
    ///
    /// Args:
    ///   applicationURL: Current application bundle URL.
    ///   homeURL: User home used only to recognize the personal Applications directory.
    /// Returns:
    ///   A fixed installation category without retaining the source path.
    static func installationLocation(applicationURL: URL, homeURL: URL) -> InstallationLocation {
        let path = applicationURL.standardizedFileURL.path
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") { return .temporary }
        if path.hasPrefix("/Applications/") { return .applications }
        if path.hasPrefix(homeURL.appendingPathComponent("Applications", isDirectory: true).path + "/") {
            return .userApplications
        }
        return .other
    }

    /// Explains the prerequisite currently blocking typing or automatic listening.
    ///
    /// Args:
    ///   environment: Current process grants and controller status.
    ///   language: Current UI language, evaluated again when the visible pane redraws.
    /// Returns:
    ///   A localized status that does not equate granted permissions with successful insertion.
    static func summary(environment: Environment, language: AppLanguage) -> String {
        let zh = language == .zh
        if environment.monitoringStatus == .recording {
            return monitoringMessage(.recording, language: language)
        }
        if !environment.permissions.accessibilityGranted {
            return zh ? "尚未获准识别输入框，请开启辅助功能" : "Allow Accessibility to identify input fields"
        }
        if !environment.permissions.canPostEvents {
            return zh ? "键盘输入尚未就绪，请重新启动 MyType" : "Keyboard input is not ready. Relaunch MyType"
        }
        if !environment.permissions.microphoneGranted {
            return zh ? "麦克风尚未授权" : "Microphone access is not allowed"
        }
        if !environment.automaticFocusEnabled {
            return monitoringMessage(.disabled, language: language)
        }
        switch environment.monitoringStatus {
        case .manualPaused, .releasingAudio, .audioFailed:
            return monitoringMessage(environment.monitoringStatus, language: language)
        default: break
        }
        if environment.lookEnabled && !environment.cameraAuthorized {
            return zh ? "注视启动需要摄像头权限" : "Look to Speak needs camera access"
        }
        switch environment.monitoringStatus {
        case .disabled, .noEditableFocus, .startingAudio:
            return monitoringMessage(environment.monitoringStatus, language: language)
        default: break
        }
        if environment.lookEnabled && environment.calibrationSeconds > 0 {
            return monitoringMessage(.calibratingAmbient, language: language)
        }
        if environment.lookEnabled {
            switch environment.lookState {
            case .calibrating, .waitingForFace, .speakerUnavailable, .analysisUnavailable, .cameraUnavailable,
                 .requestingPermission, .permissionDenied, .enrollmentRequired, .waitingForOwner, .identityUnavailable:
                return environment.lookState.title(english: !zh)
            default: break
            }
        }
        return monitoringMessage(environment.monitoringStatus, language: language)
    }

    /// Renders the live automatic-listening stage without reading faces, audio or focused text.
    ///
    /// Args:
    ///   status: Fixed state supplied by the existing automatic-listening controller.
    ///   language: Current visible product language.
    /// Returns:
    ///   A localized state description.
    static func monitoringMessage(_ status: FocusWakeupDiagnosticStatus, language: AppLanguage) -> String {
        let zh = language == .zh
        switch status {
        case .disabled: return zh ? "自动聚焦已关闭" : "Focus Auto Dictation is off"
        case .waitingForAccessibility: return zh ? "等待辅助功能授权" : "Waiting for Accessibility access"
        case .waitingForMicrophone: return zh ? "等待麦克风授权" : "Waiting for microphone access"
        case .noEditableFocus: return zh ? "尚未识别到外部输入框" : "No external input field identified"
        case .manualPaused: return zh ? "手动录音期间暂停自动监听" : "Automatic listening is paused during manual recording"
        case .releasingAudio: return zh ? "正在释放麦克风，请稍候" : "Releasing the microphone"
        case .audioFailed: return zh ? "麦克风监听已暂停，请重新检查" : "Microphone monitoring stopped. Check again"
        case .startingAudio: return zh ? "正在启动麦克风监听" : "Starting microphone monitoring"
        case .calibratingAmbient: return zh ? "正在适应环境声音，尚未开始听写" : "Learning ambient sound. Dictation has not started"
        case .cameraUnavailable: return zh ? "摄像头分析已暂停，请重新检查" : "Camera analysis stopped. Check again"
        case .waitingForAttention: return zh ? "等待面向屏幕，尚未开录" : "Waiting for you to face the screen"
        case .waitingForSpeaker: return zh ? "已确认注视，等待声音达到起录响度" : "Gaze confirmed. Waiting for sound above the start threshold."
        case .ready: return zh ? "自动监听已就绪" : "Automatic listening is ready"
        case .recording: return zh ? "正在录音" : "Recording"
        }
    }

    /// Describes the previous delivery using semantic reasons instead of a disappearing notice.
    ///
    /// Args:
    ///   reason: Last delivery reason recorded during the actual external input attempt.
    ///   language: Current visible product language.
    /// Returns:
    ///   A localized outcome or recovery hint.
    static func deliveryMessage(_ reason: InputDeliveryDiagnostics.DeliveryReason, language: AppLanguage) -> String {
        let zh = language == .zh
        switch reason {
        case .success: return zh ? "已发送文字" : "Text was dispatched"
        case .missingAX: return zh ? "当时未获辅助功能授权" : "Accessibility was unavailable at delivery"
        case .postEventNotReady: return zh ? "系统尚未允许发送键盘输入" : "Keyboard event posting was unavailable"
        case .noFocus: return zh ? "当时未识别到输入框" : "No input field was identified"
        case .unsupported: return zh ? "输入框未提供足够的编辑信息" : "The editor did not expose enough editing information"
        case .secureInput: return zh ? "目标是受保护的输入框" : "The target was a protected input field"
        case .targetChanged: return zh ? "输入位置已改变" : "The input target changed"
        case .contextChanged: return zh ? "原输入上下文已改变" : "The original input context changed"
        case .partiallyDispatched: return zh ? "可能只输入了部分文字，请先核对" : "Some text may have been entered. Check first"
        case .uncertainDispatch: return zh ? "无法确认是否已输入，请先核对" : "Input could not be confirmed. Check first"
        case .clipboardChanged: return zh ? "剪贴板已改变，文字仍可从历史恢复" : "Clipboard changed. Recover the text from history"
        case .clipboardBackupUnavailable: return zh ? "剪贴板已保留，口述可从历史记录找回" : "Clipboard preserved. Recover your dictation from History."
        case .clipboardWriteFailed: return zh ? "未能写入剪贴板，文字仍可从历史恢复" : "Clipboard write failed. Recover the text from history"
        case .configurationInvalid: return zh ? "输入配置不可用" : "Input configuration was unavailable"
        case .notDispatched: return zh ? "未发送输入，已保留文字供手动粘贴" : "Input was not dispatched. Text retained for manual paste"
        }
    }

    /// Builds a bounded support report without input contents, titles, logs, paths or credentials.
    ///
    /// Args:
    ///   environment: Non-secret application version and readiness flags.
    ///   diagnostics: Most recent metadata captured before the settings window was opened.
    /// Returns:
    ///   Plain text the user may explicitly copy for troubleshooting.
    static func text(environment: Environment, diagnostics: InputDeliveryDiagnostics.Snapshot) -> String {
        let permission = environment.permissions
        var lines = [
            "MyType input diagnostics",
            "version=\(environment.version) build=\(environment.build)",
            "macOS=\(environment.operatingSystem)",
            "installation=\(environment.installationLocation.rawValue)",
            "microphone=\(permission.microphoneGranted) accessibility=\(permission.accessibilityGranted) postEvents=\(permission.canPostEvents)",
            "eventMonitor=\(environment.eventMonitorState)",
            "automaticFocus=\(environment.automaticFocusEnabled) lookToSpeak=\(environment.lookEnabled) camera=\(environment.cameraAuthorized)",
            "lookState=\(String(describing: environment.lookState)) automaticStage=\(String(describing: environment.monitoringStatus))",
            "ambientSecondsRemaining=\(NoiseFloorCalibrationConfiguration.formattedSeconds(environment.calibrationSeconds))",
            "credentialStorage=\(environment.usesLocalCredentials ? "privateLocalFile" : "legacy")",
        ]
        if let focus = diagnostics.lastExternalFocus {
            lines.append("lastExternalApp=\(focus.bundleIdentifier ?? "unknown") proof=\(focus.proof.rawValue) role=\(focus.role.rawValue)")
            lines.append("lastEditable=\(focus.isEditable.map { String($0) } ?? "unknown") lastSecure=\(focus.isSecure.map { String($0) } ?? "unknown")")
        } else {
            lines.append("lastExternalFocus=notObserved")
        }
        lines.append("lastDelivery=\(diagnostics.lastDelivery?.reason.rawValue ?? "notAttempted")")
        if let lookup = diagnostics.lastDelivery?.focusLookup {
            lines.append("deliveryFocusSource=\(lookup.source.rawValue) focusElement=\(lookup.hasElement)")
            lines.append("deliveryFocusFailure=\(lookup.failure.rawValue) manualAccessibility=\(lookup.activation.rawValue)")
        }
        return lines.joined(separator: "\n")
    }
}
