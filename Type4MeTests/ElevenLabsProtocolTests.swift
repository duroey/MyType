import XCTest
@testable import Type4Me

final class ElevenLabsProtocolTests: XCTestCase {

    func testManualCommitWindow_staysBelowDocumentedAutomaticCommitLimit() {
        XCTAssertEqual(ElevenLabsProtocol.pcmBytesPerSecond, 32_000)
        XCTAssertEqual(ElevenLabsProtocol.manualCommitWindowBytes, 20 * 32_000)
        XCTAssertLessThan(ElevenLabsProtocol.manualCommitWindowBytes, 36 * 32_000)
    }

    func testCommitThrottled_isAnErrorEvenAfterFinalCommit() {
        let message = Data(#"{"message_type":"commit_throttled","message":"too frequent"}"#.utf8)
        for isFinalCommit in [false, true] {
            XCTAssertThrowsError(try ElevenLabsProtocol.makeTranscriptUpdate(
                from: message, confirmedSegments: ["Earlier text"], isFinalCommit: isFinalCommit
            )) { error in
                guard let protocolError = error as? ElevenLabsProtocolError,
                      case .serverError(let type, _) = protocolError else {
                    return XCTFail("Expected a server error, got \(error)")
                }
                XCTAssertEqual(type, "commit_throttled")
            }
        }
    }

    func testNewSegment_preservesWordsRepeatedFromPreviousSegment() throws {
        let committed = try XCTUnwrap(ElevenLabsProtocol.makeTranscriptUpdate(
            from: Data(#"{"message_type":"committed_transcript","text":"hello again"}"#.utf8),
            confirmedSegments: ["hello"], isFinalCommit: false
        ))
        XCTAssertEqual(committed.transcript.displayText, "hello hello again")
        XCTAssertFalse(committed.transcript.isFinal)
        let partial = try XCTUnwrap(ElevenLabsProtocol.makeTranscriptUpdate(
            from: Data(#"{"message_type":"partial_transcript","text":"hello again"}"#.utf8),
            confirmedSegments: ["hello"]
        ))
        XCTAssertEqual(partial.transcript.displayText, "hello hello again")
    }

    func testEmptyCommitAcknowledgment_preservesAccumulatedTextAndFinality() throws {
        for isFinalCommit in [false, true] {
            let update = try XCTUnwrap(ElevenLabsProtocol.makeTranscriptUpdate(
                from: Data(#"{"message_type":"committed_transcript","text":""}"#.utf8),
                confirmedSegments: ["Earlier text"], isFinalCommit: isFinalCommit
            ))
            XCTAssertTrue(update.isCommitAcknowledgment)
            XCTAssertEqual(update.transcript.displayText, "Earlier text")
            XCTAssertEqual(update.transcript.isFinal, isFinalCommit)
        }
    }

    func testBuildWebSocketURL_includesNoVerbatimAndModel() throws {
        let config = try XCTUnwrap(ElevenLabsASRConfig(credentials: [
            "apiKey": "eleven_test_key",
            "model": "scribe_v2_realtime",
            "language": "en",
        ]))
        let url = try ElevenLabsProtocol.buildWebSocketURL(config: config, options: .init())
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []

        XCTAssertEqual(components.host, "api.elevenlabs.io")
        XCTAssertEqual(components.path, "/v1/speech-to-text/realtime")
        XCTAssertEqual(items.value(for: "model_id"), "scribe_v2_realtime")
        XCTAssertEqual(items.value(for: "audio_format"), "pcm_16000")
        XCTAssertEqual(items.value(for: "commit_strategy"), "manual")
        XCTAssertEqual(items.value(for: "no_verbatim"), "true")
        XCTAssertEqual(items.value(for: "language_code"), "en")
    }

    func testMakeTranscriptUpdate_normalizesChinesePunctuationForEnglish() throws {
        let message = """
        {
          "message_type": "committed_transcript",
          "text": "Hello world。"
        }
        """

        let update = try XCTUnwrap(
            ElevenLabsProtocol.makeTranscriptUpdate(
                from: Data(message.utf8),
                confirmedSegments: [],
                isFinalCommit: true,
                languageCode: "en"
            )
        )

        XCTAssertEqual(update.confirmedSegments, ["Hello world."])
        XCTAssertEqual(update.transcript.authoritativeText, "Hello world.")
        XCTAssertTrue(update.transcript.isFinal)
    }

    func testMakeTranscriptUpdate_keepsChinesePunctuationForChinese() throws {
        let message = """
        {
          "message_type": "committed_transcript",
          "text": "你好世界。"
        }
        """

        let update = try XCTUnwrap(
            ElevenLabsProtocol.makeTranscriptUpdate(
                from: Data(message.utf8),
                confirmedSegments: [],
                isFinalCommit: true,
                languageCode: "zh"
            )
        )

        XCTAssertEqual(update.confirmedSegments, ["你好世界。"])
    }

    func testMakeTranscriptUpdate_autoDetectNormalizesLatinOnlyText() throws {
        let message = """
        {
          "message_type": "partial_transcript",
          "text": "This is a test，okay？"
        }
        """

        let update = try XCTUnwrap(
            ElevenLabsProtocol.makeTranscriptUpdate(
                from: Data(message.utf8),
                confirmedSegments: [],
                languageCode: ""
            )
        )

        XCTAssertEqual(update.transcript.partialText, "This is a test, okay?")
    }
}

private extension Array where Element == URLQueryItem {
    func value(for name: String) -> String? {
        first { $0.name == name }?.value
    }
}
