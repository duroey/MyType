import Foundation

/// Keeps automatic and manual ambient calibration on the same audio duration.
enum NoiseFloorCalibrationConfiguration {
    static let duration: TimeInterval = 1.5
    static let frameDuration = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    static let requiredFrames = Int(ceil(duration / frameDuration))
    static let audioInterruptionDelay: TimeInterval = 1
    static let displayStep: TimeInterval = 0.5

    /// Converts missing audio frames to a bounded half-second countdown.
    ///
    /// Args:
    ///   frameCount: Remaining complete audio frames, not frames already collected.
    /// Returns:
    ///   Rounded-up remaining audio duration, never zero before the final valid frame.
    static func remainingSeconds(frameCount: Int) -> TimeInterval {
        let remainingFrames = min(requiredFrames, max(0, frameCount))
        return min(duration, ceil(Double(remainingFrames) * frameDuration / displayStep) * displayStep)
    }

    /// Formats fractional calibration time consistently across both interface languages.
    ///
    /// Args:
    ///   seconds: Remaining or requested duration, without a translated unit.
    /// Returns:
    ///   Compact nonnegative seconds such as 1.5, 1 or 0.5; invalid input renders zero.
    static func formattedSeconds(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0" }
        return String(format: seconds.rounded() == seconds ? "%.0f" : "%.1f",
                      locale: Locale(identifier: "en_US_POSIX"), seconds)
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
