import AppKit
import Foundation

/// Opt-in preferences for the calibrated, in-memory Agent recipient experiment.
enum GazeAgentSettings {
    static let enabledKey = "tf_gazeAgentEnabled"
    static let enabledDefault = false

    /// Reads the user's choice without changing existing dictation preferences.
    ///
    /// Args:
    ///   defaults: Preference store containing the experiment switch.
    /// Returns:
    ///   Whether the user has explicitly enabled gaze-based Agent routing.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) != nil ? defaults.bool(forKey: enabledKey) : enabledDefault
    }
}

/// Explains why an explicit calibration request could not open its guide.
enum GazeAgentCalibrationLaunchIssue: String, CaseIterable, Equatable, Sendable {
    case automaticDictationDisabled
    case lookToSpeakDisabled
    case gazeAgentDisabled
    case recordingBusy
    case companionUnavailable
    case windowUnavailable
    case controllerUnavailable

    /// Returns the action that lets the user retry an explicit calibration request.
    ///
    /// Args:
    ///   english: Whether the visible settings surface uses English.
    /// Returns:
    ///   Localized guidance without exposing internal state or sensor measurements.
    func help(english: Bool) -> String {
        switch self {
        case .automaticDictationDisabled:
            return english ? "Turn on Focus Auto Dictation, then retry calibration."
                : "请先开启自动聚焦听写，再重试校准。"
        case .lookToSpeakDisabled:
            return english ? "Turn on Look to Speak, then retry calibration."
                : "请先开启注视启动，再重试校准。"
        case .gazeAgentDisabled:
            return english ? "Turn on Look at Personal Agent, then retry calibration."
                : "请先开启看向 Personal Agent，再重试校准。"
        case .recordingBusy:
            return english ? "Finish the current recording, then retry calibration."
                : "请先结束当前录音，再重试校准。"
        case .companionUnavailable:
            return english ? "Keep Personal Agent visible beside the camera, then retry calibration."
                : "请让 Personal Agent 显示在摄像头旁，再重试校准。"
        case .windowUnavailable:
            return english ? "The calibration window could not be shown. Try opening it again."
                : "校准窗口未能显示，请再点一次校准。"
        case .controllerUnavailable:
            return english ? "Calibration is not ready yet. Reopen MyType and try again."
                : "校准暂未就绪，请重新打开 MyType 后重试。"
        }
    }
}

/// Semantic UI state; neither calibration features nor camera images are persisted.
enum GazeAgentStatus: Equatable {
    case off
    case needsCalibration
    case calibrating
    case ready
    case agent
    case dictation
    case uncertain
    case failed(GazeAgentCalibrationError)
    case launchBlocked(GazeAgentCalibrationLaunchIssue)
    case unavailable

    /// Renders a short status for the current product language.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   A status that distinguishes Agent readiness from recording.
    func title(english: Bool) -> String {
        switch self {
        case .off: return english ? "Look at Personal Agent is off" : "看向 Personal Agent 已关闭"
        case .needsCalibration: return english ? "Calibrate your gaze toward Personal Agent" : "请先校准看向 Personal Agent 的位置"
        case .calibrating: return english ? "Calibrating gaze positions" : "正在校准注视位置"
        case .ready: return english ? "Gaze calibration ready" : "注视校准已就绪"
        case .agent: return english ? "Agent mode is active. You can speak." : "已进入 Agent 模式，可以开口"
        case .dictation: return english ? "Ordinary dictation" : "普通听写"
        case .uncertain: return english ? "Gaze position is unclear" : "注视位置暂不明确"
        case .launchBlocked: return english ? "Calibration could not start" : "暂时无法打开校准"
        case .failed(let error):
            switch error {
            case .insufficientTrainingSamples, .insufficientValidationSamples, .invalidSamples:
                return english ? "Eye signals were not clear enough" : "眼部信号还不够清晰"
            case .unstablePose:
                return english ? "Your sitting position changed during calibration" : "校准时坐姿变化较大"
            case .targetsOverlap, .validationFailed:
                return english ? "Could not distinguish Personal Agent from other positions" : "暂时分不清 Personal Agent 和其他位置"
            case .invalidConfiguration:
                return english ? "Calibration unavailable" : "暂时无法校准"
            case .interrupted:
                return english ? "Calibration was interrupted" : "校准已中断"
            }
        case .unavailable: return english ? "Camera or Personal Agent position unavailable" : "摄像头或 Personal Agent 位置暂不可用"
        }
    }

    /// Explains the current experiment state without promising exact eye tracking.
    ///
    /// Args:
    ///   english: Whether the visible surface uses English.
    /// Returns:
    ///   Actionable guidance rendered at display time.
    func help(english: Bool) -> String {
        switch self {
        case .off:
            return english ? "Enable and calibrate, then look at Personal Agent and speak to use Agent mode."
                : "开启并校准后，看向 Personal Agent 开口，使用 Agent 模式。"
        case .needsCalibration:
            return english ? "Calibrate three marked positions without speaking. Until then, use your recording shortcut or turn off this experiment for ordinary automatic dictation. Calibration lasts for this app session."
                : "跟着标记看三个位置，不必说话。校准前可用录音快捷键，或关闭此实验恢复普通自动听写；校准仅在本次运行保留。"
        case .calibrating:
            return english ? "Automatic recording is paused. Keep your head steady and follow the marker."
                : "自动接话已暂停。保持坐姿，跟着标记转动眼睛。"
        case .ready, .agent, .dictation:
            return english ? "Look at Personal Agent and speak to use Agent mode; elsewhere, dictate into the focused text field. You can look away after speaking starts; each utterance keeps its initial destination."
                : "看向 Personal Agent 开口使用 Agent 模式；看其他位置按原规则听写到当前文本框。开始说话后可以移开视线，去向保持不变。"
        case .uncertain:
            return english ? "No new recording starts while the destination is unclear. Look at Personal Agent again, or recalibrate if you moved."
                : "分不清去向时不会开始新录音。再看一下 Personal Agent；换了坐姿可以重新校准。"
        case .launchBlocked(let issue):
            return issue.help(english: english)
        case .failed(let error):
            switch error {
            case .interrupted:
                return english ? "Keep Personal Agent visible and try calibration again."
                    : "请保持 Personal Agent 可见，然后重新开始校准。"
            case .insufficientTrainingSamples, .insufficientValidationSamples, .invalidSamples:
                return english ? "Not enough clear eye samples were captured. Improve face lighting and keep both eyes visible, then retry. Use your recording shortcut, or turn off this experiment to restore ordinary automatic dictation."
                    : "这轮没有采集到足够清晰的眼部信号。请改善面部光线，让双眼清晰可见后重试；也可用录音快捷键，或关闭此实验恢复普通自动听写。"
            case .unstablePose:
                return english ? "Keep your head steady and move only your eyes while following the markers. Use your recording shortcut, or turn off this experiment for ordinary automatic dictation."
                    : "请保持头部稳定，跟着标记转动眼睛后重试；也可用录音快捷键，或关闭此实验恢复普通自动听写。"
            default:
                return english ? "The separate validation round did not support reliable routing. Use your recording shortcut, or turn off this experiment to restore ordinary automatic dictation."
                    : "独立验证的结果还不足以可靠区分是否看向 Personal Agent；可用录音快捷键，或关闭此实验恢复普通自动听写。"
            }
        case .unavailable:
            return english ? "Keep Personal Agent visible beside the camera and check camera access."
                : "请让 Personal Agent 显示在摄像头旁，并检查摄像头权限。"
        }
    }
}

/// Tracks physical target continuity using metadata, without opening a window or camera.
struct GazeAgentAnchorState {
    private(set) var frame: NSRect?
    private(set) var generation = 0
    private(set) var visibilityGeneration = 0
    private var lastVisibleFrame: NSRect?
    private var lastDisplayID: UInt32?
    private var lastScreenFrame: NSRect?

    /// Versions actual movement separately from losing and regaining visibility.
    ///
    /// Args:
    ///   frame: Physical character bounds after WindowServer has placed the window.
    ///   displayID: Identifier of the display containing those coordinates.
    ///   screenFrame: Display coordinate space, or nil while the anchor is unavailable.
    mutating func update(frame: NSRect?, displayID: UInt32?, screenFrame: NSRect?) {
        if (self.frame == nil) != (frame == nil) { visibilityGeneration &+= 1 }
        self.frame = frame
        // A missing menu snapshot revokes live visibility while retaining the
        // last physical position for the separate geometry comparison.
        guard let frame, let screenFrame else { return }
        if lastVisibleFrame != frame || lastDisplayID != displayID || lastScreenFrame != screenFrame {
            lastVisibleFrame = frame
            lastDisplayID = displayID
            lastScreenFrame = screenFrame
            generation &+= 1
        }
    }
}

/// Shares only the actual visible companion geometry with the camera owner.
@MainActor
enum GazeAgentCompanionLocation {
    private static var anchor = GazeAgentAnchorState()
    static var frame: NSRect? { anchor.frame }
    static var generation: Int { anchor.generation }
    static var visibilityGeneration: Int { anchor.visibilityGeneration }
    private(set) static var screen: NSScreen?

    /// Publishes physical window metadata without storing camera measurements.
    ///
    /// Args:
    ///   frame: Visible character bounds, or nil when safe placement is unavailable.
    ///   screen: Actual display on which those AppKit coordinates are valid.
    static func update(frame: NSRect?, screen: NSScreen?) {
        self.screen = screen
        let display = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        anchor.update(frame: frame, displayID: display?.uint32Value, screenFrame: screen?.frame)
    }
}

extension Notification.Name {
    static let gazeAgentSettingDidChange = Notification.Name("MyTypeGazeAgentSettingDidChange")
    static let gazeAgentCalibrationRequested = Notification.Name("MyTypeGazeAgentCalibrationRequested")
}
