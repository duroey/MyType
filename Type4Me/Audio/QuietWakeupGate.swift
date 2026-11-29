import Foundation

enum FocusAcousticMode: String, CaseIterable, Sendable {
    case noisy, quiet
    static let storageKey = "tf_focusAcousticMode"

    /// Resolves a persisted mode, preserving the legacy algorithm by default.
    static func resolve(_ raw: String?) -> Self { Self(rawValue: raw ?? "") ?? .noisy }

    /// Returns the label for the current UI language without persisting translated text.
    func label(english: Bool) -> String {
        switch self {
        case .noisy: return english ? "Noisy Mode" : "嘈杂模式"
        case .quiet: return english ? "Quiet Mode" : "安静模式"
        }
    }
}

/// Shared tuning for the verified quiet-room prototype, in 20 ms audio frames.
enum QuietWakeupConfiguration {
    static let calibrationFrames = NoiseFloorCalibrationConfiguration.requiredFrames
    static let minimumThreshold: Float = 50
    static let noiseMultiplier: Float = 2.5
    static let noiseMargin: Float = 20
    static let windowFrames = 5
    static let onsetFrames = 6
    static let releaseRatio: Float = 0.6
}

struct QuietWakeupGate: Sendable {
    private struct CalibrationSample: Sendable {
        let rms: Float
        let startedAt: TimeInterval?
    }

    private var calibration: [CalibrationSample] = []
    private var window: [Float] = []
    private var consecutive = 0
    private var thresholdWasAutomaticallyCalibrated = false
    private(set) var threshold: Float?
    var calibrationRemaining: Int {
        threshold == nil ? max(0, QuietWakeupConfiguration.calibrationFrames - calibration.count) : 0
    }

    /// Creates a gate with an optional threshold supplied by the shared calibration button.
    ///
    /// Args:
    ///   calibratedThreshold: Valid quiet threshold, or nil to collect startup samples.
    init(calibratedThreshold: Float? = nil) {
        if let value = calibratedThreshold, value.isFinite, value > 0 { threshold = value }
    }

    /// Calculates the quiet algorithm's threshold from ambient frame statistics.
    ///
    /// Args:
    ///   samples: PCM16 RMS values collected by either calibration entry point.
    /// Returns:
    ///   The quiet threshold, or nil when there are no valid samples.
    static func calibratedThreshold(samples: [Float]) -> Float? {
        let sorted = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { return nil }
        let p95 = sorted[Int(Double(sorted.count) * 0.95)]
        return max(QuietWakeupConfiguration.minimumThreshold,
                   p95 * QuietWakeupConfiguration.noiseMultiplier, p95 + QuietWakeupConfiguration.noiseMargin)
    }

    /// Feeds one frame, calibrating once and subsequently detecting an onset.
    ///
    /// Args:
    ///   rms: Finite, nonnegative PCM16-scale RMS for a 20 ms frame.
    ///   startedAt: Optional capture uptime, retained only for correcting late speech evidence.
    /// Returns:
    ///   True after enough consecutive raw and smoothed frames cross the fixed threshold.
    mutating func consume(_ rms: Float, startedAt: TimeInterval? = nil) -> Bool {
        guard rms.isFinite, rms >= 0 else { return false }
        guard let threshold else {
            let timestamp = startedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            calibration.append(CalibrationSample(rms: rms, startedAt: timestamp))
            if calibration.count == QuietWakeupConfiguration.calibrationFrames {
                self.threshold = Self.calibratedThreshold(samples: calibration.map(\.rms))
                thresholdWasAutomaticallyCalibrated = self.threshold != nil
            }
            return false
        }
        window.append(rms)
        if window.count > QuietWakeupConfiguration.windowFrames { window.removeFirst() }
        let average = window.reduce(0, +) / Float(window.count)
        consecutive = rms >= threshold && average >= threshold ? consecutive + 1 : 0
        return consecutive >= QuietWakeupConfiguration.onsetFrames
    }

    /// Removes confirmed speech from ambient samples, including a just-finished calibration.
    ///
    /// Args:
    ///   startedAt: First sample of the confirmed speech interval, on the capture clock.
    ///   endedAt: Last confirmed interval boundary; an in-progress utterance may use current uptime.
    /// Returns:
    ///   Whether ambient samples were removed. An explicit calibration threshold is preserved.
    @discardableResult
    mutating func excludeSpeech(startedAt: TimeInterval, endedAt: TimeInterval) -> Bool {
        guard startedAt.isFinite, endedAt.isFinite, startedAt >= 0, endedAt >= startedAt else { return false }
        let previousCount = calibration.count
        let frameSeconds = Double(AudioCaptureEngine.frameDurationMs) / 1_000
        calibration.removeAll { sample in
            guard let timestamp = sample.startedAt else { return false }
            return timestamp <= endedAt && timestamp + frameSeconds > startedAt
        }
        guard calibration.count != previousCount else { return false }
        if thresholdWasAutomaticallyCalibrated {
            threshold = nil
            thresholdWasAutomaticallyCalibrated = false
        }
        rearm()
        return true
    }

    /// Clears onset history between utterances without repeating calibration.
    mutating func rearm() { window.removeAll(keepingCapacity: true); consecutive = 0 }
}

struct QuietWakeupEndGate: Sendable {
    let threshold: Float
    let silenceSeconds: Double
    private var window: [Float] = []
    private var quietFrames = 0

    /// Freezes the lower release threshold for this recording session.
    ///
    /// Args:
    ///   onsetThreshold: Calibrated threshold that actually triggered this session.
    ///   silenceSeconds: Shared auto-submit delay, frozen for this session.
    init(onsetThreshold: Float, silenceSeconds: Double = FocusAutoStopSilenceSetting.read()) {
        threshold = onsetThreshold * QuietWakeupConfiguration.releaseRatio
        self.silenceSeconds = FocusAutoStopSilenceSetting.normalized(silenceSeconds)
    }

    /// Checks sustained silence using the same smoothing as the prototype.
    ///
    /// Args:
    ///   rms: RMS of one complete 20 ms frame.
    /// Returns:
    ///   True after the shared delay of smoothed audio below the release threshold.
    mutating func consume(_ rms: Float) -> Bool {
        guard rms.isFinite, rms >= 0 else { quietFrames = 0; return false }
        window.append(rms)
        if window.count > QuietWakeupConfiguration.windowFrames { window.removeFirst() }
        let average = window.reduce(0, +) / Float(window.count)
        // A new syllable can cross the release threshold before the five-frame average catches up.
        quietFrames = rms < threshold && average < threshold ? quietFrames + 1 : 0
        return Double(quietFrames) * Double(AudioCaptureEngine.frameDurationMs) / 1000 >= silenceSeconds
    }
}
