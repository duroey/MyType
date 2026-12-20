import CoreMedia
import XCTest
@testable import Type4Me

/// Deterministic visual-policy coverage; these tests never open camera or audio input.
final class LookToSpeakGateTests: XCTestCase {
    func testCameraFormatMatchesModelCadenceBeforeChoosingTheSmallestUsableFrame() {
        func mode(_ width: Int32, _ height: Int32, fps: Int32) -> LookToSpeakCameraFormat {
            .init(width: width, height: height, frameDuration: CMTime(value: 1, timescale: fps))
        }
        let target = CMTime(value: 1, timescale: 25)
        let vga = mode(640, 480, fps: 30)
        XCTAssertTrue(vga.isPreferred(to: mode(320, 240, fps: 25), target: target))
        XCTAssertTrue(vga.isPreferred(to: mode(1920, 1080, fps: 30), target: target))
        XCTAssertTrue(vga.isPreferred(to: mode(1280, 720, fps: 60), target: target))
        XCTAssertTrue(mode(1280, 720, fps: 25).isPreferred(to: vga, target: target))
        XCTAssertTrue(vga.isPreferred(to: mode(640, 480, fps: 15), target: target))
        XCTAssertTrue(mode(320, 240, fps: 30).isPreferred(to: mode(160, 120, fps: 30), target: target))
        XCTAssertTrue(mode(1280, 720, fps: 60).isPreferred(to: vga, target: nil))
        let fractional = LookToSpeakCameraFormat(width: 640, height: 480, frameDuration: CMTime(value: 1001, timescale: 30_000))
        XCTAssertTrue(fractional.isPreferred(to: vga, target: target))
    }

    func testCaptureRateKeepsTheSameRealModelFrameGridAcrossSupportedRanges() {
        func interval(_ fps: Int32) -> CMTime { CMTime(value: 1, timescale: fps) }
        let continuous = [interval(30)...interval(15)]
        XCTAssertEqual(LookToSpeakCameraFormat.frameDuration(in: continuous, target: interval(25)), interval(25))
        XCTAssertEqual(LookToSpeakCameraFormat.frameDuration(in: continuous, target: nil), interval(30))
        let discrete = [interval(60)...interval(60), interval(30)...interval(30), interval(15)...interval(15)]
        XCTAssertEqual(LookToSpeakCameraFormat.frameDuration(in: discrete, target: interval(25)), interval(30))
        XCTAssertEqual(LookToSpeakCameraFormat.frameDuration(in: [interval(20)...interval(10)], target: interval(25)), interval(20))
        XCTAssertNil(LookToSpeakCameraFormat.frameDuration(in: [], target: interval(25)))
    }

    func testVerifiedFocusSlowsLandmarksUntilAFreshAudibleFrameWithoutAdmittingSpeech() {
        var activity = LookToSpeakSpeechActivity()
        let config = LookToSpeakSettings.Configuration()
        XCTAssertEqual(activity.phase(verifiedGaze: false, now: 10), .responsive)
        XCTAssertEqual(activity.phase(verifiedGaze: true, now: 10), .verifiedQuiet)
        activity.observe(rms: 20, floor: 60, capturedAt: 10, now: 10)
        XCTAssertEqual(activity.phase(verifiedGaze: true, now: 10), .verifiedQuiet)
        activity.observe(rms: 20, floor: 15, capturedAt: 10, now: 10)
        XCTAssertEqual(activity.phase(verifiedGaze: true, now: 10).analysisRate(for: config), config.cameraFramesPerSecond)
        activity.observe(rms: 80, floor: 60, capturedAt: 11, now: 10.1)
        activity.observe(rms: 80, floor: 60, capturedAt: 9, now: 10.1)
        XCTAssertEqual(activity.phase(verifiedGaze: true, now: 10.4), .responsive)
        XCTAssertEqual(activity.phase(verifiedGaze: true, now: 10.5), .verifiedQuiet)
    }

    func testSettledGazeStaysReadyBetweenQuietChecksAndFocusUsesTheNextFrame() {
        let config = LookToSpeakSettings.Configuration()
        let slow = LookToSpeakCameraPhase.verifiedQuiet.analysisRate(for: config)
        XCTAssertEqual(slow, 6.25)
        XCTAssertEqual(LookToSpeakCameraPhase.responsive.analysisRate(for: config), config.cameraFramesPerSecond)
        var cadence = LookToSpeakAnalysisCadence()
        var gate = LookToSpeakGate(configuration: config)
        gate.start(now: 100)
        for index in 0..<4 {
            let time = 100 + Double(index) / 25
            gate.consume(observation(at: time), now: time, hasOwnerCrop: true)
        }
        for index in 0...75 {
            let time = 100.16 + Double(index) / 25
            if cadence.shouldAnalyze(at: time, framesPerSecond: slow) {
                gate.consume(observation(at: time), now: time, hasOwnerCrop: true)
            }
            XCTAssertTrue(gate.hasVerifiedGaze(now: time))
        }
        let focus = 103.18
        gate.prepareForNextUtterance(now: focus)
        XCTAssertTrue(gate.hasVerifiedGaze(now: focus))
        cadence.analyzeNextFrame()
        XCTAssertTrue(cadence.shouldAnalyze(at: focus + 0.02, framesPerSecond: config.cameraFramesPerSecond))
        XCTAssertFalse(cadence.shouldAnalyze(at: focus + 0.02, framesPerSecond: config.cameraFramesPerSecond))
        XCTAssertFalse(gate.hasVerifiedGaze(now: focus + config.visualMaximumAge))
        var strict = config
        strict.visualMaximumAge = 0.15
        XCTAssertEqual(LookToSpeakCameraPhase.verifiedQuiet.analysisRate(for: strict), strict.cameraFramesPerSecond)
    }

    /// Visible progress requires both distinct samples and their real stable duration.
    func testCalibrationProgressUsesMeasuredSamplesAndElapsedCaptureTime() {
        var gate = LookToSpeakGate(configuration: testConfiguration())
        gate.start(now: 10, enrollingOwner: true)
        XCTAssertEqual(gate.calibrationProgress, 0)
        gate.consume(observation(at: 10), now: 10)
        XCTAssertEqual(gate.calibrationProgress, 0)
        gate.consume(observation(at: 10.125), now: 10.125)
        XCTAssertEqual(gate.calibrationProgress, 0.5, accuracy: 0.000001)
        for _ in 0..<8 { gate.consume(observation(at: 10.125), now: 10.125) }
        XCTAssertEqual(gate.calibrationProgress, 0.5, accuracy: 0.000001)
        XCTAssertFalse(gate.hasReference)
        gate.consume(observation(at: 10.25), now: 10.25)
        XCTAssertEqual(gate.calibrationProgress, 1)
        XCTAssertTrue(gate.hasReference)
        gate.stop()
        XCTAssertEqual(gate.calibrationProgress, 1)
        XCTAssertFalse(gate.isAttentive(now: 10.25))
    }

    func testOwnerEnrollmentRequiresANewStablePoseAfterTheTrackedFaceChanges() {
        var gate = LookToSpeakGate(configuration: testConfiguration())
        gate.start(now: 10, enrollingOwner: true)
        for epoch in 0...1 {
            let start = 10 + Double(epoch) * 0.375
            for index in 0...2 {
                let time = start + Double(index) * 0.125
                var face = observation(at: time)
                face.sourceEpoch = epoch
                face.ownerMatched = false
                gate.consume(face, now: time)
                XCTAssertEqual(gate.hasReference, index == 2)
            }
        }
    }

    /// Missing or side-facing images never fill the calibration progress indicator.
    func testMissingAndSideFacingFramesCannotCompleteProgress() {
        var gate = LookToSpeakGate(configuration: testConfiguration())
        gate.start(now: 10)
        gate.expire(now: 10.1)
        XCTAssertEqual(gate.calibrationProgress, 0)
        for index in 0..<8 {
            let now = 10.125 + Double(index) * 0.125
            gate.consume(observation(at: now, yaw: 0.9), now: now)
            XCTAssertEqual(gate.calibrationProgress, 0)
        }
        XCTAssertFalse(gate.hasReference)
    }

    /// A qualified interval starts at the first continuously matching pose, before its hold completes.
    func testAttentionIntervalIncludesTheStableHoldBeforeReadiness() {
        var gate = LookToSpeakGate(configuration: testConfiguration())
        gate.start(now: 10)
        for index in 0...2 {
            let time = 10 + Double(index) * 0.125
            gate.consume(observation(at: time), now: time)
        }
        XCTAssertTrue(gate.hasReference)
        XCTAssertEqual(gate.attentionIntervalStart(now: 10.25), 10)
        gate.consume(observation(at: 10.375), now: 10.375)
        XCTAssertEqual(gate.attentionIntervalStart(now: 10.375), 10)
        gate.consume(observation(at: 10.5), now: 10.5)

        XCTAssertEqual(gate.attentionIntervalStart(now: 10.5), 10)
        XCTAssertFalse(gate.allowsAutomaticStart(now: 10.5))
        gate.consume(observation(at: 10.625), now: 10.625)
        XCTAssertEqual(gate.attentionIntervalStart(now: 10.625), 10)
    }

    func testColdCalibrationKeepsOriginalSpeechUnlessTheSourceIsInterrupted() throws {
        for interrupted in [false, true] {
            var gate = LookToSpeakGate()
            gate.start(now: 10)
            for (i, mouth) in [0.04, 0.04, 0.12, 0.12, 0.04, 0.04, 0.04, 0.04].enumerated() {
                let time = 10 + Double(i) / 8
                gate.consume(observation(at: time, mouth: mouth), now: time, hasOwnerCrop: true)
                XCTAssertEqual(gate.isAttentive(now: time), i >= 3)
                if i == 5 && interrupted { gate.clearSpeechEvidence() }
            }
            XCTAssertEqual(gate.attentionIntervalStart(now: 10.875), 10)
            XCTAssertTrue(gate.hasFacingCropMajority)
            if interrupted {
                XCTAssertNil(gate.mouthEvidence(now: 10.875))
            } else {
                let mouth = try XCTUnwrap(gate.mouthEvidence(now: 10.875))
                XCTAssertLessThan(mouth.endedAt, 10.875)
                XCTAssertGreaterThanOrEqual(mouth.startedAt, 10)
            }
        }
    }

    func testColdWindowCountsFourDistinctFacingFramesWithInterleavedMisses() {
        var gate = LookToSpeakGate()
        gate.start(now: 10)
        let yaw = [0.0, 0.9, 0.0, 0.9, 0.0, 0.9, 0.0, 0.9, 0.9]
        for (index, angle) in yaw.enumerated() {
            let time = 10 + Double(index) / 8
            let sample = observation(at: time, yaw: angle)
            gate.consume(sample, now: time, hasOwnerCrop: true)
            gate.consume(sample, now: time, hasOwnerCrop: true)
            XCTAssertEqual(gate.hasFacingCropMajority, (6...7).contains(index))
            XCTAssertEqual(gate.isAttentive(now: time), (6...7).contains(index))
        }
    }

    func testCenteredSpeakingOwnerAfterAnOffCenterPassiveReference() {
        var gate = LookToSpeakGate()
        gate.start(now: 10)
        for i in 0..<4 {
            let time = 10 + Double(i) / 30
            var sample = observation(at: time)
            sample.pitch = 0.42
            gate.consume(sample, now: time, hasOwnerCrop: true)
        }
        gate.prepareForNextUtterance(now: 10.11)
        for i in 1...12 {
            let time = 10.1 + Double(i) / 8
            let sample = observation(at: time, mouth: i < 5 ? 0.04 : 0.16)
            gate.consume(sample, now: time, hasOwnerCrop: true)
            XCTAssertTrue(gate.hasVerifiedGaze(now: time))
            if i == 7 { XCTAssertNotNil(gate.mouthEvidence(now: time)) }
        }
        for i in 1...8 {
            let time = 11.6 + Double(i) / 8
            var sample = observation(at: time)
            sample.eyeX = 0.95
            gate.consume(sample, now: time, hasOwnerCrop: true)
        }
        XCTAssertFalse(gate.hasVerifiedGaze(now: 12.6))
        XCTAssertNil(gate.mouthEvidence(now: 12.6))
    }

    func testExplicitCalibrationKeepsItsOwnDirection() {
        var gate = LookToSpeakGate()
        gate.start(now: 10, enrollingOwner: true)
        for i in 0...8 {
            let time = 10 + Double(i) / 8
            var sample = observation(at: time)
            sample.pitch = 0.42
            gate.consume(sample, now: time, hasOwnerCrop: true)
        }
        XCTAssertTrue(gate.hasReference)
        gate.stop()
        gate.start(now: 12)
        for i in 0..<8 {
            let time = 12 + Double(i) / 8
            gate.consume(observation(at: time), now: time, hasOwnerCrop: true)
        }
        XCTAssertFalse(gate.hasVerifiedGaze(now: 12.875))
    }

    func testFirstOwnerMatchUsesFourRealCameraFramesThenResumesNormalCadence() {
        for cameraFPS in [20.0, 25.0] {
            let start = 10.0
            let steadyFPS = LookToSpeakSettings.Configuration().cameraFramesPerSecond
            var cadence = LookToSpeakAnalysisCadence()
            var gate = LookToSpeakGate()
            gate.start(now: start)
            XCTAssertTrue(cadence.shouldAnalyze(at: start, framesPerSecond: steadyFPS))
            gate.consume(.init(timestamp: start, faceCount: 1), now: start)
            XCTAssertFalse(cadence.shouldAnalyze(at: start + 0.02, framesPerSecond: steadyFPS))
            XCTAssertTrue(cadence.recognizedOwner())

            for index in 1...4 {
                let time = start + Double(index) / cameraFPS
                XCTAssertTrue(cadence.shouldAnalyze(at: time, framesPerSecond: steadyFPS))
                XCTAssertFalse(cadence.shouldAnalyze(at: time, framesPerSecond: steadyFPS))
                gate.consume(observation(at: time), now: time, hasOwnerCrop: true)
                XCTAssertEqual(gate.hasFacingCropMajority, index == 4)
                XCTAssertFalse(cadence.recognizedOwner())
            }
            let last = start + 4 / cameraFPS
            XCTAssertEqual(gate.attentionIntervalStart(now: last), start + 1 / cameraFPS)
            XCTAssertFalse(gate.allowsAutomaticStart(now: last))
            XCTAssertFalse(cadence.shouldAnalyze(at: last + 1 / cameraFPS, framesPerSecond: steadyFPS))
            XCTAssertTrue(cadence.shouldAnalyze(at: last + 1 / steadyFPS, framesPerSecond: steadyFPS))
        }
    }

    func testStartupTracePreservesFirstMilestonesAndMissingClickOrReadiness() {
        var timing = LookToSpeakStartupTiming(requestedAt: 10, focusAt: 9.99, clickAt: nil)
        timing.record(.firstImage, at: 10.32)
        timing.record(.firstImage, at: 10.50)
        timing.record(.ownerFrame, at: 10.64)
        let fields = timing.logFields(endedAt: 11.10)
        XCTAssertTrue(fields.contains("firstImageMs=320"))
        XCTAssertTrue(fields.contains("ownerToReadyMs=460"))
        XCTAssertTrue(fields.contains("clickToFocusMs=na focusToRequestMs=10"))
        XCTAssertTrue(fields.contains("microphoneMs=na"))
        XCTAssertTrue(timing.logFields(endedAt: 11.10, ready: false).contains("ownerToReadyMs=na"))
    }

    func testStartupReportsClickLatencyAndDistinguishesAnUnfinishedRequest() {
        var timing = LookToSpeakStartupTiming(requestedAt: 10, focusAt: 9.99, clickAt: 9.98)
        let stopped = timing.logFields(endedAt: 10.12, ready: false)
        XCTAssertTrue(stopped.contains("requestToOwnerMs=na"))
        XCTAssertTrue(stopped.contains("clickToReadyMs=na"))
        timing.record(.ownerFrame, at: 10.04)
        let ready = timing.logFields(endedAt: 10.12)
        XCTAssertTrue(ready.contains("requestToOwnerMs=40 ownerToReadyMs=80"))
        XCTAssertTrue(ready.contains("clickToReadyMs=140"))
    }

    func testGazeAndLaterMicrophoneCaptureHaveSeparateMilestones() {
        var timing = LookToSpeakStartupTiming(requestedAt: 10, focusAt: 10, clickAt: 9.99)
        timing.record(.visualReady, at: 10.04)
        timing.record(.microphoneCapture, at: 10.06)
        timing.record(.microphone, at: 10.09)
        timing.record(.synchronizedInput, at: 10.24)
        let fields = timing.logFields(endedAt: timing.recordedAt(.visualReady)!)
        XCTAssertTrue(fields.contains("clickToReadyMs=50 "))
        XCTAssertTrue(fields.contains("microphoneCaptureMs=60"))
        XCTAssertTrue(fields.contains("microphoneMs=90 "))
        XCTAssertTrue(fields.contains("synchronizedInputMs=240 "))
    }

    /// Returning from a look away creates a different measured interval after a fresh hold.
    func testAttentionIntervalRestartsAfterLookingAway() {
        var (gate, now) = readyGate()
        let previousStart = gate.attentionIntervalStart(now: now) ?? -1
        for _ in 0..<2 {
            now += 0.125
            gate.consume(observation(at: now, yaw: 0.9), now: now)
        }
        XCTAssertNil(gate.attentionIntervalStart(now: now))
        now += 0.125
        let returnStartedAt = now
        for index in 0...2 {
            let time = returnStartedAt + Double(index) * 0.125
            gate.consume(observation(at: time), now: time)
            if index == 0 { XCTAssertNil(gate.attentionIntervalStart(now: time)) }
        }

        XCTAssertEqual(gate.attentionIntervalStart(now: returnStartedAt + 0.25) ?? -1,
                       returnStartedAt, accuracy: 0.000001)
        XCTAssertGreaterThan(returnStartedAt, previousStart)
    }

    /// Read-only interval queries cannot revive stale, stopped or future visual evidence.
    func testAttentionIntervalRejectsStaleInvalidAndStoppedEvidence() {
        var (gate, now) = readyGate()
        XCTAssertNotNil(gate.attentionIntervalStart(now: now))
        let epoch = gate.authorizationEpoch
        for queryTime in [TimeInterval.nan, .infinity, now - 1, now + 1] {
            XCTAssertNil(gate.attentionIntervalStart(now: queryTime))
        }
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        gate.stop()
        XCTAssertNil(gate.attentionIntervalStart(now: now))
        now += 2
        gate.start(now: now)
        XCTAssertNil(gate.attentionIntervalStart(now: now))
    }

    /// Warm utterance release preserves screen attention without changing its original start.
    func testNextUtteranceKeepsTheMeasuredAttentionInterval() {
        var (gate, now) = readyGate()
        let start = gate.attentionIntervalStart(now: now)
        let epoch = gate.authorizationEpoch
        now += 0.125
        gate.prepareForNextUtterance(now: now)

        XCTAssertEqual(gate.attentionIntervalStart(now: now), start)
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
        XCTAssertLessThan(start ?? .infinity, now)
    }

    /// Keeps fresh attention for the next segment while rejecting the previous mouth burst.
    func testNextUtteranceKeepsAttentionAndRequiresNewLipMotion() {
        var (gate, now) = readyGate()
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        XCTAssertTrue(gate.allowsAutomaticStart(now: now))
        let epoch = gate.authorizationEpoch
        let releasedAt = now

        gate.prepareForNextUtterance(now: now)
        XCTAssertTrue(gate.isAttentive(now: now))
        XCTAssertEqual(gate.state, .attentive)
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))

        now += 0.125
        gate.consume(observation(at: now, mouth: 0.04), now: now)
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.04), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        XCTAssertTrue(gate.allowsAutomaticStart(now: now))
        XCTAssertGreaterThanOrEqual(gate.speechEvidenceStart(now: now) ?? 0, releasedAt)
    }

    /// A warm handoff cannot manufacture fresh attention from an old camera frame.
    func testNextUtteranceDoesNotRenewStaleVisualEvidence() {
        var (gate, now) = readyGate()
        now += 1
        gate.prepareForNextUtterance(now: now)
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        XCTAssertEqual(gate.state, .analysisUnavailable)
    }

    /// Explicit shutdown remains authoritative even if a late capture release arrives.
    func testNextUtteranceCannotReactivateStoppedGate() {
        var (gate, now) = readyGate()
        gate.stop()
        let epoch = gate.authorizationEpoch
        now += 0.125
        gate.prepareForNextUtterance(now: now)
        XCTAssertEqual(gate.state, .disabled)
        XCTAssertEqual(gate.authorizationEpoch, epoch)
        XCTAssertFalse(gate.isAttentive(now: now))
    }

    /// Ensures looking toward the screen alone never authorizes recording.
    func testAttentionAndLipMovementAreSeparateRequirements() {
        var (gate, now) = readyGate()
        XCTAssertTrue(gate.isAttentive(now: now))
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        let epoch = gate.authorizationEpoch

        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        XCTAssertTrue(gate.allowsAutomaticStart(now: now))
        XCTAssertEqual(gate.speechEvidenceStart(now: now) ?? -1, now - 0.25, accuracy: 0.0001)
        XCTAssertEqual(gate.authorizationEpoch, epoch)

        for _ in 0..<4 {
            now += 0.125
            gate.consume(observation(at: now, mouth: 0.12), now: now)
        }
        XCTAssertTrue(gate.isAttentive(now: now))
        XCTAssertFalse(gate.allowsAutomaticStart(now: now), "A stationary open mouth cannot renew admission.")
        XCTAssertNil(gate.speechEvidenceStart(now: now))
        XCTAssertEqual(gate.authorizationEpoch, epoch, "Lip-motion expiry does not revoke continuous attention.")
    }

    /// Keeps a later lip-motion burst from reusing an earlier sound episode's onset.
    func testNewLipBurstGetsANewBoundedOnset() {
        var (gate, now) = readyGate()
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        let firstOnset = gate.speechEvidenceStart(now: now)
        XCTAssertNotNil(firstOnset)

        for _ in 0..<5 {
            now += 0.125
            gate.consume(observation(at: now, mouth: 0.12), now: now)
        }
        XCTAssertNil(gate.speechEvidenceStart(now: now))
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.04), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.04), now: now)
        guard let onset = gate.speechEvidenceStart(now: now) else {
            return XCTFail("A new measured mouth change should create a new burst.")
        }
        XCTAssertGreaterThan(onset, firstOnset ?? 0)
        XCTAssertGreaterThanOrEqual(onset, now - 0.125 - LookToSpeakSettings.Configuration().mouthOnsetMaximumLead)
    }

    /// Revokes one authorization interval once and requires a fresh stable return.
    func testLookingAwayClearsSpeechEvidenceAndAdvancesEpochOnce() {
        var (gate, now) = readyGate()
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        now += 0.125
        gate.consume(observation(at: now, mouth: 0.12), now: now)
        XCTAssertTrue(gate.allowsAutomaticStart(now: now))
        let epoch = gate.authorizationEpoch

        for index in 0..<2 {
            now += 0.125
            gate.consume(observation(at: now, yaw: 0.9), now: now)
            XCTAssertEqual(gate.isAttentive(now: now), index == 0)
            XCTAssertNil(gate.speechEvidenceStart(now: now))
            XCTAssertEqual(gate.authorizationEpoch, index == 0 ? epoch : epoch + 1)
        }
        for _ in 0..<3 {
            now += 0.125
            gate.consume(observation(at: now), now: now)
        }
        XCTAssertTrue(gate.isAttentive(now: now))
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
    }

    /// Makes no-face, multiple-face and missing-pose observations fail closed.
    func testAmbiguousAndMissingVisualEvidenceCannotAuthorize() {
        for faceCount in [0, 2] {
            var (gate, now) = readyGate()
            now += 0.125
            gate.consume(LookToSpeakObservation(timestamp: now, faceCount: faceCount), now: now)
            XCTAssertFalse(gate.isAttentive(now: now))
            XCTAssertFalse(gate.allowsAutomaticStart(now: now))
            XCTAssertEqual(gate.state, .waitingForOwner)
        }
        var (gate, now) = readyGate()
        now += 0.125
        var missingPitch = observation(at: now)
        missingPitch.pitch = nil
        gate.consume(missingPitch, now: now)
        XCTAssertTrue(gate.isAttentive(now: now))
        now += 0.125
        var stillMissing = observation(at: now)
        stillMissing.pitch = nil
        gate.consume(stillMissing, now: now)
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertEqual(gate.state, .analysisUnavailable)
    }

    /// Requires fresh actual frame times and never extends a stale authorization.
    func testStaleAndFutureFramesFailClosed() {
        var (gate, now) = readyGate()
        let epoch = gate.authorizationEpoch
        now += 1
        XCTAssertFalse(gate.isAttentive(now: now))
        gate.expire(now: now)
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
        gate.expire(now: now + 0.125)
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)

        gate.consume(observation(at: now + 1, mouth: 0.12), now: now)
        XCTAssertFalse(gate.allowsAutomaticStart(now: now))
        XCTAssertEqual(gate.state, .analysisUnavailable)
    }

    /// Retains only the same-device pose across camera pauses, never authorization.
    func testStopAndRestartPreserveReferenceButDiscardLiveEvidence() {
        var (gate, now) = readyGate()
        let epoch = gate.authorizationEpoch
        gate.stop()
        XCTAssertTrue(gate.hasReference)
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
        now += 2
        gate.start(now: now)
        XCTAssertEqual(gate.state, .waitingForAttention)
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertNil(gate.speechEvidenceStart(now: now))
        XCTAssertEqual(gate.authorizationEpoch, epoch + 2)

        for index in 0..<3 {
            let time = now + Double(index) * 0.125
            gate.consume(observation(at: time), now: time)
        }
        XCTAssertTrue(gate.isAttentive(now: now + 0.25), "Restart should not require another neutral-pose calibration.")
        gate.stop(clearReference: true)
        XCTAssertFalse(gate.hasReference)
    }

    /// Recalibration and camera changes erase both the reference and the old epoch.
    func testRecalibrationRequiresANewReference() {
        var (gate, now) = readyGate()
        let epoch = gate.authorizationEpoch
        now += 0.125
        gate.recalibrate(now: now)
        XCTAssertFalse(gate.hasReference)
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertNil(gate.attentionIntervalStart(now: now))
        XCTAssertEqual(gate.state, .calibrating)
        XCTAssertEqual(gate.authorizationEpoch, epoch + 1)
        gate.expire(now: now + 0.125)
        XCTAssertEqual(gate.state, .calibrating, "The first-frame startup window should retain useful guidance.")
    }

    func testFocusMajorityIsIndependentOfTheLandmarkSampleCount() {
        var (gate, now) = readyGate()
        XCTAssertTrue(gate.isAttentive(now: now))
        XCTAssertEqual(gate.focusState(hasFacingOwner: false, now: now), .waitingForAttention)
        for _ in 0..<2 {
            now += 0.125
            gate.consume(observation(at: now, yaw: 0.9), now: now)
        }
        XCTAssertFalse(gate.isAttentive(now: now))
        XCTAssertEqual(gate.focusState(hasFacingOwner: true, now: now), .attentive)
        gate.invalidate(.waitingForOwner)
        XCTAssertEqual(gate.focusState(hasFacingOwner: true, now: now), .waitingForOwner)
    }

    func testOnlyFreshHorizontalTurnsOnTheSameOwnerTrackCanEndSpeech() {
        var (gate, now) = readyGate()
        now += 0.125
        gate.consume(observation(at: now, yaw: 0.9), now: now)
        XCTAssertEqual(gate.directionVote(at: now, sourceEpoch: 0), .yaw)
        XCTAssertEqual(gate.directionVote(at: now + 0.12, sourceEpoch: 0), .yaw)
        XCTAssertEqual(gate.directionVote(at: now - 0.01, sourceEpoch: 0), .invalidFrame)
        XCTAssertEqual(gate.directionVote(at: now + 0.12, sourceEpoch: 1), .invalidFrame)
        XCTAssertEqual(gate.directionVote(at: now + OwnerFaceSettings.maximumTrackingGap + 0.01, sourceEpoch: 0), .invalidFrame)

        now += 0.125
        var eyes = observation(at: now)
        eyes.eyeX = 0.95
        gate.consume(eyes, now: now)
        XCTAssertEqual(gate.lastFrameVote, .eyeX)
        XCTAssertEqual(gate.directionVote(at: now, sourceEpoch: 0), .eyeX)
        now += 0.125
        var reading = observation(at: now)
        reading.pitch = 0.7
        gate.consume(reading, now: now)
        XCTAssertEqual(gate.directionVote(at: now, sourceEpoch: 0), .pitch)
        now += 0.125
        gate.consume(observation(at: now, yaw: -0.9), now: now)
        XCTAssertEqual(gate.directionVote(at: now, sourceEpoch: 0), .yaw)
        gate.invalidate()
        XCTAssertEqual(gate.directionVote(at: now, sourceEpoch: 0), .invalidFrame)
    }

    /// Uses available eye signals without inventing pupil coordinates when absent.
    func testEyeDirectionIsUsedWhenAvailable() {
        var (gate, now) = readyGate()
        for _ in 0..<3 {
            now += 0.125
            var turnedEyes = observation(at: now)
            turnedEyes.eyeX = 0.95
            gate.consume(turnedEyes, now: now)
        }
        XCTAssertFalse(gate.isAttentive(now: now))

        for _ in 0..<3 {
            now += 0.125
            var withoutPupils = observation(at: now)
            withoutPupils.eyeX = nil
            withoutPupils.eyeY = nil
            gate.consume(withoutPupils, now: now)
        }
        XCTAssertTrue(gate.isAttentive(now: now))
    }

    /// Rejects a stable side-facing calibration and duplicate frame timestamps.
    func testCalibrationRequiresDistinctStableFrontalFrames() {
        var configuration = testConfiguration()
        configuration.calibrationMinimumSamples = 3
        var gate = LookToSpeakGate(configuration: configuration)
        gate.start(now: 10)
        for index in 0..<8 {
            let time = 10 + Double(index) * 0.125
            gate.consume(observation(at: time, yaw: 0.9), now: time)
        }
        XCTAssertFalse(gate.hasReference)
        for _ in 0..<8 {
            gate.consume(observation(at: 11), now: 11)
        }
        XCTAssertFalse(gate.hasReference, "Repeated processing of one frame cannot complete calibration.")
    }

    /// Keeps invalid direct settings closed and optional preferences disabled by default.
    func testInvalidConfigurationAndExplicitOptIn() {
        var configuration = testConfiguration()
        configuration.visualMaximumAge = .nan
        var gate = LookToSpeakGate(configuration: configuration)
        gate.start(now: 10)
        gate.consume(observation(at: 10), now: 10)
        XCTAssertFalse(gate.isAttentive(now: 10))

        let suite = "LookToSpeakGateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("Cannot create isolated defaults.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(LookToSpeakSettings.isEnabled(userDefaults: defaults))
        defaults.set(true, forKey: LookToSpeakSettings.enabledKey)
        XCTAssertTrue(LookToSpeakSettings.isEnabled(userDefaults: defaults))
        defaults.set(Double.infinity, forKey: "tf_lookToSpeakMouthWindow")
        XCTAssertTrue(LookToSpeakSettings.Configuration.load(userDefaults: defaults).isValid)
        for rate in [8.0, 10.0, 12.0] {
            defaults.set(rate, forKey: "tf_lookToSpeakCameraFPS")
            XCTAssertEqual(LookToSpeakSettings.Configuration.load(userDefaults: defaults).cameraFramesPerSecond, rate)
        }
    }

    /// Supplies Chinese and English for every persistent visual status surface.
    func testAllStatesHaveBothProductLanguages() {
        let states: [LookToSpeakState] = [
            .disabled, .requestingPermission, .permissionDenied, .cameraUnavailable,
            .calibrating, .waitingForFace, .waitingForOwner, .waitingForAttention, .attentive, .analysisUnavailable,
        ]
        for state in states {
            XCTAssertFalse(state.title(english: false).isEmpty)
            XCTAssertFalse(state.title(english: true).isEmpty)
            XCTAssertNotEqual(state.title(english: false), state.title(english: true))
            XCTAssertNotEqual(state.help(english: false), state.help(english: true))
        }
    }

    /// Creates short deterministic timing values without involving capture hardware.
    private func testConfiguration() -> LookToSpeakSettings.Configuration {
        var configuration = LookToSpeakSettings.Configuration()
        configuration.calibrationDuration = 0.25
        configuration.calibrationMinimumSamples = 3
        configuration.attentionHold = 0.375 // Three observations at the fixture's 8 fps.
        return configuration
    }

    /// Builds a fresh, attentive policy from a stable frontal pose and static mouth.
    private func readyGate() -> (LookToSpeakGate, TimeInterval) {
        var gate = LookToSpeakGate(configuration: testConfiguration())
        gate.start(now: 10)
        let now = 10.75
        for index in 0...6 {
            let time = 10 + Double(index) * 0.125
            gate.consume(observation(at: time), now: time)
        }
        XCTAssertTrue(gate.hasReference)
        XCTAssertTrue(gate.isAttentive(now: now))
        return (gate, now)
    }

    /// Supplies only scalar face measurements so test execution cannot access images.
    private func observation(at timestamp: TimeInterval, yaw: Double = 0, mouth: Double = 0.04)
        -> LookToSpeakObservation {
        LookToSpeakObservation(timestamp: timestamp, faceCount: 1, confidence: 0.99,
                               faceHeight: 0.4, yaw: yaw, pitch: 0,
                               eyeX: 0.5, eyeY: 0.5, mouth: mouth, ownerMatched: true)
    }
}
