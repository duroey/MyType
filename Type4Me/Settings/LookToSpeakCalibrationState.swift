import Foundation

/// Camera-only guidance retained as semantic values for live language changes.
enum LookToSpeakCalibrationGuidance: Equatable, Sendable {
    case startingCamera
    case holdStill
    case oneFace
    case betterLighting
    case rememberingFace

    /// Renders the next useful action without requiring audio or exact eye tracking.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   Localized guidance for the current calibration stage.
    func help(english: Bool) -> String {
        switch self {
        case .startingCamera:
            return english ? "Starting camera…" : "正在打开摄像头…"
        case .holdStill:
            return english ? "Face the screen and hold still briefly." : "正对屏幕，保持片刻。"
        case .oneFace:
            return english ? "Keep only yourself in view." : "请让画面中只有你一人。"
        case .betterLighting:
            return english ? "Make sure your face is well lit." : "请让面部光线更充足。"
        case .rememberingFace:
            return english ? "Enrolling your face. Hold still briefly." : "正在录入面部，请保持片刻。"
        }
    }
}

/// Retryable calibration failures, with the final blocked stage retained on timeout.
enum LookToSpeakCalibrationFailure: Equatable, Sendable {
    case permissionRequired
    case cameraUnavailable
    case recordingInProgress
    case analysisUnavailable
    case identityModelUnavailable
    case identityStorageUnavailable
    case timedOut(LookToSpeakCalibrationGuidance)

    /// Explains recovery in the current language without storing translated errors.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   An actionable explanation of the failed attempt.
    func help(english: Bool) -> String {
        switch self {
        case .permissionRequired:
            return english ? "Allow camera access in System Settings, then retry."
                : "请在系统设置中允许摄像头访问后重试。"
        case .cameraUnavailable:
            return english ? "Check the camera connection, then retry." : "请检查摄像头连接后重试。"
        case .recordingInProgress:
            return english ? "Finish the current dictation, then retry." : "请结束当前输入后再校准。"
        case .analysisUnavailable:
            return english ? "Couldn't analyze the camera image. Try again." : "暂时无法识别画面，请重试。"
        case .identityModelUnavailable:
            return english ? "Face recognition is unavailable. Restart MyType and retry."
                : "面部识别暂不可用，请重启后重试。"
        case .identityStorageUnavailable:
            return english ? "Couldn't update face data. Check Private Information Protection and retry."
                : "面部信息未能更新，请检查“私密信息保护”后重试。"
        case .timedOut(let guidance):
            switch guidance {
            case .startingCamera:
                return english ? "No camera image received. Check your camera." : "未收到摄像头画面，请检查摄像头。"
            case .holdStill:
                return english ? "Face direction wasn't captured. Face the screen and retry."
                    : "朝向采集超时，请正对屏幕后重试。"
            case .oneFace:
                return english ? "Keep only yourself clearly in view, then retry."
                    : "请让画面中只有你一人，再重试。"
            case .betterLighting:
                return english ? "Your face wasn't clear. Adjust the lighting and retry."
                    : "未能看清面部，请调整光线后重试。"
            case .rememberingFace:
                return english ? "Face enrollment timed out. Try again." : "面部录入超时，请重试。"
            }
        }
    }
}

/// Calibration results survive ordinary standby and settings-view reconstruction.
enum LookToSpeakCalibrationState: Equatable, Sendable {
    case notCalibrated
    case calibrating(progress: Double, guidance: LookToSpeakCalibrationGuidance)
    case calibrated
    case failed(LookToSpeakCalibrationFailure)
    case cancelled

    var isRunning: Bool {
        if case .calibrating = self { return true }
        return false
    }

    /// Returns bounded measured progress only while calibration is running.
    var progress: Double? {
        guard case .calibrating(let value, _) = self, value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    /// Renders a calibration result independently of current attention or recording.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   A short localized calibration title.
    func title(english: Bool) -> String {
        switch self {
        case .notCalibrated: return english ? "Set up your face" : "先录入你的面部"
        case .calibrating: return english ? "Calibrating" : "正在校准"
        case .calibrated: return english ? "Calibration complete" : "校准完成"
        case .failed: return english ? "Calibration incomplete" : "校准未完成"
        case .cancelled: return english ? "Calibration cancelled" : "已取消校准"
        }
    }

    /// Renders current guidance or a retained outcome when the language changes.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   Localized help without promising speech admission or a persistent profile.
    func help(english: Bool) -> String {
        switch self {
        case .notCalibrated:
            return english ? "Face the screen with only yourself in view."
                : "请正对屏幕，校准时仅你一人入镜。"
        case .calibrating(_, let guidance): return guidance.help(english: english)
        case .calibrated:
            return english ? "Face the screen and speak to start dictating." : "看向屏幕并开口，即可开始听写。"
        case .failed(let failure): return failure.help(english: english)
        case .cancelled:
            return english ? "You can calibrate again at any time." : "需要时可重新校准。"
        }
    }

    /// Renders the action appropriate to the current attempt rather than its translation history.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   A localized button title; a running attempt's action should remain disabled.
    func buttonTitle(english: Bool) -> String {
        switch self {
        case .notCalibrated, .cancelled: return english ? "Calibrate" : "开始校准"
        case .calibrating: return english ? "Calibrating…" : "校准中…"
        case .calibrated: return english ? "Recalibrate" : "重新校准"
        case .failed: return english ? "Try Again" : "重试"
        }
    }

    var symbolName: String {
        switch self {
        case .notCalibrated: return "viewfinder"
        case .calibrating: return "camera"
        case .calibrated: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }
}

/// A camera-independent attempt whose owner supplies clock ticks even without frames.
struct LookToSpeakCalibrationSession: Equatable, Sendable {
    private(set) var state: LookToSpeakCalibrationState = .notCalibrated
    private(set) var startedAt: TimeInterval?
    private var deadline: TimeInterval?

    var isRunning: Bool { state.isRunning }

    /// Creates an uncalibrated, dormant session without scheduling work.
    init() {}

    /// Begins one bounded attempt without extending an already running deadline.
    ///
    /// Args:
    ///   now: Finite nonnegative monotonic uptime at request acceptance.
    ///   timeout: Positive finite time limit supplied by the resource owner.
    mutating func begin(now: TimeInterval, timeout: TimeInterval) {
        guard !isRunning else { return }
        guard now.isFinite, now >= 0, timeout.isFinite, timeout > 0,
              (now + timeout).isFinite else {
            fail(.analysisUnavailable)
            return
        }
        startedAt = now
        deadline = now + timeout
        state = .calibrating(progress: 0, guidance: .startingCamera)
    }

    /// Advances an active attempt, checking its deadline before accepting a reference.
    ///
    /// Args:
    ///   progress: Current measured pose-collection fraction, not a completion signal.
    ///   guidance: Most recent capture or pose requirement, retained if time expires.
    ///   hasReference: Whether the camera policy actually established a valid reference.
    ///   now: Current monotonic uptime; the owner must tick even when frames are missing.
    mutating func update(progress: Double, guidance: LookToSpeakCalibrationGuidance,
                         hasReference: Bool, now: TimeInterval) {
        guard isRunning else { return }
        guard now.isFinite, let deadline, let startedAt, now >= startedAt else {
            fail(.analysisUnavailable)
            return
        }
        guard now < deadline else {
            fail(.timedOut(guidance))
            return
        }
        if hasReference {
            finish(with: .calibrated)
            return
        }
        guard progress.isFinite else {
            fail(.analysisUnavailable)
            return
        }
        state = .calibrating(progress: min(1, max(0, progress)), guidance: guidance)
    }

    /// Records a refusal or failure and releases every active timing boundary.
    ///
    /// Args:
    ///   reason: Semantic recovery information from the resource owner.
    mutating func fail(_ reason: LookToSpeakCalibrationFailure) {
        finish(with: .failed(reason))
    }

    /// Cancels only a running attempt, preserving any already completed result.
    mutating func cancel() {
        guard isRunning else { return }
        finish(with: .cancelled)
    }

    /// Records a separately owned automatic calibration without overriding a manual run.
    mutating func recordAutomaticCalibration() {
        guard !isRunning else { return }
        finish(with: .calibrated)
    }

    /// Clears the result only when its reference is explicitly invalidated.
    mutating func reset() {
        finish(with: .notCalibrated)
    }

    /// Commits a terminal result without retaining an obsolete request deadline.
    ///
    /// Args:
    ///   result: Retained result, cancellation, or explicitly reset initial state.
    private mutating func finish(with result: LookToSpeakCalibrationState) {
        state = result
        startedAt = nil
        deadline = nil
    }
}
