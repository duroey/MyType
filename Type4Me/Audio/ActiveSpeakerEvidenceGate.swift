import Foundation

/// Explicit tensor contracts for responsive inference and the original offline reference.
enum ActiveSpeakerWindow: Int, Sendable {
    case responsive = 10
    case reference = 25

    static let audioFrameLength = 400
    static let audioFrameStep = 160
    static let audioFramesPerVideoFrame = 4

    var audioFrameCount: Int { rawValue * Self.audioFramesPerVideoFrame }
    var sampleCount: Int { (audioFrameCount - 1) * Self.audioFrameStep + Self.audioFrameLength }
}

/// Frame-level audiovisual predictions from one synchronized, fixed-size model window.
struct ActiveSpeakerPrediction: Equatable, Sendable {
    static let maximumFrameCount = ActiveSpeakerWindow.reference.rawValue
    static let frameInterval: TimeInterval = 0.04

    let windowStartedAt: TimeInterval
    let avSpeaking: [Float]
    let visualSpeaking: [Float]
    let analyzedAt: TimeInterval
    let sourceEpoch: Int
    let window: ActiveSpeakerWindow
    let captureFrameInterval: TimeInterval

    /// Creates explicitly shaped evidence without inferring a valid shape from arbitrary arrays.
    ///
    /// Args:
    ///   windowStartedAt: Capture uptime of the first video frame.
    ///   avSpeaking: Audio-visual probabilities, one per video frame.
    ///   visualSpeaking: Visual-only probabilities for the same frames.
    ///   analyzedAt: Actual model completion uptime.
    ///   sourceEpoch: Camera and audio ownership generation.
    ///   window: Tensor contract; the original offline reference remains the default.
    ///   captureFrameInterval: Model cadence mapped to uptime by the window's single clock snapshot.
    init(
        windowStartedAt: TimeInterval, avSpeaking: [Float], visualSpeaking: [Float],
        analyzedAt: TimeInterval, sourceEpoch: Int, window: ActiveSpeakerWindow = .reference,
        captureFrameInterval: TimeInterval = Self.frameInterval
    ) {
        self.windowStartedAt = windowStartedAt
        self.avSpeaking = avSpeaking
        self.visualSpeaking = visualSpeaking
        self.analyzedAt = analyzedAt
        self.sourceEpoch = sourceEpoch
        self.window = window
        self.captureFrameInterval = captureFrameInterval
    }
}

/// Admits speech only when the same recent frames support audio and visible speaking.
struct ActiveSpeakerEvidenceGate: Sendable {
    /// Engineering starting values; live false accepts and rejects require validation.
    struct Configuration: Equatable, Sendable {
        static let predictionFrameCount = ActiveSpeakerPrediction.maximumFrameCount
        static let videoFrameInterval = ActiveSpeakerPrediction.frameInterval

        var avSpeakingThreshold: Float = 0.8
        var visualSpeakingThreshold: Float = 0.6
        // Retain a short command near the beginning of either supported window;
        // its original frame time still limits the evidence lifetime.
        var recentFrameCount = ActiveSpeakerPrediction.maximumFrameCount
        var minimumPositiveFrames = 3
        var maximumPredictionAge: TimeInterval = 0.45
        var maximumPositiveAge: TimeInterval = 1.2

        /// Rejects settings that disable either modality or unbound evidence retention.
        var isValid: Bool {
            avSpeakingThreshold.isFinite && avSpeakingThreshold > 0 && avSpeakingThreshold <= 1
                && visualSpeakingThreshold.isFinite && visualSpeakingThreshold > 0
                && visualSpeakingThreshold <= 1
                && (2...ActiveSpeakerPrediction.maximumFrameCount).contains(recentFrameCount)
                && (2...recentFrameCount).contains(minimumPositiveFrames)
                && maximumPredictionAge.isFinite && maximumPredictionAge > 0
                && maximumPositiveAge.isFinite && maximumPositiveAge > 0
        }
    }

    private let configuration: Configuration
    private let expectedWindow: ActiveSpeakerWindow
    private var acceptedSourceEpoch: Int?
    private var latestWindowStartedAt: TimeInterval?
    private var latestWindowEndedAt: TimeInterval?
    private var latestAnalyzedAt: TimeInterval?
    private var latestPositiveRuns: [[TimeInterval]] = []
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
    ///   expectedWindow: One tensor contract bound to this gate's entire lifetime.
    init(configuration: Configuration = .init(), expectedWindow: ActiveSpeakerWindow = .reference) {
        self.configuration = configuration
        self.expectedWindow = expectedWindow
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
        guard prediction.window == expectedWindow,
              prediction.windowStartedAt.isFinite, prediction.windowStartedAt >= 0,
              prediction.captureFrameInterval.isFinite, prediction.captureFrameInterval > 0,
              prediction.analyzedAt.isFinite,
              prediction.avSpeaking.count == prediction.window.rawValue,
              prediction.visualSpeaking.count == prediction.window.rawValue,
              prediction.avSpeaking.allSatisfy(Self.isProbability),
              prediction.visualSpeaking.allSatisfy(Self.isProbability) else {
            revoke()
            return
        }
        let windowEndedAt = prediction.windowStartedAt
            + Double(prediction.window.rawValue - 1) * prediction.captureFrameInterval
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

        let firstRecentIndex = max(0, prediction.window.rawValue - configuration.recentFrameCount)
        let positiveRuns = (firstRecentIndex..<prediction.window.rawValue).split { index in
            let timestamp = prediction.windowStartedAt + Double(index) * prediction.captureFrameInterval
            return timestamp < notBefore
                || prediction.avSpeaking[index] < configuration.avSpeakingThreshold
                || prediction.visualSpeaking[index] < configuration.visualSpeakingThreshold
        }.map { indices in
            indices.map { prediction.windowStartedAt + Double($0) * prediction.captureFrameInterval }
        }
        guard positiveRuns.joined().count >= configuration.minimumPositiveFrames,
              let firstPositiveAt = positiveRuns.first?.first,
              let lastPositiveAt = positiveRuns.last?.last,
              isFresh(lastPositiveAt, maximumAge: configuration.maximumPositiveAge, now: now) else {
            revoke()
            return
        }
        latestPositiveRuns = positiveRuns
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

    /// Finds a speaking quorum inside the latest window and the caller's attention interval.
    ///
    /// Args:
    ///   now: Current monotonic time used to validate the existing prediction's freshness.
    ///   boundary: Inclusive measured attention or utterance boundary; it cannot lower a reset boundary.
    /// Returns:
    ///   The earliest qualifying frame when this one validated window still has enough joint positives.
    ///   A failed query neither changes authorization nor combines frames from overlapping windows.
    func speechEvidenceStart(now: TimeInterval, notBefore boundary: TimeInterval) -> TimeInterval? {
        speechEvidenceInterval(now: now, notBefore: boundary)?.lowerBound
    }

    /// Requires one window's speaking quorum to fit inside both visual time boundaries.
    ///
    /// Args:
    ///   now: Shared monotonic query time used to reject stale model results.
    ///   boundary: Inclusive focus, attention, reset and lip-matching lower boundary.
    ///   end: Inclusive last allowed frame time, or nil for a model-only query.
    /// Returns:
    ///   The first and last qualifying frame timestamps, or nil without the original quorum.
    func speechEvidenceInterval(now: TimeInterval, notBefore boundary: TimeInterval,
                                notAfter end: TimeInterval? = nil) -> ClosedRange<TimeInterval>? {
        guard boundary.isFinite, boundary >= 0, boundary <= now,
              isAuthorized(now: now) else { return nil }
        if let end {
            guard end.isFinite, end >= boundary, end <= now else { return nil }
        }
        let lowerBound = max(notBefore, boundary)
        let qualifyingTimes = latestPositiveRuns.joined().filter { timestamp in
            timestamp >= lowerBound && (end.map { timestamp <= $0 } ?? true)
        }
        guard qualifyingTimes.count >= configuration.minimumPositiveFrames,
              let first = qualifyingTimes.first, let last = qualifyingTimes.last else { return nil }
        return first...last
    }

    /// Matches one continuous run of positive model frames to the measured lip movement.
    ///
    /// Args:
    ///   now: Shared monotonic query time.
    ///   boundary: Hard focus, attention and source-reset lower boundary.
    ///   mouthInterval: Raw lip interval already clipped to the hard boundary.
    ///   registrationTolerance: Small allowance for different camera/model sampling grids.
    ///   supportNotBefore: Owner/attention boundary when a verified click permits a run to straddle its PCM start.
    /// Returns:
    ///   Eligible timestamps from a single continuous run that met the speaking quorum.
    func speechEvidenceFrameTimes(
        now: TimeInterval, notBefore boundary: TimeInterval,
        mouthInterval: ClosedRange<TimeInterval>, registrationTolerance: TimeInterval,
        supportNotBefore: TimeInterval? = nil
    ) -> [TimeInterval]? {
        guard boundary.isFinite, boundary >= 0, boundary <= now, isAuthorized(now: now),
              mouthInterval.lowerBound.isFinite, mouthInterval.upperBound.isFinite,
              mouthInterval.lowerBound >= boundary, mouthInterval.upperBound <= now,
              registrationTolerance.isFinite, registrationTolerance >= 0 else { return nil }
        let support = supportNotBefore ?? boundary
        guard support.isFinite, support >= 0, support <= boundary else { return nil }
        let start = max(boundary, mouthInterval.lowerBound - registrationTolerance)
        let end = min(now, mouthInterval.upperBound + registrationTolerance)
        for run in latestPositiveRuns.reversed() {
            let supported = run.drop(while: { $0 < support })
            guard supported.count >= configuration.minimumPositiveFrames else { continue }
            // A continuous utterance can straddle the click prefix. Earlier frames can
            // confirm the same run, but only eligible frames can match lips or select PCM.
            let eligible = supported.drop(while: { $0 < boundary })
            if eligible.contains(where: (start...end).contains) {
                return Array(eligible)
            }
        }
        return nil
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
        latestPositiveRuns.removeAll(keepingCapacity: true)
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
