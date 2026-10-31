import XCTest
import os
@testable import Type4Me

final class HotkeyRecordingAutoStopTests: XCTestCase {
    /// Batch recognition receives endAudio after speech and silence, without needing an interim caption.
    func testNoisyHotkeyWithoutPartialFinishesAndDeliversFinalText() async throws {
        let fixture = try await makeFixture(acousticMode: .noisy)
        await feed(fixture.session, amplitude: 1_000, frames: 10)
        await assertRecording(fixture.session)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertNormalOutput(fixture)
    }

    /// An uncalibrated explicit quiet start uses a generic end gate, never a fabricated quiet threshold.
    func testQuietHotkeyWithoutBaselineFinishesWithGenericFallback() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: nil)
        XCTAssertTrue(fixture.policy.usesUncalibratedQuietFallback)
        XCTAssertNil(fixture.policy.quietThreshold)
        XCTAssertFalse(fixture.policy.allowsFalseStartCancellation)
        await feed(fixture.session, amplitude: 1_000, frames: 10)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertNormalOutput(fixture)
    }

    /// The calibrated quiet algorithm keeps sustained 93-RMS speech alive and submits real silence.
    func testCalibratedQuietHotkeyPreservesContinuousLowVolumeSpeech() async throws {
        let fixture = try await makeFixture(acousticMode: .quiet, quietThreshold: 50)
        XCTAssertFalse(fixture.policy.usesUncalibratedQuietFallback)
        await feed(fixture.session, amplitude: 93, frames: 250)
        await assertRecording(fixture.session)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
        await feed(fixture.session, amplitude: 0, frames: 60)
        await assertNormalOutput(fixture)
    }

    /// Real caption changes keep generic low-level speech alive; identical repeats do not defer its end.
    func testChangingStreamingTextRefreshesSilenceButUnchangedTextDoesNot() async throws {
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
        await assertNormalOutput(fixture)
    }

    /// Disabling Auto Focus retains manual stop through a five-second pause in both acoustic modes.
    func testDisabledAutoFocusHotkeyWaitsThroughLongPauseUntilManualStop() async throws {
        for mode in FocusAcousticMode.allCases {
            let fixture = try await makeFixture(acousticMode: mode, focusEnabled: false, quietThreshold: 50)
            await feed(fixture.session, amplitude: 1_000, frames: 10)
            await fixture.session.ingestASREventForTesting(.transcript(partial("苹果放在桌上")))
            await feed(fixture.session, amplitude: 0, frames: 250)
            await assertRecording(fixture.session)
            XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
            XCTAssertEqual(fixture.autoCancels.withLock { $0 }, 0)
            await fixture.session.stopRecording()
            let text = await fixture.session.stoppedTextForTesting()
            XCTAssertEqual(text, "苹果放在桌上")
            let ends = await fixture.client.endAudioCount
            XCTAssertEqual(ends, 1)
        }
    }

    /// A stale capture's silence cannot submit the current shortcut sentence.
    func testStaleAudioGenerationCannotEndCurrentHotkeyRecording() async throws {
        let fixture = try await makeFixture(acousticMode: .noisy)
        let activeGeneration = await fixture.session.activeRecordingGenerationForStop()
        let current = try XCTUnwrap(activeGeneration)
        await feed(fixture.session, amplitude: 1_000, frames: 10, generation: current)
        await feed(fixture.session, amplitude: 0, frames: 250, generation: current - 1)
        await assertRecording(fixture.session)
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
        await feed(fixture.session, amplitude: 0, frames: 60, generation: current)
        await assertNormalOutput(fixture)
    }

    /// A shortcut's captured setting stays fixed even when the global switch changes mid-sentence.
    func testCapturedAutoFocusSettingDoesNotChangeDuringRecording() async throws {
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
            if enabledAtStart {
                await assertNormalOutput(fixture)
            } else {
                await assertRecording(fixture.session)
                XCTAssertEqual(fixture.autoStops.withLock { $0 }, 0)
                await fixture.session.stopRecording()
            }
        }
    }

    /// A new shortcut buffer seals normally behind an older worker, then delivers its own final result.
    func testHotkeyBufferAutoStopsNormallyAndRejectsOldGenerationSilence() async throws {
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
        await session.prepareRecordingStopForTesting(client: client, config: config, recordingDuration: 2) { nil }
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

    /// Requires normal finalization and the real formatted output boundary, never cancellation.
    private func assertNormalOutput(_ fixture: Fixture) async {
        XCTAssertEqual(fixture.autoStops.withLock { $0 }, 1)
        XCTAssertEqual(fixture.autoCancels.withLock { $0 }, 0)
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

    init() { (stream, continuation) = AsyncStream.makeStream() }
    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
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
