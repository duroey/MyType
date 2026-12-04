import XCTest
@testable import Type4Me

/// Exercises the independent mouth requirement with adversarial model probabilities.
final class LookToSpeakMouthAdmissionTests: XCTestCase {
    /// A false model positive cannot admit a continuously closed, attentive face.
    func testClosedMouthRejectsEvenWhenBothModelBranchesArePositive() {
        let visual = readyVisual()
        let speaker = speakerGate(start: 100.60, now: 101.03)
        XCTAssertTrue(visual.isAttentive(now: 101.03))
        XCTAssertNotNil(speaker.speechEvidenceStart(now: 101.03, notBefore: 100))
        XCTAssertNil(visual.mouthEvidence(now: 101.03))
        XCTAssertNil(admittedInterval(visual, speaker: speaker, now: 101.03))
    }

    /// Small landmark fluctuations do not become a speaking burst.
    func testClosedMouthJitterBelowTheMeasuredMotionFloorRejects() {
        var visual = readyVisual()
        for (index, ratio) in [0.040, 0.047, 0.035, 0.049, 0.039].enumerated() {
            let time = 101.04 + Double(index) / 12
            visual.consume(observation(at: time, mouth: ratio), now: time)
        }
        let now = 101.40
        let speaker = speakerGate(start: 100.97, now: now)
        XCTAssertNil(admittedInterval(visual, speaker: speaker, now: now))
    }

    /// The same model window needs three positives but a short lip event only needs one anchor.
    func testMovingMouthKeepsModelQuorumWithoutRepeatingItInsideTheLipInterval() {
        let visual = movingVisual()
        let speaker = speakerGate(start: 100.80, now: 101.23)
        let interval = admittedInterval(visual, speaker: speaker, now: 101.23)
        XCTAssertEqual(interval?.lowerBound ?? -1, 100.80, accuracy: 0.000001)
        XCTAssertEqual(interval?.upperBound ?? -1, 101.16, accuracy: 0.000001)

        let onlyTwoOverlap = speakerGate(start: 100.80, now: 101.23, positives: [5, 6, 7])
        XCTAssertNotNil(onlyTwoOverlap.speechEvidenceStart(now: 101.23, notBefore: 100))
        XCTAssertNotNil(admittedInterval(visual, speaker: onlyTwoOverlap, now: 101.23))
        let onlyTwoTotal = speakerGate(start: 100.80, now: 101.23, positives: [6, 7])
        XCTAssertNil(admittedInterval(visual, speaker: onlyTwoTotal, now: 101.23))
        let silent = speakerGate(start: 100.80, now: 101.23, av: 0.05)
        XCTAssertNil(admittedInterval(visual, speaker: silent, now: 101.23))
    }

    /// Later positive voiced frames remain available to energy checks after a short mouth anchor.
    func testShortOpeningKeepsTheContinuousVoicedBody() throws {
        let visual = movingVisual()
        let speaker = speakerGate(start: 100.96, now: 101.39, positives: [3, 4, 5, 6, 7])
        let interval = try XCTUnwrap(admittedInterval(visual, speaker: speaker, now: 101.39))
        XCTAssertEqual(interval.lowerBound, 101.08, accuracy: 0.000001)
        XCTAssertEqual(interval.upperBound, 101.24, accuracy: 0.000001)
        XCTAssertGreaterThan(interval.upperBound, try XCTUnwrap(visual.mouthEvidence(now: 101.39)).endedAt)
    }

    func testIsolatedMouthAnchorCannotBorrowLaterPositiveFramesForAQuorum() {
        let visual = movingVisual()
        for positives: Set<Int> in [[3, 6, 7], [3, 6, 7, 8, 9]] {
            let speaker = speakerGate(start: 100.96, now: 101.39, positives: positives)
            XCTAssertNil(admittedInterval(visual, speaker: speaker, now: 101.39))
        }
    }

    func testEnergyCheckReceivesOnlyThePositiveRunMatchedToTheMouth() throws {
        let speaker = speakerGate(start: 100.96, now: 101.39, positives: [1, 2, 3, 6, 7, 8, 9])
        let times = try XCTUnwrap(speaker.speechEvidenceFrameTimes(
            now: 101.39, notBefore: 100, mouthInterval: 101.04...101.08,
            registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance))
        XCTAssertEqual(times, [1, 2, 3].map { 100.96 + Double($0) * 0.04 })
        XCTAssertNil(speaker.speechEvidenceFrameTimes(
            now: 101.39, notBefore: 101.02, mouthInterval: 101.04...101.08,
            registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance))
    }

    /// Registration may not move an old lip gesture across a new focus/source boundary.
    func testRawMouthBeforeHardBoundaryCannotBorrowRegistrationTolerance() {
        let mouth = LookToSpeakMouthEvidence(startedAt: 101, endedAt: 101.08, burstEpoch: 1, sourceEpoch: 1)
        XCTAssertNil(mouth.matchingInterval(now: 101.4, notBefore: 101.09, tolerance: 0))
    }

    /// A model frame just before a sampled mouth interval uses the same bounded registration allowance.
    func testRegistrationToleranceAppliesBeforeTheRawMouthStart() {
        let speaker = speakerGate(start: 100.64, now: 101.23, positives: [7, 8, 9])
        XCTAssertNotNil(speaker.speechEvidenceFrameTimes(
            now: 101.23, notBefore: 100, mouthInterval: 101.01...101.09,
            registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance
        ))
        XCTAssertNil(speaker.speechEvidenceFrameTimes(
            now: 101.23, notBefore: 100, mouthInterval: 101.03...101.11,
            registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance
        ))
    }

    /// A pre-click tail may reuse evidence from the same articulation, but never another source or burst.
    func testClickLeadInNeedsTheSameContinuousSpeakingRunInsideTheEligibleLipInterval() throws {
        let click = 100.35
        let boundary = click - FocusStandbyAudio.clickLeadIn
        let lips = 100.28...100.33
        func eligible(_ positives: Set<Int>, support: TimeInterval?) -> [TimeInterval]? {
            speakerGate(start: 100, now: 100.4, positives: positives).speechEvidenceFrameTimes(
                now: 100.4, notBefore: boundary, mouthInterval: lips,
                registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance, supportNotBefore: support)
        }
        let frames = try XCTUnwrap(eligible([5, 6, 7, 8], support: 100))
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames.allSatisfy { $0 >= boundary && $0 < click })
        XCTAssertNil(eligible([5, 6, 7, 8], support: nil))      // A different field cannot borrow earlier evidence.
        XCTAssertNil(eligible([5, 6, 7, 8], support: 100.25))   // Owner/attention changed during the run.
        XCTAssertNil(eligible([3, 4, 5, 7, 8], support: 100))   // Earlier unrelated speech cannot complete the quorum.
        XCTAssertNil(eligible([4, 5, 6], support: 100))         // Speech ended before the prefix.
    }

    /// Nearby unrelated speaking moments cannot be joined across either end of a lip burst.
    func testModelPositivesBeforeOrAfterMouthMotionReject() {
        let visual = movingVisual()
        let earlier = speakerGate(start: 100.80, now: 101.23, positives: [0, 1, 2])
        XCTAssertNil(admittedInterval(visual, speaker: earlier, now: 101.23))
        let later = speakerGate(start: 100.96, now: 101.39, positives: [7, 8, 9])
        XCTAssertNotNil(later.speechEvidenceStart(now: 101.39, notBefore: 100))
        XCTAssertNil(admittedInterval(visual, speaker: later, now: 101.39))
    }

    /// Registration tolerance covers camera/model grid phase without widening by the audio lead.
    func testAllFortyMillisecondGridPhasesRetainAShortMeasuredMouthChange() {
        var visual = readyVisual()
        visual.consume(observation(at: 101.04, mouth: 0.04), now: 101.04)
        let end = 101.04 + 1.0 / 12
        visual.consume(observation(at: end, mouth: 0.12), now: end)
        let confirmedAt = end + 1.0 / 12
        visual.consume(observation(at: confirmedAt, mouth: 0.12), now: confirmedAt)
        for milliseconds in 0..<40 {
            let start = 100.84 + Double(milliseconds) / 1_000
            let now = start + 0.43
            let speaker = speakerGate(start: start, now: now)
            XCTAssertNotNil(admittedInterval(visual, speaker: speaker, now: now),
                            "Grid phase \(milliseconds) ms lost a measured short mouth movement.")
        }
    }

    /// A completed short phrase keeps its original lip timestamps while inference finishes.
    func testDelayedShortPhraseDoesNotRequireMouthToStillBeMoving() {
        var visual = readyVisual()
        visual.consume(observation(at: 101.0, mouth: 0.04), now: 101.0)
        visual.consume(observation(at: 101.08, mouth: 0.12), now: 101.08)
        visual.consume(observation(at: 101.16, mouth: 0.12), now: 101.16)
        visual.consume(observation(at: 101.40, mouth: 0.12), now: 101.40)
        visual.expire(now: 101.50)
        XCTAssertNil(visual.speechEvidenceStart(now: 101.50))
        let original = visual.mouthEvidence(now: 101.50)
        XCTAssertEqual(original?.endedAt ?? -1, 101.08, accuracy: 0.000001)
        let speaker = speakerGate(start: 100.96, now: 101.50, positives: [1, 2, 3])
        XCTAssertNotNil(admittedInterval(visual, speaker: speaker, now: 101.50))
        visual.consume(observation(at: 102.02, mouth: 0.12), now: 102.02)
        XCTAssertNil(visual.mouthEvidence(now: 102.02))
    }

    /// Missing lips, a changed face track and a new utterance discard historical mouth authorization.
    func testSourceMissingLandmarksAndRearmingRevokeMouthEvidence() {
        var missing = movingVisual()
        missing.consume(observation(at: 101.24, mouth: nil), now: 101.24)
        XCTAssertNil(missing.mouthEvidence(now: 101.24))

        var changed = movingVisual()
        changed.consume(observation(at: 101.24, mouth: 0.16, source: 2), now: 101.24)
        XCTAssertNil(changed.mouthEvidence(now: 101.24))

        var rearmed = movingVisual()
        rearmed.prepareForNextUtterance(now: 101.23)
        XCTAssertNil(rearmed.mouthEvidence(now: 101.23))
    }

    /// A later mouth burst has a different cache identity even with continuous screen attention.
    func testNewMouthBurstAdvancesEpochAndKeepsItsSource() {
        var visual = movingVisual()
        let first = visual.mouthEvidence(now: 101.23)
        visual.consume(observation(at: 101.50, mouth: 0.12), now: 101.50)
        visual.consume(observation(at: 101.60, mouth: 0.04), now: 101.60)
        visual.consume(observation(at: 101.68, mouth: 0.04), now: 101.68)
        let second = visual.mouthEvidence(now: 101.68)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first?.burstEpoch, second?.burstEpoch)
        XCTAssertEqual(second?.sourceEpoch, 1)
        XCTAssertGreaterThan(second?.startedAt ?? -1, first?.endedAt ?? .infinity)
    }

    /// Keeping original audio lead remains independent from the narrower lip/model matching range.
    func testAudioLeadPreservesSamplesBeforeFirstMatchedMouthFrame() throws {
        let visual = movingVisual()
        let speaker = speakerGate(start: 100.80, now: 101.23)
        let matched = try XCTUnwrap(admittedInterval(visual, speaker: speaker, now: 101.23))
        let boundary = try XCTUnwrap(visual.attentionIntervalStart(now: 101.23))
        let audioStart = max(boundary, matched.lowerBound - ActiveSpeakerTiming.audioLeadIn)
        XCTAssertLessThan(audioStart, matched.lowerBound)
        XCTAssertEqual(matched.lowerBound - audioStart, 0.35, accuracy: 0.000001)
    }

    /// Uses the same bounded mouth interval and frame quorum as runtime admission.
    ///
    /// Args:
    ///   visual: Scalar face and mouth policy under examination.
    ///   speaker: Native model-evidence policy with deterministic injected probabilities.
    ///   now: Shared monotonic query time.
    /// Returns:
    ///   The real model's qualifying frame interval, or nil without paired mouth evidence.
    private func admittedInterval(_ visual: LookToSpeakGate, speaker: ActiveSpeakerEvidenceGate,
                                  now: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard let mouth = visual.mouthEvidence(now: now),
              let boundary = visual.attentionIntervalStart(now: now),
              let matching = mouth.matchingInterval(
                  now: now, notBefore: boundary, tolerance: 0
              ) else { return nil }
        guard let times = speaker.speechEvidenceFrameTimes(
            now: now, notBefore: boundary, mouthInterval: matching,
            registrationTolerance: ActiveSpeakerTiming.videoMatchTolerance
        ), let first = times.first, let last = times.last else { return nil }
        return first...last
    }

    /// Produces calibrated, attentive scalar evidence without opening a camera.
    private func readyVisual() -> LookToSpeakGate {
        var configuration = LookToSpeakSettings.Configuration()
        configuration.cameraFramesPerSecond = 12
        configuration.attentionHold = 0.25
        configuration.calibrationDuration = 0.25
        configuration.calibrationMinimumSamples = 3
        var visual = LookToSpeakGate(configuration: configuration)
        visual.start(now: 100)
        for index in 0...12 {
            let time = 100 + Double(index) / 12
            visual.consume(observation(at: time, mouth: 0.04), now: time)
        }
        return visual
    }

    /// Adds a short two-frame opening while keeping the first measured lip-change timestamp.
    private func movingVisual() -> LookToSpeakGate {
        var visual = readyVisual()
        visual.consume(observation(at: 101.04, mouth: 0.04), now: 101.04)
        visual.consume(observation(at: 101.12, mouth: 0.12), now: 101.12)
        visual.consume(observation(at: 101.20, mouth: 0.12), now: 101.20)
        return visual
    }

    /// Supplies a complete scalar observation with a stable camera-track token.
    private func observation(at time: TimeInterval, mouth: Double?, source: Int = 1) -> LookToSpeakObservation {
        LookToSpeakObservation(timestamp: time, faceCount: 1, confidence: 0.99,
                               faceHeight: 0.4, yaw: 0, pitch: 0, mouth: mouth, sourceEpoch: source,
                               ownerMatched: true)
    }

    /// Creates a native responsive-window gate without invoking the inference worker.
    private func speakerGate(start: TimeInterval, now: TimeInterval,
                             positives: Set<Int> = Set(0..<10), av: Float = 0.99) -> ActiveSpeakerEvidenceGate {
        var gate = ActiveSpeakerEvidenceGate(expectedWindow: .responsive)
        gate.consume(ActiveSpeakerPrediction(
            windowStartedAt: start, avSpeaking: (0..<10).map { positives.contains($0) ? av : 0.01 },
            visualSpeaking: (0..<10).map { positives.contains($0) ? 0.99 : 0.01 },
            analyzedAt: now, sourceEpoch: 1, window: .responsive
        ), now: now)
        return gate
    }
}
