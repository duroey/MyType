import Foundation

/// Camera-only guidance retained as semantic values for live language changes.
enum LookToSpeakCalibrationGuidance: Equatable, Sendable {
    case startingCamera
    case holdStill
    case oneFace
    case betterLighting

    /// Renders the next useful action without requiring audio or exact eye tracking.
    ///
    /// Args:
    ///   english: Whether the current settings surface uses English.
    /// Returns:
    ///   Localized guidance for the current calibration stage.
    func help(english: Bool) -> String {
        switch self {
        case .startingCamera:
            return english ? "Starting the camera. Please wait." : "正在启动摄像头，请稍候。"
        case .holdStill:
            return english ? "Face the screen and hold still briefly. You do not need to speak."
                : "请正对屏幕并保持片刻，无需说话。"
        case .oneFace:
            return english ? "Keep exactly one face clearly visible." : "请让画面中只有一张清晰人脸。"
        case .betterLighting:
            return english ? "Improve the lighting so your face and eyes are clearly visible."
                : "请改善面部光线，让面部和双眼清晰可见。"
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
            return english ? "Allow MyType to access the camera in System Settings, then retry."
                : "请在系统设置中允许 MyType 访问摄像头，再重试。"
        case .cameraUnavailable:
            return english ? "Check the camera connection, then retry." : "请检查摄像头连接后重试。"
        case .recordingInProgress:
            return english ? "Finish the current recording or speech processing, then retry calibration."
                : "请先结束当前录音或语音处理，再重试校准。"
        case .analysisUnavailable:
            return english ? "The camera image could not be analyzed. Retry calibration."
                : "暂时无法分析画面，请重试校准。"
        case .identityModelUnavailable:
            return english ? "The local face recognition model is unavailable. Restart MyType and retry."
                : "本机面部识别模型暂不可用，请重启 MyType 后重试。"
        case .identityStorageUnavailable:
            return english ? "Face memory could not be saved or removed. Unlock this Mac and retry; the previous saved template is retained if replacement fails."
                : "无法保存或删除面部记忆。请解锁本机后重试；替换失败时保留原记录。"
        case .timedOut(let guidance):
            switch guidance {
            case .startingCamera:
                return english ? "Calibration timed out before camera images arrived. Check the camera, then retry."
                    : "校准超时，摄像头未能及时提供画面。请检查摄像头后重试。"
            case .holdStill:
                return english ? "Calibration timed out without a stable forward-facing pose. Face the screen and hold still, then retry."
                    : "校准超时，未能采集到稳定的正对朝向。请正对屏幕保持片刻后重试。"
            case .oneFace:
                return english ? "Calibration timed out without one clear face. Keep exactly one face visible, then retry."
                    : "校准超时，未能采集到单人清晰画面。请让画面中只有一张清晰人脸后重试。"
            case .betterLighting:
                return english ? "Calibration timed out while face direction could not be determined. Adjust the lighting or camera position, then retry."
                    : "校准超时，暂时无法清楚判断面部朝向。请调整光线或摄像头位置后重试。"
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
        case .notCalibrated: return english ? "Ready to calibrate your face" : "等待校准你的面部"
        case .calibrating: return english ? "Calibrating and remembering you" : "正在校准并记住你"
        case .calibrated: return english ? "Direction calibrated" : "朝向已校准"
        case .failed: return english ? "Face calibration failed" : "面部校准失败"
        case .cancelled: return english ? "Face calibration cancelled" : "面部校准已取消"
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
            return english ? "Choose Calibrate and Remember Me. Keep only your face in view; no speech is needed."
                : "点击“校准并记住我”，录入时让画面中只有你一人，无需说话。"
        case .calibrating(_, let guidance): return guidance.help(english: english)
        case .calibrated:
            return english ? "Your forward-facing direction is ready. Saved face memory stays on this Mac across restarts."
                : "正对方向已就绪。已保存的面部记忆保留在本机，重启后仍有效。"
        case .failed(let failure): return failure.help(english: english)
        case .cancelled:
            return english ? "Calibration was cancelled. Any previously saved face memory is retained."
                : "校准已取消，原先保存的面部记忆会保留。"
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
        case .notCalibrated, .cancelled: return english ? "Calibrate and Remember Me" : "校准并记住我"
        case .calibrating: return english ? "Calibrating…" : "校准中…"
        case .calibrated: return english ? "Recalibrate and Replace Face" : "重新校准并录入面部"
        case .failed: return english ? "Retry Calibration" : "重试校准"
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
