import XCTest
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
