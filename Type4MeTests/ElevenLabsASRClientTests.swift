import XCTest
@testable import Type4Me

final class ElevenLabsASRClientTests: XCTestCase {
    func testLargeReplay_waitsForEverySegmentAndPreservesAllAudio() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let events = collectEvents(client)
        let window = ElevenLabsProtocol.manualCommitWindowBytes
        var storage = Data(repeating: 9, count: 13)
        storage.append(Data(repeating: 1, count: window))
        storage.append(Data(repeating: 2, count: window))
        storage.append(Data(repeating: 3, count: 6_400))
        let pcm = storage.dropFirst(13)
        let upload = Task { try await client.sendAudio(pcm) }

        try await socket.waitForCommitCount(1)
        let firstWindow = try await socket.uploadedAudio()
        XCTAssertEqual(firstWindow, Data(repeating: 1, count: window))
        await socket.push(#"{"message_type":"committed_transcript","text":"第一段。"}"#)
        try await socket.waitForCommitCount(2)
        let secondWindow = try await socket.uploadedAudio()
        XCTAssertEqual(secondWindow, Data(pcm.prefix(window * 2)))
        await socket.push(#"{"message_type":"committed_transcript","text":"第二段。"}"#)
        try await upload.value
        let allAudio = try await socket.uploadedAudio()
        XCTAssertEqual(allAudio, pcm)

        let end = Task { try await client.endAudio() }
        try await socket.waitForCommitCount(3)
        await socket.push(#"{"message_type":"committed_transcript","text":"末段。"}"#)
        try await end.value
        let result = await events.value
        let transcripts = transcriptValues(result)
        XCTAssertEqual(transcripts.map(\.isSessionFinal), [false, false, true])
        XCTAssertEqual(transcripts.last?.displayText, "第一段。第二段。末段。")
        XCTAssertEqual(completionCount(result), 1)
        await client.disconnect()
    }

    func testEndAudio_queuesBehindPendingSegmentAcknowledgment() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let events = collectEvents(client)
        let pcm = Data(repeating: 1, count: ElevenLabsProtocol.manualCommitWindowBytes + 2)
        let upload = Task { try await client.sendAudio(pcm) }
        try await socket.waitForCommitCount(1)
        let end = Task { try await client.endAudio() }
        await socket.push(#"{"message_type":"committed_transcript","text":"前段"}"#)
        try await upload.value
        try await socket.waitForCommitCount(2)
        let allAudio = try await socket.uploadedAudio()
        XCTAssertEqual(allAudio, pcm)
        await socket.push(#"{"message_type":"committed_transcript","text":"后段"}"#)
        try await end.value
        let values = transcriptValues(await events.value)
        XCTAssertEqual(values.map(\.isSessionFinal), [false, true])
        XCTAssertEqual(values.last?.displayText, "前段后段")
        await client.disconnect()
    }

    func testCommitThrottled_failsPendingUploadWithoutFinalizingOrSendingTail() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let events = collectEvents(client)
        let window = ElevenLabsProtocol.manualCommitWindowBytes
        let upload = Task { try await client.sendAudio(Data(repeating: 1, count: window + 2)) }
        try await socket.waitForCommitCount(1)
        await socket.push(#"{"message_type":"commit_throttled","message":"too frequent"}"#)
        do {
            try await upload.value
            XCTFail("A rejected commit must not release the next audio window")
        } catch {}
        let allAudio = try await socket.uploadedAudio()
        XCTAssertEqual(allAudio.count, window)
        let values = transcriptValues(await events.value)
        XCTAssertFalse(values.contains(where: \.isSessionFinal))
        await client.disconnect()
    }

    func testFinalCommitThrottled_neverAcknowledgesIncompleteRecording() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let events = collectEvents(client)
        try await client.sendAudio(Data(repeating: 1, count: 6_400))
        await socket.push(#"{"message_type":"partial_transcript","text":"未确认的文字"}"#)
        let end = Task { try await client.endAudio() }
        try await socket.waitForCommitCount(1)
        await socket.push(#"{"message_type":"commit_throttled"}"#)
        do { try await end.value; XCTFail("Expected a rejected commit") } catch {}
        let values = transcriptValues(await events.value)
        XCTAssertFalse(values.contains(where: \.isSessionFinal))
        await client.disconnect()
    }

    func testCancelDuringSegmentCommit_releasesWaiterAndClosesOnlyThisClient() async throws {
        let socket = MockElevenLabsWebSocket()
        let otherSocket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let other = try await makeClient(socket: otherSocket)
        let upload = Task {
            try await client.sendAudio(Data(repeating: 1, count: ElevenLabsProtocol.manualCommitWindowBytes + 2))
        }
        try await socket.waitForCommitCount(1)
        upload.cancel()
        do { try await upload.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch {
            XCTFail("Unexpected error: \(error)")
        }
        try await other.sendAudio(Data([1, 2]))
        let otherAudio = try await otherSocket.uploadedAudio()
        XCTAssertEqual(otherAudio, Data([1, 2]))
        await client.disconnect()
        await other.disconnect()
    }

    func testDisconnectDuringSegmentCommit_releasesWaiter() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket)
        let upload = Task {
            try await client.sendAudio(Data(repeating: 1, count: ElevenLabsProtocol.manualCommitWindowBytes + 2))
        }
        try await socket.waitForCommitCount(1)
        await client.disconnect()
        do { try await upload.value; XCTFail("Expected disconnect cancellation") } catch {}
    }

    func testCommitTimeout_releasesWaiterWithoutSessionFinal() async throws {
        let socket = MockElevenLabsWebSocket()
        let client = try await makeClient(socket: socket, timeout: .milliseconds(20))
        let events = collectEvents(client)
        try await client.sendAudio(Data([1, 2]))
        do {
            try await client.endAudio()
            XCTFail("Expected a bounded commit wait")
        } catch ElevenLabsASRError.commitTimedOut {} catch {
            XCTFail("Unexpected error: \(error)")
        }
        let values = transcriptValues(await events.value)
        XCTAssertFalse(values.contains(where: \.isSessionFinal))
        await client.disconnect()
    }

    func testResponseGate_remembersEarlyAcknowledgmentAndHandlesCancellation() async throws {
        let acknowledged = ElevenLabsResponseGate()
        await acknowledged.succeed()
        try await acknowledged.wait(timeout: .seconds(1))
        let cancelled = ElevenLabsResponseGate()
        let wait = Task { try await cancelled.wait(timeout: .seconds(1)) }
        wait.cancel()
        do { try await wait.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// Creates an isolated client with a fake transport; no network or credentials are used.
    private func makeClient(
        socket: MockElevenLabsWebSocket,
        timeout: Duration = .seconds(2)
    ) async throws -> ElevenLabsASRClient {
        let client = ElevenLabsASRClient(commitTimeout: timeout, transportFactory: { _, _, gate in
            socket.installGate(gate)
            return socket
        })
        let config = try XCTUnwrap(ElevenLabsASRConfig(credentials: ["apiKey": "fake-test-key"]))
        try await client.connect(config: config)
        return client
    }

    private func collectEvents(_ client: ElevenLabsASRClient) -> Task<[RecognitionEvent], Never> {
        Task {
            var result: [RecognitionEvent] = []
            for await event in await client.events { result.append(event) }
            return result
        }
    }

    private func transcriptValues(_ events: [RecognitionEvent]) -> [RecognitionTranscript] {
        events.compactMap { if case .transcript(let value) = $0 { return value }; return nil }
    }

    private func completionCount(_ events: [RecognitionEvent]) -> Int {
        events.filter { if case .completed = $0 { return true }; return false }.count
    }
}

private final class MockElevenLabsWebSocket: ElevenLabsWebSocketTransport, @unchecked Sendable {
    private let state = State()
    private var gate: ElevenLabsConnectionGate?

    /// Installs the connection gate before any transport method is invoked.
    func installGate(_ gate: ElevenLabsConnectionGate) { self.gate = gate }
    func start() async { await gate?.markOpen() }
    func send(_ message: String) async throws { try await state.send(message) }
    func receive() async throws -> Data { try await state.receive() }
    func close() async { await state.close() }
    func push(_ json: String) async { await state.push(Data(json.utf8)) }
    func uploadedAudio() async throws -> Data { try await state.uploadedAudio() }

    /// Waits for an observed protocol action with a bounded fixture deadline.
    func waitForCommitCount(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await state.commitCount < count {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private actor State {
        private var messages: [String] = []
        private var incoming: [Data] = []
        private var continuation: CheckedContinuation<Data, Error>?
        private var closed = false
        private(set) var commitCount = 0

        func send(_ message: String) throws {
            guard !closed else { throw CancellationError() }
            messages.append(message)
            let json = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
            if json?["commit"] as? Bool == true { commitCount += 1 }
        }

        func receive() async throws -> Data {
            if !incoming.isEmpty { return incoming.removeFirst() }
            if closed { throw CancellationError() }
            return try await withCheckedThrowingContinuation { continuation = $0 }
        }

        func push(_ data: Data) {
            if let continuation { self.continuation = nil; continuation.resume(returning: data) }
            else { incoming.append(data) }
        }

        func close() {
            closed = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }

        func uploadedAudio() throws -> Data {
            try messages.reduce(into: Data()) { result, message in
                let object = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
                let encoded = object?["audio_base_64"] as? String ?? ""
                result.append(Data(base64Encoded: encoded) ?? Data())
            }
        }
    }
}
