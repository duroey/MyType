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
            XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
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
        for index in 0..<26 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, grayscale: crop(UInt8(index)), sourceEpoch: 1))
            }
            XCTAssertNil(buffer.receive(pcm(Int16(200 + index)), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1))
            if index == 3 { buffer.pinClick(at: click) }
        }
        XCTAssertTrue(worker.jobs.isEmpty)
        monitor.prepareForNextUtterance(notBefore: start)
        let frames = buffer.resume(clickAt: click, now: clock.now).frames
        let tail = try XCTUnwrap(frames.last)
        monitor.consumeAudio(tail.data, timing: tail.timing, precedingStandbyFrames: frames.dropLast())
        let job = try XCTUnwrap(worker.jobs.first)
        XCTAssertLessThan(job.startedAt, click)
        let firstPacket = Int(((job.startedAt - start) * 16_000).rounded()) / 320
        XCTAssertEqual(job.samples.first, Int16(200 + firstPacket))
        await finishJobs(worker, at: clock.now)
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: start))
        XCTAssertLessThan(window.start, click)
        let entire = frames.filter { $0.timing.sourceStartedAt >= window.start - 0.000_001 }
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), entire.map(\.data))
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
            await finishJobs(worker, at: clock.now)
            XCTAssertGreaterThanOrEqual(speakingCallbacks, 1, "\(timing) selected crops \(worker.jobs.map { $0.faces.compactMap(\.first) }), packets \(promotion.frames.count)")
            let prefix = try XCTUnwrap(promotion.clickAudioStart)
            let win = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: prefix))
            XCTAssertEqual(win.packets.count, timing.decisionPacketCount)
            XCTAssertEqual(win.pictures.count, timing.decisionPictureCount)
            XCTAssertEqual(monitor.admittedPackets()?.map(\.data), promotion.frames.suffix(timing.decisionPacketCount).map(\.data))
            XCTAssertNil(monitor.openWindow(now: clock.now, notBefore: click))
            monitor.stop()
        }
    }

    @MainActor
    func testSixLoudPacketsInStandbyCannotOpenAWholeDecisionWindow() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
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
        monitor.prepareForNextUtterance(notBefore: start)
        let promotion = buffer.resume(clickAt: click, now: clock.now)
        let last = try XCTUnwrap(promotion.frames.last)
        monitor.consumeAudio(last.data, timing: last.timing, precedingStandbyFrames: promotion.frames.dropLast())
        XCTAssertTrue(worker.jobs.isEmpty)
        XCTAssertNil(monitor.openWindow(now: clock.now))
    }

    @MainActor
    func testDelayedFocusRechecksTheFullWindowAtTheVerifiedClick() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        monitor.enterCameraStandby()
        let buffer = FocusStandbyAudio()
        monitor.standbyAudio = buffer
        buffer.configure(owner: 1, standby: true)
        let start = clock.now, click = start + 0.8
        for i in 0..<53 {
            let t = start + Double(i) * 0.02
            clock.now = t + 0.02
            if i.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, grayscale: crop(UInt8(i)), sourceEpoch: 1))
            }
            _ = buffer.receive(pcm((16..<40).contains(i) ? 300 : 0), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1)
            if i == 39 { buffer.pinClick(at: click) }
        }
        let promotion = buffer.resume(clickAt: click, now: clock.now)
        let boundary = try XCTUnwrap(promotion.clickAudioStart)
        monitor.prepareForNextUtterance(notBefore: boundary)
        let last = try XCTUnwrap(promotion.frames.last)
        monitor.consumeAudio(last.data, timing: last.timing, precedingStandbyFrames: promotion.frames.dropLast(), focusEventAt: click)
        XCTAssertEqual(worker.jobs.count, 1)
        await finishJobs(worker, at: clock.now)
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: boundary))
        XCTAssertLessThanOrEqual(window.end, click + 0.000_001, "oldest packet \(promotion.frames.first!.timing.sourceStartedAt), click boundary \(boundary), selected images \(worker.jobs.map { $0.faces.compactMap(\.first) })")
        let replay = try XCTUnwrap(monitor.admittedPackets())
        XCTAssertEqual(replay.first?.number, window.firstPacket)
        XCTAssertEqual(replay.last?.timing, last.timing)
        XCTAssertGreaterThan(replay.count, window.packets.count)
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
    func testRoomSpeechWithNegativeVisualScoresDoesNotOpen() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, amplitude: 900)
        XCTAssertFalse(worker.jobs.isEmpty)
        await finishJobs(worker, at: clock.now, visual: 0.1)
        XCTAssertNil(monitor.openWindow(now: clock.now))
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
        for tick in 0..<57 {
            let value = Int16(100 + tick)
            original.append(contentsOf: repeatElement(value, count: AudioCaptureEngine.samplesPerFrame))
            clock.now = start + Double(tick + 1) * 0.02
            monitor.consumeAudio(pcm(value), timing: .init(sourceStartedAt: start + Double(tick) * 0.02, clock: .uptime))
            if index < 12 {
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
        let (monitor, worker, clock) = await makeMonitor(.companion20)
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
        await finishJobs(worker, at: clock.now)
        await waitForEvidence(monitor, timing: .companion20)
        XCTAssertNotNil(monitor.openWindow(now: clock.now)?.start)
        let generation = monitor.sourceGeneration
        clock.now += ActiveSpeakerTiming.maximumVideoGap + 0.001
        monitor.consumeVideo(.init(timestamp: clock.now, grayscale: crop(99), sourceEpoch: 1))
        XCTAssertGreaterThan(monitor.sourceGeneration, generation)
        XCTAssertNil(monitor.evidenceInputTiming)
        XCTAssertNil(monitor.evidenceClockSnapshot)
        XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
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
        XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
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
        let windowStart = clock.now - 0.44
        for index in 0..<11 {
            monitor.consumeVideo(.init(timestamp: windowStart + Double(index) * monitor.inputTiming.videoFrameInterval,
                                       grayscale: crop(UInt8(index)), sourceEpoch: 1))
        }
        let job = try XCTUnwrap(worker.jobs.first)
        let first = Int(((job.startedAt - audioStart) * 16_000).rounded())
        XCTAssertEqual(job.samples, (first..<(first + sampleCount)).map { Int16($0 < 21 * 320 ? 0 : 100) })
        XCTAssertEqual(Set(job.faces.compactMap(\.first)).count, 10)
    }

    @MainActor
    func testDelayedOpeningRetainsTheWholeWinningWindowAndEveryLaterPacket() async throws {
        let (monitor, worker, clock) = await makeMonitor(.standard25)
        defer { monitor.stop() }
        monitor.openingThreshold = { _ in 100 }
        let start = clock.now
        var original = [Data]()
        for index in 0..<30 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, grayscale: crop(UInt8(index)), sourceEpoch: 1))
            }
            let packet = pcm(index < 24 && index.isMultiple(of: 2) ? Int16(200 + index) : Int16(index))
            original.append(packet)
            monitor.consumeAudio(packet, timing: .init(sourceStartedAt: t, clock: .uptime))
        }
        XCTAssertEqual(worker.jobs.count, 1)
        XCTAssertNil(monitor.openWindow(now: clock.now))
        await finishJobs(worker, at: clock.now)
        let accepted = try XCTUnwrap(monitor.openWindow(now: clock.now))
        XCTAssertEqual(accepted.firstPacket, 1)
        XCTAssertEqual(accepted.lastPacket, 24)
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), original)
        XCTAssertEqual(accepted.packets.map(\.data), Array(original.prefix(24)))

        var closures = [String]()
        monitor.onCloseWindow = { closures.append($0) }
        monitor.setReleaseThreshold(60)
        var completed = worker.jobs.count
        monitor.didClaimUtterance()
        for index in 30..<110 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, grayscale: crop(UInt8(index)), sourceEpoch: 1))
            }
            monitor.consumeAudio(pcm(900), timing: .init(sourceStartedAt: t, clock: .uptime))
            await finishJobs(worker, at: clock.now, from: completed, visual: 0.01)
            completed = worker.jobs.count
            if index < 66 { XCTAssertTrue(closures.isEmpty, "a 720 ms visual pause must keep the room audio flowing") }
        }
        XCTAssertEqual(closures, ["ownerStopped"], "the owner stopped moving their lips while the room stayed loud")
        XCTAssertEqual(accepted.packets.map(\.data), Array(original.prefix(24)))
    }

    @MainActor
    func testOnlyThisUtterancesRecentAbsentExposuresCanEndRecording() async {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, _, clock) = await makeMonitor(timing)
            var reasons: [String] = []
            monitor.onCloseWindow = { reasons.append($0) }
            let start = clock.now
            // These real negative readings belong to the time before this utterance.
            for i in 0..<25 {
                clock.now = start + Double(i) * timing.videoFrameInterval
                monitor.consumeMissingPicture(owner: false, at: clock.now)
            }
            monitor.setReleaseThreshold(60)
            monitor.didClaimUtterance()
            let opened = clock.now
            for i in 1...Int(ceil(1.1 / timing.videoFrameInterval)) {
                clock.now = opened + Double(i) * timing.videoFrameInterval
                monitor.consumeMissingPicture(owner: false, at: clock.now)
                if clock.now - opened < 0.84 { XCTAssertTrue(reasons.isEmpty) }
            }
            XCTAssertEqual(reasons, ["ownerAbsent"])
            monitor.stop()
        }
    }

    /// Creates a production monitor whose only external work is supplied by a deterministic fixture.
    ///
    /// Args:
    ///   timing: Actual camera profile selected for this fixture.
    /// Returns:
    ///   Monitor, inspectable bounded worker and manually advanced monotonic clock.
    @MainActor
    private func makeMonitor(_ timing: ActiveSpeakerInputTiming) async -> (ActiveSpeakerMonitor, Worker, Clock) {
        let worker = Worker()
        let clock = Clock()
        let monitor = ActiveSpeakerMonitor(worker: worker, uptime: { clock.now })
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

    @MainActor
    private func finishJobs(_ worker: Worker, at time: TimeInterval, from first: Int = 0, visual: Float = 0.99) async {
        var next = first
        while next < worker.jobs.count && next < first + 20 {
            worker.jobs[next].complete(at: time, visual: visual)
            next += 1
            try? await Task.sleep(for: .milliseconds(1))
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
            func complete(at time: TimeInterval, visual: Float = 0.99) {
                completion(.success(.init(windowStartedAt: startedAt,
                    avSpeaking: Array(repeating: 0.99, count: 10), visualSpeaking: Array(repeating: visual, count: 10),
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
