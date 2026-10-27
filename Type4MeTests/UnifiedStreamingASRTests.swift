import XCTest
import os
@testable import Type4Me

/// Registry-driven fixtures keep new adapters inside the same concurrency regression matrix.
enum StreamingASRTestFixtures {
    /// Creates a configuration without reading credentials or contacting the recognition service.
    ///
    /// Args:
    ///   entry: Adapter registration whose defaults define its required configuration.
    ///   mode: Recognition mode captured for this test recording.
    /// Returns:
    ///   An isolated configuration using only explicitly fake credential values.
    static func configuration(
        for entry: ASRProviderRegistry.ProviderEntry, mode: ASRRecognitionMode = .streaming
    ) throws -> any ASRProviderConfig {
        var values: [String: String] = [:]
        for field in entry.configType.credentialFields {
            if !field.defaultValue.isEmpty { values[field.key] = field.defaultValue }
            else if field.isSecure || !field.isOptional {
                values[field.key] = !field.placeholder.isEmpty && field.placeholder.allSatisfy(\.isNumber)
                    ? field.placeholder : "test-only"
            }
        }
        values[ASRRecognitionMode.credentialKey] = mode.rawValue
        return try XCTUnwrap(entry.configType.init(credentials: values), "\(entry.configType.provider)")
    }
}

final class UnifiedStreamingASRTests: XCTestCase {
    /// The primary path must not approve a sentence-final snapshot when its socket closes.
    func testPrimaryLifecycleCloseDoesNotApproveSentenceFinal() async {
        let session = RecognitionSession()
        await session.setState(.finishing)
        let waiting = Task { await session.awaitFinalTranscriptForTesting(timeout: .seconds(1)) }
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["还没有确认尾段"], partialText: "", authoritativeText: "", isFinal: true
        )))
        await session.ingestASREventForTesting(.completed)
        let text = await waiting.value
        XCTAssertNil(text)
        await session.setState(.idle)
    }

    /// An explicit whole-session receipt, even with unchanged visible text, wakes the primary wait.
    func testPrimaryWaitsForSessionReceiptAfterSentenceFinal() async throws {
        let session = RecognitionSession()
        await session.setState(.finishing)
        let resolved = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task {
            let text = await session.awaitFinalTranscriptForTesting(timeout: .seconds(1))
            resolved.withLock { $0 = true }
            return text
        }
        let sentence = RecognitionTranscript(
            confirmedSegments: ["完整内容"], partialText: "", authoritativeText: "", isFinal: true
        )
        await session.ingestASREventForTesting(.transcript(sentence))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(resolved.withLock { $0 })
        await session.ingestASREventForTesting(.transcript(sentence.completingSession()))
        let text = await waiting.value
        XCTAssertEqual(text, "完整内容")
        await session.setState(.idle)
    }

    /// Sentence finality must remain distinguishable from success of the complete audio session.
    func testSessionCompletionNormalizesTextWithoutChangingUtteranceFinality() {
        let utterance = RecognitionTranscript(
            confirmedSegments: ["前一句"], partialText: "后一句", authoritativeText: "", isFinal: true
        )
        XCTAssertFalse(utterance.isSessionFinal)
        let complete = utterance.completingSession()
        XCTAssertEqual(complete.displayText, utterance.displayText)
        XCTAssertTrue(complete.isSessionFinal)
        XCTAssertTrue(complete.isFinal)
        XCTAssertTrue(complete.partialText.isEmpty)
        XCTAssertNotEqual(complete, utterance)
    }

    /// An optional native backend still freezes its real preview setting before recognition starts.
    func testNativePreviewSettingIsCapturedWithConfiguration() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "tf_sensevoiceEnabled")
        defer { defaults.set(previous, forKey: "tf_sensevoiceEnabled") }
        defaults.set(false, forKey: "tf_sensevoiceEnabled")
        let batch = try XCTUnwrap(SherpaASRConfig(credentials: [:]))
        defaults.set(true, forKey: "tf_sensevoiceEnabled")
        let live = try XCTUnwrap(SherpaASRConfig(credentials: [:]))
        XCTAssertFalse(batch.realtimeRecognitionEnabled)
        XCTAssertTrue(live.realtimeRecognitionEnabled)
        XCTAssertFalse(ASRProviderRegistry.capabilities(for: .sherpa, config: batch).supportsRealtimeRecognition)
        XCTAssertFalse(batch.toCredentials().keys.contains("streamingPreviewEnabled"))
    }

    /// Every available realtime adapter is eligible, without duplicating a provider allowlist.
    func testEveryRealtimeAdapterUsesUnifiedBufferedRecognition() throws {
        for (provider, entry) in ASRProviderRegistry.all where entry.isAvailable {
            let modes: [ASRRecognitionMode] = entry.batch == nil ? [.streaming] : [.streaming, .batch]
            for mode in modes {
                let config = try StreamingASRTestFixtures.configuration(for: entry, mode: mode)
                let capabilities = ASRProviderRegistry.capabilities(for: provider, config: config)
                let setup = BufferedASRSetup(provider: provider, config: config, options: .init())
                XCTAssertEqual(
                    setup != nil, capabilities.isAvailable && capabilities.supportsRealtimeRecognition,
                    "\(provider) / \(mode) must follow its captured capabilities"
                )
            }
        }
    }
}
