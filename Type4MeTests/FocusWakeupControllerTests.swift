import XCTest
import os
@testable import Type4Me

final class FocusWakeupControllerTests: XCTestCase {
    /// Reopening a stopped stream retains its wait message until audio returns or the user stops.
    @MainActor
    func testQuietCalibrationKeepsRecoveryGuidanceUntilAudioResumes() {
        let state = AppState()
        let controller = FocusWakeupController(appState: state, session: RecognitionSession())
        controller.consumeQuietWaitingAudioForTesting(rms: 20, startedAt: 0, now: 0.02, hasAttention: false)
        controller.interruptQuietCalibrationForTesting()
        XCTAssertEqual(Double(state.quietCalibrationSecondsRemaining), 1.5)
        XCTAssertEqual(state.quietCalibrationPauseReason, .audioUnavailable)
        controller.consumeQuietWaitingAudioForTesting(rms: 20, startedAt: 1, now: 1.02, hasAttention: false)
        XCTAssertNil(state.quietCalibrationPauseReason)
        controller.interruptQuietCalibrationForTesting()
        controller.stop()
        XCTAssertEqual(state.quietCalibrationSecondsRemaining, 0)
        XCTAssertNil(state.quietCalibrationPauseReason)
    }

    /// A missing stream or excluded speech replaces the seconds with an explicit wait reason.
    func testQuietCalibrationInterruptionReasonsClearAfterRecovery() {
        XCTAssertEqual(FocusWakeupController.quietCalibrationPauseReason(
            remainingFrames: 75, lastFrameAt: nil, now: 5, speechDetected: false
        ), .audioUnavailable)
        XCTAssertEqual(FocusWakeupController.quietCalibrationPauseReason(
            remainingFrames: 75, lastFrameAt: 3, now: 5, speechDetected: true
        ), .audioUnavailable)
        XCTAssertEqual(FocusWakeupController.quietCalibrationPauseReason(
            remainingFrames: 75, lastFrameAt: 5, now: 5, speechDetected: true
        ), .speech)
        XCTAssertNil(FocusWakeupController.quietCalibrationPauseReason(
            remainingFrames: 75, lastFrameAt: 5, now: 5, speechDetected: false
        ))
        XCTAssertNil(FocusWakeupController.quietCalibrationPauseReason(
            remainingFrames: 0, lastFrameAt: nil, now: 5, speechDetected: true
        ))
    }

    /// Losing gaze midway through calibration must not freeze its remaining audio duration.
    @MainActor
    func testQuietCalibrationContinuesWhenAttentionDisappears() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        var recordingRequests = 0
        controller.onRecordingStartRequested = { _, _, _, _ in recordingRequests += 1; return true }
        for index in 0..<75 {
            let startedAt = Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: 20, startedAt: startedAt, now: startedAt + 0.02, hasAttention: index < 50
            )
            if index == 49 { XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 25) }
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
        XCTAssertEqual(recordingRequests, 0, "Ambient collection must never authorize recording")
    }

    /// Normal audio can calibrate without gaze, but loud audio still cannot bypass admission.
    @MainActor
    func testQuietCalibrationWithoutAttentionCannotStartRecording() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        var recordingRequests = 0
        controller.onRecordingStartRequested = { _, _, _, _ in recordingRequests += 1; return true }
        for index in 0..<100 {
            let startedAt = Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: index < 75 ? 20 : 2_000, startedAt: startedAt,
                now: startedAt + 0.02, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
        XCTAssertEqual(recordingRequests, 0)
    }

    /// Delayed or timestamp-less audio cannot fill a calibration merely to finish its countdown.
    @MainActor
    func testQuietCalibrationRejectsMissingAndStaleAudio() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        for index in 0..<75 {
            controller.consumeQuietWaitingAudioForTesting(
                rms: 20, startedAt: index.isMultiple(of: 2) ? .nan : 0,
                now: 30, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 75)
        XCTAssertEqual(controller.preRollFrameCountForTesting, 0,
                       "Missing production timing becomes NaN and cannot enter visual pre-roll")
    }

    /// Late speech evidence still removes contaminated samples before recording can begin.
    @MainActor
    func testQuietCalibrationExcludesSpeechBeforeCheckingRecordingAdmission() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        var recordingRequests = 0
        controller.onRecordingStartRequested = { _, _, _, _ in recordingRequests += 1; return true }
        for index in 0..<75 {
            let startedAt = Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: index < 65 ? 20 : 800, startedAt: startedAt, now: startedAt + 0.02, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
        controller.consumeQuietWaitingAudioForTesting(
            rms: 800, startedAt: 1.5, now: 1.52, hasAttention: true, speechStartedAt: 1.3
        )
        let missing = controller.quietCalibrationRemainingForTesting
        XCTAssertGreaterThanOrEqual(missing, 10)
        for index in 0..<missing {
            let startedAt = 4 + Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: 20, startedAt: startedAt, now: startedAt + 0.02, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
        XCTAssertEqual(recordingRequests, 0)
    }

    /// A newly selected microphone must collect its own full window of ambient audio.
    @MainActor
    func testQuietCalibrationDeviceChangeDiscardsOldSamples() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())
        for index in 0..<50 {
            let startedAt = Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: 800, startedAt: startedAt, now: startedAt + 0.02, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 25)
        controller.inputDeviceDidChange()
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 75)
        for index in 0..<75 {
            let startedAt = 2 + Double(index) * 0.02
            controller.consumeQuietWaitingAudioForTesting(
                rms: 20, startedAt: startedAt, now: startedAt + 0.02, hasAttention: false
            )
        }
        XCTAssertEqual(controller.quietCalibrationRemainingForTesting, 0)
    }

    /// Unknown focus may retain a warm monitor but cannot start a new utterance without Look enabled.
    @MainActor
    func testUnknownFocusCannotStartWithoutLookToSpeak() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())

        XCTAssertFalse(controller.automaticAdmissionForTesting(hasFocus: false, retainingUnknownFocus: false))
        XCTAssertFalse(controller.automaticAdmissionForTesting(hasFocus: true, retainingUnknownFocus: true))
        XCTAssertTrue(controller.automaticAdmissionForTesting(hasFocus: true, retainingUnknownFocus: false))
    }

    /// Queued starts need fresh focus evidence even when visual gating is disabled.
    @MainActor
    func testUnclaimedStartRequiresKnownFocus() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())

        XCTAssertFalse(controller.pendingFocusValidationForTesting(hasKnownFocus: false, isSameControl: true))
        XCTAssertTrue(controller.pendingFocusValidationForTesting(hasKnownFocus: true, isSameControl: true))
    }

    /// Two controls with identical process, role, and labels cannot authorize each other's queued start.
    @MainActor
    func testUnclaimedStartRejectsDifferentControlWithIdenticalMetadata() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())

        XCTAssertFalse(controller.pendingFocusValidationForTesting(hasKnownFocus: true, isSameControl: false))
    }

    /// A claimed sentence can finish after focus or gaze moves away from its start position.
    @MainActor
    func testClaimedSentenceDoesNotReapplyStartFocusGate() {
        let controller = FocusWakeupController(appState: AppState(), session: RecognitionSession())

        XCTAssertTrue(controller.pendingFocusValidationForTesting(
            hasKnownFocus: false, isSameControl: false, alreadyClaimed: true
        ))
    }

    /// Releasing capture must not cancel the delivery task still finishing ASR or polishing.
    @MainActor
    func testCaptureReleaseKeepsFinishingDeliveryWorkerAlive() async {
        let appState = AppState()
        let controller = FocusWakeupController(appState: appState, session: RecognitionSession())
        let entered = expectation(description: "delivery worker is finishing")
        let resume = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            await withCheckedContinuation { continuation in
                resume.withLock { $0 = continuation }
                entered.fulfill()
            }
            cancelled.withLock { $0 = Task.isCancelled }
        }
        await fulfillment(of: [entered], timeout: 2)
        controller.attachExternalAudioDeliveryForTesting(task)
        controller.sessionDidFinish()
        XCTAssertLessThanOrEqual(controller.rearmDeadlineForTesting, Date(),
                                 "Normal automatic capture release must not impose another cooldown")
        resume.withLock { $0?.resume(); $0 = nil }
        await task.value
        XCTAssertFalse(cancelled.withLock { $0 }, "Microphone release must not cancel the previous recognition/polishing task")
    }

    /// Explicit shutdown must still cancel capture delivery instead of retaining a stale worker.
    @MainActor
    func testExplicitStopStillCancelsDeliveryWorker() async {
        let appState = AppState()
        let controller = FocusWakeupController(appState: appState, session: RecognitionSession())
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let task = Task { cancelled.withLock { $0 = Task.isCancelled } }
        controller.attachExternalAudioDeliveryForTesting(task)
        controller.stop()
        await task.value
        XCTAssertTrue(cancelled.withLock { $0 })
    }

    /// Changing devices during a sentence defers recovery and preserves its finishing delivery.
    @MainActor
    func testDeviceChangeDefersUntilSentenceReleasesCapture() async {
        let appState = AppState()
        let controller = FocusWakeupController(appState: appState, session: RecognitionSession())
        let entered = expectation(description: "delivery owns original sentence")
        let resume = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            await withCheckedContinuation { continuation in
                resume.withLock { $0 = continuation }
                entered.fulfill()
            }
            cancelled.withLock { $0 = Task.isCancelled }
        }
        await fulfillment(of: [entered], timeout: 2)
        controller.attachExternalAudioDeliveryForTesting(task)
        controller.inputDeviceDidChange()
        controller.inputDeviceDidChange()
        XCTAssertTrue(controller.hasPendingMonitoringRecoveryForTesting)
        XCTAssertFalse(cancelled.withLock { $0 })
        controller.sessionDidFinish()
        XCTAssertFalse(controller.hasPendingMonitoringRecoveryForTesting)
        resume.withLock { $0?.resume(); $0 = nil }
        await task.value
        XCTAssertFalse(cancelled.withLock { $0 })
    }

    func testExternalAudioHandoffCapacityCoversSharedStartWait() {
        let configuredSafetyFrames = 25
        let capacity = FocusExternalAudioHandoffCapacityPolicy.frameCapacity(
            preRollFrames: configuredSafetyFrames
        )
        let expectedWaitFrames = Int(ceil(
            FocusExternalAudioHandoffCapacityPolicy.sharedRecordingStartWaitSeconds
                * 1_000
                / Double(AudioCaptureEngine.frameDurationMs)
        ))

        XCTAssertEqual(capacity, expectedWaitFrames + configuredSafetyFrames)
        XCTAssertGreaterThanOrEqual(
            Double(capacity * AudioCaptureEngine.frameDurationMs) / 1_000,
            FocusExternalAudioHandoffCapacityPolicy.sharedRecordingStartWaitSeconds
        )
    }

    func testExternalAudioHandoffCapacityAddsConfiguredSafetyMargin() {
        let capacity = FocusExternalAudioHandoffCapacityPolicy.frameCapacity(
            preRollFrames: 200,
            startWaitSeconds: 3,
            frameDurationMs: 20
        )

        XCTAssertEqual(capacity, 350)
    }

    func testExternalAudioHandoffCapacityRoundsUpPartialFrame() {
        let capacity = FocusExternalAudioHandoffCapacityPolicy.frameCapacity(
            preRollFrames: 0,
            startWaitSeconds: 0.101,
            frameDurationMs: 20
        )

        XCTAssertEqual(capacity, 6)
    }

    func testExternalAudioHandoffBuffersThenSwitchesToDirectDelivery() {
        var handoff = FocusExternalAudioHandoffBuffer()
        let first = Data([1])
        let second = Data([2])
        let direct = Data([3])

        handoff.beginBuffering(maxBufferedFrames: 3)

        XCTAssertEqual(handoff.route(first), .buffered)
        XCTAssertEqual(handoff.route(second), .buffered)
        let generation = handoff.claimDirectDelivery()
        XCTAssertEqual(handoff.route(direct), .queuedForDirectDelivery)
        XCTAssertEqual(handoff.phase, .direct)
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation!), .audio(first))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation!), .audio(second))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation!), .audio(direct))
        XCTAssertNil(handoff.takeNextDelivery(ownerGeneration: generation!))
    }

    func testExternalAudioHandoffQueuesFramesAfterAtomicClaimExactlyOnce() {
        var handoff = FocusExternalAudioHandoffBuffer()
        let beforeClaim = Data([1])
        let afterClaim = Data([2])
        let nextLiveFrame = Data([3])

        handoff.beginBuffering(maxBufferedFrames: 3)
        XCTAssertEqual(handoff.route(beforeClaim), .buffered)
        let generation = handoff.claimDirectDelivery()!
        XCTAssertEqual(handoff.route(afterClaim), .queuedForDirectDelivery)
        XCTAssertEqual(handoff.route(nextLiveFrame), .queuedForDirectDelivery)

        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation), .audio(beforeClaim))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation), .audio(afterClaim))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation), .audio(nextLiveFrame))
        XCTAssertNil(handoff.takeNextDelivery(ownerGeneration: generation))
    }

    func testFacePresenceUsesTheClaimedGenerationAndSharesAudioDeliveryOrder() throws {
        var handoff = FocusExternalAudioHandoffBuffer()
        handoff.beginBuffering(maxBufferedFrames: 2)
        XCTAssertFalse(handoff.routeFacePresence(false, at: 1, maximumAge: 0.45))
        XCTAssertEqual(handoff.route(Data([1])), .buffered)
        let owner = try XCTUnwrap(handoff.claimDirectDelivery())
        XCTAssertTrue(handoff.routeFacePresence(false, at: 2, maximumAge: 0.45))
        XCTAssertEqual(handoff.route(Data([2])), .queuedForDirectDelivery)
        XCTAssertTrue(handoff.routeFacePresence(nil, at: 3, maximumAge: 0.45))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: owner), .audio(Data([1])))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: owner), .facePresence(false, capturedAt: 2, maximumAge: 0.45))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: owner), .audio(Data([2])))
        handoff.reset()
        XCTAssertNil(handoff.takeNextDelivery(ownerGeneration: owner))
    }

    func testExternalAudioHandoffUsesConfiguredFrameLimit() {
        var handoff = FocusExternalAudioHandoffBuffer()
        let dropped = Data([1])
        let retainedFirst = Data([2])
        let retainedSecond = Data([3])

        handoff.beginBuffering(maxBufferedFrames: 2)
        XCTAssertEqual(handoff.route(dropped), .buffered)
        XCTAssertEqual(handoff.route(retainedFirst), .buffered)
        XCTAssertEqual(handoff.route(retainedSecond), .buffered)

        let generation = handoff.claimDirectDelivery()!
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation), .audio(retainedFirst))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: generation), .audio(retainedSecond))
        XCTAssertNil(handoff.takeNextDelivery(ownerGeneration: generation))
    }

    func testExternalAudioHandoffResetInvalidatesOldDeliveryGeneration() {
        var handoff = FocusExternalAudioHandoffBuffer()
        handoff.beginBuffering(maxBufferedFrames: 2)
        XCTAssertEqual(handoff.route(Data([1])), .buffered)
        let oldGeneration = handoff.claimDirectDelivery()!

        handoff.reset()
        handoff.beginBuffering(maxBufferedFrames: 2)
        XCTAssertEqual(handoff.route(Data([2])), .buffered)
        let newGeneration = handoff.claimDirectDelivery()!

        XCTAssertTrue(handoff.bufferedFrames.isEmpty)
        XCTAssertNil(handoff.takeNextDelivery(ownerGeneration: oldGeneration))
        XCTAssertEqual(handoff.takeNextDelivery(ownerGeneration: newGeneration), .audio(Data([2])))
    }

    func testShouldRestoreFocusWaitingWhenMonitorIsRunningAndPanelHidden() {
        let now = Date(timeIntervalSinceReferenceDate: 100)

        let shouldRestore = FocusWakeupController.shouldRestoreFocusWaitingUI(
            isMonitoringAudio: true,
            isFocusRecording: false,
            isManualRecordingPaused: false,
            hasCurrentFocus: true,
            rearmBlockedUntil: Date(timeIntervalSinceReferenceDate: 99),
            now: now,
            barPhase: .hidden
        )

        XCTAssertTrue(shouldRestore)
    }

    func testShouldReopenWhenMonitorStartedButNoFramesArrived() {
        let startedAt = Date(timeIntervalSinceReferenceDate: 100)
        let now = Date(timeIntervalSinceReferenceDate: 101.2)

        let shouldReopen = FocusWakeupController.shouldReopenAudioMonitor(
            isMonitoringAudio: true,
            noFrameReopen: 1.0,
            lastFrameAt: nil,
            monitorStartedAt: startedAt,
            now: now
        )

        XCTAssertTrue(shouldReopen)
    }

    func testShouldNotReopenBeforeNoFrameTimeout() {
        let startedAt = Date(timeIntervalSinceReferenceDate: 100)
        let now = Date(timeIntervalSinceReferenceDate: 100.5)

        let shouldReopen = FocusWakeupController.shouldReopenAudioMonitor(
            isMonitoringAudio: true,
            noFrameReopen: 1.0,
            lastFrameAt: nil,
            monitorStartedAt: startedAt,
            now: now
        )

        XCTAssertFalse(shouldReopen)
    }

    func testShouldReopenFromLastFrameTimestampWhenFramesPreviouslyArrived() {
        let startedAt = Date(timeIntervalSinceReferenceDate: 100)
        let lastFrameAt = Date(timeIntervalSinceReferenceDate: 102)
        let now = Date(timeIntervalSinceReferenceDate: 103.1)

        let shouldReopen = FocusWakeupController.shouldReopenAudioMonitor(
            isMonitoringAudio: true,
            noFrameReopen: 1.0,
            lastFrameAt: lastFrameAt,
            monitorStartedAt: startedAt,
            now: now
        )

        XCTAssertTrue(shouldReopen)
    }

    func testSpeechProfileGentlyLiftsStartThreshold() {
        let threshold = FocusWakeupController.speechProfileStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: 10_500,
            minGap: 200,
            blend: 0.25
        )

        XCTAssertEqual(threshold, 3_000)
    }

    func testSpeechProfileIsIgnoredWhenTooCloseToNoise() {
        let threshold = FocusWakeupController.speechProfileStartThreshold(
            noiseThreshold: 1_000,
            speechLowRMS: 1_100,
            minGap: 200,
            blend: 0.25
        )

        XCTAssertEqual(threshold, 1_000)
    }

    func testSpeechProfileBlendCanBeConfigured() {
        let threshold = FocusWakeupController.speechProfileStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: 10_500,
            minGap: 200,
            blend: 0.35
        )

        XCTAssertEqual(threshold, 4_000)
    }

    func testSpeechProfileThresholdFallsBackToNoiseWithoutProfile() {
        let threshold = FocusWakeupController.speechProfileStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: nil,
            minGap: 200,
            blend: 0.35
        )

        XCTAssertEqual(threshold, 500)
    }

    func testFalseStartProfileMovesThresholdAboveLearnedNoise() {
        let threshold = FocusWakeupController.learnedStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: 10_500,
            falseStartHighRMS: 4_200,
            minGap: 200,
            blend: 0.25,
            falseStartMargin: 200,
            falseStartCapBlend: 0.6,
            coldStartCapMultiplier: 2
        )

        XCTAssertEqual(threshold, 4_400)
    }

    func testFalseStartProfileCannotCrossSpeechSideCap() {
        let threshold = FocusWakeupController.learnedStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: 10_500,
            falseStartHighRMS: 9_000,
            minGap: 200,
            blend: 0.25,
            falseStartMargin: 200,
            falseStartCapBlend: 0.6,
            coldStartCapMultiplier: 2
        )

        XCTAssertEqual(threshold, 6_500)
    }

    func testFalseStartProfileIsCappedDuringColdStart() {
        let threshold = FocusWakeupController.learnedStartThreshold(
            noiseThreshold: 500,
            speechLowRMS: nil,
            falseStartHighRMS: 2_000,
            minGap: 200,
            blend: 0.25,
            falseStartMargin: 200,
            falseStartCapBlend: 0.6,
            coldStartCapMultiplier: 2
        )

        XCTAssertEqual(threshold, 1_000)
    }

    func testFocusWakeupDefaultsToVoicePolishMode() {
        let mode = FocusWakeupController.resolvedFocusWakeupMode(
            modes: ProcessingMode.defaults,
            storedModeId: nil,
            provider: .volcano
        )

        XCTAssertEqual(mode.id, ProcessingMode.formalWritingId)
    }

    func testFocusWakeupUsesStoredTextMode() {
        let mode = FocusWakeupController.resolvedFocusWakeupMode(
            modes: ProcessingMode.defaults,
            storedModeId: ProcessingMode.promptOptimizeId.uuidString,
            provider: .volcano
        )

        XCTAssertEqual(mode.id, ProcessingMode.promptOptimizeId)
    }

    func testFocusWakeupRejectsAgentRouterMode() {
        let mode = FocusWakeupController.resolvedFocusWakeupMode(
            modes: ProcessingMode.defaults,
            storedModeId: ProcessingMode.agentRouterModeId.uuidString,
            provider: .volcano
        )

        XCTAssertEqual(mode.id, ProcessingMode.formalWritingId)
    }

    func testFocusWakeupFallsBackToDirectWhenVoicePolishIsMissing() {
        let mode = FocusWakeupController.resolvedFocusWakeupMode(
            modes: [.direct],
            storedModeId: nil,
            provider: .volcano
        )

        XCTAssertEqual(mode.id, ProcessingMode.directId)
    }

}
