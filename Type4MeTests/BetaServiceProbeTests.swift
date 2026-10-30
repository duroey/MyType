import Foundation
import XCTest
@testable import Type4Me

/// Explicitly enabled checks that send synthetic input through the beta's real cloud clients.
final class BetaServiceProbeTests: XCTestCase {
    /// Loads only an explicitly supplied payload; ordinary test runs never read real credentials.
    ///
    /// Returns:
    ///   The opted-in beta configuration without consulting Keychain.
    ///
    /// Throws:
    ///   XCTSkip when live checks are disabled, or decoding errors for an invalid fixture.
    private func optedInPayload() throws -> BundledCredentialPayload {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MYTYPE_BETA_SERVICE_PROBE"] == "1",
              let path = environment["MYTYPE_BETA_PROBE_PAYLOAD_FILE"] else {
            throw XCTSkip("Real cloud checks require explicit opt-in and an external payload")
        }
        return try JSONDecoder().decode(
            BundledCredentialPayload.self, from: Data(contentsOf: URL(fileURLWithPath: path))
        )
    }

    /// Checks the configured DeepSeek streaming client returns the requested synthetic marker.
    func testDeepSeekStreamingWithSyntheticText() async throws {
        let payload = try optedInPayload()
        guard payload.llmProvider == .deepseek,
              let configuration = OpenAICompatibleLLMConfig<DeepSeekLLMTag>(
                credentials: payload.llmCredentials
              ) else { return XCTFail("Probe requires a valid DeepSeek configuration") }
        let client = DoubaoChatClient(provider: .deepseek)
        do {
            let result = try await client.process(
                text: "MYTYPE_OK", prompt: "Return the input exactly, without explanation.\n{text}",
                config: configuration.toLLMConfig(), inputBoundary: .inline
            )
            XCTAssertTrue(result.contains("MYTYPE_OK"), "DeepSeek did not return the synthetic marker")
        } catch {
            XCTFail("DeepSeek probe failed: \(String(reflecting: type(of: error)))")
        }
        await client.invalidate()
    }

    /// Checks JEV accepts the production request and returns a valid wake decision for synthetic text.
    func testTypeSafeIntentWithSyntheticText() async throws {
        let payload = try optedInPayload()
        guard let key = payload.typesafeAPIKey else { return XCTFail("Probe requires a TypeSafe credential") }
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let configuration = try JSONDecoder().decode(
            AgentIntentClassifier.Configuration.self,
            from: Data(contentsOf: sourceRoot.appendingPathComponent("Type4Me/Resources/AgentIntentConfig.json"))
        )
        let session = URLSession(
            configuration: .ephemeral, delegate: ProbeNoRedirectDelegate(), delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        do {
            let request = try AgentIntentClassifier.request(
                text: "打开之前的量化研究会话", apiKey: key, configuration: configuration
            )
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return XCTFail("TypeSafe response was not HTTP") }
            guard http.statusCode == 200 else { return XCTFail("TypeSafe HTTP status: \(http.statusCode)") }
            let decision = try AgentIntentClassifier.decodeResponse(data, configuration: configuration)
            XCTAssertEqual(decision.intent, .wake)
        } catch {
            XCTFail("TypeSafe probe failed: \(String(reflecting: type(of: error)))")
        }
    }

    /// Checks generated PCM is transcribed and acknowledged as a complete cloud ASR session.
    func testVolcanoTranscribesSyntheticAudio() async throws {
        let payload = try optedInPayload()
        guard payload.asrProvider == .volcano,
              let configuration = VolcanoASRConfig(credentials: payload.asrCredentials),
              let path = ProcessInfo.processInfo.environment["MYTYPE_BETA_PROBE_AUDIO_FILE"] else {
            return XCTFail("Probe requires Volcano configuration and generated PCM audio")
        }
        let audio = try Data(contentsOf: URL(fileURLWithPath: path))
        guard !audio.isEmpty, audio.count.isMultiple(of: 2) else { return XCTFail("Invalid PCM fixture") }
        let client = VolcASRClient()
        do {
            try await client.connect(config: configuration)
            let events = await client.events
            let receiver = Task<RecognitionTranscript, Error> {
                for await event in events {
                    switch event {
                    case .transcript(let transcript) where transcript.isSessionFinal:
                        return transcript
                    case .error:
                        throw ProbeError.recognitionFailed
                    default:
                        continue
                    }
                }
                throw ProbeError.missingCompletion
            }
            defer { receiver.cancel() }
            let packetBytes = 6_400 // 200 ms of mono 16 kHz signed 16-bit PCM.
            for start in stride(from: 0, to: audio.count, by: packetBytes) {
                try await client.sendAudio(audio.subdata(in: start..<min(start + packetBytes, audio.count)))
            }
            try await client.endAudio()
            let transcript = try await AgentIntentClassifier.withDeadline(
                ContinuousClock.now.advanced(by: .seconds(20))
            ) { try await receiver.value }
            XCTAssertFalse(transcript.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertTrue(transcript.displayText.lowercased().contains("hello"), "Missing known spoken prefix")
            XCTAssertTrue(transcript.isSessionFinal)
        } catch {
            XCTFail("Volcano probe failed: \(String(reflecting: type(of: error)))")
        }
        await client.disconnect()
    }

    private enum ProbeError: Error {
        case recognitionFailed
        case missingCompletion
    }
}

/// Keeps live-probe credentials pinned to their explicitly configured destination.
private final class ProbeNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Rejects redirects without logging their URLs, headers or response bodies.
    ///
    /// Args:
    ///   session: Probe-owned ephemeral session.
    ///   task: Task receiving a redirect response.
    ///   response: Server response requesting a redirect.
    ///   request: Proposed redirected request, which is never sent.
    ///   completionHandler: Completion receiving nil to refuse the redirect.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
