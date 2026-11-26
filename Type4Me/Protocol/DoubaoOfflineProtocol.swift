import Foundation

enum DoubaoOfflineProtocol {
    enum FrameKind: UInt8, Sendable {
        case begin = 1
        case audio = 2
        case end = 3
        case cancel = 4
        case shutdown = 5
    }

    /// Lazily split PCM using the input's actual indices, including sliced microphone tails.
    ///
    /// Args:
    ///   data: PCM bytes already validated for whole samples by the client.
    /// Returns:
    ///   Ordered chunks bounded by the worker frame limit, preserving every input byte.
    static func audioChunks(_ data: Data) -> UnfoldSequence<Data, Data.Index> {
        sequence(state: data.startIndex) { start in
            guard start < data.endIndex else { return nil }
            let end = data.index(start, offsetBy: DoubaoOfflineLimits.maximumAudioFrameBytes,
                                 limitedBy: data.endIndex) ?? data.endIndex
            defer { start = end }
            return data.subdata(in: start..<end)
        }
    }

    /// Encode the version-one binary stdin frame without host-endian assumptions.
    ///
    /// Args:
    ///   kind: Worker command.
    ///   payload: Raw UTF-8 JSON or signed PCM bytes required by that command.
    /// Returns:
    ///   A kind byte, a four-byte little-endian size, then the payload.
    static func frame(_ kind: FrameKind, payload: Data = Data()) throws -> Data {
        guard let size = UInt32(exactly: payload.count) else {
            throw DoubaoOfflineASRError.queueFull
        }
        var data = Data([kind.rawValue])
        var littleEndianSize = size.littleEndian
        withUnsafeBytes(of: &littleEndianSize) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    /// Encode optional hints for the native session prompt before streaming PCM.
    ///
    /// Args:
    ///   hotwords: Existing vocabulary for this recognition.
    ///   inputContext: Cursor text and learned corrections from the recording's input.
    /// Returns:
    ///   A bounded UTF-8 context object. Oversized optional hints fall back to hotwords.
    static func beginPayload(hotwords: [String] = [], inputContext: DoubaoOfflineContext? = nil) throws -> Data {
        var seen = Set<String>()
        let words = hotwords.compactMap { word -> [String: String]? in
            let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, seen.insert(word).inserted else { return nil }
            return ["word": word, "class": "other"]
        }
        let vocabulary: [String: Any] = words.isEmpty ? [:] : ["hotwords": words]
        if let inputContext {
            var context = vocabulary
            if !inputContext.leftText.isEmpty || !inputContext.rightText.isEmpty {
                context["bot_id"] = "lr_context"
                context["current_chat"] = ["data": [
                    "left_text": inputContext.leftText,
                    "right_text": inputContext.rightText,
                ]]
            }
            if !inputContext.corrections.isEmpty {
                context["modify_pair_info"] = ["history_pair": inputContext.corrections.map {
                    ["original_word": $0.originalWord, "modify_word": $0.modifiedWord]
                }]
            }
            let enriched = try JSONSerialization.data(
                withJSONObject: ["set_context": context], options: [.sortedKeys]
            )
            if enriched.count <= DoubaoOfflineLimits.maximumContextBytes { return enriched }
        }
        let data = try JSONSerialization.data(withJSONObject: ["set_context": vocabulary], options: [.sortedKeys])
        guard data.count <= DoubaoOfflineLimits.maximumContextBytes else {
            throw DoubaoOfflineASRError.invalidConfiguration
        }
        return data
    }

    struct VoiceActivity: Equatable, Sendable {
        let processedMilliseconds: Int
        let startedMilliseconds: Int
        let endedMilliseconds: Int?

        /// Read the VAD transition emitted by the supported native decoder build.
        /// Transcript updates and final flush markers are separate from live VAD.
        static func parse(_ line: String) -> Self? {
            let marker = "decoder_context_actor.cc:174 Get msg: type 2, time "
            guard let markerRange = line.range(of: marker),
                  let fields = line[markerRange.upperBound...].range(of: ", vad[") else { return nil }
            let payload = line[fields.upperBound...]
            guard let closing = payload.range(of: "], end[false]"),
                  let processed = Int(line[markerRange.upperBound..<fields.lowerBound]), processed >= 0
            else { return nil }
            let interval = payload[..<closing.lowerBound].split(separator: "-", omittingEmptySubsequences: false)
            guard interval.count == 2, let start = Int(interval[0]), let end = Int(interval[1]),
                  start >= 0, start <= processed, end >= 0,
                  end == 0 || (end >= start && end <= processed) else { return nil }
            return Self(processedMilliseconds: processed, startedMilliseconds: start,
                        endedMilliseconds: end == 0 ? nil : end)
        }
    }

    struct Message: Decodable, Sendable {
        let type: String
        let payload: TranscriptPayload?
        let final: Bool?
        let message: String?
    }

    struct TranscriptPayload: Decodable, Sendable {
        let results: [Result]?
    }

    struct Result: Decodable, Sendable, Equatable {
        let index: Int
        let isInterim: Bool
        let text: String
        let startTime: Double
        let endTime: Double

        enum CodingKeys: String, CodingKey {
            case index, text
            case isInterim = "is_interim"
            case startTime = "start_time"
            case endTime = "end_time"
        }
    }

    /// Parse only worker envelopes; native logs belong exclusively on stderr.
    static func decode(_ line: Data) throws -> Message {
        guard line.count <= DoubaoOfflineLimits.maximumOutputLineBytes else {
            throw DoubaoOfflineASRError.outputTooLarge
        }
        do { return try JSONDecoder().decode(Message.self, from: line) }
        catch { throw DoubaoOfflineASRError.invalidOutput }
    }
}

/// Keeps each segment replaceable when the final decoder corrects prior text.
struct DoubaoOfflineTranscriptAccumulator: Sendable {
    private(set) var confirmed: [Int64: DoubaoOfflineProtocol.Result] = [:]
    private(set) var partials: [DoubaoOfflineProtocol.Result] = []

    /// Apply segment updates; an interim/final callback never completes the session.
    ///
    /// Args:
    ///   payload: Native results; statistics and origin_text are not transcript sources.
    /// Returns:
    ///   A full ordered snapshot when there are result updates, otherwise nil.
    mutating func update(_ payload: DoubaoOfflineProtocol.TranscriptPayload) throws -> RecognitionTranscript? {
        guard let results = payload.results else { return nil }
        var next = confirmed
        var nextPartials: [DoubaoOfflineProtocol.Result] = []
        for result in results {
            guard result.index >= 0, result.startTime.isFinite, result.endTime.isFinite,
                  result.startTime >= 0, result.endTime >= result.startTime,
                  let startMilliseconds = Int64(exactly: (result.startTime * 1000).rounded()) else {
                throw DoubaoOfflineASRError.invalidOutput
            }
            // Native index restarts at zero for every VAD segment. Final results are
            // incremental, while interim results are the current payload's snapshot.
            if result.isInterim { nextPartials.append(result) }
            else { next[startMilliseconds] = result }
        }
        guard next.count + nextPartials.count <= DoubaoOfflineLimits.maximumSegments,
              next.values.reduce(0, { $0 + $1.text.utf8.count })
                + nextPartials.reduce(0, { $0 + $1.text.utf8.count }) <= DoubaoOfflineLimits.maximumTranscriptBytes else {
            throw DoubaoOfflineASRError.outputTooLarge
        }
        confirmed = next
        partials = nextPartials.sorted { $0.startTime < $1.startTime }
        return transcript(completed: false)
    }

    /// Create an authoritative snapshot; only worker completion makes it session-final.
    ///
    /// Args:
    ///   completed: True only after end/flush and every native callback were drained.
    /// Returns:
    ///   Final segments in timestamp order followed by the latest interim snapshot.
    ///   Callers must reject completion while interim results remain unfinalized.
    func transcript(completed: Bool) -> RecognitionTranscript {
        let finalText = confirmed.keys.sorted().compactMap { confirmed[$0]?.text }
        let partialText = partials.map(\.text)
        let text = finalText.joined() + partialText.joined()
        return RecognitionTranscript(
            confirmedSegments: completed ? finalText + partialText : finalText,
            partialText: completed ? "" : partialText.joined(),
            authoritativeText: text,
            isFinal: completed
        )
    }
}
