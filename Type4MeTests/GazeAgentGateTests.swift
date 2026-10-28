import XCTest
@testable import Type4Me

/// Pure scalar fixtures test routing policy, not the real camera's gaze accuracy.
final class GazeAgentGateTests: XCTestCase {
    /// Requires looking and lip movement to occur in the same stable recipient interval.
    func testStableGazeWithoutNewLipChangeDoesNotAdmitSpeech() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        XCTAssertEqual(gate.recipient, .agent)
        XCTAssertTrue(gate.isAttentive(recipient: .agent, now: stableAt))
        XCTAssertFalse(gate.allowsAutomaticStart(now: stableAt))

        let speechAt = stableAt + 0.11
        gate.consume(observation(.agent, at: speechAt, mouth: 0.12), now: speechAt)
        XCTAssertTrue(gate.allowsAutomaticStart(now: speechAt))
        XCTAssertGreaterThanOrEqual(gate.speechEvidenceStart(now: speechAt) ?? 0, stableAt)
    }

    /// Resets an interval on a single adjacent-target frame instead of accumulating glances.
    func testScatteredGlancesCannotAccumulateRecipientHold() throws {
        var gate = try installedGate()
        for index in 0..<8 {
            let time = 100 + Double(index) * 0.11
            gate.consume(observation(index.isMultiple(of: 2) ? .agent : .nearby, at: time), now: time)
            XCTAssertEqual(gate.recipient, .uncertain)
            XCTAssertFalse(gate.allowsAutomaticStart(now: time))
        }
    }

    /// Both known negative locations use the ordinary route, never the Agent route.
    func testKnownNegativeLocationsBecomeOrdinaryDictation() throws {
        for target in [GazeAgentTarget.nearby, .dictation] {
            var gate = try installedGate()
            let time = hold(target, in: &gate, startingAt: 100)
            XCTAssertEqual(gate.recipient, .dictation)
            XCTAssertFalse(gate.isAttentive(recipient: .agent, now: time))
            XCTAssertTrue(gate.isAttentive(recipient: .dictation, now: time))
        }
    }

    /// Missing pupils and multiple faces revoke rather than fall back to normal input.
    func testIncompleteVisualEvidenceIsUncertain() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        let epoch = gate.authorizationEpoch
        var missingEye = observation(.agent, at: stableAt + 0.11, mouth: 0.12)
        missingEye.eyeY = nil
        gate.consume(missingEye, now: missingEye.timestamp)
        XCTAssertEqual(gate.recipient, .uncertain)
        XCTAssertGreaterThan(gate.authorizationEpoch, epoch)
        XCTAssertFalse(gate.allowsAutomaticStart(now: missingEye.timestamp))
        XCTAssertFalse(gate.isAttentive(recipient: .uncertain, now: missingEye.timestamp))

        let multiple = LookToSpeakObservation(timestamp: stableAt + 0.22, faceCount: 2)
        gate.consume(multiple, now: multiple.timestamp)
        XCTAssertEqual(gate.recipient, .uncertain)
        XCTAssertTrue(gate.hasModel)
    }

    /// Looking midway between learned targets is rejected without inventing a route.
    func testBetweenTargetsHasNoRecipient() throws {
        var gate = try installedGate()
        var middle = observation(.agent, at: 100)
        middle.eyeX = (center(.agent).0 + center(.nearby).0) / 2
        for index in 0..<6 {
            var sample = observation(.agent, at: 100 + Double(index) * 0.11)
            sample.eyeX = middle.eyeX
            gate.consume(sample, now: sample.timestamp)
        }
        XCTAssertEqual(gate.recipient, .uncertain)
    }

    /// A moved face cannot reuse the same pupil reading as valid gaze evidence.
    func testSittingPoseDriftRevokesAgentAdmission() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        var moved = observation(.agent, at: stableAt + 0.11, mouth: 0.12)
        moved.faceCenterX = 0.65
        gate.consume(moved, now: moved.timestamp)
        XCTAssertEqual(gate.recipient, .uncertain)
        XCTAssertFalse(gate.allowsAutomaticStart(now: moved.timestamp))
    }

    /// A different recipient must supply new mouth motion rather than reuse the old onset.
    func testRecipientSwitchDiscardsOldSpeechEvidence() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        let speechAt = stableAt + 0.11
        gate.consume(observation(.agent, at: speechAt, mouth: 0.12), now: speechAt)
        XCTAssertTrue(gate.allowsAutomaticStart(now: speechAt))

        let nextStable = hold(.dictation, in: &gate, startingAt: speechAt + 0.11, mouth: 0.12)
        XCTAssertEqual(gate.recipient, .dictation)
        XCTAssertNil(gate.speechEvidenceStart(now: nextStable))
        let nextSpeech = nextStable + 0.11
        gate.consume(observation(.dictation, at: nextSpeech, mouth: 0.04), now: nextSpeech)
        XCTAssertTrue(gate.allowsAutomaticStart(now: nextSpeech))
        XCTAssertGreaterThanOrEqual(gate.speechEvidenceStart(now: nextSpeech) ?? 0, nextStable)
    }

    /// A stationary open mouth cannot keep authorizing recording indefinitely.
    func testFixedOpenMouthDoesNotRenewSpeechEvidence() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        for index in 1...7 {
            let time = stableAt + Double(index) * 0.11
            gate.consume(observation(.agent, at: time, mouth: 0.12), now: time)
        }
        let finalTime = stableAt + 0.77
        XCTAssertTrue(gate.isAttentive(recipient: .agent, now: finalTime))
        XCTAssertFalse(gate.allowsAutomaticStart(now: finalTime))
    }

    /// Capture age is checked even if no more camera callbacks arrive.
    func testStaleFutureAndDuplicateFramesCannotAuthorize() throws {
        var gate = try installedGate()
        let stableAt = hold(.agent, in: &gate, startingAt: 100)
        XCTAssertFalse(gate.isAttentive(recipient: .agent, now: stableAt + 1))
        let epoch = gate.authorizationEpoch
        gate.expire(now: stableAt + 1)
        XCTAssertEqual(gate.recipient, .uncertain)
        XCTAssertGreaterThan(gate.authorizationEpoch, epoch)
        let future = observation(.agent, at: 103)
        gate.consume(future, now: 102)
        XCTAssertEqual(gate.recipient, .uncertain)

        let sample = observation(.agent, at: 104)
        gate.consume(sample, now: 104)
        gate.consume(sample, now: 104.1)
        XCTAssertEqual(gate.recipient, .uncertain)
        XCTAssertFalse(gate.allowsAutomaticStart(now: 104.1))
    }

    /// Releasing live capture preserves the model, while explicit clearing erases it.
    func testLiveResetAndModelClearHaveSeparateLifetimes() throws {
        var gate = try installedGate()
        _ = hold(.agent, in: &gate, startingAt: 100)
        gate.resetLive()
        XCTAssertTrue(gate.hasModel)
        XCTAssertEqual(gate.recipient, .uncertain)
        gate.clearModel()
        XCTAssertFalse(gate.hasModel)
        XCTAssertEqual(gate.recipient, .uncertain)
    }

    /// Identical pupil signals cannot pass by learning different head directions.
    func testOverlappingTargetsFailCalibration() {
        var training = samples(training: true)
        training[.nearby] = training[.nearby]?.map { original in
            var sample = original
            sample.eyeX = center(.agent).0
            sample.eyeY = center(.agent).1
            return sample
        }
        XCTAssertThrowsError(try GazeAgentModel.fit(training: training, validation: samples(training: false))) {
            XCTAssertEqual($0 as? GazeAgentCalibrationError, .targetsOverlap)
        }
    }

    /// Any negative held-out prediction of Agent blocks installation of the model.
    func testIndependentNegativeValidationMustNotHitAgent() {
        for target in [GazeAgentTarget.nearby, .dictation] {
            var validation = samples(training: false)
            validation[target] = validation[target]?.map { original in
                var sample = original
                sample.eyeX = center(.agent).0
                sample.eyeY = center(.agent).1
                return sample
            }
            XCTAssertThrowsError(try GazeAgentModel.fit(training: samples(training: true), validation: validation)) {
                XCTAssertEqual($0 as? GazeAgentCalibrationError, .validationFailed(target))
            }
        }
    }

    /// The two ordinary-input examples can overlap when both remain far from Agent.
    func testOverlappingNegativeTargetsRemainValidOrdinaryInput() throws {
        var training = samples(training: true)
        var validation = samples(training: false)
        training[.dictation] = training[.dictation]?.map { original in
            var sample = original
            sample.eyeX = center(.nearby).0
            sample.eyeY = center(.nearby).1
            return sample
        }
        validation[.dictation] = validation[.dictation]?.map { original in
            var sample = original
            sample.eyeX = center(.nearby).0
            sample.eyeY = center(.nearby).1
            return sample
        }
        let model = try GazeAgentModel.fit(training: training, validation: validation)
        var gate = GazeAgentGate()
        gate.install(model)
        let ordinaryAt = hold(.nearby, in: &gate, startingAt: 100)
        XCTAssertTrue(gate.isAttentive(recipient: .dictation, now: ordinaryAt))
        XCTAssertFalse(gate.isAttentive(recipient: .agent, now: ordinaryAt))

        gate.resetLive()
        let agentAt = hold(.agent, in: &gate, startingAt: 102)
        XCTAssertTrue(gate.isAttentive(recipient: .agent, now: agentAt))
    }

    /// Validation cannot reuse training frames or a shuffled subset of one capture.
    func testValidationFramesMustBeCapturedAfterTraining() {
        let training = samples(training: true)
        XCTAssertThrowsError(try GazeAgentModel.fit(training: training, validation: training)) {
            XCTAssertEqual($0 as? GazeAgentCalibrationError, .invalidSamples(.agent))
        }
    }

    /// Duplicate timestamps cannot masquerade as enough independent calibration frames.
    func testDuplicateTrainingFrameIsRejected() {
        var training = samples(training: true)
        var agent = training[.agent] ?? []
        agent[1] = agent[0]
        training[.agent] = agent
        XCTAssertThrowsError(try GazeAgentModel.fit(training: training, validation: samples(training: false))) {
            XCTAssertEqual($0 as? GazeAgentCalibrationError, .invalidSamples(.agent))
        }
    }

    /// A calibration dominated by deliberate head movement is not eye-target evidence.
    func testTrainingHeadMovementCannotSubstituteForGaze() {
        var training = samples(training: true)
        training[.agent] = training[.agent]?.map { original in
            var sample = original
            sample.yaw = 0.20
            return sample
        }
        XCTAssertThrowsError(try GazeAgentModel.fit(training: training, validation: samples(training: false))) {
            XCTAssertEqual($0 as? GazeAgentCalibrationError, .unstablePose)
        }
    }

    /// A blink is not a usable calibration sample even though old admission can use head pose.
    func testCalibrationSampleRequiresRealPupilAndFaceCenterMeasurements() {
        var sample = observation(.agent, at: 100)
        XCTAssertTrue(GazeAgentModel.acceptsCalibrationObservation(sample))
        sample.eyeX = nil
        XCTAssertFalse(GazeAgentModel.acceptsCalibrationObservation(sample))
        sample = observation(.agent, at: 100)
        sample.faceCenterY = nil
        XCTAssertFalse(GazeAgentModel.acceptsCalibrationObservation(sample))
    }

    /// Builds a model from synthetic separated eye clusters without touching devices.
    ///
    /// Returns:
    ///   A dormant gate containing a validated scalar-fixture model.
    private func installedGate() throws -> GazeAgentGate {
        let model = try GazeAgentModel.fit(training: samples(training: true), validation: samples(training: false))
        var gate = GazeAgentGate()
        gate.install(model)
        return gate
    }

    /// Supplies two non-overlapping chronological rounds with small in-class jitter.
    ///
    /// Args:
    ///   training: Selects the earlier 16-frame round rather than 12 held-out frames.
    /// Returns:
    ///   Distinct scalar observations grouped by known target.
    private func samples(training: Bool) -> [GazeAgentTarget: [LookToSpeakObservation]] {
        Dictionary(uniqueKeysWithValues: GazeAgentTarget.allCases.enumerated().map { index, target in
            let start = (training ? 10.0 : 40.0) + Double(index) * 4
            let count = training ? 16 : 12
            return (target, (0..<count).map { step in
                var sample = observation(target, at: start + Double(step) * 0.1)
                sample.eyeX = (sample.eyeX ?? 0) + Double(step % 3 - 1) * 0.001
                sample.eyeY = (sample.eyeY ?? 0) + Double(step % 2) * 0.001
                return sample
            })
        })
    }

    /// Produces enough continuous samples to satisfy the configured live dwell.
    ///
    /// Args:
    ///   target: Calibration location the synthetic eye measurements represent.
    ///   gate: Pure recipient policy receiving samples.
    ///   startingAt: First capture uptime.
    ///   mouth: Fixed mouth openness throughout the dwell.
    /// Returns:
    ///   Capture uptime of the fourth frame.
    @discardableResult
    private func hold(
        _ target: GazeAgentTarget, in gate: inout GazeAgentGate,
        startingAt: TimeInterval, mouth: Double = 0.04
    ) -> TimeInterval {
        for index in 0..<4 {
            let time = startingAt + Double(index) * 0.11
            gate.consume(observation(target, at: time, mouth: mouth), now: time)
        }
        return startingAt + 0.33
    }

    /// Provides deliberately distinct eye coordinates for policy tests only.
    ///
    /// Args:
    ///   target: Synthetic calibration label.
    /// Returns:
    ///   A point that makes no claim about real camera accuracy.
    private func center(_ target: GazeAgentTarget) -> (Double, Double) {
        switch target {
        case .agent: return (0.32, 0.32)
        case .nearby: return (0.55, 0.32)
        case .dictation: return (0.55, 0.65)
        }
    }

    /// Creates one complete scalar camera observation for deterministic policy checks.
    ///
    /// Args:
    ///   target: Synthetic target whose pupil coordinates are used.
    ///   time: Capture uptime.
    ///   mouth: Normalized lip openness.
    /// Returns:
    ///   A single clear face at a stable sitting pose, with no image or identity.
    private func observation(
        _ target: GazeAgentTarget, at time: TimeInterval, mouth: Double = 0.04
    ) -> LookToSpeakObservation {
        let point = center(target)
        var sample = LookToSpeakObservation(
            timestamp: time, faceCount: 1, confidence: 0.95, faceHeight: 0.35,
            yaw: 0, pitch: 0, eyeX: point.0, eyeY: point.1, mouth: mouth
        )
        sample.faceCenterX = 0.5
        sample.faceCenterY = 0.5
        return sample
    }
}
