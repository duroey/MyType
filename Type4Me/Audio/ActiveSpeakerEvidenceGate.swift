import Foundation

/// Frame-level audiovisual predictions from one synchronized, fixed-size model window.
struct ActiveSpeakerPrediction: Equatable, Sendable {
    static let frameCount = 25
    static let frameInterval: TimeInterval = 0.04

    let windowStartedAt: TimeInterval
    let avSpeaking: [Float]
    let visualSpeaking: [Float]
    let analyzedAt: TimeInterval
    let sourceEpoch: Int
}

/// Admits speech only when the same recent frames support audio and visible speaking.
struct ActiveSpeakerEvidenceGate: Sendable {
    /// Engineering starting values; live false accepts and rejects require validation.
    struct Configuration: Equatable, Sendable {
        static let predictionFrameCount = ActiveSpeakerPrediction.frameCount
        static let videoFrameInterval = ActiveSpeakerPrediction.frameInterval

        var avSpeakingThreshold: Float = 0.8
        var visualSpeakingThreshold: Float = 0.6
        // The model needs roughly one second of audiovisual context. Retain a
        // short command spoken near the start of that first completed window;
        // its original positive-frame time still limits the evidence lifetime.
        var recentFrameCount = ActiveSpeakerPrediction.frameCount
        var minimumPositiveFrames = 3
        var maximumPredictionAge: TimeInterval = 0.45
        var maximumPositiveAge: TimeInterval = 1.2

        /// Rejects settings that disable either modality or unbound evidence retention.
        var isValid: Bool {
            avSpeakingThreshold.isFinite && avSpeakingThreshold > 0 && avSpeakingThreshold <= 1
                && visualSpeakingThreshold.isFinite && visualSpeakingThreshold > 0
                && visualSpeakingThreshold <= 1
                && (2...ActiveSpeakerPrediction.frameCount).contains(recentFrameCount)
                && (2...recentFrameCount).contains(minimumPositiveFrames)
                && maximumPredictionAge.isFinite && maximumPredictionAge > 0
                && maximumPositiveAge.isFinite && maximumPositiveAge > 0
        }
    }

    private let configuration: Configuration
    private var acceptedSourceEpoch: Int?
    private var latestWindowStartedAt: TimeInterval?
    private var latestWindowEndedAt: TimeInterval?
    private var latestAnalyzedAt: TimeInterval?
    private var notBefore: TimeInterval = 0
    private var resetBoundaryIsValid = true
    private var authorized = false
    private var speechStartedAt: TimeInterval?
    private(set) var latestSpeechAt: TimeInterval?
    private(set) var authorizationEpoch = 0

    /// Creates a dormant policy without opening devices, loading models, or storing media.
    ///
    /// Args:
    ///   configuration: Explicit probability, frame-count, and freshness limits.
    init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    /// Consumes one ordered model result whose modalities describe the same video frames.
    ///
    /// Args:
    ///   prediction: Model probabilities aligned to one camera/audio source epoch.
    ///   now: Current monotonic capture-clock time, never wall-clock time.
    mutating func consume(_ prediction: ActiveSpeakerPrediction, now: TimeInterval) {
        expire(now: now)
        guard configuration.isValid, resetBoundaryIsValid,
              prediction.sourceEpoch >= 0 else {
            revoke()
            return
        }
        if let acceptedSourceEpoch {
            guard prediction.sourceEpoch >= acceptedSourceEpoch else {
                revoke()
                return
            }
            if prediction.sourceEpoch > acceptedSourceEpoch {
                revoke(forceEpoch: true)
                latestWindowStartedAt = nil
                latestWindowEndedAt = nil
                latestAnalyzedAt = nil
            }
        }
        // A newer source remains authoritative even when its first model result
        // is malformed. An older source must not revive as a fallback afterward.
        acceptedSourceEpoch = prediction.sourceEpoch
        guard prediction.windowStartedAt.isFinite, prediction.windowStartedAt >= 0,
              prediction.analyzedAt.isFinite,
              prediction.avSpeaking.count == ActiveSpeakerPrediction.frameCount,
              prediction.visualSpeaking.count == ActiveSpeakerPrediction.frameCount,
              prediction.avSpeaking.allSatisfy(Self.isProbability),
              prediction.visualSpeaking.allSatisfy(Self.isProbability) else {
            revoke()
            return
        }
        let windowEndedAt = prediction.windowStartedAt
            + Double(ActiveSpeakerPrediction.frameCount - 1) * ActiveSpeakerPrediction.frameInterval
        guard windowEndedAt.isFinite,
              prediction.analyzedAt >= windowEndedAt,
              isFresh(prediction.analyzedAt, maximumAge: configuration.maximumPredictionAge, now: now),
              isFresh(windowEndedAt, maximumAge: configuration.maximumPredictionAge, now: now) else {
            revoke()
            return
        }

        guard latestWindowStartedAt.map({ prediction.windowStartedAt > $0 }) ?? true,
              latestAnalyzedAt.map({ prediction.analyzedAt > $0 }) ?? true else {
            // Preserve both watermarks: rejecting an old result must not make its
            // next replay look like a new observation after live evidence clears.
            revoke()
            return
        }
        latestWindowStartedAt = prediction.windowStartedAt
        latestWindowEndedAt = windowEndedAt
        latestAnalyzedAt = prediction.analyzedAt

        let firstRecentIndex = ActiveSpeakerPrediction.frameCount - configuration.recentFrameCount
        let jointPositiveTimes = (firstRecentIndex..<ActiveSpeakerPrediction.frameCount).compactMap {
            index -> TimeInterval? in
            let timestamp = prediction.windowStartedAt + Double(index) * ActiveSpeakerPrediction.frameInterval
            guard timestamp >= notBefore,
                  prediction.avSpeaking[index] >= configuration.avSpeakingThreshold,
                  prediction.visualSpeaking[index] >= configuration.visualSpeakingThreshold else { return nil }
            return timestamp
        }
        guard jointPositiveTimes.count >= configuration.minimumPositiveFrames,
              let firstPositiveAt = jointPositiveTimes.first,
              let lastPositiveAt = jointPositiveTimes.last,
              isFresh(lastPositiveAt, maximumAge: configuration.maximumPositiveAge, now: now) else {
            revoke()
            return
        }
        if !authorized {
            authorizationEpoch &+= 1
            speechStartedAt = firstPositiveAt
        }
        authorized = true
        // Overlapping windows may repeat a positive frame. Their later analysis
        // time is not new speaking evidence and cannot extend its actual lifetime.
        latestSpeechAt = max(latestSpeechAt ?? lastPositiveAt, lastPositiveAt)
    }

    /// Revokes a stale interval even when the model stops producing callbacks.
    ///
    /// Args:
    ///   now: Current time on the same monotonic clock as model-window timestamps.
    mutating func expire(now: TimeInterval) {
        guard isAuthorized(now: now) else {
            revoke()
            return
        }
    }

    /// Starts a new utterance without reusing positives from its context-only frames.
    ///
    /// Args:
    ///   notBefore: Earliest permissible speaking-frame time in the next utterance.
    mutating func reset(notBefore: TimeInterval) {
        revoke(forceEpoch: true)
        guard notBefore.isFinite, notBefore >= 0 else {
            resetBoundaryIsValid = false
            return
        }
        resetBoundaryIsValid = true
        self.notBefore = max(self.notBefore, notBefore)
        // Keep the source and prediction watermarks across warm resets. Context
        // may overlap the boundary, but no prior result may become fresh again.
    }

    /// Checks current authorization without renewing evidence or changing its epoch.
    ///
    /// Args:
    ///   now: Current monotonic time shared by video and audio capture.
    /// Returns:
    ///   True only for fresh, validated joint visual/audio speaking evidence.
    func isAuthorized(now: TimeInterval) -> Bool {
        guard configuration.isValid, resetBoundaryIsValid, authorized,
              let speechStartedAt, speechStartedAt >= notBefore,
              let latestSpeechAt, let latestWindowEndedAt, let latestAnalyzedAt else { return false }
        return isFresh(latestSpeechAt, maximumAge: configuration.maximumPositiveAge, now: now)
            && isFresh(latestWindowEndedAt, maximumAge: configuration.maximumPredictionAge, now: now)
            && isFresh(latestAnalyzedAt, maximumAge: configuration.maximumPredictionAge, now: now)
    }

    /// Returns the original onset of the current confirmed interval for pre-roll trimming.
    ///
    /// Args:
    ///   now: Current monotonic time used to check evidence freshness.
    /// Returns:
    ///   A stable onset within the current utterance, or nil without authorization.
    func speechEvidenceStart(now: TimeInterval) -> TimeInterval? {
        isAuthorized(now: now) ? speechStartedAt : nil
    }

    /// Clears live evidence once, while retaining replay protection and reset boundaries.
    ///
    /// Args:
    ///   forceEpoch: Whether an explicit reset or source change must mark a new interval.
    private mutating func revoke(forceEpoch: Bool = false) {
        if authorized || speechStartedAt != nil || latestSpeechAt != nil || forceEpoch {
            authorizationEpoch &+= 1
        }
        authorized = false
        speechStartedAt = nil
        latestSpeechAt = nil
    }

    /// Validates a probability without clamping invalid model output into acceptance.
    ///
    /// Args:
    ///   value: Untrusted model output for one modality and video frame.
    /// Returns:
    ///   Whether the output is finite and belongs to the probability range.
    private static func isProbability(_ value: Float) -> Bool {
        value.isFinite && (0...1).contains(value)
    }

    /// Rejects old, future, nonfinite, or negative times on the capture clock.
    ///
    /// Args:
    ///   timestamp: Actual frame or completed-analysis timestamp.
    ///   maximumAge: Explicit evidence lifetime.
    ///   now: Current monotonic time.
    /// Returns:
    ///   Whether the evidence is past and remains within its allowed lifetime.
    private func isFresh(_ timestamp: TimeInterval, maximumAge: TimeInterval, now: TimeInterval) -> Bool {
        timestamp.isFinite && timestamp >= 0 && now.isFinite && now >= timestamp
            && now - timestamp <= maximumAge
    }
}
