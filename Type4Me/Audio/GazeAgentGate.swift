import Foundation

/// Known locations used only during this camera's in-memory calibration.
enum GazeAgentTarget: CaseIterable, Hashable, Sendable {
    case agent
    case nearby
    case dictation
}

/// A clear recipient is required before either automatic speech route is admitted.
enum GazeAgentRecipient: Equatable, Sendable {
    case agent
    case dictation
    case uncertain
}

/// Named starting values for the experimental, individually calibrated gaze check.
struct GazeAgentConfiguration: Equatable, Sendable {
    static let absoluteMaximumSamplesPerTarget = 64
    var minimumTrainingSamples = 16
    var minimumValidationSamples = 12
    var maximumSamplesPerTarget = 64
    var minimumTrainingDuration: TimeInterval = 1.0
    var minimumValidationDuration: TimeInterval = 0.7
    var eyeScaleFloorX = 0.015
    var eyeScaleFloorY = 0.025
    var medianAbsoluteDeviationScale = 1.4826
    var minimumSeparation = 4.0
    var maximumDistanceSquared = 9.0
    var minimumDistanceMargin = 4.0
    var maximumCalibrationYawSpread = 0.12
    var maximumCalibrationPitchSpread = 0.12
    var maximumYawDrift = 0.15
    var maximumPitchDrift = 0.15
    var maximumCenterDrift = 0.05
    var maximumRelativeHeightDrift = 0.20
    var minimumFaceConfidence = 0.70
    var minimumFaceHeight = 0.14
    var maximumAbsoluteYaw = 0.52
    var maximumAbsolutePitch = 0.52
    var maximumObservationAge: TimeInterval = 0.45
    var recipientHold: TimeInterval = 0.30
    var minimumHoldSamples = 4
    var minimumValidationCoverage = 0.85
    var minimumAgentValidationRecall = 0.90

    /// Rejects invalid policy values before calibration or live admission.
    var isValid: Bool {
        let positive = [
            minimumTrainingDuration, minimumValidationDuration, eyeScaleFloorX,
            eyeScaleFloorY, medianAbsoluteDeviationScale, minimumSeparation,
            maximumDistanceSquared, minimumDistanceMargin, maximumCalibrationYawSpread,
            maximumCalibrationPitchSpread, maximumYawDrift, maximumPitchDrift,
            maximumCenterDrift, maximumRelativeHeightDrift, maximumObservationAge,
            recipientHold, maximumAbsoluteYaw, maximumAbsolutePitch,
        ]
        return positive.allSatisfy { $0.isFinite && $0 > 0 }
            && minimumTrainingSamples >= 2 && minimumValidationSamples >= 2
            && maximumSamplesPerTarget >= max(minimumTrainingSamples, minimumValidationSamples)
            && maximumSamplesPerTarget <= Self.absoluteMaximumSamplesPerTarget
            && minimumHoldSamples >= 2 && minimumHoldSamples <= maximumSamplesPerTarget
            && minimumFaceConfidence.isFinite && (0...1).contains(minimumFaceConfidence)
            && minimumFaceHeight.isFinite && (0...1).contains(minimumFaceHeight)
            && minimumValidationCoverage.isFinite && (0...1).contains(minimumValidationCoverage)
            && minimumAgentValidationRecall.isFinite && (0...1).contains(minimumAgentValidationRecall)
    }
}

/// Calibration failures are semantic values; observations and images are never logged.
enum GazeAgentCalibrationError: Error, Equatable, Sendable {
    case invalidConfiguration
    case interrupted
    case insufficientTrainingSamples(GazeAgentTarget)
    case insufficientValidationSamples(GazeAgentTarget)
    case invalidSamples(GazeAgentTarget)
    case unstablePose
    case targetsOverlap
    case validationFailed(GazeAgentTarget)
}

/// A small personal eye-position model, valid only within its calibrated sitting pose.
struct GazeAgentModel: Sendable {
    private struct Point: Sendable {
        let x: Double
        let y: Double
    }

    private struct Pose: Sendable {
        let yaw: Double
        let pitch: Double
        let centerX: Double
        let centerY: Double
        let height: Double
    }

    fileprivate let configuration: GazeAgentConfiguration
    private let centers: [GazeAgentTarget: Point]
    private let scale: Point
    private let pose: Pose

    /// Fits eye-only class centers and checks a separately captured validation round.
    ///
    /// Args:
    ///   training: Distinct chronological frames for all three known targets.
    ///   validation: A later round of new frames, never reused for model fitting.
    ///   configuration: Bounded quality, separation and held-out acceptance settings.
    /// Returns:
    ///   A model only when Agent is separated from both ordinary-input examples.
    /// Throws:
    ///   GazeAgentCalibrationError when data is invalid or held-out routing is unreliable.
    static func fit(
        training: [GazeAgentTarget: [LookToSpeakObservation]],
        validation: [GazeAgentTarget: [LookToSpeakObservation]],
        configuration: GazeAgentConfiguration = .init()
    ) throws -> GazeAgentModel {
        guard configuration.isValid else { throw GazeAgentCalibrationError.invalidConfiguration }
        var timestamps = Set<TimeInterval>()
        for target in GazeAgentTarget.allCases {
            try validateSamples(training[target] ?? [], target: target, training: true,
                                configuration: configuration, timestamps: &timestamps)
        }
        let allTraining = GazeAgentTarget.allCases.flatMap { training[$0] ?? [] }
        let lastTrainingTime = allTraining.map(\.timestamp).max() ?? 0
        for target in GazeAgentTarget.allCases {
            let samples = validation[target] ?? []
            try validateSamples(samples, target: target, training: false,
                                configuration: configuration, timestamps: &timestamps)
            guard samples.allSatisfy({ $0.timestamp > lastTrainingTime }) else {
                throw GazeAgentCalibrationError.invalidSamples(target)
            }
        }

        let pose = Pose(
            yaw: median(allTraining.compactMap(\.yaw)),
            pitch: median(allTraining.compactMap(\.pitch)),
            centerX: median(allTraining.compactMap(\.faceCenterX)),
            centerY: median(allTraining.compactMap(\.faceCenterY)),
            height: median(allTraining.map(\.faceHeight))
        )
        guard allTraining.allSatisfy({ sample in
            abs((sample.yaw ?? .infinity) - pose.yaw) <= configuration.maximumCalibrationYawSpread
                && abs((sample.pitch ?? .infinity) - pose.pitch) <= configuration.maximumCalibrationPitchSpread
                && poseContains(sample, reference: pose, configuration: configuration)
        }) else { throw GazeAgentCalibrationError.unstablePose }

        let centers = Dictionary(uniqueKeysWithValues: GazeAgentTarget.allCases.map { target in
            let samples = training[target] ?? []
            return (target, Point(x: median(samples.compactMap(\.eyeX)),
                                  y: median(samples.compactMap(\.eyeY))))
        })
        let residualX = GazeAgentTarget.allCases.flatMap { target in
            (training[target] ?? []).map { abs(($0.eyeX ?? 0) - (centers[target]?.x ?? 0)) }
        }
        let residualY = GazeAgentTarget.allCases.flatMap { target in
            (training[target] ?? []).map { abs(($0.eyeY ?? 0) - (centers[target]?.y ?? 0)) }
        }
        let scale = Point(
            x: max(configuration.eyeScaleFloorX, median(residualX) * configuration.medianAbsoluteDeviationScale),
            y: max(configuration.eyeScaleFloorY, median(residualY) * configuration.medianAbsoluteDeviationScale)
        )
        for negativeTarget in [GazeAgentTarget.nearby, .dictation] {
            guard let agent = centers[.agent], let negative = centers[negativeTarget],
                  distanceSquared(agent, negative, scale: scale)
                    >= configuration.minimumSeparation * configuration.minimumSeparation else {
                throw GazeAgentCalibrationError.targetsOverlap
            }
        }
        let model = GazeAgentModel(configuration: configuration, centers: centers, scale: scale, pose: pose)
        for target in GazeAgentTarget.allCases {
            let samples = validation[target] ?? []
            let predictions = samples.map { model.classify($0) }
            let covered = predictions.compactMap { $0 }.count
            let expected: GazeAgentRecipient = target == .agent ? .agent : .dictation
            let correct = predictions.filter { prediction in
                prediction.map { ($0 == .agent ? GazeAgentRecipient.agent : .dictation) == expected } ?? false
            }.count
            let requiredRecall = target == .agent
                ? configuration.minimumAgentValidationRecall : configuration.minimumValidationCoverage
            guard Double(covered) / Double(samples.count) >= configuration.minimumValidationCoverage,
                  Double(correct) / Double(samples.count) >= requiredRecall,
                  target == .agent || !predictions.contains(where: { $0 == .agent }) else {
                throw GazeAgentCalibrationError.validationFailed(target)
            }
        }
        return model
    }

    /// Allows calibration UI to discard a blink or incomplete frame before buffering.
    ///
    /// Args:
    ///   observation: Scalar evidence produced by one camera frame.
    ///   configuration: Quality limits shared with fitting and live prediction.
    /// Returns:
    ///   True for one sufficiently visible face with measured pupils, center and pose.
    static func acceptsCalibrationObservation(
        _ observation: LookToSpeakObservation,
        configuration: GazeAgentConfiguration = .init()
    ) -> Bool {
        guard configuration.isValid, observation.timestamp.isFinite, observation.timestamp >= 0,
              observation.faceCount == 1, observation.confidence.isFinite,
              (configuration.minimumFaceConfidence...1).contains(observation.confidence),
              observation.faceHeight.isFinite,
              (configuration.minimumFaceHeight...1).contains(observation.faceHeight),
              let yaw = observation.yaw, yaw.isFinite, abs(yaw) <= configuration.maximumAbsoluteYaw,
              let pitch = observation.pitch, pitch.isFinite, abs(pitch) <= configuration.maximumAbsolutePitch,
              let eyeX = observation.eyeX, eyeX.isFinite, (0...1).contains(eyeX),
              let eyeY = observation.eyeY, eyeY.isFinite, (0...1).contains(eyeY),
              let centerX = observation.faceCenterX, centerX.isFinite, (0...1).contains(centerX),
              let centerY = observation.faceCenterY, centerY.isFinite, (0...1).contains(centerY) else { return false }
        return true
    }

    /// Predicts a recipient only inside both the learned eye clusters and sitting pose.
    ///
    /// Args:
    ///   observation: A camera measurement whose capture age is checked by the live gate.
    /// Returns:
    ///   Agent, ordinary dictation, or uncertainty without a default routing fallback.
    fileprivate func recipient(for observation: LookToSpeakObservation) -> GazeAgentRecipient {
        guard let target = classify(observation) else { return .uncertain }
        return target == .agent ? .agent : .dictation
    }

    /// Separates Agent from the closest ordinary-input cluster, not negatives from each other.
    ///
    /// Args:
    ///   observation: Scalar eye and posture measurements.
    /// Returns:
    ///   Agent or the closest negative target, or nil when the two recipients are ambiguous.
    private func classify(_ observation: LookToSpeakObservation) -> GazeAgentTarget? {
        guard Self.acceptsCalibrationObservation(observation, configuration: configuration),
              Self.poseContains(observation, reference: pose, configuration: configuration),
              let eyeX = observation.eyeX, let eyeY = observation.eyeY else { return nil }
        guard let agentCenter = centers[.agent] else { return nil }
        let point = Point(x: eyeX, y: eyeY)
        let agentDistance = Self.distanceSquared(point, agentCenter, scale: scale)
        let negative = [GazeAgentTarget.nearby, .dictation].compactMap { target -> (GazeAgentTarget, Double)? in
            guard let center = centers[target] else { return nil }
            return (target, Self.distanceSquared(point, center, scale: scale))
        }.min { $0.1 < $1.1 }
        guard let negative else { return nil }
        if agentDistance < negative.1 {
            guard agentDistance <= configuration.maximumDistanceSquared,
                  negative.1 - agentDistance >= configuration.minimumDistanceMargin else { return nil }
            return .agent
        }
        guard negative.1 <= configuration.maximumDistanceSquared,
              agentDistance - negative.1 >= configuration.minimumDistanceMargin else { return nil }
        return negative.0
    }

    /// Validates chronological sample identity and prevents training/validation reuse.
    ///
    /// Args:
    ///   samples: One target's ordered in-memory observations.
    ///   target: Target used only to identify a semantic failure.
    ///   training: Whether this is the training round rather than the held-out round.
    ///   configuration: Minimum duration, capacity and sample quality limits.
    ///   timestamps: Frame identities already used by earlier targets or rounds.
    /// Throws:
    ///   GazeAgentCalibrationError if samples are missing, reused or invalid.
    private static func validateSamples(
        _ samples: [LookToSpeakObservation], target: GazeAgentTarget, training: Bool,
        configuration: GazeAgentConfiguration, timestamps: inout Set<TimeInterval>
    ) throws {
        let minimum = training ? configuration.minimumTrainingSamples : configuration.minimumValidationSamples
        guard samples.count >= minimum else {
            throw training ? GazeAgentCalibrationError.insufficientTrainingSamples(target)
                : GazeAgentCalibrationError.insufficientValidationSamples(target)
        }
        let duration = training ? configuration.minimumTrainingDuration : configuration.minimumValidationDuration
        guard samples.count <= configuration.maximumSamplesPerTarget,
              let first = samples.first, let last = samples.last,
              last.timestamp - first.timestamp >= duration else {
            throw GazeAgentCalibrationError.invalidSamples(target)
        }
        var previous: TimeInterval?
        for sample in samples {
            guard acceptsCalibrationObservation(sample, configuration: configuration),
                  previous.map({ sample.timestamp > $0 }) ?? true,
                  timestamps.insert(sample.timestamp).inserted else {
                throw GazeAgentCalibrationError.invalidSamples(target)
            }
            previous = sample.timestamp
        }
    }

    /// Limits extrapolation rather than treating a new head position as new gaze intent.
    ///
    /// Args:
    ///   observation: A quality-checked face measurement.
    ///   reference: Median sitting pose of the training round.
    ///   configuration: Maximum allowed rotation, translation and distance change.
    /// Returns:
    ///   True only inside the calibrated pose's validity limits.
    private static func poseContains(
        _ observation: LookToSpeakObservation, reference: Pose,
        configuration: GazeAgentConfiguration
    ) -> Bool {
        guard let yaw = observation.yaw, let pitch = observation.pitch,
              let centerX = observation.faceCenterX, let centerY = observation.faceCenterY,
              reference.height > 0 else { return false }
        return abs(yaw - reference.yaw) <= configuration.maximumYawDrift
            && abs(pitch - reference.pitch) <= configuration.maximumPitchDrift
            && abs(centerX - reference.centerX) <= configuration.maximumCenterDrift
            && abs(centerY - reference.centerY) <= configuration.maximumCenterDrift
            && abs(observation.faceHeight - reference.height) / reference.height
                <= configuration.maximumRelativeHeightDrift
    }

    /// Computes squared eye distance in common robust within-class noise units.
    ///
    /// Args:
    ///   first: First pupil feature point.
    ///   second: Second pupil feature point.
    ///   scale: Strictly positive pooled noise scales.
    /// Returns:
    ///   Squared standardized distance; it is not a probability.
    private static func distanceSquared(_ first: Point, _ second: Point, scale: Point) -> Double {
        let dx = (first.x - second.x) / scale.x
        let dy = (first.y - second.y) / scale.y
        return dx * dx + dy * dy
    }

    /// Returns a robust center for a nonempty collection of finite measurements.
    ///
    /// Args:
    ///   values: Valid scalar samples checked before fitting.
    /// Returns:
    ///   The middle value, averaging the middle pair for an even count.
    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

/// Combines fresh stable recipient evidence with actual lip change for one utterance.
struct GazeAgentGate {
    private struct MouthReading {
        let timestamp: TimeInterval
        let openness: Double
    }

    private var model: GazeAgentModel?
    private let speechConfiguration: LookToSpeakSettings.Configuration
    private var lastObservationAt: TimeInterval?
    private var candidate: GazeAgentRecipient = .uncertain
    private var candidateSince: TimeInterval?
    private var candidateSamples = 0
    private var stableSince: TimeInterval?
    private var mouthReadings: [MouthReading] = []
    private var lastMouthMotionAt: TimeInterval?
    private var mouthBurstStartedAt: TimeInterval?
    private(set) var recipient: GazeAgentRecipient = .uncertain
    private(set) var authorizationEpoch = 0

    var hasModel: Bool { model != nil }

    /// Creates a dormant gate without opening devices or reading calibration from disk.
    ///
    /// Args:
    ///   speechConfiguration: Existing named lip-change and evidence-age limits.
    init(speechConfiguration: LookToSpeakSettings.Configuration = .load()) {
        self.speechConfiguration = speechConfiguration
    }

    /// Installs a validated in-memory model and requires a new live attention interval.
    ///
    /// Args:
    ///   model: A model produced by successful independent calibration validation.
    mutating func install(_ model: GazeAgentModel) {
        self.model = model
        resetLive()
    }

    /// Erases calibration and all authorization without retaining biometric features.
    mutating func clearModel() {
        model = nil
        resetLive()
    }

    /// Revokes live evidence while retaining an optional same-camera calibration.
    mutating func resetLive() {
        authorizationEpoch &+= 1
        recipient = .uncertain
        candidate = .uncertain
        candidateSince = nil
        candidateSamples = 0
        stableSince = nil
        lastObservationAt = nil
        clearMouth()
    }

    /// Consumes a distinct current frame, revoking old evidence on any invalid input.
    ///
    /// Args:
    ///   observation: Scalar camera evidence captured on the monotonic uptime clock.
    ///   now: Current uptime, used to reject delayed or future frames.
    mutating func consume(_ observation: LookToSpeakObservation, now: TimeInterval) {
        guard let model, speechConfiguration.isValid,
              isFresh(observation.timestamp, maximumAge: model.configuration.maximumObservationAge, now: now),
              lastObservationAt.map({ observation.timestamp > $0 }) ?? true else {
            resetLive()
            return
        }
        if let lastObservationAt,
           observation.timestamp - lastObservationAt > model.configuration.maximumObservationAge {
            resetLive()
        }
        lastObservationAt = observation.timestamp
        let next = model.recipient(for: observation)
        guard next != .uncertain else {
            revokeRecipient()
            return
        }
        if candidate != next {
            revokeRecipient()
            candidate = next
            candidateSince = observation.timestamp
            candidateSamples = 1
            return
        }
        candidateSamples = min(candidateSamples + 1, model.configuration.maximumSamplesPerTarget)
        if recipient != next {
            guard let candidateSince,
                  observation.timestamp - candidateSince >= model.configuration.recipientHold,
                  candidateSamples >= model.configuration.minimumHoldSamples else { return }
            recipient = next
            stableSince = observation.timestamp
            authorizationEpoch &+= 1
            clearMouth()
        }
        updateMouth(observation)
    }

    /// Expires stale visual and mouth evidence without waiting for another camera frame.
    ///
    /// Args:
    ///   now: Current monotonic uptime.
    mutating func expire(now: TimeInterval) {
        guard let model, let lastObservationAt,
              isFresh(lastObservationAt, maximumAge: model.configuration.maximumObservationAge, now: now) else {
            if recipient != .uncertain || candidate != .uncertain { resetLive() }
            return
        }
        if let lastMouthMotionAt,
           !isFresh(lastMouthMotionAt, maximumAge: speechConfiguration.mouthMotionMaximumAge, now: now) {
            clearMouth()
        }
    }

    /// Checks a current stable recipient without treating uncertainty as ordinary input.
    ///
    /// Args:
    ///   recipient: Explicit recipient required by the caller's pending start.
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   True only while fresh frames still support the same recipient interval.
    func isAttentive(recipient: GazeAgentRecipient, now: TimeInterval) -> Bool {
        guard recipient != .uncertain, self.recipient == recipient,
              candidate == recipient, stableSince != nil,
              let model, let lastObservationAt else { return false }
        return isFresh(lastObservationAt, maximumAge: model.configuration.maximumObservationAge, now: now)
    }

    /// Requires actual recent lip change after a recipient became stable.
    ///
    /// Args:
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   True only for speech belonging to the current authorized recipient interval.
    func allowsAutomaticStart(now: TimeInterval) -> Bool {
        speechEvidenceStart(now: now) != nil
    }

    /// Provides a bounded onset for trimming existing audio pre-roll.
    ///
    /// Args:
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   A fresh measured mouth-change onset inside the current stable interval.
    func speechEvidenceStart(now: TimeInterval) -> TimeInterval? {
        guard isAttentive(recipient: recipient, now: now), let stableSince,
              let mouthBurstStartedAt, let lastMouthMotionAt,
              isFresh(lastMouthMotionAt, maximumAge: speechConfiguration.mouthMotionMaximumAge, now: now) else {
            return nil
        }
        return max(mouthBurstStartedAt, stableSince)
    }

    /// Discards the old recipient interval once when confidence or target changes.
    private mutating func revokeRecipient() {
        if recipient != .uncertain || candidate != .uncertain { authorizationEpoch &+= 1 }
        recipient = .uncertain
        candidate = .uncertain
        candidateSince = nil
        candidateSamples = 0
        stableSince = nil
        clearMouth()
    }

    /// Records measured changes, so a fixed open mouth cannot repeatedly authorize audio.
    ///
    /// Args:
    ///   observation: A distinct frame already assigned to a stable recipient.
    private mutating func updateMouth(_ observation: LookToSpeakObservation) {
        let timestamp = observation.timestamp
        if let lastMouthMotionAt,
           timestamp - lastMouthMotionAt > speechConfiguration.mouthMotionMaximumAge {
            mouthBurstStartedAt = nil
            self.lastMouthMotionAt = nil
        }
        mouthReadings.removeAll { timestamp - $0.timestamp > speechConfiguration.mouthWindow }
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
              abs(mouth - previous.openness) >= speechConfiguration.mouthFrameChangeFloor,
              let changedFrom = mouthReadings.dropLast().last(where: {
                  abs(mouth - $0.openness) >= speechConfiguration.mouthMotionMinimum
              }) else { return }
        if mouthBurstStartedAt == nil {
            mouthBurstStartedAt = max(changedFrom.timestamp, timestamp - speechConfiguration.mouthOnsetMaximumLead)
        }
        lastMouthMotionAt = timestamp
    }

    /// Clears all mouth measurements belonging to an old or expired interval.
    private mutating func clearMouth() {
        mouthReadings.removeAll(keepingCapacity: true)
        lastMouthMotionAt = nil
        mouthBurstStartedAt = nil
    }

    /// Rejects future, nonfinite or old timestamps on the shared uptime clock.
    ///
    /// Args:
    ///   timestamp: Actual capture or speech-evidence uptime.
    ///   maximumAge: Maximum accepted age of the evidence.
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   True for finite past evidence no older than its explicit limit.
    private func isFresh(_ timestamp: TimeInterval, maximumAge: TimeInterval, now: TimeInterval) -> Bool {
        timestamp.isFinite && now.isFinite && timestamp >= 0 && now >= timestamp
            && now - timestamp <= maximumAge
    }
}
