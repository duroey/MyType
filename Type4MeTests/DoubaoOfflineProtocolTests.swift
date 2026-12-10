import XCTest
import Type4MeIntelliSenseCore
@testable import Type4Me

final class DoubaoOfflineProtocolTests: XCTestCase {
    /// Microphone tails keep their original indices after full chunks are removed.
    func testAudioChunksPreserveNonzeroIndexTail() {
        let original = Data((0..<16_000).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8) ^ ($0 >> 16)) })
        var tail = original
        tail.removeFirst(12_800)
        XCTAssertEqual(tail.startIndex, 12_800)
        XCTAssertEqual(tail.count, 3_200)

        let chunks = Array(DoubaoOfflineProtocol.audioChunks(tail))
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first, Data(original.suffix(3_200)))
    }

    /// Bounded frames preserve every PCM byte across slice and frame boundaries.
    func testAudioChunksPreserveSlicedPayloadAcrossFrameBoundaries() throws {
        let limit = DoubaoOfflineLimits.maximumAudioFrameBytes
        for byteCount in [0, 2, limit - 2, limit, limit + 2, limit * 2 + 2] {
            let expected = Data((0..<byteCount).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8) ^ ($0 >> 16)) })
            var sliced = Data(repeating: 0, count: 12_800)
            sliced.append(expected)
            sliced.removeFirst(12_800)
            if !sliced.isEmpty { XCTAssertGreaterThan(sliced.startIndex, 0) }

            let chunks = Array(DoubaoOfflineProtocol.audioChunks(sliced))
            var restored = Data()
            for chunk in chunks {
                XCTAssertGreaterThan(chunk.count, 0)
                XCTAssertLessThanOrEqual(chunk.count, limit)
                XCTAssertTrue(chunk.count.isMultiple(of: DoubaoOfflineLimits.bytesPerSample))
                let frame = try DoubaoOfflineProtocol.frame(.audio, payload: chunk)
                restored.append(frame.dropFirst(5))
            }
            XCTAssertEqual(restored, expected)
            XCTAssertEqual(chunks.count, (byteCount + limit - 1) / limit)
        }
    }

    /// Audio framing preserves PCM bytes and encodes a little-endian payload length.
    func testAudioFramePreservesPayload() throws {
        let audio = Data([0x00, 0x80, 0xff, 0x7f])
        XCTAssertEqual(try DoubaoOfflineProtocol.frame(.audio, payload: audio),
                       Data([2, 4, 0, 0, 0, 0x00, 0x80, 0xff, 0x7f]))
        XCTAssertEqual(try DoubaoOfflineProtocol.frame(.end), Data([3, 0, 0, 0, 0]))
    }

    /// Verified hotwords are normalized without adding unrelated context fields.
    func testBeginUsesVerifiedHotwordSchema() throws {
        let data = try DoubaoOfflineProtocol.beginPayload(hotwords: [" O3 ", "O3", "", "我的词"])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let context = try XCTUnwrap(root["set_context"] as? [String: Any])
        let words = try XCTUnwrap(context["hotwords"] as? [[String: String]])
        XCTAssertEqual(words, [["word": "O3", "class": "other"], ["word": "我的词", "class": "other"]])
        XCTAssertEqual(context.count, 1)
        let empty = try JSONSerialization.jsonObject(with: DoubaoOfflineProtocol.beginPayload()) as? [String: Any]
        XCTAssertEqual((empty?["set_context"] as? [String: Any])?.count, 0)
    }

    func testBeginIncludesCursorAndOnlyActiveUnambiguousCorrectionsFromTheSameApp() throws {
        let local = LearnedCorrectionReference(
            wrongText: "扣戴克斯", correctedText: "Codex", bundleIdentifier: "com.example.editor"
        )
        let otherApp = LearnedCorrectionReference(
            wrongText: "误识别", correctedText: "OtherApp", bundleIdentifier: "com.example.notes"
        )
        let removed = LearnedCorrectionReference(
            wrongText: "旧拼写", correctedText: "Removed", bundleIdentifier: "com.example.editor"
        )
        let conflict = ["Aster", "Astor"].map {
            LearnedCorrectionReference(wrongText: "阿斯特", correctedText: $0, bundleIdentifier: "com.example.editor")
        }
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: [local, otherApp, removed] + conflict,
            hotwords: ["Codex", "OtherApp", "Aster", "Astor"]
        )
        let hints = try XCTUnwrap(DoubaoOfflineContext(
            snapshot: cursorSnapshot(before: "准备检查 ", after: " 的日志。"), vocabulary: snapshot
        ))
        let context = try beginContext(hotwords: ["Codex"], hints: hints)
        XCTAssertEqual(context["bot_id"] as? String, "lr_context")
        XCTAssertEqual(context["current_chat"] as? [String: [String: String]], [
            "data": ["left_text": "准备检查 ", "right_text": " 的日志。"],
        ])
        XCTAssertEqual(context["modify_pair_info"] as? [String: [[String: String]]], [
            "history_pair": [["original_word": "扣戴克斯", "modify_word": "Codex"]],
        ])
        XCTAssertEqual(context["hotwords"] as? [[String: String]], [["word": "Codex", "class": "other"]])
    }

    func testCorrectionsCanUseDefaultTemplateAndExcludedInputOmitsHints() throws {
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: [.init(wrongText: "扣戴克斯", correctedText: "Codex", bundleIdentifier: "com.example.editor")],
            hotwords: ["Codex"]
        )
        let hints = try XCTUnwrap(DoubaoOfflineContext(
            snapshot: cursorSnapshot(before: "[EOS]", after: "   "), vocabulary: snapshot
        ))
        let context = try beginContext(hints: hints)
        XCTAssertNil(context["bot_id"])
        XCTAssertNil(context["current_chat"])
        XCTAssertNotNil(context["modify_pair_info"])

        for excluded in [ContextAvailability.sensitive, .blacklisted, .unavailable] {
            XCTAssertNil(DoubaoOfflineContext(
                snapshot: cursorSnapshot(before: "ABC", availability: excluded), vocabulary: snapshot
            ))
        }
    }

    func testOversizedOptionalContextFallsBackToHotwords() throws {
        let hints = try XCTUnwrap(DoubaoOfflineContext(
            snapshot: cursorSnapshot(before: String(repeating: "字", count: DoubaoOfflineLimits.maximumContextBytes))
        ))
        XCTAssertEqual(
            try DoubaoOfflineProtocol.beginPayload(hotwords: ["Codex"], inputContext: hints),
            try DoubaoOfflineProtocol.beginPayload(hotwords: ["Codex"])
        )
    }

    /// A reused editor must still own its original document before contextual hints are prepared.
    func testChangedDocumentDropsCursorAndSkipsVocabularyRead() {
        let original = ContextInputIdentity(window: nil, controlIdentifier: "editor", controlDocument: "first",
                                            windowDocument: nil, windowTitle: nil)
        let next = ContextInputIdentity(window: nil, controlIdentifier: "editor", controlDocument: "second",
                                        windowDocument: nil, windowTitle: nil)
        let options = ASRRequestOptions(hotwords: ["previous"])
        func unexpectedRead() -> ProperNounPromptReferences.Snapshot? {
            XCTFail("A different document must not trigger a correction lookup")
            return nil
        }
        for identity in [next, nil] {
            XCTAssertEqual(DoubaoOfflineContext.requestOptions(
                from: options, snapshot: cursorSnapshot(before: "other document"),
                expectedIdentity: original, capturedIdentity: identity, vocabulary: unexpectedRead()
            ), options)
        }
    }

    /// A dictionary edit at startup must not mix old hotwords with newly accepted spelling pairs.
    func testOfflineHotwordsAndCorrectionsUseOneVocabularySnapshot() {
        let identity = ContextInputIdentity(window: nil, controlIdentifier: "editor", controlDocument: "first",
                                            windowDocument: nil, windowTitle: nil)
        let reference = LearnedCorrectionReference(wrongText: "麦泰普", correctedText: "MyType",
                                                   bundleIdentifier: "com.example.editor")
        let options = DoubaoOfflineContext.requestOptions(
            from: .init(hotwords: ["withdrawn"]), snapshot: cursorSnapshot(before: "editor"),
            expectedIdentity: identity, capturedIdentity: identity,
            vocabulary: .init(references: [reference], hotwords: ["MyType"])
        )
        XCTAssertEqual(options.hotwords, ["MyType"])
        XCTAssertEqual(options.doubaoOfflineContext?.corrections, [.init(originalWord: "麦泰普", modifiedWord: "MyType")])
    }

    func testScopedWordReachesNativeAndInlineHotwordRequestsWithVerifiedContext() {
        let identity = ContextInputIdentity(window: nil, controlIdentifier: "editor", controlDocument: "first",
                                            windowDocument: nil, windowTitle: nil)
        let reference = LearnedCorrectionReference(
            wrongText: "冯记", correctedText: "冯骥", bundleIdentifier: "com.example.editor",
            contextualUse: .init(scopesHotword: true, observedInASR: true)
        )
        let vocabulary = ProperNounPromptReferences.Snapshot(references: [reference], hotwords: ["冯骥", "Manual"])
        for includeNativeContext in [true, false] {
            let options = DoubaoOfflineContext.requestOptions(
                from: .init(hotwords: ["Manual"]), snapshot: cursorSnapshot(before: "制作人冯骥"),
                expectedIdentity: identity, capturedIdentity: identity, vocabulary: vocabulary,
                includeNativeContext: includeNativeContext
            )
            XCTAssertEqual(options.hotwords, ["冯骥", "Manual"])
            if includeNativeContext {
                XCTAssertEqual(options.doubaoOfflineContext?.corrections,
                               [.init(originalWord: "冯记", modifiedWord: "冯骥")])
            } else {
                XCTAssertNil(options.doubaoOfflineContext)
            }
        }
    }

    private func cursorSnapshot(
        before: String, after: String = "", availability: ContextAvailability = .full
    ) -> IntelliSenseContextSnapshot {
        .init(bundleIdentifier: "com.example.editor", appName: "Editor", appCategory: .document,
              controlCategory: .multiLine, contextBeforeCursor: before, contextAfterCursor: after,
              availability: availability, wasTruncated: false)
    }

    private func beginContext(hotwords: [String] = [], hints: DoubaoOfflineContext) throws -> [String: Any] {
        let data = try DoubaoOfflineProtocol.beginPayload(hotwords: hotwords, inputContext: hints)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["set_context"] as? [String: Any])
    }

    /// Final segments accumulate by timestamp even when native indices all equal zero.
    func testFinalCorrectionReplacesEarlierSegment() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        _ = try accumulator.update(payload(#"{"results":[{"index":0,"is_interim":true,"text":"O三","start_time":0.91,"end_time":1.6}]}"#))
        let interim = try XCTUnwrap(accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"O三","start_time":0,"end_time":2},{"index":0,"is_interim":true,"text":"更","start_time":2.1,"end_time":3}]}"#
        )))
        XCTAssertEqual(interim.displayText, "O三更")
        _ = try accumulator.update(payload(#"{"results":[{"index":0,"is_interim":false,"text":"更快。","start_time":2,"end_time":4}]}"#))
        let corrected = try XCTUnwrap(accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"O3","start_time":0,"end_time":2}],"extra":{"origin_text":""}}"#
        )))
        XCTAssertEqual(corrected.displayText, "O3更快。")
        XCTAssertFalse(corrected.isFinal, "A final VAD segment must not finalize the recording")
        let completed = accumulator.transcript(completed: true)
        XCTAssertEqual(completed.displayText, "O3更快。")
        XCTAssertTrue(completed.isFinal)
        XCTAssertEqual(completed.partialText, "")
    }

    /// Statistics and origin_text never replace recognition result segments.
    func testStatisticsDoNotOverwriteTranscript() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        _ = try accumulator.update(payload(#"{"results":[{"index":0,"is_interim":false,"text":"你好。","start_time":0,"end_time":2}]}"#))
        XCTAssertNil(try accumulator.update(payload(#"{"extra":{"origin_text":"错误文本"}}"#)))
        XCTAssertEqual(accumulator.transcript(completed: true).displayText, "你好。")
    }

    func testLeakedPromptSuffixIsExcludedFromBothInterimAndFinalText() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        let interim = try XCTUnwrap(accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":true,"text":"这两个位置都有R[CLS]","start_time":0,"end_time":1}]}"#
        )))
        XCTAssertEqual(interim.partialText, "这两个位置都有")
        XCTAssertEqual(interim.displayText, "这两个位置都有")

        _ = try accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"这两个位置都有 R [CLS]","start_time":0,"end_time":2}]}"#
        ))
        let final = accumulator.transcript(completed: true)
        XCTAssertEqual(final.confirmedSegments, ["这两个位置都有"])
        XCTAssertEqual(final.displayText, "这两个位置都有")
    }

    func testPromptSuffixRemovalKeepsSpokenLettersAndInlineTokenNames() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        let snapshot = try XCTUnwrap(accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"比较 [CLS] 和 OpenXR[CLS]","start_time":0,"end_time":2},{"index":0,"is_interim":true,"text":" R","start_time":2,"end_time":3}]}"#
        )))
        XCTAssertEqual(snapshot.confirmedSegments, ["比较 [CLS] 和 OpenXR"])
        XCTAssertEqual(snapshot.partialText, " R")
    }

    func testPromptMarkerByItselfDoesNotCreateSpeech() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        _ = try accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"R[CLS]","start_time":0,"end_time":1}]}"#
        ))
        XCTAssertTrue(accumulator.transcript(completed: true).displayText.isEmpty)
    }

    /// The ten-minute regression keeps all 69 finalized segments with repeated indices.
    func testRepeatedNativeIndexRetainsLongRecording() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        for segment in 0..<69 {
            let start = Double(segment * 8)
            let result = DoubaoOfflineProtocol.Result(
                index: 0, isInterim: false, text: "第\(segment)句。", startTime: start, endTime: start + 8
            )
            _ = try accumulator.update(.init(results: [result]))
        }
        let transcript = accumulator.transcript(completed: true)
        XCTAssertEqual(transcript.confirmedSegments.count, 69)
        XCTAssertEqual(transcript.displayText, (0..<69).map { "第\($0)句。" }.joined())
    }

    /// Interim callbacks replace their snapshot instead of persisting stale words.
    func testInterimSnapshotReplacesPreviousPartial() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        _ = try accumulator.update(payload(#"{"results":[{"index":0,"is_interim":true,"text":"旧词","start_time":0.1,"end_time":1}]}"#))
        let updated = try XCTUnwrap(accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":true,"text":"新词","start_time":0.2,"end_time":1.2}]}"#
        )))
        XCTAssertEqual(updated.displayText, "新词")
        XCTAssertEqual(updated.confirmedSegments, [])
        let cleared = try XCTUnwrap(accumulator.update(payload(#"{"results":[]}"#)))
        XCTAssertEqual(cleared.displayText, "")
        XCTAssertTrue(accumulator.partials.isEmpty)
    }

    /// Invalid timestamps and oversized JSON lines cannot expand transcript state.
    func testRejectsUnboundedOutput() throws {
        var accumulator = DoubaoOfflineTranscriptAccumulator()
        XCTAssertThrowsError(try accumulator.update(payload(
            #"{"results":[{"index":0,"is_interim":false,"text":"x","start_time":-1,"end_time":0}]}"#
        )))
        XCTAssertThrowsError(try DoubaoOfflineProtocol.decode(
            Data(repeating: 0x20, count: DoubaoOfflineLimits.maximumOutputLineBytes + 1)
        ))
    }

    /// Decode only the payload fixture while retaining native JSON field spelling.
    private func payload(_ json: String) throws -> DoubaoOfflineProtocol.TranscriptPayload {
        try JSONDecoder().decode(DoubaoOfflineProtocol.TranscriptPayload.self, from: Data(json.utf8))
    }
}
