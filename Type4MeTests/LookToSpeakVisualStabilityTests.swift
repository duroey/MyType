import XCTest
@testable import Type4Me

/// Checks temporal robustness with scalar input, independently of camera and microphone ownership.
final class LookToSpeakVisualStabilityTests: XCTestCase {
    /// One implausible mouth measurement and its return cannot generate a visual speaking interval.
    func testIsolatedMouthSpikesAreRejected() {
        for spike in [0.08, 0.20, 0.50] {
            var gate = readyGate()
            for (index, openness) in [0.04, 0.04, spike, 0.04, 0.04, 0.04].enumerated() {
                let now = 11.1 + Double(index) / 12
                gate.consume(observation(at: now, mouth: openness), now: now)
                XCTAssertNil(gate.mouthEvidence(now: now))
            }
        }
    }

    /// A short opening gains confirmation from a second frame without shifting its measured time.
    func testShortOpeningKeepsOriginalTimeAfterConfirmation() throws {
        var gate = readyGate()
        gate.consume(observation(at: 11.1, mouth: 0.12), now: 11.1)
        XCTAssertNil(gate.mouthEvidence(now: 11.1))
        gate.consume(observation(at: 11.1 + 1.0 / 12, mouth: 0.11), now: 11.1 + 1.0 / 12)
        let evidence = try XCTUnwrap(gate.mouthEvidence(now: 11.2))
        XCTAssertEqual(evidence.endedAt, 11.1, accuracy: 0.000001)
        XCTAssertLessThan(evidence.startedAt, evidence.endedAt)
    }

    /// Several supported small articulations can qualify without lowering the single-change threshold.
    func testSustainedSmallArticulationCanQualify() {
        var gate = readyGate()
        let values = [0.040, 0.052, 0.064, 0.064, 0.052, 0.040]
        for (index, openness) in values.enumerated() {
            let now = 11.1 + Double(index) / 12
            gate.consume(observation(at: now, mouth: openness), now: now)
        }
        XCTAssertNotNil(gate.mouthEvidence(now: 11.6))
    }

    /// Low-amplitude idle jitter remains below both strong and sustained motion requirements.
    func testSmallIdleJitterRemainsRejected() {
        var gate = readyGate()
        for (index, openness) in [0.040, 0.047, 0.035, 0.049, 0.039, 0.046, 0.036, 0.041].enumerated() {
            let now = 11.1 + Double(index) / 12
            gate.consume(observation(at: now, mouth: openness), now: now)
            XCTAssertNil(gate.mouthEvidence(now: now))
        }
    }

    /// A blink or invalid eye value preserves an established attention interval and existing lip evidence.
    func testUnreliableEyesDoNotEraseConfirmedMouthEvidence() throws {
        var gate = readyGate()
        gate.consume(observation(at: 11.1, mouth: 0.12), now: 11.1)
        gate.consume(observation(at: 11.2, mouth: 0.12), now: 11.2)
        let evidence = try XCTUnwrap(gate.mouthEvidence(now: 11.2))
        let epoch = gate.authorizationEpoch
        for (index, eyeY) in [Double?.none, .some(.nan), .some(1.4), .some(0.5)].enumerated() {
            let now = 11.25 + Double(index) / 12
            var sample = observation(at: now, mouth: 0.12)
            sample.eyeY = eyeY
            gate.consume(sample, now: now)
            XCTAssertTrue(gate.isAttentive(now: now))
            XCTAssertEqual(gate.authorizationEpoch, epoch)
            XCTAssertEqual(gate.mouthEvidence(now: now), evidence)
        }
    }

    /// A single eye-direction outlier is tolerated, but continuous reliable look-away revokes attention.
    func testBriefEyeOutlierAndSustainedEyeLookAwayAreDifferent() {
        var gate = readyGate()
        let epoch = gate.authorizationEpoch
        var away = observation(at: 11.1)
        away.eyeX = 0.95
        gate.consume(away, now: 11.1)
        XCTAssertTrue(gate.isAttentive(now: 11.1))
        gate.consume(observation(at: 11.2), now: 11.2)
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        for index in 0..<4 {
            let now = 11.3 + Double(index) / 12
            var sample = observation(at: now)
            sample.eyeX = 0.95
            gate.consume(sample, now: now)
        }
        XCTAssertFalse(gate.isAttentive(now: 11.6))
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
    }

    /// Loss of the owner, stale frames and changed tracks immediately discard prior votes.
    func testHardBoundariesStillRevokeImmediately() {
        for kind in 0..<3 {
            var gate = readyGate()
            var sample = observation(at: 11.1)
            if kind == 0 { sample.ownerMatched = false }
            if kind == 1 { sample.sourceEpoch = 2 }
            if kind == 2 { sample = observation(at: 10.1) }
            gate.consume(sample, now: 11.1)
            XCTAssertFalse(gate.isAttentive(now: 11.1))
            XCTAssertNil(gate.mouthEvidence(now: 11.1))
        }
    }

    /// Other faces entering the scene do not revoke the already matched user's attention or lip motion.
    func testMatchedOwnerRemainsAvailableInAMultiFaceScene() {
        var gate = readyGate()
        let epoch = gate.authorizationEpoch
        gate.consume(observation(at: 11.1, mouth: 0.12, faceCount: 2), now: 11.1)
        gate.consume(observation(at: 11.2, mouth: 0.12, faceCount: 3), now: 11.2)
        XCTAssertTrue(gate.isAttentive(now: 11.2))
        XCTAssertNotNil(gate.mouthEvidence(now: 11.2))
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        gate.consume(observation(at: 11.3, mouth: 0.12, faceCount: 2, ownerMatched: false), now: 11.3)
        XCTAssertFalse(gate.isAttentive(now: 11.3))
        XCTAssertNil(gate.mouthEvidence(now: 11.3))
        XCTAssertEqual(gate.state, .waitingForOwner)
    }

    /// An explicit single-face enrollment does not authorize an unrecognized face in a later session.
    func testEnrollmentExceptionDoesNotSurviveStopAndRestart() {
        var configuration = LookToSpeakSettings.Configuration()
        configuration.calibrationDuration = 0.25
        configuration.calibrationMinimumSamples = 3
        var gate = LookToSpeakGate(configuration: configuration)
        gate.start(now: 10, enrollingOwner: true)
        for index in 0...12 {
            let now = 10 + Double(index) / 12
            gate.consume(observation(at: now, ownerMatched: false), now: now)
        }
        XCTAssertTrue(gate.hasReference)
        gate.stop()
        gate.start(now: 12)
        gate.consume(observation(at: 12.1, ownerMatched: false), now: 12.1)
        XCTAssertFalse(gate.isAttentive(now: 12.1))
        XCTAssertEqual(gate.state, .waitingForOwner)
    }

    /// Produces a calibrated policy with a stable closed-mouth baseline and reliable pupils.
    ///
    /// Returns:
    ///   An attentive gate whose latest capture time is 11 seconds.
    private func readyGate() -> LookToSpeakGate {
        var configuration = LookToSpeakSettings.Configuration()
        configuration.cameraFramesPerSecond = 12
        configuration.attentionHold = 0.25
        configuration.calibrationDuration = 0.25
        configuration.calibrationMinimumSamples = 3
        var gate = LookToSpeakGate(configuration: configuration)
        gate.start(now: 10)
        for index in 0...12 {
            let now = 10 + Double(index) / 12
            gate.consume(observation(at: now), now: now)
        }
        return gate
    }

    /// Creates a same-track scalar frame with no camera or audio dependency.
    ///
    /// Args:
    ///   now: Monotonic capture time.
    ///   mouth: Rotation-normalized inner-lip openness.
    ///   faceCount: Total scene face count, independent of target identity matching.
    ///   ownerMatched: Whether the selected target was matched to the explicitly enrolled user.
    /// Returns:
    ///   A clear, frontal, centered-pupil observation.
    private func observation(at now: TimeInterval, mouth: Double = 0.04, faceCount: Int = 1,
                             ownerMatched: Bool = true) -> LookToSpeakObservation {
        LookToSpeakObservation(timestamp: now, faceCount: faceCount, confidence: 0.99, faceHeight: 0.4,
                               yaw: 0, pitch: 0, eyeX: 0.5, eyeY: 0.5, mouth: mouth, sourceEpoch: 1,
                               ownerMatched: ownerMatched)
    }
}
