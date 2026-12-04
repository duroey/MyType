import XCTest
@testable import Type4Me

/// Exercises production scheduling with scalar worker fixtures, never Core ML or capture devices.
final class ActiveSpeakerMonitorTimingTests: XCTestCase {
    @MainActor
    func testNegotiatedCaptureRateCanShowReadyBeforeTheModelCadenceWindow() async {
        for (reportedFPS, deliveredFPS, packets, expected) in [(30, 30, 8, true), (60, 60, 4, true),
                                                               (60, 10, 4, false), (60, 25, 10, true)] {
            let (monitor, worker, clock) = await makeMonitor(.standard25)
            monitor.configureInput(deviceID: "camera", inputTiming: .standard25, captureFrameInterval: 1 / Double(reportedFPS))
            let start = clock.now
            var index = 0
            for tick in 0...packets {
                clock.now = start + Double(tick) * 0.02
                while start + Double(index) / Double(deliveredFPS) <= clock.now {
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / Double(deliveredFPS),
                                               grayscale: crop(UInt8(index)), sourceEpoch: 1))
                    index += 1
                }
                if tick > 0 {
                    monitor.consumeAudio(pcm(0), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime))
                }
            }
            XCTAssertEqual(monitor.hasUsableVideoInput(now: clock.now), expected)
            XCTAssertEqual(monitor.inputTiming, .standard25)
            XCTAssertTrue(worker.jobs.isEmpty)
            monitor.stop()
        }
    }

    /// The camera can settle the vote in standby and publish it on focus with zero new input.
    @MainActor
    func testConfirmedStandbyGazeIsVisibleAtFocusBeforeAnyNewCameraOrMicrophoneFrame() async {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, worker, clock) = await makeMonitor(timing)
            monitor.enterCameraStandby()
            var gate = LookToSpeakGate()
            gate.start(now: clock.now)
            for index in 0..<4 {
                clock.now += 1.0 / 30
                let observation = LookToSpeakObservation(timestamp: clock.now, faceCount: 1, confidence: 1,
                    faceHeight: 0.5, yaw: 0, pitch: 0, sourceEpoch: 1, ownerMatched: true)
                monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(UInt8(index)), sourceEpoch: 1))
                gate.consume(observation, now: clock.now, hasOwnerCrop: true)
                XCTAssertEqual(gate.hasFacingCropMajority, index == 3)
            }
            func visible() -> LookToSpeakState {
                LookToSpeakReadinessPresentation.resolve(state: gate.state, monitoring: true, calibrating: false,
                    identityAvailable: true, speakerAvailable: true,
                    hasVerifiedGaze: gate.hasVerifiedGaze(now: clock.now))
            }
            clock.now += 0.01
            gate.prepareForNextUtterance(now: clock.now)
            monitor.prepareForNextUtterance()
            XCTAssertEqual(visible(), .attentive)
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertNil(monitor.speechEvidenceStart(now: clock.now))
            XCTAssertTrue(worker.jobs.isEmpty)
            monitor.invalidateSource(reason: .audioContinuity)
            XCTAssertEqual(visible(), .attentive)
            clock.now += ActiveSpeakerTiming.maximumCaptureAge + 1
            gate.prepareForNextUtterance(now: clock.now)
            XCTAssertNotEqual(visible(), .attentive)
            monitor.stop()
        }
    }

    @MainActor
    func testSameCameraRateSwitchPreservesBufferedOwnerCropsAndSynchronizedInput() async {
        let (monitor, _, clock) = await makeMonitor(.standard25)
        monitor.configureInput(deviceID: "camera", inputTiming: .standard25, captureFrameInterval: 1.0 / 25)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1)
        let generation = monitor.sourceGeneration
        for fps in [30.0, 25.0, 30.0] {
            monitor.updateCaptureFrameInterval(1 / fps)
            XCTAssertEqual(monitor.sourceGeneration, generation)
            XCTAssertTrue(monitor.hasFreshOwnerCrop(now: clock.now))
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
        }
        monitor.stop()
    }

    @MainActor
    func testStartupReadinessRequiresLiveAudioAndRealVideoCadence() async {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, worker, clock) = await makeMonitor(timing)
            let start = clock.now
            for index in 0..<10 {
                clock.now = start + Double(index) / 30
                monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(UInt8(index)), sourceEpoch: 1))
                XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            }
            monitor.invalidateSource()
            feed(monitor, clock: clock, videoFPS: 5, epoch: 2)
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertTrue(worker.jobs.isEmpty)
            monitor.stop()
        }
    }

    @MainActor
    func testMissingCropOnlyRevokesAnEstablishedTrackOnce() async {
        let (monitor, _, clock) = await makeMonitor(.standard25)
        let initial = monitor.sourceGeneration
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        XCTAssertEqual(monitor.sourceGeneration, initial)
        monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(1), sourceEpoch: 1))
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        XCTAssertEqual(monitor.sourceGeneration, initial + 1)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        monitor.stop()
    }

    @MainActor
    func testStandbyKeepsTheCameraTrackButRequiresTheNewMicrophonesSamples() async {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, worker, clock) = await makeMonitor(timing)
            let fps = 1 / timing.videoFrameInterval
            feed(monitor, clock: clock, videoFPS: fps, epoch: 1, amplitude: 0)
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
            let previous = monitor.sourceGeneration
            monitor.enterCameraStandby()
            XCTAssertFalse(monitor.isSourceCurrent(generation: previous, now: clock.now))
            for frame in 0..<10 {
                clock.now += timing.videoFrameInterval
                monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(UInt8(frame)), sourceEpoch: 1))
                XCTAssertTrue(monitor.hasFreshOwnerCrop(now: clock.now))
                XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            }

            monitor.prepareForNextUtterance()
            let focused = monitor.sourceGeneration
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            feed(monitor, clock: clock, videoFPS: fps, epoch: 1, ticks: 14, amplitude: 0)
            XCTAssertEqual(monitor.sourceGeneration, focused)
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertTrue(worker.jobs.isEmpty)
            monitor.invalidateSource(reason: .videoTrack)
            XCTAssertFalse(monitor.hasFreshOwnerCrop(now: clock.now))
            monitor.stop()
        }
    }

    @MainActor
    func testStandbyAudioScoresTheClickedSpeechWithoutANewCaptureAfterFocus() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        monitor.enterCameraStandby()
        let buffer = FocusStandbyAudio()
        monitor.standbyAudio = buffer
        buffer.configure(owner: 1, standby: true)
        let start = clock.now
        let click = start + 0.08
        for index in 0..<22 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, grayscale: crop(UInt8(index)), sourceEpoch: 1))
            }
            XCTAssertNil(buffer.receive(pcm(Int16(200 + index)), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1))
            if index == 3 { buffer.pinClick(at: click) }
        }
        XCTAssertTrue(worker.jobs.isEmpty)
        monitor.prepareForNextUtterance(notBefore: click)
        let frames = buffer.resume(clickAt: click, now: clock.now).frames
        let tail = try XCTUnwrap(frames.last)
        monitor.consumeAudio(tail.data, timing: tail.timing, precedingStandbyFrames: frames.dropLast())
        let job = try XCTUnwrap(worker.jobs.first)
        XCTAssertLessThan(job.startedAt, click)
        let firstPacket = Int(((job.startedAt - start) / 0.02).rounded(.down))
        XCTAssertEqual(job.samples.first, Int16(200 + firstPacket))
        job.complete(at: clock.now)
        await waitForEvidence(monitor, timing: .standard25)
        let matched = try XCTUnwrap(monitor.speechEvidenceFrameTimes(now: clock.now, notBefore: click,
            matchingMouth: click...clock.now))
        XCTAssertTrue(matched.allSatisfy { $0 >= click && $0 < clock.now })
    }

    @MainActor
    func testWarmClickHasAFullAlignedModelWindowWithZeroPostclickPacketsAtBothRates() async throws {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, worker, clock) = await makeMonitor(timing)
            var speakingCallbacks = 0
            monitor.onSpeakingPrediction = { speakingCallbacks += 1 }
            monitor.enterCameraStandby()
            let sourceStart = clock.now
            let buffer = FocusStandbyAudio()
            monitor.standbyAudio = buffer
            buffer.configure(owner: 1, standby: true)
            var videoIndex = 0
            for index in 0..<100 {
                let t = sourceStart + Double(index) * 0.02
                clock.now = t + 0.02
                while sourceStart + Double(videoIndex) * timing.videoFrameInterval <= clock.now {
                    monitor.consumeVideo(.init(timestamp: sourceStart + Double(videoIndex) * timing.videoFrameInterval,
                                               grayscale: crop(UInt8(videoIndex)), sourceEpoch: 1))
                    videoIndex += 1
                }
                buffer.receive(pcm(Int16(100 + index)), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1)
            }
            let click = clock.now
            buffer.pinClick(at: click)
            XCTAssertTrue(worker.jobs.isEmpty)
            monitor.prepareForNextUtterance(notBefore: sourceStart)
            let promotion = buffer.resume(clickAt: click, now: clock.now)
            let tail = try XCTUnwrap(promotion.frames.last)
            monitor.consumeAudio(tail.data, timing: tail.timing, precedingStandbyFrames: promotion.frames.dropLast())
            let job = try XCTUnwrap(worker.jobs.first)
            XCTAssertEqual(worker.jobs.count, 1)
            XCTAssertEqual(job.samples.count, timing.sampleCount(for: .responsive))
            XCTAssertEqual(Set(job.faces.compactMap(\.first)).count, 10)
            let firstSample = Int(((job.startedAt - sourceStart) * 16_000).rounded())
            XCTAssertEqual(job.samples, (firstSample..<(firstSample + job.samples.count)).map { Int16(100 + $0 / 320) })
            job.complete(at: clock.now)
            await waitForEvidence(monitor, timing: timing)
            XCTAssertEqual(speakingCallbacks, 1)
            let prefix = try XCTUnwrap(promotion.clickAudioStart)
            let matched = try XCTUnwrap(monitor.speechEvidenceFrameTimes(
                now: clock.now, notBefore: prefix, matchingMouth: prefix...click, supportNotBefore: sourceStart))
            XCTAssertTrue(matched.allSatisfy { $0 >= prefix && $0 < click })
            XCTAssertNil(monitor.speechEvidenceFrameTimes(now: clock.now, notBefore: click, matchingMouth: click...click))
            monitor.stop()
        }
    }

    @MainActor
    func testDelayedWarmFocusSelectsTheBufferedWordInsteadOfTheLatestSilence() async throws {
        var motion: LookToSpeakMouthEvidence?
        let (monitor, worker, clock) = await makeMonitor(.standard25) { _ in motion }
        defer { monitor.stop() }
        let start = clock.now
        monitor.enterCameraStandby()
        let buffer = FocusStandbyAudio()
        monitor.standbyAudio = buffer
        buffer.configure(owner: 1, standby: true)
        let click = start + 1.50
        for index in 0..<100 {
            let time = start + Double(index) * 0.02
            clock.now = time + 0.02
            if index == 74 { buffer.pinClick(at: click) }
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: time, grayscale: crop(UInt8(index)), sourceEpoch: 1))
            }
            let speaking = (70..<76).contains(index)
            buffer.receive(pcm(speaking ? 300 : 0), timing: .init(sourceStartedAt: time, clock: .uptime), owner: 1)
        }
        motion = .init(startedAt: start + 1.40, endedAt: start + 1.52, burstEpoch: 1, sourceEpoch: 1)
        monitor.prepareForNextUtterance(notBefore: start)
        let promotion = buffer.resume(clickAt: click, now: clock.now)
        let last = try XCTUnwrap(promotion.frames.last)
        monitor.consumeAudio(last.data, timing: last.timing, precedingStandbyFrames: promotion.frames.dropLast())
        let job = try XCTUnwrap(worker.jobs.first)
        XCTAssertLessThan(job.startedAt, start + 1.40)
        XCTAssertGreaterThan(job.startedAt + 9 * job.captureFrameInterval, start + 1.52)
        XCTAssertEqual(job.samples.filter { $0 == 300 }.count, 6 * 320)
        XCTAssertEqual(worker.jobs.count, 1)
    }

    @MainActor
    func testQuietSpeechCanScheduleInferenceAtItsCalibratedThreshold() async {
        for threshold: Float? in [nil, 50, 250] {
            let (monitor, worker, clock) = await makeMonitor(.standard25)
            feed(monitor, clock: clock, videoFPS: 25, epoch: 1, amplitude: 55, quietThreshold: threshold)
            XCTAssertEqual(!worker.jobs.isEmpty, threshold == 50)
            monitor.stop()
        }
    }

    @MainActor
    func testRoomSpeechWaitsForMatchingOwnerMotionAndReusesBufferedInput() async throws {
        var mouth: LookToSpeakMouthEvidence?
        let (monitor, worker, clock) = await makeMonitor(.standard25) { _ in mouth }
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, ticks: 400, amplitude: 900)
        XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertTrue(worker.jobs.isEmpty)

        mouth = .init(startedAt: clock.now - 0.08, endedAt: clock.now, burstEpoch: 1, sourceEpoch: 2)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, ticks: 1, amplitude: 900)
        XCTAssertTrue(worker.jobs.isEmpty)
        mouth = .init(startedAt: 100.01, endedAt: 100.05, burstEpoch: 1, sourceEpoch: 1)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, ticks: 1, amplitude: 900)
        XCTAssertTrue(worker.jobs.isEmpty)

        let motionStart = clock.now - 0.08
        mouth = .init(startedAt: motionStart, endedAt: clock.now, burstEpoch: 2, sourceEpoch: 1)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, ticks: 1, amplitude: 900)
        let job = try XCTUnwrap(worker.jobs.first)
        XCTAssertLessThan(job.startedAt, motionStart)
        XCTAssertTrue(job.samples.allSatisfy { $0 == 900 })
    }

    /// Silence and a delayed camera callback still supply a fresh input for the gaze checkmark.
    @MainActor
    func testQuietOverlappingCaptureIsReadyAcrossCallbackDelays() async {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, worker, clock) = await makeMonitor(timing)
            let start = clock.now
            var index = 0
            for tick in 1...65 {
                clock.now = start + Double(tick) * 0.02
                monitor.consumeAudio(pcm(0), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime))
                while start + Double(index) / 30 <= clock.now - 0.14 {
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / 30,
                                               grayscale: crop(UInt8(index)), sourceEpoch: 1))
                    index += 1
                }
                if tick > 40 { XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now)) }
            }
            XCTAssertTrue(worker.jobs.isEmpty)
            clock.now += ActiveSpeakerTiming.maximumCaptureAge + 0.01
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            monitor.stop()
        }
    }

    /// The model receives the PCM that coincides with the delayed pictures, including its real onset.
    @MainActor
    func testDelayedPicturesSelectTheirOriginalPCM() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        let start = clock.now
        var original: [Int16] = []
        var index = 0
        for tick in 0..<50 {
            let value = Int16(100 + tick)
            original.append(contentsOf: repeatElement(value, count: AudioCaptureEngine.samplesPerFrame))
            clock.now = start + Double(tick + 1) * 0.02
            monitor.consumeAudio(pcm(value), timing: .init(sourceStartedAt: start + Double(tick) * 0.02, clock: .uptime))
            if index < 10 {
                let capturedAt = start + 0.465 + Double(index) / 25
                if capturedAt <= clock.now - 0.14 {
                    monitor.consumeVideo(.init(timestamp: capturedAt, grayscale: crop(UInt8(index)), sourceEpoch: 1))
                    index += 1
                }
            }
        }
        let job = try XCTUnwrap(worker.jobs.first)
        let offset = Int(((job.startedAt - start) * Double(ActiveSpeakerMFCC.sampleRate)).rounded())
        XCTAssertLessThan(offset + job.samples.count, original.count)
        XCTAssertEqual(job.samples, Array(original[offset..<offset + job.samples.count]))
        XCTAssertEqual(job.faces.compactMap(\.first), (0..<10).map(UInt8.init))
    }

    /// A source switch clears all history and rejects the old queued result before another job runs.
    @MainActor
    func testSourceSwitchRejectsOldCompletionAndFreezesEachJobCadence() async throws {
        var track = 1
        let (monitor, worker, clock) = await makeMonitor(.companion20) { now in
            .init(startedAt: now - 0.1, endedAt: now, burstEpoch: 1, sourceEpoch: track)
        }
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 22, epoch: 1)
        let old = try XCTUnwrap(worker.jobs.first)
        XCTAssertEqual(old.inputTiming, .companion20)
        XCTAssertEqual(old.samples.count, 8_300)
        XCTAssertTrue(old.samples.allSatisfy { $0 == 100 })
        XCTAssertEqual(old.faces.count, 10)
        XCTAssertEqual(Set(old.faces.compactMap(\.first)).count, 10)
        XCTAssertEqual(old.captureFrameInterval, 0.05)
        XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
        let oldGeneration = monitor.sourceGeneration
        monitor.configureInput(deviceID: "ordinary-camera", inputTiming: .standard25)
        track = 2
        XCTAssertGreaterThan(monitor.sourceGeneration, oldGeneration)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertNil(monitor.evidenceClockSnapshot)
        XCTAssertNil(monitor.evidenceInputTiming)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 2)
        XCTAssertEqual(worker.jobs.count, 1, "the old worker slot remains occupied")
        old.complete(at: clock.now)
        // A new job proves the old asynchronous callback has released its slot.
        for _ in 0..<100 where worker.jobs.count < 2 {
            try await Task.sleep(for: .milliseconds(1))
            feed(monitor, clock: clock, videoFPS: 25, epoch: 2, ticks: 1)
        }
        XCTAssertEqual(worker.jobs.count, 2)
        XCTAssertNil(monitor.evidenceInputTiming, "old 20 fps completion must not revive evidence")
        let current = try XCTUnwrap(worker.jobs.last)
        XCTAssertEqual(current.inputTiming, .standard25)
        XCTAssertEqual(current.samples.count, 6_640)
        XCTAssertEqual(current.captureFrameInterval, 0.04)
        XCTAssertNotEqual(current.sourceEpoch, old.sourceEpoch)
        current.complete(at: clock.now)
        await waitForEvidence(monitor, timing: .standard25)
        XCTAssertNotNil(monitor.evidenceClockSnapshot)
        let generation = monitor.sourceGeneration
        monitor.configureInput(deviceID: "ordinary-camera", inputTiming: .standard25)
        XCTAssertEqual(monitor.sourceGeneration, generation, "unchanged source must not clear windows")
        monitor.configureInput(deviceID: "other-ordinary-camera", inputTiming: .standard25)
        XCTAssertGreaterThan(monitor.sourceGeneration, generation, "same cadence still has distinct device ownership")
        XCTAssertNil(monitor.evidenceInputTiming)
    }

    /// The existing 120 ms real-video discontinuity revokes both evidence and buffered audio.
    @MainActor
    func testCompanionVideoDiscontinuityStillRevokesEvidence() async throws {
        let (monitor, worker, clock) = await makeMonitor(.companion20)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 22, epoch: 1)
        try XCTUnwrap(worker.jobs.first).complete(at: clock.now)
        await waitForEvidence(monitor, timing: .companion20)
        XCTAssertNotNil(monitor.speechEvidenceStart(now: clock.now))
        let generation = monitor.sourceGeneration
        clock.now += ActiveSpeakerTiming.maximumVideoGap + 0.001
        monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(99), sourceEpoch: 1))
        XCTAssertGreaterThan(monitor.sourceGeneration, generation)
        XCTAssertNil(monitor.evidenceInputTiming)
        XCTAssertNil(monitor.evidenceClockSnapshot)
        XCTAssertNil(monitor.speechEvidenceStart(now: clock.now))
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertEqual(monitor.inputTiming, .companion20, "discontinuity cannot dynamically retune cadence")
    }

    /// Capture age and unknown timing retain their fail-closed behavior at the slower model cadence.
    @MainActor
    func testCompanionStaleAndUnknownCaptureRemainUnavailable() async throws {
        let (monitor, worker, clock) = await makeMonitor(.companion20)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 22, epoch: 1)
        try XCTUnwrap(worker.jobs.first).complete(at: clock.now)
        await waitForEvidence(monitor, timing: .companion20)
        clock.now += ActiveSpeakerTiming.maximumCaptureAge + 0.001
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertNil(monitor.speechEvidenceStart(now: clock.now))
        monitor.consumeAudio(pcm(), timing: nil)
        XCTAssertNil(monitor.evidenceInputTiming)
        XCTAssertNil(monitor.evidenceClockSnapshot)
    }

    @MainActor
    func testEnergeticAudioAfterSilenceCanMatchLaterVideo() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        let audioStart = clock.now
        for index in 0..<42 {
            let packetStart = audioStart + Double(index) * 0.02
            clock.now = packetStart + 0.02
            monitor.consumeAudio(pcm(index < 21 ? 0 : 100),
                                 timing: .init(sourceStartedAt: packetStart, clock: .uptime))
        }
        XCTAssertTrue(worker.jobs.isEmpty)

        let sampleCount = monitor.inputTiming.sampleCount(for: ActiveSpeakerTiming.modelWindow)
        let windowStart = clock.now - Double(sampleCount) / Double(ActiveSpeakerMFCC.sampleRate)
        for index in 0..<ActiveSpeakerTiming.modelWindow.rawValue {
            monitor.consumeVideo(.init(timestamp: windowStart + Double(index) * monitor.inputTiming.videoFrameInterval,
                                       grayscale: crop(UInt8(index)), sourceEpoch: 1))
        }

        let job = try XCTUnwrap(worker.jobs.first)
        XCTAssertEqual(job.samples, Array(repeating: Int16(100), count: sampleCount))
        XCTAssertEqual(job.faces.compactMap(\.first), (0..<10).map(UInt8.init))
    }

    /// Creates a production monitor whose only external work is supplied by a deterministic fixture.
    ///
    /// Args:
    ///   timing: Actual camera profile selected for this fixture.
    /// Returns:
    ///   Monitor, inspectable bounded worker and manually advanced monotonic clock.
    @MainActor
    private func makeMonitor(_ timing: ActiveSpeakerInputTiming,
                             ownerMouthEvidence: @escaping (TimeInterval) -> LookToSpeakMouthEvidence? = { now in
                                 .init(startedAt: now - 0.4, endedAt: now, burstEpoch: 1, sourceEpoch: 1)
                             }) async
        -> (ActiveSpeakerMonitor, Worker, Clock) {
        let worker = Worker()
        let clock = Clock()
        let monitor = ActiveSpeakerMonitor(worker: worker, uptime: { clock.now }, ownerMouthEvidence: ownerMouthEvidence)
        let ready = expectation(description: "fixture model readiness")
        monitor.onAvailabilityChange = { if $0 { ready.fulfill() } }
        monitor.start()
        await fulfillment(of: [ready], timeout: 1)
        monitor.configureInput(deviceID: "companion-camera", inputTiming: timing)
        return (monitor, worker, clock)
    }

    /// Delivers uniquely identified synthetic video and unchanged PCM in capture-time order.
    ///
    /// Args:
    ///   monitor: Production input scheduler under test.
    ///   clock: Manually advanced shared uptime domain.
    ///   videoFPS: Real input frame rate, intentionally independent of model cadence.
    ///   epoch: Actual camera track generation.
    ///   ticks: Number of original 20 ms PCM packets to deliver.
    @MainActor
    private func feed(_ monitor: ActiveSpeakerMonitor, clock: Clock, videoFPS: Double, epoch: Int, ticks: Int = 32,
                      amplitude: Int16 = 100, quietThreshold: Float? = nil) {
        let start = clock.now + 0.02
        var nextVideo = start
        var frame = 0
        for tick in 0..<ticks {
            clock.now = start + Double(tick) * 0.02
            while nextVideo <= clock.now {
                monitor.consumeVideo(.init(timestamp: nextVideo, grayscale: crop(UInt8(frame + 1)), sourceEpoch: epoch))
                frame += 1
                nextVideo = start + Double(frame) / videoFPS
            }
            monitor.consumeAudio(pcm(amplitude), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime),
                                 quietThreshold: quietThreshold)
        }
    }

    /// Waits briefly for an actor-delivered scalar callback, with no model or device polling.
    ///
    /// Args:
    ///   monitor: Monitor receiving the queued fixture completion.
    ///   timing: Expected frozen evidence profile.
    @MainActor
    private func waitForEvidence(_ monitor: ActiveSpeakerMonitor, timing: ActiveSpeakerInputTiming) async {
        for _ in 0..<100 where monitor.evidenceInputTiming != timing {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(monitor.evidenceInputTiming, timing)
    }

    /// Creates one PCM packet with a constant sample value.
    /// Args:
    ///   value: Sample value used throughout the packet.
    ///
    /// Returns:
    ///   Exactly 320 mono PCM16 samples.
    private func pcm(_ value: Int16 = 100) -> Data {
        Array(repeating: value, count: 320).withUnsafeBytes { Data($0) }
    }

    /// Encodes a frame identity into a valid synthetic grayscale crop.
    ///
    /// Args:
    ///   value: Distinct source-frame identifier for duplicate detection.
    /// Returns:
    ///   One 112 by 112 crop without a face image.
    private func crop(_ value: UInt8) -> [UInt8] { Array(repeating: value, count: 112 * 112) }

    @MainActor
    private final class Clock { var now: TimeInterval = 100 }

    /// Stores only the bounded synthetic requests used by each test.
    private final class Worker: ActiveSpeakerPredicting, @unchecked Sendable {
        struct Job: Sendable {
            let samples: [Int16]
            let faces: [[UInt8]]
            let startedAt: TimeInterval
            let captureFrameInterval: TimeInterval
            let sourceEpoch: Int
            let inputTiming: ActiveSpeakerInputTiming
            let completion: @Sendable (Result<ActiveSpeakerPrediction, Error>) -> Void

            /// Completes a fixture with scalar positive probabilities and its original metadata.
            ///
            /// Args:
            ///   time: Deterministic inference-completion uptime.
            func complete(at time: TimeInterval) {
                completion(.success(.init(windowStartedAt: startedAt,
                    avSpeaking: Array(repeating: 0.99, count: 10), visualSpeaking: Array(repeating: 0.99, count: 10),
                    analyzedAt: time, sourceEpoch: sourceEpoch, window: .responsive,
                    captureFrameInterval: captureFrameInterval)))
            }
        }
        private let lock = NSLock()
        private var pending: [Job] = []
        var jobs: [Job] { lock.withLock { pending } }

        /// Reports fixture readiness immediately without constructing a model.
        ///
        /// Args:
        ///   completion: Availability callback from the production monitor.
        func load(completion: @escaping @Sendable (Bool) -> Void) { completion(true) }

        /// Retains one request so tests control completion ordering across source generations.
        ///
        /// Args:
        ///   samples: Original PCM passed by production scheduling.
        ///   faces: Distinct selected synthetic crops.
        ///   startedAt: Window capture uptime.
        ///   captureFrameInterval: Projected model interval.
        ///   sourceEpoch: Frozen source generation.
        ///   inputTiming: Frozen MFCC cadence.
        ///   completion: Production result callback retained until explicit completion.
        func predict(samples: [Int16], faces: [[UInt8]], startedAt: TimeInterval,
                     captureFrameInterval: TimeInterval, sourceEpoch: Int, inputTiming: ActiveSpeakerInputTiming,
                     completion: @escaping @Sendable (Result<ActiveSpeakerPrediction, Error>) -> Void) {
            lock.withLock {
                pending.append(.init(samples: samples, faces: faces, startedAt: startedAt,
                    captureFrameInterval: captureFrameInterval, sourceEpoch: sourceEpoch,
                    inputTiming: inputTiming, completion: completion))
            }
        }
    }
}
