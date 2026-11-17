import Foundation

/// Keeps automatic and manual ambient calibration on the same audio duration.
enum NoiseFloorCalibrationConfiguration {
    static let duration: TimeInterval = 2
    static let frameDuration = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    static let requiredFrames = Int(ceil(duration / frameDuration))
    static let audioInterruptionDelay: TimeInterval = 1

    /// Converts missing audio frames to the remaining whole-second display.
    ///
    /// Args:
    ///   frameCount: Remaining complete audio frames, not frames already collected.
    /// Returns:
    ///   The rounded-up remaining audio duration, bounded by the calibration window.
    static func remainingSeconds(frameCount: Int) -> Int {
        let remainingFrames = min(requiredFrames, max(0, frameCount))
        return Int(ceil(Double(remainingFrames) * frameDuration))
    }
}

/// Explains why ambient sampling is waiting without showing a frozen countdown.
enum NoiseFloorCalibrationPauseReason: Equatable, Sendable {
    case speech
    case audioUnavailable

    /// Renders the current reason using the selected interface language.
    ///
    /// Args:
    ///   english: Whether the current interface language is English.
    /// Returns:
    ///   Guidance for resuming ambient calibration without treating speech as noise.
    func message(english: Bool) -> String {
        switch self {
        case .speech:
            return english ? "Speech detected. Stay quiet to finish calibration."
                : "检测到说话，请保持安静以完成校准"
        case .audioUnavailable:
            return english ? "Waiting for microphone audio. Calibration will resume when audio arrives."
                : "正在等待麦克风音频，收到后继续校准"
        }
    }
}
