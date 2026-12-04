import XCTest
import os
@testable import Type4Me

final class HotkeyRecordingAutoStopTests: XCTestCase {
    /// A batch shortcut keeps capturing through silence and receives final text after manual stop.
    func testNoisyHotkeyWithoutPartialWaitsForManualStopAndDeliversFinalText() async throws {
        let fixture = try await makeFixture(acousticMode: .noisy)
        await feed(fixture.session, amplitude: 1_000, frames: 10)
        await assertRecording(fixture.session)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertManualOutput(fixture)
    }

    /// A quiet shortcut without calibration stays manual instead of enabling a fallback end gate.
    func testQuietHotkeyWithoutBaselineKeepsManualStop() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: nil)
        XCTAssertFalse(fixture.policy.enabled)
        XCTAssertFalse(fixture.policy.usesUncalibratedQuietFallback)
        XCTAssertNil(fixture.policy.quietThreshold)
        XCTAssertFalse(fixture.policy.allowsFalseStartCancellation)
        await feed(fixture.session, amplitude: 1_000, frames: 10)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertManualOutput(fixture)
    }

    /// Quiet calibration cannot turn a shortcut's low-volume speech or later silence into auto stop.
    func testCalibratedQuietHotkeyWaitsForManualStopAfterLowVolumeSpeech() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: 50)
        XCTAssertFalse(fixture.policy.usesUncalibratedQuietFallback)
        await feed(fixture.session, amplitude: 93, frames: 250)
        await assertRecording(fixture.session)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertManualOutput(fixture)
    }

    /// Changing or repeated captions never let silence finish a manually started streaming capture.
    func testStreamingHotkeyKeepsManualStopWithChangingOrRepeatedText() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: nil, recognitionMode: .streaming)
        for index in 0..<10 {
            await fixture.session.ingestASREventForTesting(.transcript(partial("还在说\(index)")))
            await feed(fixture.session, amplitude: 93, frames: 30)
            await assertRecording(fixture.session)
        }
        let last = partial("这句话说完了")
        await fixture.session.ingestASREventForTesting(.transcript(last))
        await feed(fixture.session, amplitude: 0, frames: 35)
        await assertRecording(fixture.session)
        await fixture.session.ingestASREventForTesting(.transcript(last))
        await feed(fixture.session, amplitude: 0, frames: 5)
        await assertManualOutput(fixture)
    }

    /// Either Auto Focus setting retains manual stop through a five-second pause in both modes.
    func testHotkeyWaitsThroughLongPauseWithEitherAutoFocusSetting() async throws {
        for focusEnabled in [false, true] {
            for mode in FocusAcousticMode.allCases {
                let fixture = try await makeFixture(
                    acousticMode: mode, focusEnabled: focusEnabled, quietThreshold: 50
                )
                await feed(fixture.session, amplitude: 1_000, frames: 10)
                await fixture.session.ingestASREventForTesting(.transcript(partial("苹果放在桌上")))
                await feed(fixture.session, amplitude: 0, frames: 250)
                await assertManualOutput(fixture)
            }
        }
    }

    /// A stale capture's silence cannot submit the current shortcut sentence.
    func testStaleAudioGenerationCannotEndCurrentHotkeyRecording() async throws {
        let fixture = try await makeFixture(acousticMode: .noisy)
        let activeGeneration = await fixture.session.activeRecordingGenerationForStop()
        let current = try XCTUnwrap(activeGeneration)
        await feed(fixture.session, amplitude: 1_000, frames: 10, generation: current)
        await feed(fixture.session, amplitude: 0, frames: 250, generation: current - 1)
        await feedFaceAbsence(fixture.session, owner: current, duration: 0.8)
        await assertRecording(fixture.session)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
        await feed(fixture.session, amplitude: 0, frames: 60, generation: current)
        await assertManualOutput(fixture)
    }

    func testFaceAbsenceEndsOnlyTheOwningAutomaticRecordingAndDeliversFinalASR() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: 50)
        await fixture.session.configureRecordingEndGateForTesting(
            policy: .freeze(autoStopEnabled: true, acousticMode: .quiet,
                            calibratedQuietThreshold: 50, isAutomaticTrigger: true),
            configuration: .init(silenceSeconds: 0.8, noisyThreshold: 183)
        )
        let active = await fixture.session.activeRecordingGenerationForStop()
        let owner = try XCTUnwrap(active)
        await feed(fixture.session, amplitude: 1_000, frames: 45, generation: owner)
        await feedFaceAbsence(fixture.session, owner: owner - 1, duration: 0.8)
        await assertRecording(fixture.session)
        await feedFaceAbsence(fixture.session, owner: owner, duration: 0.8)
        let text = await fixture.session.stoppedTextForTesting()
        let ends = await fixture.client.endAudioCount
        XCTAssertEqual(text, "苹果放在桌上")
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 1)
        XCTAssertEqual(fixture.autoCancels.withLock { $0 }, 0)
    }

    func testFocusWindowDrainsPartialAudioBeforeEndAndFinalTranscript() async throws {
        let session = RecognitionSession()
        let client = HotkeyFinalOnlyASR()
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "fixture"]))
        await session.prepareRecordingStopForTesting(client: client, config: config, provider: .volcano,
                                                    focusWindowEndpoint: true)
        let active = await session.activeRecordingGenerationForStop()
        let owner = try XCTUnwrap(active)
        let frames = (101...105).map { pcmFrame(amplitude: Int16($0)) }
        for packet in frames { await session.acceptExternalAudioFrame(packet, expectedGeneration: owner) }
        await session.finishFocusWindow(expectedGeneration: owner - 1, reason: "quiet")
        await assertRecording(session)
        await session.finishFocusWindow(expectedGeneration: owner, reason: "quiet")
        await session.finishFocusWindow(expectedGeneration: owner, reason: "quiet")
        let received = await client.audioAtEnd
        let ends = await client.endAudioCount
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(received, frames.reduce(into: Data()) { $0.append($1) })
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(text, "苹果放在桌上")
    }

    func testOverlappingFocusWindowOnlySealsOnItsOwnEndMarker() async throws {
        let session = RecognitionSession()
        let client = HotkeyFinalOnlyASR()
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "fixture"]))
        await session.prepareBufferedPipelineForTesting(processor: { _ in })
        await session.setBufferedRecognizerForTesting { (client, config) }
        let started = await session.startBufferedRecording(
            mode: .direct, initialAudioChunks: [pcmFrame(amplitude: 300)], externalAudioInput: true,
            focusWindowEndpoint: true, stopPolicy: .freeze(autoStopEnabled: true, acousticMode: .quiet,
                calibratedQuietThreshold: 50, isAutomaticTrigger: true))
        XCTAssertTrue(started)
        let active = await session.bufferedSnapshotForTesting()
        let owner = try XCTUnwrap(active.activeID)
        await feedFaceAbsence(session, owner: owner, duration: 2)
        await session.finishFocusWindow(expectedGeneration: owner - 1, reason: "ownerStopped")
        let stillActive = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(stillActive.activeID, owner)
        await session.acceptExternalAudioFrame(pcmFrame(amplitude: 105), expectedGeneration: owner)
        await session.finishFocusWindow(expectedGeneration: owner, reason: "ownerStopped")
        let sealed = await session.bufferedSnapshotForTesting()
        XCTAssertNil(sealed.activeID)
        XCTAssertEqual(sealed.pendingIDs, [owner])
    }

    func testFaceAbsenceSealsOnlyTheOwningAutomaticBuffer() async throws {
        let defaults = UserDefaults.standard
        let key = FocusAutoStopSilenceSetting.storageKey
        let savedDelay = defaults.object(forKey: key)
        defaults.set(0.8, forKey: key)
        defer {
            if let savedDelay { defaults.set(savedDelay, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let session = RecognitionSession()
        let client = HotkeyFinalOnlyASR()
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "synthetic-not-used"]))
        await session.prepareBufferedPipelineForTesting(processor: { _ in })
        await session.setBufferedRecognizerForTesting { (client, config) }
        let started = await session.startBufferedRecording(
            mode: .direct, initialAudioChunks: [pcmFrame(amplitude: 1_000)], externalAudioInput: true,
            stopPolicy: .freeze(autoStopEnabled: true, acousticMode: .quiet,
                                calibratedQuietThreshold: 50, isAutomaticTrigger: true)
        )
        XCTAssertTrue(started)
        let initial = await session.bufferedSnapshotForTesting()
        let owner = try XCTUnwrap(initial.activeID)
        await feedFaceAbsence(session, owner: owner - 1, duration: 0.8)
        let ongoing = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(ongoing.activeID, owner)
        await feedFaceAbsence(session, owner: owner, duration: 0.8)
        let sealed = await session.bufferedSnapshotForTesting()
        XCTAssertNil(sealed.activeID)
        XCTAssertEqual(sealed.pendingIDs, [owner])
    }

    private func feedFaceAbsence(_ session: RecognitionSession, owner: Int, duration: TimeInterval) async {
        let start = ProcessInfo.processInfo.systemUptime
        let steps = Int(ceil(duration / 0.1))
        for step in 0...steps {
            let time = start + duration * Double(step) / Double(steps)
            await session.acceptFocusFacePresence(false, capturedAt: time, maximumAge: 0.45,
                                                  expectedGeneration: owner, now: time)
        }
    }

    /// A shortcut remains manual when Auto Focus changes during the captured sentence.
    func testAutoFocusChangesCannotAutoStopAnActiveShortcutRecording() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "tf_focusWakeupEnabled")
        defer {
            if let saved { defaults.set(saved, forKey: "tf_focusWakeupEnabled") }
            else { defaults.removeObject(forKey: "tf_focusWakeupEnabled") }
        }
        for enabledAtStart in [true, false] {
            let fixture = try await makeFixture(acousticMode: .noisy, focusEnabled: enabledAtStart)
            defaults.set(!enabledAtStart, forKey: "tf_focusWakeupEnabled")
            await feed(fixture.session, amplitude: 1_000, frames: 10)
            await fixture.session.ingestASREventForTesting(.transcript(partial("苹果放在桌上")))
            await feed(fixture.session, amplitude: 0, frames: 250)
            await assertManualOutput(fixture)
        }
    }

    /// A shortcut buffer rejects stale audio and only seals after its explicit manual stop.
    func testHotkeyBufferWaitsForManualStopAndRejectsOldGenerationSilence() async throws {
        let defaults = UserDefaults.standard
        let savedDelay = defaults.object(forKey: FocusAutoStopSilenceSetting.storageKey)
        let savedWindow = defaults.object(forKey: "tf_focusAutoStopRMSWindowFrames")
        defaults.set(0.8, forKey: FocusAutoStopSilenceSetting.storageKey)
        defaults.set(2, forKey: "tf_focusAutoStopRMSWindowFrames")
        defer {
            if let savedDelay { defaults.set(savedDelay, forKey: FocusAutoStopSilenceSetting.storageKey) }
            else { defaults.removeObject(forKey: FocusAutoStopSilenceSetting.storageKey) }
            if let savedWindow { defaults.set(savedWindow, forKey: "tf_focusAutoStopRMSWindowFrames") }
            else { defaults.removeObject(forKey: "tf_focusAutoStopRMSWindowFrames") }
        }
        let session = RecognitionSession()
        let client = HotkeyFinalOnlyASR()
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "synthetic-not-used"]))
        await session.prepareBufferedPipelineForTesting()
        await session.setBufferedRecognizerForTesting { (client, config) }
        let released = OSAllocatedUnfairLock(initialState: [Int]())
        let cancellations = OSAllocatedUnfairLock(initialState: 0)
        await session.setOnCaptureReleased { id in released.withLock { $0.append(id) } }
        await session.setOnAutoCancel { _ in cancellations.withLock { $0 += 1 } }
        let policy = RecordingStopPolicy.freeze(
            autoStopEnabled: RMSGatePolicy.usesEndGateForPipelineStart(source: .hotkey, focusWakeupEnabled: true),
            acousticMode: .quiet, calibratedQuietThreshold: nil, isAutomaticTrigger: false
        )
        let started = await session.startBufferedRecording(
            mode: .direct, stopPolicy: policy, autoStopThresholdOverride: 183
        )
        XCTAssertTrue(started)
        let initial = await session.bufferedSnapshotForTesting()
        let id = try XCTUnwrap(initial.activeID)
        let speech = pcmFrame(amplitude: 1_000)
        let silence = pcmFrame(amplitude: 0)
        for _ in 0..<10 { await session.acceptExternalAudioFrame(speech, expectedGeneration: id) }
        for _ in 0..<100 { await session.acceptExternalAudioFrame(silence, expectedGeneration: id - 1) }
        let stillRecording = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(stillRecording.activeID, id)
        for _ in 0..<60 { await session.acceptExternalAudioFrame(silence, expectedGeneration: id) }
        let pausedSpeech = await session.bufferedSnapshotForTesting()
        XCTAssertEqual(pausedSpeech.activeID, id)
        XCTAssertTrue(pausedSpeech.pendingIDs.isEmpty)
        XCTAssertTrue(released.withLock { $0 }.isEmpty)
        XCTAssertEqual(cancellations.withLock { $0 }, 0)
        await session.stopRecording(expectedGeneration: id)
        let sealed = await session.bufferedSnapshotForTesting()
        XCTAssertNil(sealed.activeID)
        XCTAssertEqual(sealed.pendingIDs, [id])
        XCTAssertEqual(released.withLock { $0 }, [id])
        XCTAssertEqual(cancellations.withLock { $0 }, 0)
        await session.setState(.idle)
        let deadline = ContinuousClock.now + .seconds(2)
        while await session.stoppedTextForTesting() == nil, ContinuousClock.now < deadline { await Task.yield() }
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "苹果放在桌上")
        let ends = await client.endAudioCount
        XCTAssertEqual(ends, 1)
    }

    private struct Fixture {
        let session: RecognitionSession
        let client: HotkeyFinalOnlyASR
        let policy: RecordingStopPolicy
        let autoStops: OSAllocatedUnfairLock<Int>
        let autoCancels: OSAllocatedUnfairLock<Int>
    }

    /// Creates a real session stop pipeline with a final-only recognizer and intercepted output.
    ///
    /// Args:
    ///   acousticMode: Frozen start-time acoustic mode.
    ///   focusEnabled: Frozen Auto Focus preference for this ordinary shortcut.
    ///   quietThreshold: Current microphone's verified quiet threshold, if available.
    ///   recognitionMode: Provider mode; batch fixtures intentionally emit no partials.
    /// Returns:
    ///   A fixture without microphone, network, real credentials or system text injection.
    private func makeFixture(
        acousticMode: FocusAcousticMode, focusEnabled: Bool = true,
        quietThreshold: Float? = nil, recognitionMode: ASRRecognitionMode = .batch
    ) async throws -> Fixture {
        let session = RecognitionSession()
        let client = HotkeyFinalOnlyASR()
        let config = try XCTUnwrap(StepFunASRConfig(credentials: [
            "apiKey": "synthetic-not-used", "recognitionMode": recognitionMode.rawValue,
        ]))
        let policy = RecordingStopPolicy.freeze(
            autoStopEnabled: RMSGatePolicy.usesEndGateForPipelineStart(
                source: .hotkey, focusWakeupEnabled: focusEnabled
            ),
            acousticMode: acousticMode, calibratedQuietThreshold: quietThreshold, isAutomaticTrigger: false
        )
        await session.configureRecordingEndGateForTesting(
            policy: policy,
            configuration: .init(silenceSeconds: 0.8, noisyThreshold: 183, noisyWindowFrames: 2)
        )
        // The shortcut's microphone level independently established speech before this stop fixture.
        await session.prepareRecordingStopForTesting(client: client, config: config, recordingDuration: 2) { nil }
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let cancels = OSAllocatedUnfairLock(initialState: 0)
        await session.setOnAutoStop { _ in stops.withLock { $0 += 1 } }
        await session.setOnAutoCancel { _ in cancels.withLock { $0 += 1 } }
        return Fixture(session: session, client: client, policy: policy, autoStops: stops, autoCancels: cancels)
    }

    /// Sends exact PCM16 frames through the session's production end-gate handler.
    ///
    /// Args:
    ///   session: Fixture whose capture owns the frames.
    ///   amplitude: Alternating signed PCM16 sample amplitude.
    ///   frames: Number of complete 20 ms frames.
    ///   generation: Optional explicit owner used to exercise stale-frame rejection.
    private func feed(_ session: RecognitionSession, amplitude: Int16, frames: Int, generation: Int? = nil) async {
        let frame = pcmFrame(amplitude: amplitude)
        for _ in 0..<frames {
            await session.consumeRecordingFrameForTesting(frame, expectedGeneration: generation)
        }
    }

    /// Builds deterministic mono PCM without opening capture hardware.
    ///
    /// Args:
    ///   amplitude: Alternating signed sample amplitude.
    /// Returns:
    ///   Exactly one standard capture frame.
    private func pcmFrame(amplitude: Int16) -> Data {
        var frame = Data()
        for index in 0..<AudioCaptureEngine.samplesPerFrame {
            let value = UInt16(bitPattern: index.isMultiple(of: 2) ? amplitude : -amplitude)
            frame.append(UInt8(truncatingIfNeeded: value))
            frame.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        return frame
    }

    /// Verifies capture ownership without touching a device or UI.
    private func assertRecording(_ session: RecognitionSession) async {
        let state = await session.state
        XCTAssertEqual(state, .recording)
    }

    /// Requires manual finalization and the real formatted output boundary after uninterrupted capture.
    ///
    /// Args:
    ///   fixture: Scripted capture that must still be recording before the explicit stop.
    private func assertManualOutput(_ fixture: Fixture) async {
        await assertRecording(fixture.session)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
        XCTAssertEqual(fixture.autoCancels.withLock { $0 }, 0)
        await fixture.session.stopRecording()
        let text = await fixture.session.stoppedTextForTesting()
        XCTAssertEqual(text, "苹果放在桌上")
        let ends = await fixture.client.endAudioCount
        XCTAssertEqual(ends, 1)
    }

    /// Creates synthetic changing captions independently from the final provider receipt.
    private func partial(_ text: String) -> RecognitionTranscript {
        RecognitionTranscript(confirmedSegments: [], partialText: text, authoritativeText: "", isFinal: false)
    }
}

/// Emits its only transcript after endAudio, reproducing batch-only recognition's ordering.
private actor HotkeyFinalOnlyASR: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private(set) var endAudioCount = 0
    private var received = Data()
    private(set) var audioAtEnd = Data()

    init() { (stream, continuation) = AsyncStream.makeStream() }
    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws { received.append(data) }
    func endAudio() async throws {
        audioAtEnd = received
        endAudioCount += 1
        let text = "苹果放在桌上"
        continuation.yield(.transcript(RecognitionTranscript(
            confirmedSegments: [text], partialText: "", authoritativeText: text, isFinal: true
        ).completingSession()))
        continuation.yield(.completed)
        continuation.finish()
    }
    func disconnect() async { continuation.finish() }
}
