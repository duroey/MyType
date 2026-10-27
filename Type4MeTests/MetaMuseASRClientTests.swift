import XCTest
@testable import Type4Me

final class MetaMuseASRClientTests: XCTestCase {

    func testSessionCompletion_waitsUntilProcessedAudioCoversAllUploadedPCM() {
        let uploadedPCMBytes = 64_000 // Two seconds of 16 kHz mono Int16 PCM.
        XCTAssertFalse(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: 1_999, uploadedPCMBytes: uploadedPCMBytes
        ))
        XCTAssertTrue(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: 2_000, uploadedPCMBytes: uploadedPCMBytes
        ))
        XCTAssertTrue(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: 2_001, uploadedPCMBytes: uploadedPCMBytes
        ))
    }

    func testSessionCompletion_requiresEndAudioEvenWithFullCoverage() {
        XCTAssertFalse(MetaMuseASRClient.canCompleteSession(
            didEndAudio: false, audioProcessedMs: 2_000, uploadedPCMBytes: 64_000
        ))
        XCTAssertFalse(MetaMuseASRClient.canCompleteSession(
            didEndAudio: false, audioProcessedMs: nil, uploadedPCMBytes: 64_000
        ))
    }

    func testSessionCompletion_withoutDurationPreservesPushToTalkContract() {
        XCTAssertTrue(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: nil, uploadedPCMBytes: 64_000
        ))
    }

    func testSessionCompletion_roundsUpSubMillisecondAudioAndRejectsNegativeDuration() {
        XCTAssertFalse(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: 1, uploadedPCMBytes: 34
        ))
        XCTAssertTrue(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: 2, uploadedPCMBytes: 34
        ))
        XCTAssertFalse(MetaMuseASRClient.canCompleteSession(
            didEndAudio: true, audioProcessedMs: -1, uploadedPCMBytes: 0
        ))
    }

    func testEndAudio_withoutConnect_doesNotThrow() async throws {
        let client = MetaMuseASRClient()
        try await client.endAudio()
    }

    func testSendAudio_withoutConnect_doesNotThrow() async throws {
        let client = MetaMuseASRClient()
        try await client.sendAudio(Data(repeating: 0, count: 3200))
        try await client.endAudio()
    }

    func testDisconnect_withoutConnect_isSafeAndRepeatable() async {
        let client = MetaMuseASRClient()
        await client.disconnect()
        await client.disconnect()
    }

    func testConnect_rejectsInvalidConfigType() async {
        let client = MetaMuseASRClient()
        struct DummyConfig: ASRProviderConfig {
            static var provider: ASRProvider { .apple }
            static var displayName: String { "Dummy" }
            static var credentialFields: [CredentialField] { [] }
            init?(credentials: [String: String]) {}
            func toCredentials() -> [String: String] { [:] }
            var isValid: Bool { true }
        }

        do {
            try await client.connect(config: DummyConfig(credentials: [:])!)
            XCTFail("Expected invalidConfig error")
        } catch {
            XCTAssertEqual(error as? MetaMuseASRError, .invalidConfig)
        }
    }

    func testCloseTracker_recordsFirstAbnormalCloseOnly() async {
        let tracker = MetaMuseCloseTracker()
        await tracker.recordClose(code: .internalServerError, reason: "first")
        await tracker.recordClose(code: .policyViolation, reason: "second")

        let consumed = await tracker.consumeCloseError()
        guard let museError = consumed as? MetaMuseASRError,
              case .closed(let code, let reason) = museError
        else {
            return XCTFail("Expected .closed error")
        }
        XCTAssertEqual(code, URLSessionWebSocketTask.CloseCode.internalServerError.rawValue)
        XCTAssertEqual(reason, "first")

        let afterConsume = await tracker.consumeCloseError()
        XCTAssertNil(afterConsume)
    }

    func testEvents_createsAsyncStream() async {
        let client = MetaMuseASRClient()
        let events = await client.events
        XCTAssertNotNil(events)
    }
}
