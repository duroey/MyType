import XCTest
@testable import Type4Me

/// Exercises the production focus gate with timestamped owner observations and original PCM.
final class FocusPresenceMonitorTimingTests: XCTestCase {
    @MainActor
    func testNegotiatedCaptureRateCanShowReadyBeforeTheModelCadenceWindow() {
        for (reportedFPS, deliveredFPS, packets, expected) in [(30, 30, 8, true), (60, 60, 4, true),
                                                               (60, 10, 4, false), (60, 25, 10, true)] {
            let (monitor, clock) = makeMonitor(.standard25)
            monitor.configureInput(deviceID: "camera", inputTiming: .standard25, captureFrameInterval: 1 / Double(reportedFPS))
            let start = clock.now
            var index = 0
            for tick in 0...packets {
                clock.now = start + Double(tick) * 0.02
                while start + Double(index) / Double(deliveredFPS) <= clock.now {
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / Double(deliveredFPS), sourceEpoch: 1))
                    index += 1
                }
                if tick > 0 {
                    monitor.consumeAudio(pcm(0), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime))
                }
            }
            XCTAssertEqual(monitor.hasUsableVideoInput(now: clock.now), expected)
            XCTAssertEqual(monitor.inputTiming, .standard25)
            XCTAssertNil(monitor.openWindow(now: clock.now))
            monitor.stop()
        }
    }

    /// The camera can settle the vote in standby and publish it on focus with zero new input.
    @MainActor
    func testConfirmedStandbyGazeIsVisibleAtFocusBeforeAnyNewCameraOrMicrophoneFrame() {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            monitor.enterCameraStandby()
            var gate = LookToSpeakGate()
            gate.start(now: clock.now)
            for index in 0..<4 {
                clock.now += 1.0 / 30
                let observation = LookToSpeakObservation(timestamp: clock.now, faceCount: 1, confidence: 1,
                    faceHeight: 0.5, yaw: 0, pitch: 0, sourceEpoch: 1, ownerMatched: true)
                monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1))
                gate.consume(observation, now: clock.now, hasOwnerCrop: true)
                XCTAssertEqual(gate.hasFacingCropMajority, index == 3)
            }
            func visible() -> LookToSpeakState {
                LookToSpeakReadinessPresentation.resolve(state: gate.state, monitoring: true, calibrating: false,
                    identityAvailable: true,
                    hasVerifiedGaze: gate.hasVerifiedGaze(now: clock.now))
            }
            clock.now += 0.01
            gate.prepareForNextUtterance(now: clock.now)
            monitor.prepareForNextUtterance()
            XCTAssertEqual(visible(), .attentive)
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
            XCTAssertNil(monitor.openWindow(now: clock.now))
            monitor.invalidateSource(reason: .audioContinuity)
            XCTAssertEqual(visible(), .attentive)
            clock.now += ActiveSpeakerTiming.maximumCaptureAge + 1
            gate.prepareForNextUtterance(now: clock.now)
            XCTAssertNotEqual(visible(), .attentive)
            monitor.stop()
        }
    }

    @MainActor
    func testSameCameraRateSwitchPreservesBufferedOwnerFramesAndSynchronizedInput() {
        let (monitor, clock) = makeMonitor(.standard25)
        monitor.configureInput(deviceID: "camera", inputTiming: .standard25, captureFrameInterval: 1.0 / 25)
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1)
        let generation = monitor.sourceGeneration
        for fps in [30.0, 25.0, 30.0] {
            monitor.updateCaptureFrameInterval(1 / fps)
            XCTAssertEqual(monitor.sourceGeneration, generation)
            XCTAssertTrue(monitor.hasFreshOwnerFrame(now: clock.now))
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
        }
        monitor.stop()
    }

    @MainActor
    func testStartupReadinessRequiresLiveAudioAndRealVideoCadence() {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            let start = clock.now
            for index in 0..<10 {
                clock.now = start + Double(index) / 30
                monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1))
                XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            }
            monitor.invalidateSource()
            feed(monitor, clock: clock, videoFPS: 5, epoch: 2)
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertNil(monitor.openWindow(now: clock.now))
            monitor.stop()
        }
    }

    @MainActor
    func testMissingOwnerFrameOnlyRevokesAnEstablishedTrackOnce() {
        let (monitor, clock) = makeMonitor(.standard25)
        let initial = monitor.sourceGeneration
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        XCTAssertEqual(monitor.sourceGeneration, initial)
        monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1))
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        XCTAssertEqual(monitor.sourceGeneration, initial + 1)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        monitor.stop()
    }

    @MainActor
    func testStandbyKeepsTheCameraTrackButRequiresTheNewMicrophonesSamples() {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            let fps = 1 / timing.videoFrameInterval
            feed(monitor, clock: clock, videoFPS: fps, epoch: 1, amplitude: 0)
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
            let previous = monitor.sourceGeneration
            monitor.enterCameraStandby()
            XCTAssertFalse(monitor.isSourceCurrent(generation: previous, now: clock.now))
            for _ in 0..<10 {
                clock.now += timing.videoFrameInterval
                monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1))
                XCTAssertTrue(monitor.hasFreshOwnerFrame(now: clock.now))
                XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            }

            monitor.prepareForNextUtterance()
            let focused = monitor.sourceGeneration
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            feed(monitor, clock: clock, videoFPS: fps, epoch: 1, ticks: 14, amplitude: 0)
            XCTAssertEqual(monitor.sourceGeneration, focused)
            XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertNil(monitor.openWindow(now: clock.now))
            monitor.invalidateSource(reason: .videoTrack)
            XCTAssertFalse(monitor.hasFreshOwnerFrame(now: clock.now))
            monitor.stop()
        }
    }

    @MainActor
    func testStandbyAudioAdmitsTheClickedWindowWithoutANewCaptureAfterFocus() throws {
        let (monitor, clock) = makeMonitor(.standard25)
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
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1))
            }
            XCTAssertNil(buffer.receive(pcm(Int16(200 + index)), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1))
            if index == 3 { buffer.pinClick(at: click) }
        }
        XCTAssertNil(monitor.openWindow(now: clock.now))
        monitor.prepareForNextUtterance(notBefore: start)
        let frames = buffer.resume(clickAt: click, now: clock.now).frames
        let tail = try XCTUnwrap(frames.last)
        monitor.consumeAudio(tail.data, timing: tail.timing, precedingStandbyFrames: frames.dropLast())
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: start))
        XCTAssertLessThan(window.start, click)
        let entire = frames.filter { $0.timing.sourceStartedAt >= window.start - 0.000_001 }
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), entire.map(\.data))
    }

    @MainActor
    func testWarmClickHasAFullAlignedWindowWithZeroPostclickPacketsAtBothRates() throws {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            var openingCallbacks = 0
            monitor.onOpeningWindow = { openingCallbacks += 1 }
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
                    monitor.consumeVideo(.init(timestamp: sourceStart + Double(videoIndex) * timing.videoFrameInterval, sourceEpoch: 1))
                    videoIndex += 1
                }
                buffer.receive(pcm(Int16(100 + index)), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1)
            }
            let click = clock.now
            buffer.pinClick(at: click)
            XCTAssertNil(monitor.openWindow(now: clock.now))
            monitor.prepareForNextUtterance(notBefore: sourceStart)
            let promotion = buffer.resume(clickAt: click, now: clock.now)
            let tail = try XCTUnwrap(promotion.frames.last)
            monitor.consumeAudio(tail.data, timing: tail.timing, precedingStandbyFrames: promotion.frames.dropLast())
            XCTAssertGreaterThanOrEqual(openingCallbacks, 1)
            let prefix = try XCTUnwrap(promotion.clickAudioStart)
            let win = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: prefix))
            XCTAssertEqual(win.packets.count, FocusSpeechWindow.packetCount)
            XCTAssertEqual(win.pictures.count, FocusSpeechWindow.pictureCount(frameInterval: timing.videoFrameInterval))
            XCTAssertEqual(monitor.admittedPackets()?.map(\.data), promotion.frames.suffix(FocusSpeechWindow.packetCount).map(\.data))
            XCTAssertNil(monitor.openWindow(now: clock.now, notBefore: click))
            monitor.stop()
        }
    }

    @MainActor
    func testSixLoudPacketsInStandbyCannotOpenAWholeDecisionWindow() throws {
        let (monitor, clock) = makeMonitor(.standard25)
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
                monitor.consumeVideo(.init(timestamp: time, sourceEpoch: 1))
            }
            let speaking = (70..<76).contains(index)
            buffer.receive(pcm(speaking ? 300 : 0), timing: .init(sourceStartedAt: time, clock: .uptime), owner: 1)
        }
        monitor.prepareForNextUtterance(notBefore: start)
        let promotion = buffer.resume(clickAt: click, now: clock.now)
        let last = try XCTUnwrap(promotion.frames.last)
        monitor.consumeAudio(last.data, timing: last.timing, precedingStandbyFrames: promotion.frames.dropLast())
        XCTAssertNil(monitor.openWindow(now: clock.now))
    }

    @MainActor
    func testDelayedFocusRechecksTheFullWindowAtTheVerifiedClick() throws {
        let (monitor, clock) = makeMonitor(.standard25)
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
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1))
            }
            _ = buffer.receive(pcm((16..<40).contains(i) ? 300 : 0), timing: .init(sourceStartedAt: t, clock: .uptime), owner: 1)
            if i == 39 { buffer.pinClick(at: click) }
        }
        let promotion = buffer.resume(clickAt: click, now: clock.now)
        let boundary = try XCTUnwrap(promotion.clickAudioStart)
        monitor.prepareForNextUtterance(notBefore: boundary)
        let last = try XCTUnwrap(promotion.frames.last)
        monitor.consumeAudio(last.data, timing: last.timing, precedingStandbyFrames: promotion.frames.dropLast(), focusEventAt: click)
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: boundary))
        XCTAssertLessThanOrEqual(window.end, click + 0.000_001)
        let replay = try XCTUnwrap(monitor.admittedPackets())
        XCTAssertEqual(replay.first?.number, window.firstPacket)
        XCTAssertEqual(replay.last?.timing, last.timing)
        XCTAssertGreaterThan(replay.count, window.packets.count)
    }

    @MainActor
    func testQuietSpeechCanOpenAtItsCalibratedThreshold() {
        for threshold: Float? in [nil, 50, 250] {
            let (monitor, clock) = makeMonitor(.standard25)
            feed(monitor, clock: clock, videoFPS: 25, epoch: 1, amplitude: 55, quietThreshold: threshold)
            XCTAssertEqual(monitor.openWindow(now: clock.now) != nil, threshold == 50)
            monitor.stop()
        }
    }

    @MainActor
    func testPresentOwnerAndSoundOpenWithoutAnyLipData() {
        let (monitor, clock) = makeMonitor(.standard25)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 25, epoch: 1, amplitude: 900)
        XCTAssertNotNil(monitor.openWindow(now: clock.now))
    }

    @MainActor
    func testColdFocusOpensAtHalfOfTheFixedWindowWithEitherStreamArrivingLast() throws {
        for audioLast in [true, false] {
            let (monitor, clock) = makeMonitor(.standard25)
            defer { monitor.stop() }
            let start = clock.now
            for index in 0..<23 {
                let time = start + Double(index) * 0.02
                clock.now = time + 0.02
                if index < 22, index.isMultiple(of: 2) {
                    monitor.consumeVideo(.init(timestamp: time, sourceEpoch: 1))
                }
                monitor.consumeAudio(pcm(), timing: .init(sourceStartedAt: time, clock: .uptime))
            }
            let picture = FocusOwnerFrame(timestamp: start + 0.44, sourceEpoch: 1)
            let packet = CapturedAudioFrameTiming(sourceStartedAt: start + 0.46, clock: .uptime)
            clock.now = start + 0.48
            if audioLast { monitor.consumeVideo(picture) }
            else { monitor.consumeAudio(pcm(), timing: packet) }
            XCTAssertNil(monitor.openWindow(now: clock.now))
            if audioLast { monitor.consumeAudio(pcm(), timing: packet) }
            else { monitor.consumeVideo(picture) }
            let window = try XCTUnwrap(monitor.openWindow(now: clock.now))
            XCTAssertEqual(window.packets.count, 24)
            XCTAssertEqual(window.pictures.count, 12)
            XCTAssertEqual(window.start, start, accuracy: 0.000_001)
        }
    }

    @MainActor
    func testAudioFromBeforeCameraStartupCanWinWithLaterOwnerPicturesInTheSameWindow() throws {
        let clock = Clock()
        let monitor = FocusPresenceMonitor(uptime: { clock.now })
        monitor.start()
        defer { monitor.stop() }
        let start = clock.now
        var original = [Data]()
        for index in 0..<48 {
            let time = start + Double(index) * 0.02
            clock.now = time + 0.02
            if index == 24 { monitor.configureInput(deviceID: "camera", inputTiming: .standard25) }
            if index >= 24, index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: time, sourceEpoch: 1))
            }
            let audio = pcm(index < 24 ? Int16(200 + index) : 0)
            original.append(audio)
            monitor.consumeAudio(audio, timing: .init(sourceStartedAt: time, clock: .uptime))
            if index < 46 { XCTAssertNil(monitor.openWindow(now: clock.now)) }
        }
        let gazeBegan = start + 0.48
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now, notBefore: start, endingAfter: gazeBegan))
        XCTAssertEqual(window.start, start, accuracy: 0.000_001)
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), original)
        XCTAssertNil(monitor.openWindow(now: clock.now, endingAfter: clock.now))
    }

    @MainActor
    func testLoudAudioWithAnUnverifiedOrAbsentOwnerCannotOpen() {
        let (monitor, clock) = makeMonitor(.standard25)
        var opened = 0
        monitor.onOpeningWindow = { opened += 1 }
        let start = clock.now
        for i in 0..<64 {
            let t = start + Double(i) * ActiveSpeakerTiming.packetDuration
            clock.now = t + ActiveSpeakerTiming.packetDuration
            if i.isMultiple(of: 2) {
                monitor.consumeMissingPicture(owner: i < 32 ? nil : false, at: t)
            }
            monitor.consumeAudio(pcm(900), timing: .init(sourceStartedAt: t, clock: .uptime))
        }
        XCTAssertEqual(opened, 0)
        XCTAssertNil(monitor.openWindow(now: clock.now))
    }

    /// Silence and a delayed camera callback still supply a fresh input for the gaze checkmark.
    @MainActor
    func testQuietOverlappingCaptureIsReadyAcrossCallbackDelays() {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            let start = clock.now
            var index = 0
            for tick in 1...65 {
                clock.now = start + Double(tick) * 0.02
                monitor.consumeAudio(pcm(0), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime))
                while start + Double(index) / 30 <= clock.now - 0.14 {
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / 30, sourceEpoch: 1))
                    index += 1
                }
                if tick > 40 { XCTAssertTrue(monitor.hasUsableVideoInput(now: clock.now)) }
            }
            XCTAssertNil(monitor.openWindow(now: clock.now))
            clock.now += ActiveSpeakerTiming.maximumCaptureAge + 0.01
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            monitor.stop()
        }
    }

    /// A delayed camera callback selects the original PCM from the same time window.
    @MainActor
    func testDelayedPicturesSelectTheirOriginalPCM() throws {
        let (monitor, clock) = makeMonitor(.standard25)
        defer { monitor.stop() }
        let start = clock.now
        var original: [Data] = []
        var index = 0
        for tick in 0..<57 {
            let value = Int16(100 + tick)
            original.append(pcm(value))
            clock.now = start + Double(tick + 1) * 0.02
            monitor.consumeAudio(pcm(value), timing: .init(sourceStartedAt: start + Double(tick) * 0.02, clock: .uptime))
            if index < 12 {
                let capturedAt = start + 0.465 + Double(index) / 25
                if capturedAt <= clock.now - 0.14 {
                    monitor.consumeVideo(.init(timestamp: capturedAt, sourceEpoch: 1))
                    index += 1
                }
            }
        }
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now))
        let offset = Int(((window.start - start) / ActiveSpeakerTiming.packetDuration).rounded())
        XCTAssertLessThan(offset + window.packets.count, original.count)
        XCTAssertEqual(window.packets.map(\.data), Array(original[offset..<(offset + window.packets.count)]))
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), Array(original[offset...]))
    }

    @MainActor
    func testSourceSwitchRequiresNewOwnerAndAudioAtTheNewCadence() throws {
        let (monitor, clock) = makeMonitor(.companion20)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 20, epoch: 1, ticks: 45)
        let previous = try XCTUnwrap(monitor.openWindow(now: clock.now))
        XCTAssertTrue((24...48).contains(previous.packets.count))
        let oldGeneration = monitor.sourceGeneration

        monitor.configureInput(deviceID: "ordinary-camera", inputTiming: .standard25)
        XCTAssertGreaterThan(monitor.sourceGeneration, oldGeneration)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertNil(monitor.openWindow(now: clock.now))
        XCTAssertNil(monitor.admittedPackets())
        feed(monitor, clock: clock, videoFPS: 25, epoch: 2)
        let current = try XCTUnwrap(monitor.openWindow(now: clock.now))
        XCTAssertTrue((24...48).contains(current.packets.count))
        XCTAssertGreaterThan(current.firstPacket, previous.lastPacket)

        let generation = monitor.sourceGeneration
        monitor.configureInput(deviceID: "ordinary-camera", inputTiming: .standard25)
        XCTAssertEqual(monitor.sourceGeneration, generation)
        monitor.configureInput(deviceID: "other-ordinary-camera", inputTiming: .standard25)
        XCTAssertGreaterThan(monitor.sourceGeneration, generation)
        XCTAssertNil(monitor.openWindow(now: clock.now))
    }

    /// The existing 120 ms real-video discontinuity revokes both evidence and buffered audio.
    @MainActor
    func testCompanionVideoDiscontinuityStillRevokesEvidence() throws {
        let (monitor, clock) = makeMonitor(.companion20)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 22, epoch: 1)
        XCTAssertNotNil(monitor.openWindow(now: clock.now)?.start)
        let generation = monitor.sourceGeneration
        clock.now += ActiveSpeakerTiming.maximumVideoGap + 0.001
        monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1))
        XCTAssertGreaterThan(monitor.sourceGeneration, generation)
        XCTAssertNil(monitor.admittedPackets())
        XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertEqual(monitor.inputTiming, .companion20, "discontinuity cannot dynamically retune cadence")
    }

    /// Capture age and unknown timing retain their fail-closed behavior at the slower model cadence.
    @MainActor
    func testCompanionStaleAndUnknownCaptureRemainUnavailable() throws {
        let (monitor, clock) = makeMonitor(.companion20)
        defer { monitor.stop() }
        feed(monitor, clock: clock, videoFPS: 22, epoch: 1)
        XCTAssertNotNil(monitor.openWindow(now: clock.now))
        clock.now += ActiveSpeakerTiming.maximumCaptureAge + 0.001
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        XCTAssertNil(monitor.openWindow(now: clock.now)?.start)
        monitor.consumeAudio(pcm(), timing: nil)
        XCTAssertNil(monitor.admittedPackets())
    }

    @MainActor
    func testEnergeticAudioAfterSilenceCanMatchLaterVideo() throws {
        let (monitor, clock) = makeMonitor(.standard25)
        defer { monitor.stop() }
        let audioStart = clock.now
        for index in 0..<48 {
            let packetStart = audioStart + Double(index) * 0.02
            clock.now = packetStart + 0.02
            monitor.consumeAudio(pcm(index < 24 ? 0 : 100),
                                 timing: .init(sourceStartedAt: packetStart, clock: .uptime))
        }
        XCTAssertNil(monitor.openWindow(now: clock.now))

        // All twelve exposures lie inside the audio interval, including its last half-open packet.
        let windowStart = clock.now - 0.445
        for index in 0..<12 {
            monitor.consumeVideo(.init(timestamp: windowStart + Double(index) * monitor.inputTiming.videoFrameInterval, sourceEpoch: 1))
        }
        let window = try XCTUnwrap(monitor.openWindow(now: clock.now))
        XCTAssertTrue(window.isLoud)
        XCTAssertTrue(window.packets.contains { $0.data == pcm(0) })
        XCTAssertTrue(window.packets.contains { $0.data == pcm(100) })
    }

    @MainActor
    func testOpeningRetainsTheWholeWinningWindowAndEveryLaterPacket() throws {
        let (monitor, clock) = makeMonitor(.standard25)
        defer { monitor.stop() }
        monitor.openingThreshold = { _ in 100 }
        let start = clock.now
        var original = [Data]()
        for index in 0..<54 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1))
            }
            let packet = pcm(index < 48 && !index.isMultiple(of: 2) ? Int16(200 + index) : Int16(index))
            original.append(packet)
            monitor.consumeAudio(packet, timing: .init(sourceStartedAt: t, clock: .uptime))
        }
        let accepted = try XCTUnwrap(monitor.openWindow(now: clock.now))
        XCTAssertEqual(accepted.firstPacket, 1)
        XCTAssertEqual(accepted.lastPacket, 48)
        XCTAssertEqual(monitor.admittedPackets()?.map(\.data), original)
        XCTAssertEqual(accepted.packets.map(\.data), Array(original.prefix(48)))

        var closures = [String]()
        monitor.onCloseWindow = { closures.append($0) }
        monitor.didClaimUtterance()
        for index in 54..<134 {
            let t = start + Double(index) * 0.02
            clock.now = t + 0.02
            if index.isMultiple(of: 2) {
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1))
            }
            monitor.consumeAudio(pcm(900), timing: .init(sourceStartedAt: t, clock: .uptime))
        }
        XCTAssertTrue(closures.isEmpty, "a visible owner with ongoing sound keeps the recording open")
        XCTAssertEqual(accepted.packets.map(\.data), Array(original.prefix(48)))
    }

    @MainActor
    func testOnlyThisUtterancesRecentAbsentExposuresCanEndRecording() {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            var reasons: [String] = []
            monitor.onCloseWindow = { reasons.append($0) }
            let start = clock.now
            // These real negative readings belong to the time before this utterance.
            for i in 0..<25 {
                clock.now = start + Double(i) * timing.videoFrameInterval
                monitor.consumeMissingPicture(owner: false, at: clock.now)
            }
            monitor.didClaimUtterance()
            let opened = clock.now
            for i in 1...Int(ceil(1.1 / timing.videoFrameInterval)) {
                clock.now = opened + Double(i) * timing.videoFrameInterval
                monitor.consumeMissingPicture(owner: false, at: clock.now)
                if clock.now - opened < 0.84 - 0.000_001 { XCTAssertTrue(reasons.isEmpty) }
            }
            XCTAssertEqual(reasons, ["ownerAbsent"])
            monitor.stop()
        }
    }

    @MainActor
    private func makeMonitor(_ timing: ActiveSpeakerInputTiming) -> (FocusPresenceMonitor, Clock) {
        let clock = Clock()
        let monitor = FocusPresenceMonitor(uptime: { clock.now })
        monitor.start()
        monitor.configureInput(deviceID: "companion-camera", inputTiming: timing)
        return (monitor, clock)
    }

    /// Delivers synthetic owner observations and original PCM in capture-time order.
    ///
    /// Args:
    ///   monitor: Production input scheduler under test.
    ///   clock: Manually advanced shared uptime domain.
    ///   videoFPS: Real input frame rate, intentionally independent of model cadence.
    ///   epoch: Actual camera track generation.
    ///   ticks: Number of original 20 ms PCM packets to deliver.
    @MainActor
    private func feed(_ monitor: FocusPresenceMonitor, clock: Clock, videoFPS: Double, epoch: Int, ticks: Int = 32,
                      amplitude: Int16 = 100, quietThreshold: Float? = nil) {
        let start = clock.now + 0.02
        var nextVideo = start
        var frame = 0
        for tick in 0..<ticks {
            clock.now = start + Double(tick) * 0.02
            while nextVideo <= clock.now {
                monitor.consumeVideo(.init(timestamp: nextVideo, sourceEpoch: epoch))
                frame += 1
                nextVideo = start + Double(frame) / videoFPS
            }
            monitor.consumeAudio(pcm(amplitude), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime),
                                 quietThreshold: quietThreshold)
        }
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

    @MainActor
    private final class Clock { var now: TimeInterval = 100 }
}
