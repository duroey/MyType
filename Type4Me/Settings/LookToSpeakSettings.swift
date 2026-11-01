import Foundation

/// Settings for an optional, in-memory visual admission check for automatic input.
enum LookToSpeakSettings {
    static let enabledKey = "tf_lookToSpeakEnabled"
    static let enabledDefault = false

    /// Resolves visual admission under its parent without changing either preference.
    ///
    /// Args:
    ///   userDefaults: Preference store containing the parent and feature switches.
    /// Returns:
    ///   Whether both automatic focus and the visual opt-in are currently enabled.
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard FocusWakeupSettings.isEnabled(userDefaults: userDefaults) else { return false }
        guard userDefaults.object(forKey: enabledKey) != nil else { return enabledDefault }
        return userDefaults.bool(forKey: enabledKey)
    }

    /// Named visual thresholds; these do not replace the existing audio thresholds.
    struct Configuration: Equatable, Sendable {
        var cameraFramesPerSecond = 12.0
        var visualMaximumAge: TimeInterval = 0.45
        var audioMaximumAge: TimeInterval = 0.45
        var statusPollInterval: TimeInterval = 0.10
        var attentionHold: TimeInterval = 0.25
        var yawTolerance = 0.32
        var pitchTolerance = 0.30
        var eyeTolerance = 0.24
        var minimumFaceHeight = 0.14
        var confidenceFloor = 0.70
        var calibrationDuration: TimeInterval = 0.80
        var calibrationMinimumSamples = 8
        var calibrationTimeout: TimeInterval = Self.maximumManualCalibrationDuration
        var calibrationFrontalYaw = 0.52
        var calibrationFrontalPitch = 0.52
        var calibrationPoseSpread = 0.12
        var mouthWindow: TimeInterval = 0.40
        var mouthMotionMinimum = 0.028
        var mouthFrameChangeFloor = 0.006
        var mouthMotionMaximumAge: TimeInterval = 0.35
        var mouthOnsetMaximumLead: TimeInterval = 0.14
        // Preserve original lip times while a short audiovisual window finishes inference.
        // This is retention only; matching still requires model positives inside that interval.
        var mouthEvidenceMaximumAge: TimeInterval = 0.90

        /// Bounds the amount of transient landmark data retained in memory.
        static let maximumBufferedSamples = 256
        static let maximumManualCalibrationDuration: TimeInterval = 12

        /// Validates direct configuration values before they can admit recording.
        var isValid: Bool {
            let positive = [
                cameraFramesPerSecond, visualMaximumAge, audioMaximumAge, statusPollInterval, attentionHold,
                yawTolerance, pitchTolerance, eyeTolerance, calibrationDuration,
                calibrationTimeout, calibrationFrontalYaw, calibrationFrontalPitch,
                calibrationPoseSpread, mouthWindow, mouthMotionMinimum,
                mouthFrameChangeFloor, mouthMotionMaximumAge, mouthOnsetMaximumLead, mouthEvidenceMaximumAge,
            ]
            return positive.allSatisfy { $0.isFinite && $0 > 0 }
                && (10...12).contains(cameraFramesPerSecond)
                && calibrationMinimumSamples >= 2
                && calibrationMinimumSamples <= Self.maximumBufferedSamples
                && calibrationDuration < calibrationTimeout
                && mouthFrameChangeFloor <= mouthMotionMinimum
                && mouthEvidenceMaximumAge >= mouthMotionMaximumAge
                && minimumFaceHeight.isFinite && (0...1).contains(minimumFaceHeight)
                && confidenceFloor.isFinite && (0...1).contains(confidenceFloor)
                && calibrationTimeout * cameraFramesPerSecond < Double(Self.maximumBufferedSamples)
                && mouthWindow * cameraFramesPerSecond < Double(Self.maximumBufferedSamples)
        }

        /// Loads optional advanced preferences, falling back for invalid values.
        ///
        /// Args:
        ///   userDefaults: Preference store; every override uses a tf_lookToSpeak prefix.
        /// Returns:
        ///   A bounded configuration with no camera, microphone or storage side effects.
        static func load(userDefaults: UserDefaults = .standard) -> Configuration {
            var result = Configuration()
            let overrides: [(String, WritableKeyPath<Configuration, Double>, ClosedRange<Double>)] = [
                ("CameraFPS", \.cameraFramesPerSecond, 10...12),
                ("VisualMaximumAge", \.visualMaximumAge, 0.15...1),
                ("AudioMaximumAge", \.audioMaximumAge, 0.15...1),
                ("StatusPollInterval", \.statusPollInterval, 0.05...0.25),
                ("AttentionHold", \.attentionHold, 0.1...2),
                ("YawTolerance", \.yawTolerance, 0.05...0.6),
                ("PitchTolerance", \.pitchTolerance, 0.05...0.6),
                ("EyeTolerance", \.eyeTolerance, 0.05...0.5),
                ("MinimumFaceHeight", \.minimumFaceHeight, 0.05...0.8),
                ("ConfidenceFloor", \.confidenceFloor, 0.5...1),
                ("CalibrationDuration", \.calibrationDuration, 0.3...3),
                ("CalibrationTimeout", \.calibrationTimeout, 4...20),
                ("CalibrationFrontalYaw", \.calibrationFrontalYaw, 0.1...0.7),
                ("CalibrationFrontalPitch", \.calibrationFrontalPitch, 0.1...0.7),
                ("CalibrationPoseSpread", \.calibrationPoseSpread, 0.02...0.25),
                ("MouthWindow", \.mouthWindow, 0.15...0.75),
                ("MouthMotionMinimum", \.mouthMotionMinimum, 0.005...0.2),
                ("MouthFrameChangeFloor", \.mouthFrameChangeFloor, 0.001...0.05),
                ("MouthMotionMaximumAge", \.mouthMotionMaximumAge, 0.15...0.6),
                ("MouthOnsetMaximumLead", \.mouthOnsetMaximumLead, 0.05...0.25),
                ("MouthEvidenceMaximumAge", \.mouthEvidenceMaximumAge, 0.35...1.2),
            ]
            for (suffix, keyPath, bounds) in overrides {
                let key = "tf_lookToSpeak\(suffix)"
                guard userDefaults.object(forKey: key) != nil else { continue }
                let value = userDefaults.double(forKey: key)
                if value.isFinite, bounds.contains(value) { result[keyPath: keyPath] = value }
            }
            let countKey = "tf_lookToSpeakCalibrationMinimumSamples"
            if userDefaults.object(forKey: countKey) != nil {
                let count = userDefaults.integer(forKey: countKey)
                if (2...36).contains(count) { result.calibrationMinimumSamples = count }
            }
            return result.isValid ? result : Configuration()
        }
    }
}

/// Visual readiness describes approximate direction, never a person's identity.
enum LookToSpeakState: Equatable, Sendable {
    case disabled
    case requestingPermission
    case permissionDenied
    case cameraUnavailable
    case calibrating
    case waitingForFace
    case waitingForAttention
    case attentive
    case analysisUnavailable
    case speakerUnavailable

    var title: String { title(english: AppLanguage.current == .en) }
    var help: String { help(english: AppLanguage.current == .en) }

    /// Returns a short status in the currently displayed product language.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   A localized status that does not imply precise eye tracking.
    func title(english: Bool) -> String {
        switch self {
        case .disabled: return english ? "Look to Speak is off" : "看向屏幕开口已关闭"
        case .requestingPermission: return english ? "Waiting for camera permission" : "等待摄像头授权"
        case .permissionDenied: return english ? "Camera permission required" : "需要摄像头权限"
        case .cameraUnavailable: return english ? "Camera unavailable" : "摄像头不可用"
        case .calibrating: return english ? "Face the screen briefly" : "请短暂正对屏幕"
        case .waitingForFace: return english ? "Waiting for one visible face" : "等待一张清晰人脸"
        case .waitingForAttention: return english ? "Face the screen to speak" : "面向屏幕后开口"
        case .attentive: return english ? "Ready, start speaking" : "已关注，请开口"
        case .analysisUnavailable: return english ? "Visual signal unavailable" : "暂时无法判断朝向"
        case .speakerUnavailable: return english ? "Local speaker detection unavailable" : "本地说话者检测不可用"
        }
    }

    /// Explains the next action without promising identity or exact gaze detection.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   Localized guidance for the current camera state.
    func help(english: Bool) -> String {
        switch self {
        case .disabled:
            return english
                ? "Enable this option to require facing the screen and recent lip movement before automatic recording starts."
                : "开启后，自动录音需先面向屏幕并出现近期嘴部变化。"
        case .requestingPermission, .permissionDenied:
            return english
                ? "Allow camera access in System Settings. Automatic recording waits until visual evidence is available."
                : "请在系统设置中允许摄像头访问。获得可用画面前，自动录音会继续等待。"
        case .cameraUnavailable:
            return english ? "Connect an available camera, then try again." : "请连接可用摄像头后重试。"
        case .calibrating:
            return english
                ? "Keep one face steady toward the screen briefly. No silence or voice sample is needed."
                : "请让一张人脸短暂稳定地正对屏幕，无需保持环境安静或提供语音样本。"
        case .waitingForFace:
            return english
                ? "Keep one face clearly visible. Multiple faces do not authorize automatic recording."
                : "请让画面中只有一张清晰人脸。多人画面不会允许自动录音。"
        case .waitingForAttention:
            return english
                ? "Face the screen and start speaking. Head direction and available eye signals give an approximate attention check."
                : "请面向屏幕开口，通过头部朝向及可用眼部信号近似判断关注状态。"
        case .attentive:
            return english
                ? "Start speaking. Audio and face motion are checked locally before recording begins; you may then look at your documents."
                : "开口后会先在本机核对音画再接话；录音开始后可以转头查看文档。"
        case .analysisUnavailable:
            return english
                ? "Keep your face well lit and facing the screen, or recalibrate the neutral direction."
                : "请保持面部光线充足并面向屏幕，也可以重新校准正对方向。"
        case .speakerUnavailable:
            return english
                ? "Restart MyType to retry. Automatic recording is paused; your recording shortcut remains available."
                : "请重启 MyType 后重试。自动接话在此期间暂停，仍可使用原录音快捷键。"
        }
    }
}

extension Notification.Name {
    static let lookToSpeakSettingDidChange = Notification.Name("MyTypeLookToSpeakSettingDidChange")
    static let lookToSpeakRecalibrationRequested = Notification.Name("MyTypeLookToSpeakRecalibrationRequested")
    static let lookToSpeakCalibrationCancellationRequested = Notification.Name("MyTypeLookToSpeakCalibrationCancellationRequested")
}
