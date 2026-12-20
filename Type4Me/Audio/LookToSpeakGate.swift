import Foundation

/// Scalar pose, mouth and owner-match evidence from one frame; no image or template is retained.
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
    var ownerMatched = false

    /// Shares enrollment eligibility between camera collection and the main-actor handoff.
    ///
    /// Args:
    ///   configuration: Active face-size and detection-confidence policy.
    /// Returns:
    ///   Whether one finite, sufficiently resolved face can continue this enrollment attempt.
    func isUsableForOwnerEnrollment(configuration: LookToSpeakSettings.Configuration) -> Bool {
        configuration.isValid && faceCount == 1 && confidence.isFinite && faceHeight.isFinite
            && (configuration.confidenceFloor...1).contains(confidence)
            && (configuration.minimumFaceHeight...1).contains(faceHeight)
            && yaw?.isFinite == true && pitch?.isFinite == true
    }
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
    enum FrameVote: String, CaseIterable {
        case facing, cameraForward, yaw, pitch, eyeX, eyeY, poseUnavailable, noOwner, acquiringReference, invalidFrame

        var isFacing: Bool { self == .facing || self == .cameraForward }
    }

    private struct Reference: Sendable {
        let yaw: Double
        let pitch: Double
        let eyeX: Double?
        let eyeY: Double?
        var passive = false

        static let cameraForward = Reference(yaw: 0, pitch: 0, eyeX: 0.5, eyeY: 0.5)
    }

    private struct MouthReading: Sendable {
        let timestamp: TimeInterval
        let openness: Double
    }

    private struct CalibrationFrame: Sendable {
        var observation: LookToSpeakObservation
        let hasOwnerCrop: Bool
    }

    private let configuration: LookToSpeakSettings.Configuration
    private var reference: Reference?
    private var calibrationReadings: [CalibrationFrame] = []
    private var calibrationStartedAt: TimeInterval?
    private var sessionStartedAt: TimeInterval?
    private var lastObservationAt: TimeInterval?
    private var attentionSince: TimeInterval?
    private struct AttentionFrame: Sendable {
        let time: TimeInterval
        let facing: Bool
        let facingWithCrop: Bool
    }
    private var attentionFrames: [AttentionFrame] = []
    private var lastAttentionLoss: TimeInterval?
    private(set) var hasFacingCropMajority = false
    private(set) var lastFrameVote: FrameVote = .acquiringReference
    private var rawMouthReadings: [MouthReading] = []
    private var mouthReadings: [MouthReading] = []
    private var lastMouthMotionAt: TimeInterval?
    private var mouthBurstStartedAt: TimeInterval?
    private var latestMouthEvidence: LookToSpeakMouthEvidence?
    private var mouthBurstEpoch = 0
    private var sourceEpoch: Int?
    private var active = false
    private var enrollingOwner = false
    private var attentionAuthorized = false
    private(set) var state: LookToSpeakState = .disabled
    private(set) var authorizationEpoch = 0

    var hasReference: Bool { reference != nil }

    /// Reports enrollment progress from stable samples and their capture-time span.
    var calibrationProgress: Double {
        if hasReference { return 1 }
        guard enrollingOwner, let first = calibrationReadings.first, let last = calibrationReadings.last,
              configuration.isValid else { return 0 }
        let samples = Double(calibrationReadings.count) / Double(configuration.calibrationMinimumSamples)
        let duration = max(0, last.observation.timestamp - first.observation.timestamp) / configuration.calibrationDuration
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
    ///   enrollingOwner: Whether an explicit enrollment may collect a single as-yet-unmatched face.
    mutating func start(now: TimeInterval, enrollingOwner: Bool = false) {
        clearTransient(incrementEpoch: true)
        self.enrollingOwner = enrollingOwner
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
        clearSpeechEvidence()
        authorizationEpoch &+= 1
    }

    /// Releases live authorization; the pose reference can survive an active utterance.
    ///
    /// Args:
    ///   clearReference: Whether explicit opt-out also erases the in-memory reference.
    mutating func stop(clearReference: Bool = false) {
        clearTransient(incrementEpoch: active)
        active = false
        enrollingOwner = false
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
    mutating func consume(_ observation: LookToSpeakObservation, now: TimeInterval, hasOwnerCrop: Bool = false) {
        guard active, configuration.isValid,
              observation.sourceEpoch >= 0,
              isFresh(observation.timestamp, maximumAge: configuration.visualMaximumAge, now: now) else {
            lastFrameVote = .invalidFrame
            invalidate()
            return
        }
        guard lastObservationAt.map({ observation.timestamp > $0 }) ?? true else { return }
        if let lastObservationAt, observation.timestamp - lastObservationAt > configuration.visualMaximumAge {
            clearTransient(incrementEpoch: attentionAuthorized)
        }
        if enrollingOwner, sourceEpoch != observation.sourceEpoch {
            reference = nil
        }
        if let sourceEpoch, sourceEpoch != observation.sourceEpoch {
            revokeAttention()
            calibrationReadings.removeAll(keepingCapacity: true)
        }
        sourceEpoch = observation.sourceEpoch
        lastObservationAt = observation.timestamp
        guard (enrollingOwner && observation.faceCount == 1)
            || (observation.ownerMatched && observation.faceCount >= 1) else {
            lastFrameVote = .noOwner
            revokeAttention()
            calibrationReadings.removeAll(keepingCapacity: true)
            state = enrollingOwner ? .waitingForFace : .waitingForOwner
            return
        }
        let usable = usablePose(observation)
        lastFrameVote = usable ? .acquiringReference : .poseUnavailable
        if let reference {
            updateAttention(observation, reference: reference, usable: usable, hasOwnerCrop: hasOwnerCrop)
        } else if !enrollingOwner {
            establishPassiveReference(observation, usable: usable, hasOwnerCrop: hasOwnerCrop)
        } else if usable {
            updateCalibration(observation, now: now, hasOwnerCrop: hasOwnerCrop)
        } else {
            calibrationReadings.removeAll(keepingCapacity: true)
            state = .analysisUnavailable
        }
    }

    private mutating func updateAttention(_ observation: LookToSpeakObservation, reference: Reference,
                                          usable: Bool, hasOwnerCrop: Bool) {
        lastFrameVote = usable ? direction(of: observation, relativeTo: reference) : .poseUnavailable
        // A passive reference can be established while the owner is reading the edge of
        // the screen. Returning to a centered head and eyes must still count as facing.
        if usable, reference.passive, !lastFrameVote.isFacing,
           direction(of: observation, relativeTo: .cameraForward) == .facing {
            lastFrameVote = .cameraForward
        }
        let facing = lastFrameVote.isFacing
        let time = observation.timestamp
        let capacity = configuration.attentionWindowFrames
        let oldest = time - configuration.attentionWindowDuration - configuration.visualMaximumAge
        attentionFrames.removeAll { $0.time < oldest }
        if attentionFrames.count == capacity { attentionFrames.removeFirst() }
        attentionFrames.append(.init(time: time, facing: facing, facingWithCrop: facing && hasOwnerCrop))
        // Unseen slots are misses. Four verified frames already settle an eight-frame vote.
        let distinctFrames = attentionFrames.count >= 2
        let attentive = distinctFrames && attentionFrames.filter(\.facing).count * 2 >= capacity
        hasFacingCropMajority = distinctFrames && attentionFrames.filter(\.facingWithCrop).count * 2 >= capacity

        if attentive, !attentionAuthorized {
            let boundary = lastAttentionLoss ?? -.infinity
            attentionSince = attentionFrames.first { $0.facing && $0.time > boundary }?.time
        } else if !attentive, attentionAuthorized {
            authorizationEpoch &+= 1
            attentionSince = nil
            lastAttentionLoss = time
            clearMouth()
        }
        attentionAuthorized = attentive
        if attentive { state = .attentive }
        else { state = usable ? .waitingForAttention : .analysisUnavailable }
        if facing { updateMouth(observation) } else { clearMouth() }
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

    /// Vision runs less often than the camera. Reuse only the latest fresh
    /// direction of the same verified track, never the smoothed gaze decision.
    func directionVote(at timestamp: TimeInterval, sourceEpoch: Int) -> FrameVote {
        let maximumAge = min(configuration.visualMaximumAge, OwnerFaceSettings.maximumTrackingGap)
        guard active, !enrollingOwner, self.sourceEpoch == sourceEpoch, let lastObservationAt,
              isFresh(lastObservationAt, maximumAge: maximumAge, now: timestamp) else { return .invalidFrame }
        return lastFrameVote
    }

    /// Focus dictation gets its majority from camera exposures. The separate
    /// landmark history used for mouth motion cannot grant or veto this vote.
    func focusState(hasFacingOwner: Bool, now: TimeInterval) -> LookToSpeakState {
        guard active, !enrollingOwner, hasReference, let lastObservationAt,
              isFresh(lastObservationAt, maximumAge: configuration.visualMaximumAge, now: now)
        else { return state == .attentive ? .analysisUnavailable : state }
        switch state {
        case .attentive, .waitingForAttention, .analysisUnavailable:
            if hasFacingOwner { return .attentive }
            return lastFrameVote == .poseUnavailable ? .analysisUnavailable : .waitingForAttention
        default: return state
        }
    }

    /// The indicator can reuse a settled vote while an actual supporting owner crop is still fresh.
    func hasVerifiedGaze(now: TimeInterval) -> Bool {
        guard hasFacingCropMajority, isAttentive(now: now),
              let crop = attentionFrames.last(where: \.facingWithCrop) else { return false }
        return isFresh(crop.time, maximumAge: configuration.visualMaximumAge, now: now)
    }

    /// Returns the measured beginning of the currently stable screen-attention interval.
    ///
    /// Args:
    ///   now: Current monotonic time used to reject expired or future visual evidence.
    /// Returns:
    ///   The first supporting frame of this voting interval, or nil without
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
    mutating func clearSpeechEvidence() {
        clearMouth()
        // A speech interruption also revokes pending lip motion. Captured pose votes remain valid.
        for index in calibrationReadings.indices {
            calibrationReadings[index].observation.mouth = nil
        }
    }

    /// Checks a unique sufficiently large face with a measured finite head pose.
    private func usablePose(_ observation: LookToSpeakObservation) -> Bool {
        guard observation.confidence.isFinite, observation.faceHeight.isFinite,
              (configuration.confidenceFloor...1).contains(observation.confidence),
              (configuration.minimumFaceHeight...1).contains(observation.faceHeight),
              let yaw = observation.yaw, yaw.isFinite,
              let pitch = observation.pitch, pitch.isFinite else { return false }
        return true
    }

    private func frontalPose(_ observation: LookToSpeakObservation) -> (yaw: Double, pitch: Double)? {
        guard usablePose(observation), let yaw = observation.yaw, let pitch = observation.pitch,
              abs(yaw) <= configuration.calibrationFrontalYaw, abs(pitch) <= configuration.calibrationFrontalPitch
        else { return nil }
        return (yaw, pitch)
    }

    /// Uses the same rolling observations for a returning owner's reference and first attention vote.
    private mutating func establishPassiveReference(_ observation: LookToSpeakObservation, usable: Bool, hasOwnerCrop: Bool) {
        let capacity = configuration.attentionWindowFrames
        let oldest = observation.timestamp - configuration.attentionWindowDuration - configuration.visualMaximumAge
        calibrationReadings.removeAll { $0.observation.timestamp < oldest }
        if calibrationReadings.count == capacity { calibrationReadings.removeFirst() }
        calibrationReadings.append(.init(observation: observation, hasOwnerCrop: hasOwnerCrop))
        guard let pose = frontalPose(observation) else {
            state = usable ? .calibrating : .analysisUnavailable
            return
        }
        let matching = calibrationReadings.compactMap { frame -> LookToSpeakObservation? in
            guard let candidate = frontalPose(frame.observation),
                  abs(candidate.yaw - pose.yaw) <= configuration.calibrationPoseSpread,
                  abs(candidate.pitch - pose.pitch) <= configuration.calibrationPoseSpread else { return nil }
            return frame.observation
        }
        guard matching.count >= max(2, min(configuration.calibrationMinimumSamples, (capacity + 1) / 2)) else {
            state = .calibrating
            return
        }
        finishPoseReference(using: matching, yaw: pose.yaw, pitch: pose.pitch)
    }

    /// Explicit owner enrollment also requires one uninterrupted stable pose of the configured duration.
    private mutating func updateCalibration(_ observation: LookToSpeakObservation, now: TimeInterval,
                                            hasOwnerCrop: Bool) {
        guard let (yaw, pitch) = frontalPose(observation) else {
            calibrationReadings.removeAll(keepingCapacity: true)
            state = .calibrating
            return
        }
        if let first = calibrationReadings.first?.observation,
           abs(yaw - (first.yaw ?? yaw)) > configuration.calibrationPoseSpread
            || abs(pitch - (first.pitch ?? pitch)) > configuration.calibrationPoseSpread {
            calibrationReadings.removeAll(keepingCapacity: true)
        }
        calibrationReadings.append(.init(observation: observation, hasOwnerCrop: hasOwnerCrop))
        if calibrationReadings.count > LookToSpeakSettings.Configuration.maximumBufferedSamples {
            calibrationReadings.removeFirst()
        }
        guard let first = calibrationReadings.first?.observation,
              calibrationReadings.count >= configuration.calibrationMinimumSamples,
              observation.timestamp - first.timestamp >= configuration.calibrationDuration else {
            state = now - (calibrationStartedAt ?? now) > configuration.calibrationTimeout
                ? .analysisUnavailable : .calibrating
            return
        }
        finishPoseReference(using: calibrationReadings.map(\.observation), yaw: yaw, pitch: pitch)
    }

    private mutating func finishPoseReference(using samples: [LookToSpeakObservation], yaw: Double, pitch: Double) {
        let reference = Reference(
            yaw: mean(samples.compactMap(\.yaw)) ?? yaw,
            pitch: mean(samples.compactMap(\.pitch)) ?? pitch,
            eyeX: median(samples.compactMap { reliableEyeValue($0.eyeX) }),
            eyeY: median(samples.compactMap { reliableEyeValue($0.eyeY) }),
            passive: !enrollingOwner
        )
        self.reference = reference
        // Vote and measure lip motion at the original capture times once the reference is known.
        for frame in calibrationReadings {
            updateAttention(frame.observation, reference: reference, usable: usablePose(frame.observation),
                            hasOwnerCrop: frame.hasOwnerCrop)
        }
        calibrationReadings.removeAll(keepingCapacity: true)
    }

    private func direction(of observation: LookToSpeakObservation, relativeTo reference: Reference) -> FrameVote {
        guard let yaw = observation.yaw, let pitch = observation.pitch else { return .poseUnavailable }
        if abs(yaw - reference.yaw) > configuration.yawTolerance { return .yaw }
        if abs(pitch - reference.pitch) > configuration.pitchTolerance { return .pitch }
        if let x = reliableEyeValue(observation.eyeX), let baseline = reference.eyeX,
           abs(x - baseline) > configuration.eyeTolerance { return .eyeX }
        if let y = reliableEyeValue(observation.eyeY), let baseline = reference.eyeY,
           abs(y - baseline) > configuration.eyeTolerance { return .eyeY }
        return .facing
    }

    /// Confirms mouth changes with a short median filter and retains original measurement times.
    ///
    /// Args:
    ///   observation: Fresh same-track mouth openness, already normalized for head rotation.
    private mutating func updateMouth(_ observation: LookToSpeakObservation) {
        let timestamp = observation.timestamp
        if let lastMouthMotionAt, timestamp - lastMouthMotionAt > configuration.mouthMotionMaximumAge {
            mouthBurstStartedAt = nil
            self.lastMouthMotionAt = nil
        }
        guard let mouth = observation.mouth, mouth.isFinite, mouth >= 0 else {
            clearMouth()
            return
        }
        rawMouthReadings.append(MouthReading(timestamp: timestamp, openness: mouth))
        let filterCount = LookToSpeakSettings.Configuration.mouthMedianSampleCount
        if rawMouthReadings.count > filterCount { rawMouthReadings.removeFirst() }
        guard rawMouthReadings.count == filterCount,
              let filteredMouth = median(rawMouthReadings.map(\.openness)) else { return }
        // A confirming frame cannot move an earlier lip gesture across a later focus boundary.
        let filtered = MouthReading(timestamp: rawMouthReadings[filterCount / 2].timestamp,
                                    openness: filteredMouth)
        mouthReadings.removeAll { filtered.timestamp - $0.timestamp > configuration.mouthWindow }
        let previous = mouthReadings.last
        mouthReadings.append(filtered)
        if mouthReadings.count > LookToSpeakSettings.Configuration.maximumBufferedSamples {
            mouthReadings.removeFirst()
        }
        guard let previous,
              abs(filtered.openness - previous.openness) >= configuration.mouthFrameChangeFloor else { return }
        let changedFrom = mouthReadings.dropLast().last {
            abs(filtered.openness - $0.openness) >= configuration.mouthMotionMinimum
        } ?? sustainedMouthOnset()
        guard let changedFrom else { return }
        if mouthBurstStartedAt == nil {
            mouthBurstEpoch &+= 1
            mouthBurstStartedAt = max(changedFrom.timestamp, filtered.timestamp - configuration.mouthOnsetMaximumLead)
        }
        lastMouthMotionAt = filtered.timestamp
        if let mouthBurstStartedAt, let sourceEpoch {
            latestMouthEvidence = LookToSpeakMouthEvidence(
                startedAt: mouthBurstStartedAt, endedAt: filtered.timestamp,
                burstEpoch: mouthBurstEpoch, sourceEpoch: sourceEpoch
            )
        }
    }

    /// Accepts sustained smaller articulations only after several confirmed, nontrivial changes.
    ///
    /// Returns:
    ///   The first participating reading when range and accumulated motion are sufficient, or nil.
    private func sustainedMouthOnset() -> MouthReading? {
        guard let first = mouthReadings.first,
              let minimum = mouthReadings.map(\.openness).min(),
              let maximum = mouthReadings.map(\.openness).max(),
              maximum - minimum >= configuration.mouthSustainedMotionMinimum else { return nil }
        let changes = zip(mouthReadings, mouthReadings.dropFirst()).compactMap { first, second -> Double? in
            let change = abs(second.openness - first.openness)
            return change >= configuration.mouthFrameChangeFloor ? change : nil
        }
        guard changes.count >= LookToSpeakSettings.Configuration.mouthSustainedChangingFrames,
              changes.reduce(0, +) >= configuration.mouthMotionMinimum else { return nil }
        return first
    }

    /// Revokes an attention interval once, independently of lip-motion expiry.
    private mutating func revokeAttention() {
        if attentionAuthorized { authorizationEpoch &+= 1 }
        attentionAuthorized = false
        attentionSince = nil
        attentionFrames.removeAll(keepingCapacity: true)
        hasFacingCropMajority = false
        lastAttentionLoss = nil
        clearMouth()
    }

    /// Clears transient authorization without erasing the neutral pose reference.
    private mutating func clearTransient(incrementEpoch: Bool) {
        if incrementEpoch { authorizationEpoch &+= 1 }
        attentionAuthorized = false
        attentionSince = nil
        attentionFrames.removeAll(keepingCapacity: true)
        hasFacingCropMajority = false
        lastAttentionLoss = nil
        lastObservationAt = nil
        sessionStartedAt = nil
        sourceEpoch = nil
        calibrationReadings.removeAll(keepingCapacity: true)
        clearMouth()
    }

    /// Discards all evidence from the prior lip-motion burst.
    private mutating func clearMouth() {
        rawMouthReadings.removeAll(keepingCapacity: true)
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

    /// Removes nonfinite or out-of-eye pupil coordinates before treating them as direction evidence.
    ///
    /// Args:
    ///   value: Optional normalized pupil coordinate from a quality-filtered eye.
    /// Returns:
    ///   A value in the measured eye, or nil when the eye cannot provide reliable direction.
    private func reliableEyeValue(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    /// Returns a bounded sample median so one landmark spike cannot change the baseline or mouth state.
    ///
    /// Args:
    ///   values: Finite scalar measurements from the bounded visual sample buffers.
    /// Returns:
    ///   The middle value, or the middle pair's mean, and nil for an empty input.
    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
