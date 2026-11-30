import XCTest
@testable import Type4Me

/// Pure prediction fixtures exercise admission; no camera, microphone, or model runs.
final class ActiveSpeakerEvidenceGateTests: XCTestCase {
    /// The responsive model uses real 415 ms audio with ten aligned camera frames.
    func testResponsiveWindowHasExplicitShortCaptureContract() throws {
        XCTAssertEqual(ActiveSpeakerWindow.responsive.rawValue, 10)
        XCTAssertEqual(ActiveSpeakerWindow.responsive.audioFrameCount, 40)
        XCTAssertEqual(ActiveSpeakerWindow.responsive.sampleCount, 6_640)
        let features = try ActiveSpeakerMFCC(window: .responsive)
            .extract(Array(repeating: Int16(0), count: ActiveSpeakerWindow.responsive.sampleCount))
        XCTAssertEqual(features.count, 40 * ActiveSpeakerMFCC.coefficientCount)
        XCTAssertTrue(features.allSatisfy(\.isFinite))
    }

    /// A short model window retains both thresholds and the same three-frame quorum.
    func testResponsiveWindowRequiresAlignedThreeFrameQuorum() {
        for positiveCount in 0...3 {
            var gate = ActiveSpeakerEvidenceGate(expectedWindow: .responsive)
            let values = (0..<ActiveSpeakerWindow.responsive.rawValue).map {
                $0 < positiveCount ? Float(0.99) : Float(0.01)
            }
            let sample = ActiveSpeakerPrediction(
                windowStartedAt: 100, avSpeaking: values, visualSpeaking: values,
                analyzedAt: 100.43, sourceEpoch: 1, window: .responsive
            )
            gate.consume(sample, now: sample.analyzedAt)
            XCTAssertEqual(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: 100) != nil,
                           positiveCount == 3)
        }
    }

    /// A tensor length must match its declared contract rather than another supported model.
    func testResponsiveWindowRejectsReferenceSizedArrays() {
        var gate = ActiveSpeakerEvidenceGate(expectedWindow: .responsive)
        let sample = ActiveSpeakerPrediction(
            windowStartedAt: 100, avSpeaking: Array(repeating: 0.99, count: 25),
            visualSpeaking: Array(repeating: 0.99, count: 25), analyzedAt: 101.05,
            sourceEpoch: 1, window: .responsive
        )
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// A different temporal contract cannot continue a reference interval or its cached onset.
    func testOneSourceCannotSwitchTemporalContracts() {
        var gate = ActiveSpeakerEvidenceGate(expectedWindow: .reference)
        let first = prediction(positives: [0, 1, 2])
        gate.consume(first, now: first.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: first.analyzedAt))
        let sample = ActiveSpeakerPrediction(
            windowStartedAt: 100.8, avSpeaking: Array(repeating: 0.99, count: 10),
            visualSpeaking: Array(repeating: 0.99, count: 10), analyzedAt: 101.23,
            sourceEpoch: 1, window: .responsive
        )
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertNil(gate.speechEvidenceStart(now: sample.analyzedAt))
    }

    /// Keeps a missing local model distinct from a ready camera in both languages.
    func testUnavailableSpeakerModelHasActionableBilingualFeedback() {
        let state = LookToSpeakState.speakerUnavailable
        XCTAssertTrue(state.title(english: false).contains("说话者"))
        XCTAssertTrue(state.title(english: true).contains("speaker"))
        XCTAssertTrue(state.help(english: false).contains("快捷键"))
        XCTAssertTrue(state.help(english: true).contains("shortcut"))
        XCTAssertEqual(LookToSpeakIndicatorPresentation.resolve(state: state, preparing: false),
                       .notice(.speakerUnavailable))
    }

    /// High audio confidence cannot authorize a face whose visual branch is quiet.
    func testExternalVoiceWithStaticFaceDoesNotAuthorize() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction(av: Array(repeating: 0.99, count: 25),
                                visual: Array(repeating: 0.05, count: 25))
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
        XCTAssertNil(gate.latestSpeechAt)
        XCTAssertNil(gate.speechEvidenceStart(now: sample.analyzedAt))
        XCTAssertNil(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: sample.windowStartedAt))
    }

    /// Visible silent mouth activity cannot substitute for audiovisual speaking evidence.
    func testVisualSpeakingWithoutAudiovisualMatchDoesNotAuthorize() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction(av: Array(repeating: 0.1, count: 25),
                                visual: Array(repeating: 0.95, count: 25))
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// Both branches must support the same frames rather than unrelated nearby moments.
    func testDisjointModalityPositivesCannotBeCombined() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction(av: probabilities(at: [17, 18, 19]),
                                visual: probabilities(at: [22, 23, 24]))
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// A single outlier or two joint positives cannot form the configured three-frame quorum.
    func testInsufficientJointFramesDoNotAuthorize() {
        for indices in [[24], [23, 24]] {
            var gate = ActiveSpeakerEvidenceGate()
            let sample = prediction(positives: indices)
            gate.consume(sample, now: sample.analyzedAt)
            XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
        }
    }

    /// A short command at the start remains eligible once its one-second context completes.
    func testEarlyShortSpeechCanAuthorizeAfterTheFirstModelWindow() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction(positives: [0, 1, 2])
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: sample.analyzedAt))
        XCTAssertEqual(gate.speechEvidenceStart(now: sample.analyzedAt) ?? -1, 100, accuracy: 0.000001)
        XCTAssertEqual(gate.latestSpeechAt ?? -1, 100.08, accuracy: 0.000001)
    }

    /// A deliberately narrower recent-tail configuration rejects early-window activity.
    func testConfiguredRecentTailRejectsEarlierPositives() {
        var configuration = ActiveSpeakerEvidenceGate.Configuration()
        configuration.recentFrameCount = 8
        var gate = ActiveSpeakerEvidenceGate(configuration: configuration)
        let sample = prediction(positives: [0, 1, 2, 3, 4, 5])
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// Three recent joint positives carry their actual first and last video times.
    func testJointEvidenceAuthorizesWithActualFrameTimes() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: sample.analyzedAt))
        XCTAssertEqual(gate.speechEvidenceStart(now: sample.analyzedAt) ?? -1,
                       sample.windowStartedAt + 22 * 0.04, accuracy: 0.000001)
        XCTAssertEqual(gate.latestSpeechAt ?? -1, sample.windowStartedAt + 24 * 0.04, accuracy: 0.000001)
    }

    /// Sliding inference must not repeatedly move the onset of the same confirmed interval.
    func testContinuousWindowsPreserveTheOriginalOnset() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        let onset = gate.speechEvidenceStart(now: first.analyzedAt)
        let epoch = gate.authorizationEpoch
        let next = prediction(start: first.windowStartedAt + 0.16)
        gate.consume(next, now: next.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: next.analyzedAt))
        XCTAssertEqual(gate.speechEvidenceStart(now: next.analyzedAt), onset)
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        XCTAssertEqual(gate.latestSpeechAt ?? -1, next.windowStartedAt + 0.96, accuracy: 0.000001)
    }

    /// A new attention interval can use recent speaking frames without resetting ongoing speech.
    func testContinuousSpeechCanStartInsideANewAttentionInterval() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction(positives: Array(0..<ActiveSpeakerPrediction.maximumFrameCount))
        gate.consume(first, now: first.analyzedAt)
        let originalOnset = gate.speechEvidenceStart(now: first.analyzedAt)
        let originalEpoch = gate.authorizationEpoch
        var latest = first
        for index in 1...12 {
            latest = prediction(start: first.windowStartedAt + Double(index) * 0.2,
                                positives: Array(0..<ActiveSpeakerPrediction.maximumFrameCount))
            gate.consume(latest, now: latest.analyzedAt)
        }
        let attentionStartedAt = latest.windowStartedAt + 5 * ActiveSpeakerPrediction.frameInterval

        XCTAssertEqual(gate.speechEvidenceStart(now: latest.analyzedAt), originalOnset)
        XCTAssertLessThan(originalOnset ?? .infinity, latest.windowStartedAt - 1.8)
        XCTAssertEqual(gate.speechEvidenceStart(now: latest.analyzedAt, notBefore: attentionStartedAt) ?? -1,
                       attentionStartedAt, accuracy: 0.000001)
        XCTAssertEqual(gate.authorizationEpoch, originalEpoch)
    }

    /// Stable screen attention can admit ongoing speech that originally began before that interval.
    func testNewMeasuredAttentionCanUseOngoingSpeechWithoutRestartingEitherGate() {
        var configuration = LookToSpeakSettings.Configuration()
        configuration.calibrationDuration = 0.25
        configuration.calibrationMinimumSamples = 3
        configuration.attentionHold = 0.25
        var attention = LookToSpeakGate(configuration: configuration)
        attention.start(now: 100)
        for index in 0...11 {
            let time = 100 + Double(index) * 0.125
            attention.consume(LookToSpeakObservation(
                timestamp: time, faceCount: 1, confidence: 0.99, faceHeight: 0.4,
                yaw: (6...7).contains(index) ? 0.9 : 0, pitch: 0, ownerMatched: true
            ), now: time)
        }
        var speech = ActiveSpeakerEvidenceGate()
        var latest = prediction()
        for index in 0...2 {
            latest = prediction(start: 100 + Double(index) * 0.2,
                                positives: Array(0..<ActiveSpeakerPrediction.maximumFrameCount))
            speech.consume(latest, now: latest.analyzedAt)
        }
        guard let intervalStart = attention.attentionIntervalStart(now: latest.analyzedAt) else {
            return XCTFail("The returned frontal pose should have completed its stable hold.")
        }

        XCTAssertEqual(intervalStart, 101, accuracy: 0.000001)
        XCTAssertLessThan(speech.speechEvidenceStart(now: latest.analyzedAt) ?? .infinity, intervalStart)
        XCTAssertEqual(speech.speechEvidenceStart(now: latest.analyzedAt, notBefore: intervalStart) ?? -1,
                       intervalStart, accuracy: 0.000001)
    }

    /// The boundary is inclusive and three current-window positives remain necessary.
    func testAttentionBoundaryRequiresThreeQualifyingFramesWithoutChangingAuthorization() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        let epoch = gate.authorizationEpoch
        let firstPositive = sample.windowStartedAt + 22 * ActiveSpeakerPrediction.frameInterval
        let onlyTwoRemain = sample.windowStartedAt + 23 * ActiveSpeakerPrediction.frameInterval

        XCTAssertEqual(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: firstPositive) ?? -1,
                       firstPositive, accuracy: 0.000001)
        XCTAssertNil(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: onlyTwoRemain))
        XCTAssertTrue(gate.isAuthorized(now: sample.analyzedAt))
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        XCTAssertEqual(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: firstPositive) ?? -1,
                       firstPositive, accuracy: 0.000001)
    }

    /// Overlapping windows cannot combine two eligible frames into a false quorum.
    func testAttentionQueryDoesNotAccumulatePositivesAcrossWindows() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction(positives: [20, 23, 24])
        let boundary = first.windowStartedAt + 23 * ActiveSpeakerPrediction.frameInterval
        gate.consume(first, now: first.analyzedAt)
        XCTAssertNil(gate.speechEvidenceStart(now: first.analyzedAt, notBefore: boundary))
        let next = prediction(start: first.windowStartedAt + ActiveSpeakerPrediction.frameInterval,
                              positives: [19, 22, 23])
        gate.consume(next, now: next.analyzedAt)

        XCTAssertTrue(gate.isAuthorized(now: next.analyzedAt))
        XCTAssertNil(gate.speechEvidenceStart(now: next.analyzedAt, notBefore: boundary))
    }

    /// Invalid query times cannot weaken the gate or destroy an otherwise valid interval.
    func testAttentionQueryRejectsInvalidTimesWithoutMutatingEvidence() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        let epoch = gate.authorizationEpoch
        for boundary in [TimeInterval.nan, .infinity, -1, sample.analyzedAt + 1] {
            XCTAssertNil(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: boundary))
        }
        for now in [TimeInterval.nan, .infinity, sample.windowStartedAt - 1] {
            XCTAssertNil(gate.speechEvidenceStart(now: now, notBefore: sample.windowStartedAt))
        }

        XCTAssertNotNil(gate.speechEvidenceStart(now: sample.analyzedAt, notBefore: sample.windowStartedAt))
        XCTAssertEqual(gate.authorizationEpoch, epoch)
    }

    /// Querying recent-window positives never renews an expired prediction.
    func testAttentionQueryCannotUseExpiredEvidence() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        let staleAt = sample.analyzedAt + ActiveSpeakerEvidenceGate.Configuration().maximumPredictionAge + 0.001

        XCTAssertNil(gate.speechEvidenceStart(now: staleAt, notBefore: sample.windowStartedAt))
        gate.expire(now: staleAt)
        XCTAssertNil(gate.speechEvidenceStart(now: staleAt, notBefore: sample.windowStartedAt))
    }

    /// Repeated positive frames in overlapping windows never borrow their later analysis time.
    func testOverlapDoesNotRenewTheLifetimeOfOldPositiveFrames() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        let lastSpeakingAt = gate.latestSpeechAt ?? -1
        let next = prediction(start: first.windowStartedAt + 0.88, positives: [0, 1, 2])
        gate.consume(next, now: next.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: next.analyzedAt))
        XCTAssertEqual(gate.latestSpeechAt ?? -1, lastSpeakingAt, accuracy: 0.000001)
        let staleAt = lastSpeakingAt + 1.201
        gate.expire(now: staleAt)
        XCTAssertFalse(gate.isAuthorized(now: staleAt))
        XCTAssertNil(gate.latestSpeechAt)
    }

    /// Confirmed non-speaking output closes a live interval before its old positives expire.
    func testNegativeWindowRevokesTheCurrentInterval() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        let epoch = gate.authorizationEpoch
        let silent = prediction(start: 100.04, positives: [])
        gate.consume(silent, now: silent.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: silent.analyzedAt))
        XCTAssertNil(gate.speechEvidenceStart(now: silent.analyzedAt))
        XCTAssertNil(gate.speechEvidenceStart(now: silent.analyzedAt, notBefore: silent.windowStartedAt))
        XCTAssertGreaterThan(gate.authorizationEpoch, epoch)
    }

    /// Expiry revokes once while preserving a watermark against reanalysis of the old window.
    func testNoCallbacksExpireEvidenceWithoutRepeatedEpochChanges() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        let staleAt = sample.analyzedAt + 1
        XCTAssertFalse(gate.isAuthorized(now: staleAt))
        gate.expire(now: staleAt)
        let revokedEpoch = gate.authorizationEpoch
        gate.expire(now: staleAt + 1)
        XCTAssertEqual(gate.authorizationEpoch, revokedEpoch)
    }

    /// Fresh analysis timestamps cannot make a queued old video window current again.
    func testOldVideoWithFreshAnalysisTimeIsRejected() {
        var gate = ActiveSpeakerEvidenceGate()
        let sample = prediction(analyzedAt: 103)
        gate.consume(sample, now: 103)
        XCTAssertFalse(gate.isAuthorized(now: 103))
    }

    /// Model output cannot describe future frames or complete before its last video frame.
    func testFutureAndImpossibleAnalysisTimesAreRejected() {
        for analyzedAt in [100.95, 101.2] {
            var gate = ActiveSpeakerEvidenceGate()
            let sample = prediction(analyzedAt: analyzedAt)
            gate.consume(sample, now: 101)
            XCTAssertFalse(gate.isAuthorized(now: 101))
        }
    }

    /// Nonfinite capture metadata cannot turn model probabilities into fresh evidence.
    func testNonfiniteWindowAndAnalysisTimesFailClosed() {
        let invalidSamples = [
            prediction(start: .nan), prediction(start: .infinity), prediction(start: -1),
            prediction(analyzedAt: .nan), prediction(analyzedAt: .infinity),
        ]
        for sample in invalidSamples {
            var gate = ActiveSpeakerEvidenceGate()
            gate.consume(sample, now: 101.1)
            XCTAssertFalse(gate.isAuthorized(now: 101.1))
        }
    }

    /// A newer clip cannot carry an older analysis completion stamp in the same source.
    func testAnalysisCompletionOrderCannotMoveBackwards() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction(analyzedAt: 101.4)
        gate.consume(first, now: 101.4)
        XCTAssertTrue(gate.isAuthorized(now: 101.4))
        let outOfOrder = prediction(start: 100.04, analyzedAt: 101.3)
        gate.consume(outOfOrder, now: 101.4)
        XCTAssertFalse(gate.isAuthorized(now: 101.4))
    }

    /// A malformed array revokes prior authorization instead of preserving a stale success.
    func testWrongFrameCountFailsClosed() {
        for count in [0, 24, 26] {
            var gate = ActiveSpeakerEvidenceGate()
            let first = prediction()
            gate.consume(first, now: first.analyzedAt)
            let invalid = prediction(start: 100.04, av: Array(repeating: 0.99, count: count))
            gate.consume(invalid, now: invalid.analyzedAt)
            XCTAssertFalse(gate.isAuthorized(now: invalid.analyzedAt))
        }
    }

    /// NaN, infinity, and out-of-range outputs must be rejected without clamping.
    func testInvalidProbabilitiesFailClosed() {
        for invalid in [Float.nan, Float.infinity, -0.01, 1.01] {
            for visualBranch in [false, true] {
                var gate = ActiveSpeakerEvidenceGate()
                var av = probabilities(at: [22, 23, 24])
                var visual = av
                if visualBranch { visual[24] = invalid } else { av[24] = invalid }
                let sample = prediction(av: av, visual: visual)
                gate.consume(sample, now: sample.analyzedAt)
                XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
            }
        }
    }

    /// Replayed or out-of-order windows revoke admission and cannot reset their watermark.
    func testReplayedWindowCannotReviveAnOldEpoch() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        gate.consume(first, now: first.analyzedAt + 0.01)
        XCTAssertFalse(gate.isAuthorized(now: first.analyzedAt + 0.01))
        gate.consume(first, now: first.analyzedAt + 0.02)
        XCTAssertFalse(gate.isAuthorized(now: first.analyzedAt + 0.02))
        let newer = prediction(start: 100.04)
        gate.consume(newer, now: newer.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: newer.analyzedAt))
    }

    /// A source change creates a new interval, and delayed results from the old source stay invalid.
    func testSourceEpochCannotMoveBackwards() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction(epoch: 2)
        gate.consume(first, now: first.analyzedAt)
        let epoch = gate.authorizationEpoch
        let replacement = prediction(start: 100.04, epoch: 3)
        gate.consume(replacement, now: replacement.analyzedAt)
        XCTAssertGreaterThan(gate.authorizationEpoch, epoch)
        XCTAssertEqual(gate.speechEvidenceStart(now: replacement.analyzedAt, notBefore: 0) ?? -1,
                       replacement.windowStartedAt + 22 * ActiveSpeakerPrediction.frameInterval,
                       accuracy: 0.000001)
        let delayed = prediction(start: 100.08, epoch: 2)
        gate.consume(delayed, now: delayed.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: delayed.analyzedAt))
        XCTAssertNil(gate.speechEvidenceStart(now: delayed.analyzedAt, notBefore: 0))
        let valid = prediction(start: 100.12, epoch: 3)
        gate.consume(valid, now: valid.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: valid.analyzedAt))
    }

    /// A malformed result from a newer source cannot cause fallback to an older source.
    func testNewSourceFailureDoesNotRestoreOldSource() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction(epoch: 2)
        gate.consume(first, now: first.analyzedAt)
        let failedNewSource = prediction(start: 100.04, epoch: 3, av: [])
        gate.consume(failedNewSource, now: failedNewSource.analyzedAt)
        let delayedOldSource = prediction(start: 100.08, epoch: 2)
        gate.consume(delayedOldSource, now: delayedOldSource.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: delayedOldSource.analyzedAt))
    }

    /// Warm reset permits old context but counts only new-utterance positive frames.
    func testWarmResetRequiresNewPositivesBeyondItsBoundary() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        gate.reset(notBefore: 100.99)
        XCTAssertFalse(gate.isAuthorized(now: 101))
        XCTAssertNil(gate.speechEvidenceStart(now: 101, notBefore: 0))
        let onlyOneNewPositive = prediction(start: 100.04)
        gate.consume(onlyOneNewPositive, now: onlyOneNewPositive.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: onlyOneNewPositive.analyzedAt))
        let newSpeech = prediction(start: 100.12)
        gate.consume(newSpeech, now: newSpeech.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: newSpeech.analyzedAt))
        XCTAssertGreaterThanOrEqual(gate.speechEvidenceStart(now: newSpeech.analyzedAt) ?? 0, 100.99)
        XCTAssertGreaterThanOrEqual(gate.speechEvidenceStart(now: newSpeech.analyzedAt, notBefore: 0) ?? 0, 100.99)
    }

    /// Even a reset boundary inside the old window cannot permit reanalysis of that window.
    func testWarmResetPreservesPredictionReplayProtection() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        gate.reset(notBefore: 100.9)
        gate.consume(first, now: first.analyzedAt + 0.01)
        XCTAssertFalse(gate.isAuthorized(now: first.analyzedAt + 0.01))
        XCTAssertNil(gate.speechEvidenceStart(now: first.analyzedAt + 0.01, notBefore: 0))
        let next = prediction(start: 100.04)
        gate.consume(next, now: next.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: next.analyzedAt))
    }

    /// Resetting cannot lower the temporal boundary and revive context from the previous sentence.
    func testResetBoundaryIsMonotonic() {
        var gate = ActiveSpeakerEvidenceGate()
        gate.reset(notBefore: 101)
        gate.reset(notBefore: 100)
        let oldSpeech = prediction(start: 100.03)
        gate.consume(oldSpeech, now: oldSpeech.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: oldSpeech.analyzedAt))
    }

    /// A gap beyond the old evidence lifetime begins a new onset and authorization epoch.
    func testSeparatedSpeechCannotInheritThePreviousOnset() {
        var gate = ActiveSpeakerEvidenceGate()
        let first = prediction()
        gate.consume(first, now: first.analyzedAt)
        let onset = gate.speechEvidenceStart(now: first.analyzedAt) ?? 0
        let epoch = gate.authorizationEpoch
        let later = prediction(start: 102)
        gate.consume(later, now: later.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: later.analyzedAt))
        XCTAssertGreaterThan(gate.speechEvidenceStart(now: later.analyzedAt) ?? 0, onset)
        XCTAssertGreaterThan(gate.authorizationEpoch, epoch)
    }

    /// Invalid reset times suspend admission until an explicit valid reset repairs the boundary.
    func testInvalidResetTimeCannotAuthorize() {
        var gate = ActiveSpeakerEvidenceGate()
        gate.reset(notBefore: .nan)
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
        gate.reset(notBefore: 100)
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertTrue(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// Neither modality can be disabled through an invalid zero threshold.
    func testInvalidConfigurationDoesNotAuthorize() {
        var configuration = ActiveSpeakerEvidenceGate.Configuration()
        configuration.visualSpeakingThreshold = 0
        var gate = ActiveSpeakerEvidenceGate(configuration: configuration)
        let sample = prediction()
        gate.consume(sample, now: sample.analyzedAt)
        XCTAssertFalse(gate.isAuthorized(now: sample.analyzedAt))
    }

    /// Builds a fixed model window with explicit frame times and optional modality corruption.
    ///
    /// Args:
    ///   start: Actual first video-frame uptime.
    ///   epoch: Monotonic identity of the synchronized capture source.
    ///   positives: Joint high-probability frame indices when arrays are not supplied.
    ///   analyzedAt: Analysis completion time, defaulting shortly after the last frame.
    ///   av: Optional audiovisual array used to construct malformed or mismatched cases.
    ///   visual: Optional visual-only array for the same frame positions.
    /// Returns:
    ///   A deterministic prediction without loading any model or opening any device.
    private func prediction(
        start: TimeInterval = 100, epoch: Int = 1, positives: [Int] = [22, 23, 24],
        analyzedAt: TimeInterval? = nil, av: [Float]? = nil, visual: [Float]? = nil
    ) -> ActiveSpeakerPrediction {
        ActiveSpeakerPrediction(
            windowStartedAt: start, avSpeaking: av ?? probabilities(at: positives),
            visualSpeaking: visual ?? probabilities(at: positives),
            analyzedAt: analyzedAt ?? start + 1.015 + 0.02, sourceEpoch: epoch
        )
    }

    /// Supplies one branch's high and low probabilities at known video-frame indices.
    ///
    /// Args:
    ///   indices: Frames that the synthetic model considers speaking.
    /// Returns:
    ///   Exactly 25 finite model probabilities.
    private func probabilities(at indices: [Int]) -> [Float] {
        (0..<25).map { indices.contains($0) ? 0.99 : 0.05 }
    }
}
