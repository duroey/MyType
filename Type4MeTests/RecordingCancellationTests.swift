import XCTest
import os
@testable import Type4Me

final class RecordingCancellationTests: XCTestCase {
    /// Both ways a live stream can fail must retry with the original dictation hints.
    func testDoubaoFullAudioRetryPreservesTheRecordingOptions() async throws {
        let term = "MyType"
        let editor = "com.example.editor"
        let context = try XCTUnwrap(DoubaoOfflineContext(
            snapshot: .init(bundleIdentifier: editor, appName: "Editor", appCategory: .document,
                            controlCategory: .multiLine, contextBeforeCursor: "左侧", contextAfterCursor: "右侧",
                            availability: .full, wasTruncated: false),
            vocabulary: .init(references: [.init(wrongText: "麦泰普", correctedText: term, bundleIdentifier: editor)],
                              hotwords: [term])
        ))
        let original = ASRRequestOptions(hotwords: [term, "FrozenFixture"], doubaoOfflineContext: context)
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": "/fixture"]))

        for interruptedWhileRecording in [true, false] {
            let session = RecognitionSession()
            let path = interruptedWhileRecording ? "stream interruption" : "stop"
            let retried = expectation(description: "full-audio retry after \(path)")
            let replay = FinishingASRStub(emitsError: true, onEndAudio: { retried.fulfill() })
            await session.prepareRecordingStopForTesting(
                client: FinishingASRStub(emitsError: true), config: config, provider: .doubaoOffline,
                offlineOptions: original, offlineReplayClient: replay
            )
            if interruptedWhileRecording {
                await session.ingestASREventForTesting(.error(DoubaoOfflineASRError.notReady))
            } else {
                await session.stopRecording()
            }
            await fulfillment(of: [retried], timeout: 2)
            let options = await replay.lastOptions
            XCTAssertEqual(options?.doubaoOfflineContext, context, path)
            XCTAssertTrue(options?.hotwords == original.hotwords, "Hotwords changed on \(path)")
        }
    }

    /// A short capture with delayed first text must still finish input before deciding it was empty.
    func testShortRecordingWithoutInterimTextStillFinishesRecognition() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let ended = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "一小句", onEndAudio: { ended.withLock { $0 += 1 } }),
            retryCount: retryCount, recordingDuration: 2
        )
        await session.stopRecording()
        XCTAssertEqual(ended.withLock { $0 }, 1)
        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "一小句")
    }

    /// A clean socket close after a sentence-final still requires full-audio recovery.
    func testPrimarySentenceFinalWithoutSessionReceiptReplaysWholeRecording() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "只有前半句", sessionFinal: false),
            retryCount: retryCount, retryResult: "包含后半句的完整结果"
        )
        await session.stopRecording()
        XCTAssertEqual(retryCount.withLock { $0 }, 1)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "包含后半句的完整结果")
    }

    /// Failed full-audio recovery must not label an unproven prefix as successful input.
    func testPrimaryMissingSessionReceiptAndFailedReplayDoesNotDeliverPrefix() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "只有前半句", sessionFinal: false), retryCount: retryCount
        )
        let error = expectation(description: "incomplete recording reported")
        await session.setOnASREvent { event in
            if case .error = event { error.fulfill() }
        }
        await session.stopRecording()
        await fulfillment(of: [error], timeout: 1)
        let text = await session.stoppedTextForTesting()
        XCTAssertNil(text)
        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    func testCancelledEmptyStreamFinishesWithoutReplayingAudio() async throws {
        for policy in ClipboardOutputPolicy.allCases {
            try await assertCancelledEmptyStreamCompletes(policy: policy)
        }
    }

    private func assertCancelledEmptyStreamCompletes(policy: ClipboardOutputPolicy) async throws {
        let client = FinishingASRStub()
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let completed = expectation(description: "empty cancellation completed")
        let cleared = expectation(description: "processing indicator cleared")
        let session = try await makeSession(client: client, retryCount: retryCount, policy: policy)
        await session.setOnASREvent { event in
            if case .completed = event { completed.fulfill() }
            if case .processingResult(let text) = event, text.isEmpty { cleared.fulfill() }
        }

        await session.abortInjection()
        await session.stopRecording()

        await fulfillment(of: [completed, cleared], timeout: 1)
        XCTAssertEqual(retryCount.withLock { $0 }, 0,
                       "An empty cancelled stream must not start a second 90-second recognition")
        let canStart = await session.canStartRecording
        let disconnects = await client.disconnectCount
        XCTAssertTrue(canStart)
        XCTAssertEqual(disconnects, 1)
    }

}

/// Isolates transcript-retention grace periods from the multi-policy cancellation test.
final class RecordingTranscriptRecoveryTests: XCTestCase {
    func testNormalStopOfEmptyStreamStillRetriesAndRetainsRecoveredText() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, retryResult: "recovered speech"
        )

        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "recovered speech")
    }

    func testCancellationDuringFinalizationAlsoSkipsEmptyRetry() async throws {
        let endAudioCalled = expectation(description: "original finalization started")
        let client = FinishingASRStub(onEndAudio: { endAudioCalled.fulfill() })
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: client, retryCount: retryCount)
        let stopTask = Task { await session.stopRecording() }
        await fulfillment(of: [endAudioCalled], timeout: 2)

        await session.abortInjection()
        await stopTask.value

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testLateFinalTextDuringDrainIsStillRetainedAfterCancellation() async throws {
        // Deliberately arrive after the original 2-second final-result wait.
        let client = FinishingASRStub(finalText: "late speech", finalDelay: .milliseconds(2200))
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: client, retryCount: retryCount)

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "late speech")
    }

    func testEarlierTextIsNotForgottenWhenProviderClearsTranscript() async throws {
        let transcripts = [
            RecognitionTranscript(confirmedSegments: [], partialText: "partial speech", authoritativeText: "", isFinal: false),
            RecognitionTranscript(confirmedSegments: [], partialText: "", authoritativeText: "authoritative speech", isFinal: false),
            // A whitespace-only authoritative update must not mask composed text.
            RecognitionTranscript(confirmedSegments: [], partialText: "composed speech", authoritativeText: " ", isFinal: false),
        ]
        for transcript in transcripts {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: retryCount, retryResult: "recovered speech"
            )
            await session.ingestASREventForTesting(.transcript(transcript))
            await session.ingestASREventForTesting(.transcript(.empty))

            await session.abortInjection()
            await session.stopRecording()

            XCTAssertEqual(retryCount.withLock { $0 }, 1)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "recovered speech")
        }
    }

}

/// Keeps transport-recovery cases in a separate process from cancellation-policy cases.
/// Each group stays within the test runner's per-process deadline without shortening real grace periods.
final class RecordingTeardownRecoveryTests: XCTestCase {
    func testWhitespaceOnlyUpdatesDoNotTriggerCancelledRetry() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: FinishingASRStub(), retryCount: retryCount)
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: [], partialText: " \n", authoritativeText: "\t ", isFinal: false
        )))

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledEmptyStreamStillRetriesWhenEndAudioFails() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(endAudioFails: true), retryCount: retryCount
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    func testCancelledEmptyStreamStillRetriesAfterExplicitStreamingError() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(emitsError: true), retryCount: retryCount
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    func testCancelledEmptyStreamStillRetriesAfterUploadFailure() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, uploadFailed: true
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    func testCancelledEmptyStreamStillRetriesIfAudioUploadDidNotDrain() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { sender.cancel() }
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, audioSender: sender
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    func testCancelledBatchProviderStillRetriesWithoutStreamingText() async throws {
        // Batch providers are not expected to return text during recording.
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, recognitionMode: .batch
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

}

/// Full-audio replay must drain all packets, not use the realtime tail's one-second budget.
final class BufferedReplayDrainTests: XCTestCase {
    func testReplayWaitsForTailBeyondOneSecondBeforeEndingASR() async throws {
        let tailSent = OSAllocatedUnfairLock(initialState: false)
        let tailPresentAtEnd = OSAllocatedUnfairLock(initialState: false)
        let sender = Task<Void, Never> {
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            tailSent.withLock { $0 = true }
        }
        defer { sender.cancel() }
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let client = FinishingASRStub(finalText: "完整录音", onEndAudio: {
            tailPresentAtEnd.withLock { $0 = tailSent.withLock { $0 } }
        })
        let session = try await makeSession(client: client, retryCount: retries, audioSender: sender)
        await session.prepareReplayDrainForTesting()
        await session.stopRecording()
        XCTAssertTrue(tailPresentAtEnd.withLock { $0 })
        XCTAssertEqual(retries.withLock { $0 }, 0)
        let result = await session.stoppedTextForTesting()
        XCTAssertEqual(result, "完整录音")
    }

    func testShortReplayWithoutPartialWaitsForFinalAfterEndAudio() async throws {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "第二句短话", finalDelay: .milliseconds(100)), retryCount: retries
        )
        await session.prepareReplayDrainForTesting(audioDuration: 2)
        await session.stopRecording()
        let result = await session.stoppedTextForTesting()
        XCTAssertEqual(result, "第二句短话")
        XCTAssertEqual(retries.withLock { $0 }, 0)
    }

    func testShortReplayUploadTimeoutWithoutPartialStillRetriesAllAudio() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { sender.cancel() }
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retries,
            audioSender: sender, retryResult: "恢复完整短录音"
        )
        await session.prepareReplayDrainForTesting(timeout: .milliseconds(20), audioDuration: 2)
        await session.stopRecording()
        let result = await session.stoppedTextForTesting()
        XCTAssertEqual(result, "恢复完整短录音")
        XCTAssertEqual(retries.withLock { $0 }, 1)
    }

    func testReplayUploadTimeoutRetriesWholeAudioDespiteConfirmedPrefix() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { sender.cancel() }
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "只有前半段"), retryCount: retries,
            audioSender: sender, retryResult: "包含后半段的完整结果"
        )
        await session.prepareReplayDrainForTesting(timeout: .milliseconds(20))
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["只有前半段"], partialText: "", authoritativeText: "", isFinal: false
        )))
        await session.stopRecording()
        XCTAssertEqual(retries.withLock { $0 }, 1)
        let result = await session.stoppedTextForTesting()
        XCTAssertEqual(result, "包含后半段的完整结果")
    }

    func testFailedFullReplayNeverPresentsPrefixAsSuccessfulInput() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { sender.cancel() }
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let errorShown = expectation(description: "incomplete replay reported")
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "只有前半段"), retryCount: retries, audioSender: sender
        )
        await session.prepareReplayDrainForTesting(timeout: .milliseconds(20))
        await session.setOnASREvent { event in
            if case .error = event { errorShown.fulfill() }
        }
        await session.stopRecording()
        await fulfillment(of: [errorShown], timeout: 1)
        let result = await session.stoppedTextForTesting()
        let state = await session.state
        XCTAssertNil(result)
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(retries.withLock { $0 }, 1)
    }
}

/// Creates an isolated stop fixture without microphone, network, or text injection.
private func makeSession(
        client: FinishingASRStub,
        retryCount: OSAllocatedUnfairLock<Int>,
        provider: ASRProvider = .stepfun,
        recognitionMode: ASRRecognitionMode = .streaming,
        policy: ClipboardOutputPolicy = .cancelProcessed,
        uploadFailed: Bool = false,
        audioSender: Task<Void, Never>? = nil,
        recordingDuration: TimeInterval = 10,
        retryResult: String? = nil
    ) async throws -> RecognitionSession {
        let config = try XCTUnwrap(StepFunASRConfig(credentials: [
            "apiKey": "test-not-used",
            "recognitionMode": recognitionMode.rawValue,
        ]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: client, config: config, provider: provider, policy: policy,
            uploadFailed: uploadFailed, audioSender: audioSender, recordingDuration: recordingDuration
        ) {
            retryCount.withLock { $0 += 1 }
            return retryResult
        }
        return session
    }
/// A provider that accepts endAudio but may omit its final event, matching the
/// reported StepFun trace. No microphone, network, or credentials are used.
private actor FinishingASRStub: SpeechRecognizer {
    private enum StubError: Error { case transportFailure }
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let endAudioFails: Bool
    private let emitsError: Bool
    private let finalText: String?
    private let sessionFinal: Bool
    private let finalDelay: Duration
    private let onEndAudio: @Sendable () -> Void
    private let onFirstDisconnect: @Sendable () async -> Void
    private var finalTask: Task<Void, Never>?
    private(set) var connectCount = 0
    private(set) var lastOptions: ASRRequestOptions?
    private(set) var disconnectCount = 0

    init(
        endAudioFails: Bool = false,
        emitsError: Bool = false,
        finalText: String? = nil,
        sessionFinal: Bool = true,
        finalDelay: Duration = .zero,
        onEndAudio: @escaping @Sendable () -> Void = {},
        onFirstDisconnect: @escaping @Sendable () async -> Void = {}
    ) {
        (stream, continuation) = AsyncStream.makeStream()
        self.endAudioFails = endAudioFails
        self.emitsError = emitsError
        self.finalText = finalText
        self.sessionFinal = sessionFinal
        self.finalDelay = finalDelay
        self.onEndAudio = onEndAudio
        self.onFirstDisconnect = onFirstDisconnect
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        connectCount += 1
        lastOptions = options
    }
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        onEndAudio()
        if endAudioFails { throw StubError.transportFailure }
        if emitsError {
            continuation.yield(.error(StubError.transportFailure))
            continuation.finish()
        }
        if let finalText {
            let continuation = continuation
            let delay = finalDelay
            let sessionFinal = sessionFinal
            finalTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                let transcript = RecognitionTranscript(
                    confirmedSegments: [finalText], partialText: "", authoritativeText: finalText, isFinal: true
                )
                continuation.yield(.transcript(sessionFinal ? transcript.completingSession() : transcript))
                continuation.yield(.completed)
                continuation.finish()
            }
        }
    }
    func disconnect() async {
        disconnectCount += 1
        if disconnectCount == 1 { await onFirstDisconnect() }
        finalTask?.cancel()
        finalTask = nil
        continuation.finish()
    }
}

/// Uses the real replay loop and exclusive lease coordinator with isolated, scripted recognizers.
final class DoubaoOfflineReplayCancellationTests: XCTestCase {
    /// Interrupting a live-stream recovery withdraws its queued replay without acquiring the engine.
    func testRecoveryInterruptionRemovesOnlyTheQueuedReplay() async throws {
        let session = RecognitionSession()
        let resources = ASRSessionResources()
        let policy = DoubaoOfflineASRConfig.sessionPolicy
        let held = try await resources.acquire(policy.resource, timeout: .seconds(1))
        let adapter = FinishingASRStub()
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": "/fixture"]))
        await session.setASRResourcesForTesting(resources)
        await session.prepareRecordingStopForTesting(
            client: FinishingASRStub(), config: config, provider: .doubaoOffline, offlineOptions: .init(),
            offlineReplayClient: ManagedSpeechRecognizer(client: adapter, policy: policy, resources: resources)
        )
        await session.ingestASREventForTesting(.error(DoubaoOfflineASRError.notReady))
        try await waitForQueuedClients(1, in: resources)
        let prompted = await session.handleRecoveryHotkeyPress()
        let interrupted = await session.handleRecoveryHotkeyPress()
        XCTAssertEqual(prompted, .prompted)
        XCTAssertEqual(interrupted, .interrupted)
        try await waitForQueuedClients(0, in: resources)
        await resources.release(held)
        let next = try await resources.acquire(policy.resource, timeout: .seconds(1))
        await resources.release(next)
        let starts = await adapter.connectCount
        XCTAssertEqual(starts, 0)
    }

    /// A cancelled finishing replay holds the lease until cleanup, then ignores its late completion.
    func testResetReleasesRunningReplayWithoutAffectingNewRecording() async throws {
        let session = RecognitionSession()
        let resources = ASRSessionResources()
        let policy = DoubaoOfflineASRConfig.sessionPolicy
        let ended = expectation(description: "retry processed all audio")
        let disconnecting = expectation(description: "retry closing")
        let (cleanupGate, releaseCleanup) = AsyncStream<Void>.makeStream()
        defer { releaseCleanup.finish() }
        let adapter = FinishingASRStub(onEndAudio: { ended.fulfill() }, onFirstDisconnect: {
            disconnecting.fulfill()
            for await _ in cleanupGate { break }
        })
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": "/fixture"]))
        await session.setASRResourcesForTesting(resources)
        await session.prepareRecordingStopForTesting(
            client: FinishingASRStub(finalText: "first segment"), config: config, provider: .doubaoOffline,
            uploadFailed: true, offlineOptions: .init(),
            offlineReplayClient: ManagedSpeechRecognizer(client: adapter, policy: policy, resources: resources)
        )
        let stopping = Task { await session.stopRecording() }
        await fulfillment(of: [ended], timeout: 3)
        await session.cancelCurrentSession()
        await fulfillment(of: [disconnecting], timeout: 2)
        let nextEnded = expectation(description: "new recording replay received its entire audio")
        let nextClosing = expectation(description: "new recording retained cancel ownership")
        let nextAdapter = FinishingASRStub(onEndAudio: { nextEnded.fulfill() }, onFirstDisconnect: {
            nextClosing.fulfill()
        })
        await session.prepareRecordingStopForTesting(
            client: FinishingASRStub(finalText: "new prefix"), config: config, provider: .doubaoOffline,
            uploadFailed: true, offlineOptions: .init(),
            offlineReplayClient: ManagedSpeechRecognizer(client: nextAdapter, policy: policy, resources: resources)
        )
        let stoppingNext = Task { await session.stopRecording() }
        try await waitForQueuedClients(1, in: resources)
        let starts = await nextAdapter.connectCount
        XCTAssertEqual(starts, 0, "A new replay must wait for the previous native disconnect")
        releaseCleanup.finish()
        await adapter.disconnect()
        await stopping.value
        await fulfillment(of: [nextEnded], timeout: 2)
        let state = await session.state
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(state, .finishing)
        XCTAssertNil(text)
        await session.cancelCurrentSession()
        await fulfillment(of: [nextClosing], timeout: 2)
        // Also unblock the fixture on assertion failure, so a cancellation regression has a bounded test.
        await nextAdapter.disconnect()
        await stoppingNext.value
        let lease = try await resources.acquire(policy.resource, timeout: .seconds(1))
        await resources.release(lease)
    }

    /// Waits for the observed native queue boundary without contacting an ASR provider.
    ///
    /// Args:
    ///   count: Number of clients expected to be waiting for the exclusive engine.
    ///   resources: Lease coordinator isolated to this test.
    private func waitForQueuedClients(_ count: Int, in resources: ASRSessionResources) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await resources.waitingCount(for: "doubao-native") != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let actual = await resources.waitingCount(for: "doubao-native")
        XCTAssertEqual(actual, count)
    }
}
