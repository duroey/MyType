import Foundation

/// Settings for an optional, in-memory visual admission check for automatic input.
enum LookToSpeakSettings {
    static let enabledKey = "tf_lookToSpeakEnabled"
    static let enabledDefault = false
    static let standbyKey = "tf_lookToSpeakCameraStandby"
    static let standbyDefault = true

    static func isStandbyEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard isEnabled(userDefaults: userDefaults) else { return false }
        guard userDefaults.object(forKey: standbyKey) != nil else { return standbyDefault }
        return userDefaults.bool(forKey: standbyKey)
    }

    static func standbyTitle(english: Bool) -> String {
        english ? "Keep the camera and microphone ready" : "提前开启摄像头和麦克风"
    }

    static func standbyHelp(english: Bool) -> String {
        english
            ? "While your Mac is unlocked, the camera can recognize you and the microphone keeps the last 80 ms of sound in memory. Click a text field and start speaking. Dictation starts once your voice and lip movement match."
            : "Mac 解锁时，摄像头提前识别你，麦克风在内存中保留最近 80 毫秒的声音。点进输入框就可以开口，声音和口型匹配后开始听写。"
    }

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
        // Three measured lip changes must fit in the default 0.40 s window.
        static let analysisFrameRates = 8.0...12.0
        var cameraFramesPerSecond = Self.analysisFrameRates.lowerBound
        var visualMaximumAge: TimeInterval = 0.45
        var audioMaximumAge: TimeInterval = 0.45
        var statusPollInterval: TimeInterval = 0.10
        var attentionHold: TimeInterval = 1.0
        var yawTolerance = 0.32
        var pitchTolerance = 0.30
        var eyeTolerance = 0.24
        var eyeAwayHold: TimeInterval = 0.18
        var mouthMinimumWidthPixels = 6.0
        var eyeMinimumWidthPixels = 8.0
        var eyeMinimumHeightPixels = 5.0
        var eyeMinimumAspectRatio = 0.12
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
        var mouthSustainedMotionMinimum = 0.018
        var mouthMotionMaximumAge: TimeInterval = 0.35
        var mouthOnsetMaximumLead: TimeInterval = 0.14
        // Preserve original lip times while a short audiovisual window finishes inference.
        // This is retention only; matching still requires model positives inside that interval.
        var mouthEvidenceMaximumAge: TimeInterval = 0.90

        /// Bounds the amount of transient landmark data retained in memory.
        static let maximumBufferedSamples = 256
        static let maximumManualCalibrationDuration: TimeInterval = 12
        static let mouthMedianSampleCount = 3
        static let mouthSustainedChangingFrames = 3
        static let minimumRegionPointCount = 4

        /// The existing advanced timing preferences size one window of distinct analyzed frames.
        var attentionWindowDuration: TimeInterval { max(attentionHold, eyeAwayHold) }
        var attentionWindowFrames: Int { max(2, Int(ceil(attentionWindowDuration * cameraFramesPerSecond))) }

        /// Validates direct configuration values before they can admit recording.
        var isValid: Bool {
            let positive = [
                cameraFramesPerSecond, visualMaximumAge, audioMaximumAge, statusPollInterval, attentionHold,
                yawTolerance, pitchTolerance, eyeTolerance, eyeAwayHold,
                mouthMinimumWidthPixels, eyeMinimumWidthPixels, eyeMinimumHeightPixels,
                eyeMinimumAspectRatio, calibrationDuration,
                calibrationTimeout, calibrationFrontalYaw, calibrationFrontalPitch,
                calibrationPoseSpread, mouthWindow, mouthMotionMinimum,
                mouthFrameChangeFloor, mouthSustainedMotionMinimum, mouthMotionMaximumAge,
                mouthOnsetMaximumLead, mouthEvidenceMaximumAge,
            ]
            return positive.allSatisfy { $0.isFinite && $0 > 0 }
                && Self.analysisFrameRates.contains(cameraFramesPerSecond)
                && attentionWindowDuration * cameraFramesPerSecond <= Double(Self.maximumBufferedSamples)
                && calibrationMinimumSamples >= 2
                && calibrationMinimumSamples <= Self.maximumBufferedSamples
                && calibrationDuration < calibrationTimeout
                && mouthFrameChangeFloor <= mouthMotionMinimum
                && mouthSustainedMotionMinimum >= mouthFrameChangeFloor
                && mouthSustainedMotionMinimum <= mouthMotionMinimum
                && eyeMinimumAspectRatio < 1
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
                ("CameraFPS", \.cameraFramesPerSecond, Self.analysisFrameRates),
                ("VisualMaximumAge", \.visualMaximumAge, 0.15...1),
                ("AudioMaximumAge", \.audioMaximumAge, 0.15...1),
                ("StatusPollInterval", \.statusPollInterval, 0.05...0.25),
                ("AttentionHold", \.attentionHold, 0.1...2),
                ("YawTolerance", \.yawTolerance, 0.05...0.6),
                ("PitchTolerance", \.pitchTolerance, 0.05...0.6),
                ("EyeTolerance", \.eyeTolerance, 0.05...0.5),
                ("EyeAwayHold", \.eyeAwayHold, 0.08...0.30),
                ("MouthMinimumWidthPixels", \.mouthMinimumWidthPixels, 4...20),
                ("EyeMinimumWidthPixels", \.eyeMinimumWidthPixels, 4...20),
                ("EyeMinimumHeightPixels", \.eyeMinimumHeightPixels, 3...12),
                ("EyeMinimumAspectRatio", \.eyeMinimumAspectRatio, 0.08...0.30),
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
                ("MouthSustainedMotionMinimum", \.mouthSustainedMotionMinimum, 0.005...0.1),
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
            result.mouthSustainedMotionMinimum = min(result.mouthSustainedMotionMinimum, result.mouthMotionMinimum)
            return result.isValid ? result : Configuration()
        }
    }
}

/// Semantic readiness for local owner recognition, approximate direction and speech admission.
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
    case enrollmentRequired
    case waitingForOwner
    case identityUnavailable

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
        case .waitingForAttention: return english ? "Look at the screen and wait for ✓" : "看向屏幕，等 ✓ 亮起"
        case .attentive: return english ? "Gaze confirmed" : "已确认注视"
        case .analysisUnavailable: return english ? "Visual input is not stable" : "视觉输入暂不稳定"
        case .speakerUnavailable: return english ? "Local speaker detection unavailable" : "本地说话者检测不可用"
        case .enrollmentRequired: return english ? "Enroll your face in Settings" : "请先在设置中录入你的面部"
        case .waitingForOwner: return english ? "Waiting to recognize you" : "等待识别到你"
        case .identityUnavailable: return english ? "Face recognition unavailable" : "面部识别暂不可用"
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
                ? "Look at the screen. A ✓ next to the dog confirms your gaze."
                : "看向屏幕。小狗旁边的 ✓ 表示已确认你在注视屏幕。"
        case .attentive:
            return english
                ? "MyType can see you looking at the screen. Dictation starts when your voice matches your lip movement."
                : "已确认你在看屏幕。检测到声音和口型吻合后，MyType 会开始听写。"
        case .analysisUnavailable:
            return english
                ? "Keep your face visible and check that camera video is continuous. Automatic recording waits for usable input; your recording shortcut remains available."
                : "请保持人脸清晰可见，并检查摄像头画面是否连贯。自动录音会等待可用画面，仍可使用录音快捷键。"
        case .speakerUnavailable:
            return english
                ? "Restart MyType to retry. Automatic recording is paused; your recording shortcut remains available."
                : "请重启 MyType 后重试。自动接话在此期间暂停，仍可使用原录音快捷键。"
        case .enrollmentRequired:
            return english
                ? "Choose Calibrate and Remember Me in Settings. Automatic recording will then follow your face, including when others are visible."
                : "请在设置中点击“校准并记住我”。录入后会跟踪你的面部，旁人入镜也可以开口唤醒。"
        case .waitingForOwner:
            return english
                ? "Keep your enrolled face visible. Other people may remain in view; only your face and speech are used to start recording."
                : "请让录入的面部清晰可见。旁人可以同时入镜，开始录音只依据你的面部和说话状态。"
        case .identityUnavailable:
            return english
                ? "Unlock private information in General Settings. If it is already unlocked, retry face enrollment or restart MyType."
                : "请先在通用设置中解锁私密信息。若已解锁，可重新录入面部或重启 MyType。"
        }
    }
}

extension Notification.Name {
    static let lookToSpeakSettingDidChange = Notification.Name("MyTypeLookToSpeakSettingDidChange")
    static let lookToSpeakStandbyDidChange = Notification.Name("MyTypeLookToSpeakStandbyDidChange")
    static let lookToSpeakRecalibrationRequested = Notification.Name("MyTypeLookToSpeakRecalibrationRequested")
    static let lookToSpeakCalibrationCancellationRequested = Notification.Name("MyTypeLookToSpeakCalibrationCancellationRequested")
}
