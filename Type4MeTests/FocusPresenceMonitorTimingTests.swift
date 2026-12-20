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
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / Double(deliveredFPS), sourceEpoch: 1), direction: .facing)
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
                monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .facing)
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
        monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .facing)
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        monitor.invalidateSource(reason: .faceFrameUnavailable)
        XCTAssertEqual(monitor.sourceGeneration, initial + 1)
        XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
        monitor.stop()
    }

    @MainActor
    func testLeavingFocusDiscardsAudioAndOwnerEvidenceUntilTheNextCapture() throws {
        for timing in ActiveSpeakerInputTiming.allCases {
            let (monitor, clock) = makeMonitor(timing)
            let fps = 1 / timing.videoFrameInterval
            feed(monitor, clock: clock, videoFPS: fps, epoch: 1, amplitude: 300)
            let previous = monitor.sourceGeneration
            XCTAssertNotNil(monitor.openWindow(now: clock.now))
            monitor.didClaimUtterance()

            monitor.stop()
            feed(monitor, clock: clock, videoFPS: fps, epoch: 2, amplitude: 500)
            XCTAssertFalse(monitor.hasFreshOwnerFrame(now: clock.now))
            XCTAssertFalse(monitor.isSourceCurrent(generation: previous, now: clock.now))
            XCTAssertNil(monitor.openWindow(now: clock.now))

            monitor.start()
            let focusAt = clock.now
            XCTAssertFalse(monitor.hasUsableVideoInput(now: clock.now))
            XCTAssertNil(monitor.openWindow(now: clock.now))
            feed(monitor, clock: clock, videoFPS: fps, epoch: 3, amplitude: 600)

            let window = try XCTUnwrap(monitor.openWindow(now: clock.now))
            XCTAssertGreaterThanOrEqual(window.start, focusAt)
            let expected = pcm(600)
            XCTAssertTrue(window.packets.allSatisfy { $0.data == expected })
            monitor.stop()
        }
    }

    @MainActor
    func testSoftSpeechCanOpenAtItsFixedVoiceThreshold() {
        for threshold: Float? in [nil, 50, 250] {
            let (monitor, clock) = makeMonitor(.standard25)
            feed(monitor, clock: clock, videoFPS: 25, epoch: 1, amplitude: 55, voiceThreshold: threshold)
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
                    monitor.consumeVideo(.init(timestamp: time, sourceEpoch: 1), direction: .facing)
                }
                monitor.consumeAudio(pcm(), timing: .init(sourceStartedAt: time, clock: .uptime))
            }
            let picture = FocusOwnerFrame(timestamp: start + 0.44, sourceEpoch: 1)
            let packet = CapturedAudioFrameTiming(sourceStartedAt: start + 0.46, clock: .uptime)
            clock.now = start + 0.48
            if audioLast { monitor.consumeVideo(picture, direction: .facing) }
            else { monitor.consumeAudio(pcm(), timing: packet) }
            XCTAssertNil(monitor.openWindow(now: clock.now))
            if audioLast { monitor.consumeAudio(pcm(), timing: packet) }
            else { monitor.consumeVideo(picture, direction: .facing) }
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
                monitor.consumeVideo(.init(timestamp: time, sourceEpoch: 1), direction: .facing)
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
    func testReadinessAndLoudAdmissionUseTheSameExposuresInBothDeliveryOrders() {
        for (fps, required) in [(20, 10), (25, 12), (30, 15), (60, 29)] {
            for audioFirst in [true, false] {
                let (monitor, clock) = makeMonitor(.standard25)
                monitor.updateCaptureFrameInterval(1 / Double(fps))
                let start = clock.now
                var audio = 0
                for i in 0..<(2 * required) {
                    let time = start + Double(i) / Double(fps)
                    clock.now = start + Double(i + 1) / Double(fps)
                    let frame = FocusOwnerFrame(timestamp: time, sourceEpoch: 1)
                    let direction: LookToSpeakGate.FrameVote = i.isMultiple(of: 2) ? .yaw : .cameraForward
                    if !audioFirst { monitor.consumeVideo(frame, direction: direction) }
                    while (audio + 1) * fps <= (i + 1) * 50 {
                        let timing = CapturedAudioFrameTiming(sourceStartedAt: start + Double(audio) / 50, clock: .uptime)
                        monitor.consumeAudio(pcm(900), timing: timing)
                        audio += 1
                    }
                    if audioFirst { monitor.consumeVideo(frame, direction: direction) }
                    let ready = i + 1 == 2 * required
                    XCTAssertEqual(monitor.hasFacingOwner(now: clock.now), ready)
                    XCTAssertEqual(monitor.openWindow(now: clock.now) != nil, ready)
                }
                clock.now += ActiveSpeakerTiming.maximumCaptureAge + 0.01
                XCTAssertFalse(monitor.hasFacingOwner(now: clock.now))
                XCTAssertNil(monitor.openWindow(now: clock.now))
            }
        }
    }

    @MainActor
    func testRearmingKeepsReadinessButAReacquiredTrackMustQualifyAgain() {
        let (monitor, clock) = makeMonitor(.standard25)
        for _ in 0..<12 {
            clock.now += 0.04
            monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .facing)
        }
        XCTAssertTrue(monitor.hasFacingOwner(now: clock.now))
        monitor.prepareForNextUtterance()
        XCTAssertTrue(monitor.hasFacingOwner(now: clock.now))
        monitor.didClaimUtterance()
        for _ in 0..<12 {
            clock.now += 0.04
            monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .facing)
        }
        clock.now += 0.04
        monitor.invalidateSource(reason: .videoTrack)
        monitor.prepareForNextUtterance()
        monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 2), direction: .facing)
        XCTAssertFalse(monitor.hasFacingOwner(now: clock.now))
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
                    monitor.consumeVideo(.init(timestamp: start + Double(index) / 30, sourceEpoch: 1), direction: .facing)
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
                    monitor.consumeVideo(.init(timestamp: capturedAt, sourceEpoch: 1), direction: .facing)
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
        monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .facing)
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
            monitor.consumeVideo(.init(timestamp: windowStart + Double(index) * monitor.inputTiming.videoFrameInterval, sourceEpoch: 1), direction: .facing)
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
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1), direction: .facing)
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
                monitor.consumeVideo(.init(timestamp: t, sourceEpoch: 1), direction: .facing)
            }
            monitor.consumeAudio(pcm(900), timing: .init(sourceStartedAt: t, clock: .uptime))
        }
        XCTAssertTrue(closures.isEmpty, "a visible owner with ongoing sound keeps the recording open")
        XCTAssertEqual(accepted.packets.map(\.data), Array(original.prefix(48)))
    }

    @MainActor
    func testTurnClosesWithOngoingSoundAtCameraCadenceOnlyAfterSevenEighths() {
        for fps in [20, 25, 30, 60] {
            let (monitor, clock) = makeMonitor(.standard25)
            let interval = 1 / Double(fps)
            monitor.updateCaptureFrameInterval(interval)
            let required = Int(ceil(Double(FocusSpeechWindow.pictureCount(frameInterval: interval)) * 7 / 8))
            var reasons: [String] = []
            monitor.onCloseWindow = { reasons.append($0) }
            let start = clock.now
            monitor.didClaimUtterance()
            var nextAudio = start
            for i in 0..<(fps + required + 2) {
                clock.now = start + Double(i) * interval
                while nextAudio + 0.02 <= clock.now {
                    monitor.consumeAudio(pcm(900), timing: .init(sourceStartedAt: nextAudio, clock: .uptime))
                    nextAudio += 0.02
                }
                // A brief glance, a return to the screen, then a sustained turn.
                monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1),
                                     direction: (i < fps / 4 || i >= fps) ? .yaw : .facing)
                XCTAssertEqual(reasons, i + 1 < fps + required ? [] : ["ownerTurnedAway"])
            }
        }
    }

    @MainActor
    func testTurnFollowedByTrackLossKeepsVotesOnlyForTheSameCamera() {
        for reset in [FocusPresenceMonitor.SourceResetReason.videoTrack, .cameraSource, .visualAnalysis] {
            let (monitor, clock) = makeMonitor(.standard25)
            var reasons: [String] = []
            monitor.onCloseWindow = { reasons.append($0) }
            monitor.didClaimUtterance()
            let start = clock.now
            for i in 0..<21 {
                clock.now = start + Double(i) / 25
                if i < 12 {
                    monitor.consumeVideo(.init(timestamp: clock.now, sourceEpoch: 1), direction: .yaw)
                } else {
                    if i == 12 { monitor.invalidateSource(reason: reset) }
                    monitor.consumeMissingPicture(owner: false, at: clock.now)
                }
                if i < 20 { XCTAssertTrue(reasons.isEmpty) }
            }
            XCTAssertEqual(reasons, reset == .videoTrack ? ["ownerTurnedAway"] : [])
        }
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
                      amplitude: Int16 = 100, voiceThreshold: Float? = nil) {
        let start = clock.now + 0.02
        var nextVideo = start
        var frame = 0
        for tick in 0..<ticks {
            clock.now = start + Double(tick) * 0.02
            while nextVideo <= clock.now {
                monitor.consumeVideo(.init(timestamp: nextVideo, sourceEpoch: epoch), direction: .facing)
                frame += 1
                nextVideo = start + Double(frame) / videoFPS
            }
            monitor.consumeAudio(pcm(amplitude), timing: .init(sourceStartedAt: clock.now - 0.02, clock: .uptime),
                                 voiceThreshold: voiceThreshold)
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
