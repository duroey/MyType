import Foundation

/// Pose and mouth measurements from one frame; no image or identity is retained.
struct LookToSpeakObservation: Equatable, Sendable {
    let timestamp: TimeInterval
    let faceCount: Int
    var confidence: Double = 0
    var faceHeight: Double = 0
    var faceCenterX: Double?
    var faceCenterY: Double?
    var yaw: Double?
    var pitch: Double?
    var eyeX: Double?
    var eyeY: Double?
    var mouth: Double?
    var sourceEpoch = 0
}

/// Original lip-motion timestamps from one bounded burst and camera track.
struct LookToSpeakMouthEvidence: Equatable, Sendable {
    let startedAt: TimeInterval
    let endedAt: TimeInterval
    let burstEpoch: Int
    let sourceEpoch: Int

    /// Aligns camera samples to model frames without using the longer audio lead-in.
    ///
    /// Args:
    ///   now: Shared monotonic query time; future intervals never authorize recording.
    ///   boundary: Earliest allowed focus, attention and source-reset timestamp.
    ///   tolerance: Small camera/model sampling registration allowance.
    /// Returns:
    ///   The bounded matching interval, or nil for invalid or disjoint evidence.
    func matchingInterval(now: TimeInterval, notBefore boundary: TimeInterval,
                          tolerance: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard now.isFinite, boundary.isFinite, boundary >= 0, boundary <= now,
              startedAt.isFinite, startedAt >= 0, endedAt.isFinite,
              endedAt >= startedAt, endedAt <= now,
              tolerance.isFinite, tolerance >= 0, burstEpoch >= 0, sourceEpoch >= 0 else { return nil }
        let start = max(boundary, startedAt - tolerance)
        let end = min(now, endedAt + tolerance)
        return start <= end ? start...end : nil
    }
}

/// Pure visual admission policy independent of the microphone and ASR lifecycle.
struct LookToSpeakGate: Sendable {
    private struct Reference: Sendable {
        let yaw: Double
        let pitch: Double
        let eyeX: Double?
        let eyeY: Double?
    }

    private struct MouthReading: Sendable {
        let timestamp: TimeInterval
        let openness: Double
    }

    private let configuration: LookToSpeakSettings.Configuration
    private var reference: Reference?
    private var calibrationReadings: [LookToSpeakObservation] = []
    private var calibrationStartedAt: TimeInterval?
    private var sessionStartedAt: TimeInterval?
    private var lastObservationAt: TimeInterval?
    private var attentionSince: TimeInterval?
    private var mouthReadings: [MouthReading] = []
    private var lastMouthMotionAt: TimeInterval?
    private var mouthBurstStartedAt: TimeInterval?
    private var latestMouthEvidence: LookToSpeakMouthEvidence?
    private var mouthBurstEpoch = 0
    private var sourceEpoch: Int?
    private var active = false
    private var attentionAuthorized = false
    private(set) var state: LookToSpeakState = .disabled
    private(set) var authorizationEpoch = 0

    var hasReference: Bool { reference != nil }

    /// Reports progress from actual stable samples and their capture-time span.
    var calibrationProgress: Double {
        if hasReference { return 1 }
        guard let first = calibrationReadings.first, let last = calibrationReadings.last,
              configuration.isValid else { return 0 }
        let samples = Double(calibrationReadings.count) / Double(configuration.calibrationMinimumSamples)
        let duration = max(0, last.timestamp - first.timestamp) / configuration.calibrationDuration
        return min(1, samples, duration)
    }

    /// Creates an audio-independent policy with explicit timing and pose settings.
    ///
    /// Args:
    ///   configuration: Named settings; invalid values keep the policy closed.
    ///   authorizationEpoch: Previous epoch retained when advanced settings reload.
    init(configuration: LookToSpeakSettings.Configuration = .init(), authorizationEpoch: Int = 0) {
        self.configuration = configuration
        self.authorizationEpoch = authorizationEpoch
    }

    /// Starts fresh evidence collection while preserving the same camera's reference.
    ///
    /// Args:
    ///   now: Monotonic process uptime at the start of this waiting period.
    mutating func start(now: TimeInterval) {
        clearTransient(incrementEpoch: true)
        active = true
        calibrationStartedAt = now
        sessionStartedAt = now
        state = reference == nil ? .calibrating : .waitingForAttention
    }

    /// Re-arms speech admission without restarting a healthy visual stream.
    ///
    /// Args:
    ///   now: Monotonic capture-release time; old visual evidence is never renewed.
    mutating func prepareForNextUtterance(now: TimeInterval) {
        guard active else { return }
        expire(now: now)
        clearMouth()
        authorizationEpoch &+= 1
    }

    /// Releases live authorization; the pose reference can survive an active utterance.
    ///
    /// Args:
    ///   clearReference: Whether explicit opt-out also erases the in-memory reference.
    mutating func stop(clearReference: Bool = false) {
        clearTransient(incrementEpoch: active)
        active = false
        if clearReference { reference = nil }
        state = .disabled
    }

    /// Clears a pose reference after explicit recalibration or a camera change.
    ///
    /// Args:
    ///   now: Monotonic process uptime at the new calibration boundary.
    mutating func recalibrate(now: TimeInterval) {
        reference = nil
        clearTransient(incrementEpoch: attentionAuthorized)
        calibrationStartedAt = now
        sessionStartedAt = now
        state = active ? .calibrating : .disabled
    }

    /// Revokes authorization immediately when a sensor cannot provide valid evidence.
    ///
    /// Args:
    ///   unavailableState: Camera or analysis status presented by the resource owner.
    mutating func invalidate(_ unavailableState: LookToSpeakState = .analysisUnavailable) {
        clearTransient(incrementEpoch: attentionAuthorized)
        state = unavailableState
    }

    /// Consumes a distinct observation on the process uptime clock.
    ///
    /// Args:
    ///   observation: Transient visual measurements from a unique camera frame.
    ///   now: Current monotonic process uptime, never a wall-clock date.
    mutating func consume(_ observation: LookToSpeakObservation, now: TimeInterval) {
        guard active, configuration.isValid,
              observation.sourceEpoch >= 0,
              isFresh(observation.timestamp, maximumAge: configuration.visualMaximumAge, now: now) else {
            invalidate()
            return
        }
        guard lastObservationAt.map({ observation.timestamp > $0 }) ?? true else { return }
        if let lastObservationAt, observation.timestamp - lastObservationAt > configuration.visualMaximumAge {
            clearTransient(incrementEpoch: attentionAuthorized)
        }
        if let sourceEpoch, sourceEpoch != observation.sourceEpoch {
            revokeAttention()
            calibrationReadings.removeAll(keepingCapacity: true)
        }
        sourceEpoch = observation.sourceEpoch
        lastObservationAt = observation.timestamp
        guard observation.faceCount == 1 else {
            revokeAttention()
            calibrationReadings.removeAll(keepingCapacity: true)
            state = .waitingForFace
            return
        }
        guard usablePose(observation) else {
            revokeAttention()
            calibrationReadings.removeAll(keepingCapacity: true)
            state = .analysisUnavailable
            return
        }
        if reference == nil {
            updateCalibration(observation, now: now)
            guard reference != nil else { return }
        }
        guard let reference, facesReference(observation, reference: reference) else {
            revokeAttention()
            state = .waitingForAttention
            return
        }
        if attentionSince == nil { attentionSince = observation.timestamp }
        attentionAuthorized = observation.timestamp - (attentionSince ?? observation.timestamp)
            >= configuration.attentionHold
        state = attentionAuthorized ? .attentive : .waitingForAttention
        updateMouth(observation)
    }

    /// Expires live evidence even when the camera stops producing callbacks.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    mutating func expire(now: TimeInterval) {
        guard active else { return }
        if lastObservationAt == nil, let sessionStartedAt,
           isFresh(sessionStartedAt, maximumAge: configuration.visualMaximumAge, now: now) {
            return
        }
        guard configuration.isValid,
              let lastObservationAt,
              isFresh(lastObservationAt, maximumAge: configuration.visualMaximumAge, now: now) else {
            invalidate()
            return
        }
        if let lastMouthMotionAt,
           !isFresh(lastMouthMotionAt, maximumAge: configuration.mouthMotionMaximumAge, now: now) {
            mouthBurstStartedAt = nil
            self.lastMouthMotionAt = nil
        }
        if let latestMouthEvidence,
           !isFresh(latestMouthEvidence.endedAt, maximumAge: configuration.mouthEvidenceMaximumAge, now: now) {
            self.latestMouthEvidence = nil
        }
    }

    /// Checks continuous, fresh attention without requiring continued lip movement.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    /// Returns:
    ///   True only within the current fresh, stable attention interval.
    func isAttentive(now: TimeInterval) -> Bool {
        active && configuration.isValid && attentionAuthorized
            && lastObservationAt.map {
                isFresh($0, maximumAge: configuration.visualMaximumAge, now: now)
            } == true
    }

    /// Returns the measured beginning of the currently stable screen-attention interval.
    ///
    /// Args:
    ///   now: Current monotonic time used to reject expired or future visual evidence.
    /// Returns:
    ///   The first continuously matching pose, including the hold before readiness, or nil without
    ///   current attention. This interval is independent of lip movement and utterance rearming.
    func attentionIntervalStart(now: TimeInterval) -> TimeInterval? {
        isAttentive(now: now) ? attentionSince : nil
    }

    /// Requires recent lip changes only for admission of a new automatic utterance.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    /// Returns:
    ///   True when attention and recent measured lip changes agree.
    func allowsAutomaticStart(now: TimeInterval) -> Bool {
        speechEvidenceStart(now: now) != nil
    }

    /// Supplies a bounded visual onset for trimming the existing audio pre-roll.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    /// Returns:
    ///   This lip-motion burst's onset, including only the configured visual lead.
    ///   An old burst or an earlier episode of background audio cannot supply it.
    func speechEvidenceStart(now: TimeInterval) -> TimeInterval? {
        guard isAttentive(now: now), let lastMouthMotionAt, let mouthBurstStartedAt,
              isFresh(lastMouthMotionAt, maximumAge: configuration.mouthMotionMaximumAge, now: now) else {
            return nil
        }
        return max(mouthBurstStartedAt, attentionSince ?? mouthBurstStartedAt)
    }

    /// Retains captured lip motion for a delayed model result without extending its timestamps.
    ///
    /// Args:
    ///   now: Monotonic query time used to bound the original evidence lifetime.
    /// Returns:
    ///   The most recent same-track burst while attention remains current, or nil.
    func mouthEvidence(now: TimeInterval) -> LookToSpeakMouthEvidence? {
        guard isAttentive(now: now), let latestMouthEvidence,
              latestMouthEvidence.sourceEpoch == sourceEpoch,
              isFresh(latestMouthEvidence.endedAt,
                      maximumAge: configuration.mouthEvidenceMaximumAge, now: now),
              let attentionSince else { return nil }
        let start = max(latestMouthEvidence.startedAt, attentionSince)
        guard start <= latestMouthEvidence.endedAt else { return nil }
        return LookToSpeakMouthEvidence(
            startedAt: start, endedAt: latestMouthEvidence.endedAt,
            burstEpoch: latestMouthEvidence.burstEpoch, sourceEpoch: latestMouthEvidence.sourceEpoch
        )
    }

    /// Revokes lip evidence when the camera cannot provide a current speaker crop.
    mutating func clearSpeechEvidence() { clearMouth() }

    /// Checks a unique sufficiently large face with a measured finite head pose.
    private func usablePose(_ observation: LookToSpeakObservation) -> Bool {
        guard observation.confidence.isFinite, observation.faceHeight.isFinite,
              (configuration.confidenceFloor...1).contains(observation.confidence),
              (configuration.minimumFaceHeight...1).contains(observation.faceHeight),
              let yaw = observation.yaw, yaw.isFinite,
              let pitch = observation.pitch, pitch.isFinite else { return false }
        return [observation.eyeX, observation.eyeY].allSatisfy { $0?.isFinite ?? true }
    }

    /// Builds a neutral direction only from stable, approximately frontal frames.
    private mutating func updateCalibration(_ observation: LookToSpeakObservation, now: TimeInterval) {
        guard let yaw = observation.yaw, let pitch = observation.pitch,
              abs(yaw) <= configuration.calibrationFrontalYaw,
              abs(pitch) <= configuration.calibrationFrontalPitch else {
            calibrationReadings.removeAll(keepingCapacity: true)
            state = .calibrating
            return
        }
        if let first = calibrationReadings.first,
           abs(yaw - (first.yaw ?? yaw)) > configuration.calibrationPoseSpread
            || abs(pitch - (first.pitch ?? pitch)) > configuration.calibrationPoseSpread {
            calibrationReadings.removeAll(keepingCapacity: true)
        }
        calibrationReadings.append(observation)
        if calibrationReadings.count > LookToSpeakSettings.Configuration.maximumBufferedSamples {
            calibrationReadings.removeFirst()
        }
        guard let first = calibrationReadings.first,
              calibrationReadings.count >= configuration.calibrationMinimumSamples,
              observation.timestamp - first.timestamp >= configuration.calibrationDuration else {
            state = now - (calibrationStartedAt ?? now) > configuration.calibrationTimeout
                ? .analysisUnavailable : .calibrating
            return
        }
        reference = Reference(
            yaw: mean(calibrationReadings.compactMap(\.yaw)) ?? yaw,
            pitch: mean(calibrationReadings.compactMap(\.pitch)) ?? pitch,
            eyeX: mean(calibrationReadings.compactMap(\.eyeX)),
            eyeY: mean(calibrationReadings.compactMap(\.eyeY))
        )
        calibrationReadings.removeAll(keepingCapacity: true)
    }

    /// Applies available pupil information without inventing missing eye landmarks.
    private func facesReference(_ observation: LookToSpeakObservation, reference: Reference) -> Bool {
        guard let yaw = observation.yaw, let pitch = observation.pitch,
              abs(yaw - reference.yaw) <= configuration.yawTolerance,
              abs(pitch - reference.pitch) <= configuration.pitchTolerance else { return false }
        for (measured, baseline) in [(observation.eyeX, reference.eyeX), (observation.eyeY, reference.eyeY)] {
            if let measured, let baseline, abs(measured - baseline) > configuration.eyeTolerance { return false }
        }
        return true
    }

    /// Records actual changes; a stationary open mouth does not renew speech evidence.
    private mutating func updateMouth(_ observation: LookToSpeakObservation) {
        let timestamp = observation.timestamp
        if let lastMouthMotionAt, timestamp - lastMouthMotionAt > configuration.mouthMotionMaximumAge {
            mouthBurstStartedAt = nil
            self.lastMouthMotionAt = nil
        }
        mouthReadings.removeAll { timestamp - $0.timestamp > configuration.mouthWindow }
        guard let mouth = observation.mouth, mouth.isFinite, mouth >= 0 else {
            clearMouth()
            return
        }
        let previous = mouthReadings.last
        mouthReadings.append(MouthReading(timestamp: timestamp, openness: mouth))
        if mouthReadings.count > LookToSpeakSettings.Configuration.maximumBufferedSamples {
            mouthReadings.removeFirst()
        }
        guard let previous,
              abs(mouth - previous.openness) >= configuration.mouthFrameChangeFloor,
              let changedFrom = mouthReadings.dropLast().last(where: {
                  abs(mouth - $0.openness) >= configuration.mouthMotionMinimum
              }) else { return }
        if mouthBurstStartedAt == nil {
            mouthBurstEpoch &+= 1
            mouthBurstStartedAt = max(changedFrom.timestamp, timestamp - configuration.mouthOnsetMaximumLead)
        }
        lastMouthMotionAt = timestamp
        if let mouthBurstStartedAt, let sourceEpoch {
            latestMouthEvidence = LookToSpeakMouthEvidence(
                startedAt: mouthBurstStartedAt, endedAt: timestamp,
                burstEpoch: mouthBurstEpoch, sourceEpoch: sourceEpoch
            )
        }
    }

    /// Revokes an attention interval once, independently of lip-motion expiry.
    private mutating func revokeAttention() {
        if attentionAuthorized { authorizationEpoch &+= 1 }
        attentionAuthorized = false
        attentionSince = nil
        clearMouth()
    }

    /// Clears transient authorization without erasing the neutral pose reference.
    private mutating func clearTransient(incrementEpoch: Bool) {
        if incrementEpoch { authorizationEpoch &+= 1 }
        attentionAuthorized = false
        attentionSince = nil
        lastObservationAt = nil
        sessionStartedAt = nil
        sourceEpoch = nil
        calibrationReadings.removeAll(keepingCapacity: true)
        clearMouth()
    }

    /// Discards all evidence from the prior lip-motion burst.
    private mutating func clearMouth() {
        mouthReadings.removeAll(keepingCapacity: true)
        lastMouthMotionAt = nil
        mouthBurstStartedAt = nil
        latestMouthEvidence = nil
    }

    /// Validates freshness on one monotonic clock without accepting future frames.
    private func isFresh(_ timestamp: TimeInterval, maximumAge: TimeInterval, now: TimeInterval) -> Bool {
        now.isFinite && timestamp.isFinite && timestamp >= 0 && now >= timestamp
            && now - timestamp <= maximumAge
    }

    /// Averages temporary scalar measurements; images and face templates are absent.
    private func mean(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}
