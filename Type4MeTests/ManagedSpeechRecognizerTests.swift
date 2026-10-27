import Foundation
import XCTest
@preconcurrency import AVFoundation
@testable import Type4Me

final class ManagedSpeechRecognizerTests: XCTestCase {
    /// Recognition errors follow language changes without requiring another recording or relaunch.
    func testErrorsFollowCurrentApplicationLanguage() {
        let previous = UserDefaults.standard.object(forKey: "tf_language")
        defer { UserDefaults.standard.set(previous, forKey: "tf_language") }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(ManagedSpeechRecognizerError.notReady.errorDescription, "语音识别尚未就绪。")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(ManagedSpeechRecognizerError.notReady.errorDescription, "Speech recognition is not ready yet.")
        XCTAssertEqual(
            ManagedSpeechRecognizerError.timedOut(.connection).errorDescription,
            "Speech recognition took too long to connect. Please try again."
        )
    }

    /// Verifies same-key acquisition is FIFO while other keys and independent clients remain runnable.
    func testResourcesPreserveFIFOWithoutBlockingUnrelatedKeys() async throws {
        let resources = ASRSessionResources()
        let first = try await resources.acquire(.exclusive("native"), timeout: .seconds(1))
        let second = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 1)
        let third = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 2)
        let other = try await resources.acquire(.exclusive("other"), timeout: .milliseconds(20))
        let independent = try await resources.acquire(.independent, timeout: .milliseconds(20))
        await resources.release(first)
        let acquiredSecond = try await second.value
        let remaining = await resources.waitingCount(for: "native")
        XCTAssertEqual(remaining, 1)
        await resources.release(acquiredSecond)
        let acquiredThird = try await third.value
        await resources.release(acquiredThird)
        await resources.release(other)
        await resources.release(independent)
    }

    /// Verifies cancelling one queued owner neither releases the active owner nor removes the next waiter.
    func testCancelledWaiterDoesNotStealOrReleaseAnotherLease() async throws {
        let resources = ASRSessionResources()
        let first = try await resources.acquire(.exclusive("native"), timeout: .seconds(1))
        let cancelled = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 1)
        let next = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 2)
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled waiter acquired the resource") }
        catch is CancellationError {} catch { XCTFail("Unexpected cancellation error: \(error)") }
        try await waitForQueue(resources, key: "native", count: 1)
        await resources.release(first)
        let lease = try await next.value
        await resources.release(first) // A stale release must not release the new owner.
        let blocked = Task { try await resources.acquire(.exclusive("native"), timeout: .milliseconds(20)) }
        do { _ = try await blocked.value; XCTFail("Stale owner released the current lease") }
        catch ManagedSpeechRecognizerError.timedOut(.acquisition) {} catch { XCTFail("Unexpected error: \(error)") }
        await resources.release(lease)
    }

    /// Verifies a queued timeout removes only that request and leaves the resource reusable.
    func testAcquisitionTimeoutRemovesWaiter() async throws {
        let resources = ASRSessionResources()
        let first = try await resources.acquire(.exclusive("native"), timeout: .seconds(1))
        do {
            _ = try await resources.acquire(.exclusive("native"), timeout: .milliseconds(20))
            XCTFail("A held resource must time out")
        } catch ManagedSpeechRecognizerError.timedOut(.acquisition) {}
        let count = await resources.waitingCount(for: "native")
        XCTAssertEqual(count, 0)
        await resources.release(first)
        let replacement = try await resources.acquire(.exclusive("native"), timeout: .milliseconds(20))
        await resources.release(replacement)
    }

    /// Verifies resource contention has its own budget and does not consume the subsequent connection deadline.
    func testWaitingForResourceDoesNotConsumeConnectionBudget() async throws {
        let resources = ASRSessionResources()
        let previous = try await resources.acquire(.exclusive("native"), timeout: .seconds(1))
        let raw = ManagedRecognizerFake()
        let managed = ManagedSpeechRecognizer(
            client: raw, policy: policy(connection: .milliseconds(50)), resources: resources
        )
        let connection = Task { try await managed.connect(config: config, options: .init()) }
        try await waitForQueue(resources, key: "native", count: 1)
        try await Task.sleep(for: .milliseconds(150))
        let before = await raw.connectCount
        XCTAssertEqual(before, 0)
        await resources.release(previous)
        try await connection.value
        let after = await raw.connectCount
        XCTAssertEqual(after, 1)
        await managed.disconnect()
    }

    /// Verifies timed-out connect returns promptly without releasing a lease held by late native initialization.
    func testLateConnectionKeepsLeaseUntilLateReturnAndFinalCleanup() async throws {
        let resources = ASRSessionResources()
        let raw = ManagedRecognizerFake(holdConnect: true)
        let managed = ManagedSpeechRecognizer(client: raw, policy: policy(connection: .milliseconds(20)), resources: resources)
        do { try await managed.connect(config: config, options: .init()); XCTFail("Expected connection timeout") }
        catch ManagedSpeechRecognizerError.timedOut(.connection) {}
        let nextRaw = ManagedRecognizerFake()
        let next = ManagedSpeechRecognizer(client: nextRaw, policy: policy(), resources: resources)
        let connecting = Task { try await next.connect(config: config, options: .init()) }
        try await waitForQueue(resources, key: "native", count: 1)
        let before = await nextRaw.connectCount
        XCTAssertEqual(before, 0)
        await raw.releaseConnection()
        try await connecting.value
        let cleaned = await raw.disconnectCount
        XCTAssertGreaterThanOrEqual(cleaned, 2, "Late connect needs cleanup after it actually returns")
        await managed.disconnect()
        await next.disconnect()
    }

    /// Verifies cancellation can resolve a connect caller while the noncooperative adapter retains its lease.
    func testCancelledConnectionWaitsForActualResourceRelease() async throws {
        let resources = ASRSessionResources()
        let raw = ManagedRecognizerFake(holdConnect: true)
        let managed = ManagedSpeechRecognizer(client: raw, policy: policy(), resources: resources)
        let connection = Task { try await managed.connect(config: config, options: .init()) }
        try await waitForCalls(raw, connect: 1)
        connection.cancel()
        do { try await connection.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        let waiting = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 1)
        await raw.releaseConnection()
        let lease = try await waiting.value
        await resources.release(lease)
        await managed.disconnect()
    }

    /// Verifies endAudio timeout cannot free a resource while its native end call is still outstanding.
    func testFinalizationTimeoutRetainsLeaseUntilOutstandingEndReturns() async throws {
        let resources = ASRSessionResources()
        let raw = ManagedRecognizerFake(holdEnd: true)
        let managed = ManagedSpeechRecognizer(client: raw, policy: policy(finalization: .milliseconds(20)), resources: resources)
        try await managed.connect(config: config, options: .init())
        do { try await managed.endAudio(); XCTFail("Expected finalization timeout") }
        catch ManagedSpeechRecognizerError.timedOut(.finalization) {}
        let waiting = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 1)
        await raw.releaseEnd()
        let lease = try await waiting.value
        await resources.release(lease)
        await managed.disconnect()
    }

    /// Verifies normal disconnect does not report resource release before adapter cleanup returns.
    func testDisconnectWaitsForAdapterCleanup() async throws {
        let resources = ASRSessionResources()
        let raw = ManagedRecognizerFake(holdDisconnect: true)
        let managed = ManagedSpeechRecognizer(client: raw, policy: policy(), resources: resources)
        try await managed.connect(config: config, options: .init())
        let disconnect = Task { await managed.disconnect() }
        try await waitForCalls(raw, disconnect: 1)
        let waiting = Task { try await resources.acquire(.exclusive("native"), timeout: .seconds(1)) }
        try await waitForQueue(resources, key: "native", count: 1)
        await raw.releaseDisconnection()
        await disconnect.value
        let lease = try await waiting.value
        await resources.release(lease)
    }

    /// Verifies event and both audio formats pass through without rewriting content or ordering.
    func testTransparentAudioAndEvents() async throws {
        let raw = ManagedRecognizerFake()
        let managed = ManagedSpeechRecognizer(client: raw, policy: .init(), resources: ASRSessionResources())
        try await managed.connect(config: config, options: .init())
        let stream = await managed.events
        await raw.emitReady()
        var iterator = stream.makeAsyncIterator()
        guard case .ready? = await iterator.next() else { return XCTFail("Missing forwarded event") }
        let bytes = Data([1, 0, 2, 0])
        try await managed.sendAudio(bytes)
        let buffer = try XCTUnwrap(AudioCaptureEngine.makePCMBuffer(from: bytes))
        try await managed.sendAudioBuffer(buffer)
        try await managed.endAudio()
        let audio = await raw.audio
        let bufferFrames = await raw.bufferFrames
        XCTAssertEqual(audio, bytes)
        XCTAssertEqual(bufferFrames, 2)
        await managed.disconnect()
    }

    private var config: VolcanoASRConfig { VolcanoASRConfig(credentials: ["apiKey": "test-only"])! }

    /// Provides short isolated deadlines without changing production tuning.
    private func policy(connection: Duration = .seconds(1), finalization: Duration = .seconds(1)) -> ASRSessionPolicy {
        .init(resource: .exclusive("native"), acquisitionTimeout: .seconds(1),
              connectionTimeout: connection, finalizationTimeout: finalization)
    }

    /// Waits for a known actor queue state, avoiding sleeps as a substitute for acquisition evidence.
    private func waitForQueue(_ resources: ASRSessionResources, key: String, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while await resources.waitingCount(for: key) != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let actual = await resources.waitingCount(for: key)
        XCTAssertEqual(actual, count)
    }

    /// Waits for adapter calls to reach their intentionally suspended boundaries.
    private func waitForCalls(_ raw: ManagedRecognizerFake, connect: Int = 0, disconnect: Int = 0) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if await raw.connectCount >= connect, await raw.disconnectCount >= disconnect { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Adapter did not reach the expected boundary")
    }
}

/// Noncooperative boundaries model native operations that do not stop when their Swift task is cancelled.
private actor ManagedRecognizerFake: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let holdConnect: Bool
    private let holdEnd: Bool
    private let holdDisconnect: Bool
    private var connectWaiter: CheckedContinuation<Void, Never>?
    private var endWaiter: CheckedContinuation<Void, Never>?
    private var disconnectWaiter: CheckedContinuation<Void, Never>?
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var audio = Data()
    private(set) var bufferFrames: AVAudioFrameCount = 0

    /// Configures only which native boundaries are held by the isolated test.
    init(holdConnect: Bool = false, holdEnd: Bool = false, holdDisconnect: Bool = false) {
        (stream, continuation) = AsyncStream.makeStream()
        self.holdConnect = holdConnect
        self.holdEnd = holdEnd
        self.holdDisconnect = holdDisconnect
    }

    var events: AsyncStream<RecognitionEvent> { stream }

    /// Records connection and optionally ignores cancellation until explicitly released.
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        connectCount += 1
        if holdConnect { await withCheckedContinuation { connectWaiter = $0 } }
    }

    /// Retains the exact byte sequence delivered through the wrapper.
    func sendAudio(_ data: Data) async throws { audio.append(data) }

    /// Records native-buffer routing without accessing a capture device.
    func sendAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws { bufferFrames += buffer.frameLength }

    /// Models a native finalization call that ignores cancellation.
    func endAudio() async throws {
        if holdEnd { await withCheckedContinuation { endWaiter = $0 } }
    }

    /// Models cleanup that may also need explicit native completion.
    func disconnect() async {
        disconnectCount += 1
        if holdDisconnect { await withCheckedContinuation { disconnectWaiter = $0 } }
    }

    /// Emits one event without replacing the adapter's stream.
    func emitReady() { continuation.yield(.ready) }

    /// Completes the deliberately late connection.
    func releaseConnection() { connectWaiter?.resume(); connectWaiter = nil }

    /// Completes the deliberately late endAudio operation.
    func releaseEnd() { endWaiter?.resume(); endWaiter = nil }

    /// Completes adapter cleanup without releasing other operations.
    func releaseDisconnection() { disconnectWaiter?.resume(); disconnectWaiter = nil }
}
