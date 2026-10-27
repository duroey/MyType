import XCTest
@testable import Type4Me

final class CartesiaProtocolTests: XCTestCase {
    func testConfigDefaultsToInk2English() throws {
        let config = try XCTUnwrap(CartesiaASRConfig(credentials: ["apiKey": "key"]))
        XCTAssertEqual(CartesiaASRConfig.model, "ink-2")
        XCTAssertEqual(CartesiaASRConfig.language, "en")
        XCTAssertTrue(config.isValid)
        XCTAssertTrue(ASRProviderRegistry.configType(for: .cartesia) == CartesiaASRConfig.self)
        XCTAssertTrue(ASRProviderRegistry.entry(for: .cartesia)?.isAvailable == true)
    }

    func testWebSocketURLUsesDocumentedInk2ParametersAndKeyterms() throws {
        let config = try XCTUnwrap(CartesiaASRConfig(credentials: ["apiKey": "key"]))
        let url = try CartesiaProtocol.buildWebSocketURL(
            config: config,
            options: ASRRequestOptions(hotwords: ["Type4Me", "Ink 2"])
        )
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host, "api.cartesia.ai")
        XCTAssertEqual(items.first(where: { $0.name == "model" })?.value, "ink-2")
        XCTAssertEqual(items.first(where: { $0.name == "encoding" })?.value, "pcm_s16le")
        XCTAssertEqual(items.first(where: { $0.name == "sample_rate" })?.value, "16000")
        XCTAssertEqual(items.first(where: { $0.name == "cartesia_version" })?.value, CartesiaProtocol.apiVersion)
        XCTAssertEqual(items.filter { $0.name == "keyterm" }.compactMap(\.value), ["Type4Me", "Ink 2"])
    }

    func testTranscriptDeltasAreConcatenatedOnlyWhenFinal() throws {
        let partial = try CartesiaProtocol.makeTranscriptUpdate(
            from: Data(#"{"type":"transcript","is_final":false,"text":"Hello"}"#.utf8),
            confirmedSegments: []
        )
        XCTAssertEqual(partial?.transcript.partialText, "Hello")
        XCTAssertTrue(partial?.confirmedSegments.isEmpty == true)

        let final = try CartesiaProtocol.makeTranscriptUpdate(
            from: Data(#"{"type":"transcript","is_final":true,"text":"Hello world"}"#.utf8),
            confirmedSegments: []
        )
        XCTAssertEqual(final?.transcript.authoritativeText, "Hello world")
        XCTAssertTrue(final?.transcript.isFinal == true)
        XCTAssertFalse(final?.transcript.isSessionFinal == true)
    }

    func testPureFinalizationAcknowledgmentsNeedNoTranscriptFields() throws {
        XCTAssertEqual(
            try CartesiaProtocol.parseServerEvent(from: Data(#"{"type":"flush_done"}"#.utf8), confirmedSegments: []),
            .flushDone
        )
        XCTAssertEqual(
            try CartesiaProtocol.parseServerEvent(from: Data(#"{"type":"done"}"#.utf8), confirmedSegments: []),
            .done
        )
    }

    func testMultipleFinalBlocksCompleteOnlyAtRequestedAcknowledgment() throws {
        for acknowledgment in ["flush_done", "done"] {
            var state = CartesiaRecordingState()
            state.requestFinalization()

            for text in ["Hello", " world"] {
                let update = try XCTUnwrap(state.consume(
                    Data("{\"type\":\"transcript\",\"is_final\":true,\"text\":\"\(text)\"}".utf8)
                ))
                XCTAssertFalse(update.isComplete)
                XCTAssertFalse(update.transcript?.isSessionFinal == true)
            }

            let complete = try XCTUnwrap(state.consume(Data("{\"type\":\"\(acknowledgment)\"}".utf8)))
            XCTAssertTrue(complete.isComplete)
            XCTAssertEqual(complete.transcript?.displayText, "Hello world")
            XCTAssertTrue(complete.transcript?.isSessionFinal == true)
            XCTAssertNil(try state.consume(Data(#"{"type":"done"}"#.utf8)))
        }
    }

    func testUnrequestedAcknowledgmentDoesNotCompleteRecording() throws {
        var state = CartesiaRecordingState()
        XCTAssertNil(try state.consume(Data(#"{"type":"flush_done"}"#.utf8)))
        let block = try XCTUnwrap(state.consume(Data(#"{"type":"transcript","is_final":true,"text":"Hello"}"#.utf8)))
        XCTAssertFalse(block.isComplete)
        XCTAssertEqual(block.transcript?.displayText, "Hello")
    }

    func testAcknowledgmentCannotPromoteResidualPartialText() throws {
        var state = CartesiaRecordingState()
        _ = try state.consume(Data(#"{"type":"transcript","is_final":true,"text":"Hello"}"#.utf8))
        _ = try state.consume(Data(#"{"type":"transcript","is_final":false,"text":" unfinished"}"#.utf8))
        state.requestFinalization()

        let complete = try XCTUnwrap(state.consume(Data(#"{"type":"flush_done"}"#.utf8)))
        XCTAssertTrue(complete.isComplete)
        XCTAssertNil(complete.transcript)
    }

    func testEmptyRecordingCanCompleteWithPureAcknowledgment() throws {
        var state = CartesiaRecordingState()
        state.requestFinalization()

        let complete = try XCTUnwrap(state.consume(Data(#"{"type":"flush_done"}"#.utf8)))
        XCTAssertTrue(complete.isComplete)
        XCTAssertEqual(complete.transcript?.displayText, "")
        XCTAssertTrue(complete.transcript?.isSessionFinal == true)
    }
}
