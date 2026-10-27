import Foundation

enum ElevenLabsProtocolError: Error, LocalizedError {
    case invalidEndpoint
    case serverError(type: String, message: String?)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return L("无法生成 ElevenLabs WebSocket URL", "Failed to build ElevenLabs WebSocket URL")
        case .serverError(let type, let message):
            if let message, !message.isEmpty {
                return L("ElevenLabs 错误（\(type)）：\(message)", "ElevenLabs error (\(type)): \(message)")
            }
            return L("ElevenLabs 错误：\(type)", "ElevenLabs error: \(type)")
        }
    }
}

struct ElevenLabsTermsError: Error, LocalizedError {
    var errorDescription: String? {
        L("ElevenLabs 条款尚未接受。请访问 elevenlabs.io/app/product-terms 启用 Speech-to-Text。", "ElevenLabs terms not accepted. Please visit elevenlabs.io/app/product-terms to enable Speech-to-Text.")
    }
}

struct ElevenLabsTranscriptUpdate: Sendable, Equatable {
    let transcript: RecognitionTranscript
    let confirmedSegments: [String]
    let isCommitAcknowledgment: Bool
}

enum ElevenLabsProtocol {

    private static let endpoint = "wss://api.elevenlabs.io/v1/speech-to-text/realtime"
    private static let sampleRate = 16000
    static let pcmBytesPerSecond = sampleRate * MemoryLayout<Int16>.size
    // The official manual-commit guide recommends 20–30 seconds and documents an
    // automatic commit around 36 seconds. Keep each outstanding window at 20 seconds.
    // https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/transcripts-and-commit-strategies
    static let manualCommitWindowBytes = 20 * pcmBytesPerSecond
    static let audioChunkBytes = pcmBytesPerSecond / 5 // 200 ms, within the recommended 0.1–1 s.
    static let commitTimeout: Duration = .seconds(30)

    // MARK: - URL

    /// Builds the realtime endpoint with an explicit manual commit strategy.
    ///
    /// Args:
    ///   config: Provider model and language settings.
    ///   options: Request-specific keyword hints.
    /// Returns:
    ///   The URL for the configured streaming session.
    static func buildWebSocketURL(config: ElevenLabsASRConfig, options: ASRRequestOptions) throws -> URL {
        guard var components = URLComponents(string: endpoint) else {
            throw ElevenLabsProtocolError.invalidEndpoint
        }
        var queryItems = [
            URLQueryItem(name: "model_id", value: config.model),
            URLQueryItem(name: "audio_format", value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
            URLQueryItem(name: "no_verbatim", value: "true"),
        ]
        if !config.language.isEmpty {
            queryItems.append(URLQueryItem(name: "language_code", value: config.language))
        }
        // Keyterm prompting: ElevenLabs supports up to 50 keyterms, each ≤20 characters
        let keyterms = options.hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 20 }
            .prefix(50)
        for term in keyterms {
            queryItems.append(URLQueryItem(name: "keyterm", value: term))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw ElevenLabsProtocolError.invalidEndpoint
        }
        return url
    }

    // MARK: - Outbound messages

    /// Encode a PCM audio chunk as a JSON message with base64 audio.
    static func audioChunkMessage(_ pcmData: Data) -> String {
        let b64 = pcmData.base64EncodedString()
        let payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": b64,
            "sample_rate": sampleRate,
        ]
        return jsonString(payload)
    }

    /// Final commit message — tells the server to finalize the current segment.
    static func commitMessage() -> String {
        let payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": "",
            "commit": true,
            "sample_rate": sampleRate,
        ]
        return jsonString(payload)
    }

    // MARK: - Inbound message parsing

    private struct InboundMessage: Decodable {
        let messageType: String
        let text: String?          // ElevenLabs uses "text" not "transcript"
        let message: String?       // Error detail message

        enum CodingKeys: String, CodingKey {
            case messageType = "message_type"
            case text
            case message
        }
    }

    /// Parses segment text without treating throttled or intermediate commits as recording ends.
    ///
    /// Args:
    ///   data: One server WebSocket message.
    ///   confirmedSegments: Previously acknowledged transcript segments.
    ///   isFinalCommit: Whether the sole outstanding commit is the user's final commit.
    ///   languageCode: Language used for punctuation normalization.
    /// Returns:
    ///   A text update and explicit commit acknowledgment, or nil for unrelated messages.
    static func makeTranscriptUpdate(
        from data: Data,
        confirmedSegments: [String],
        isFinalCommit: Bool = false,
        languageCode: String = ""
    ) throws -> ElevenLabsTranscriptUpdate? {
        guard data.first == UInt8(ascii: "{") else { return nil }
        let message = try JSONDecoder().decode(InboundMessage.self, from: data)

        switch message.messageType {
        case "partial_transcript":
            guard let text = message.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let confirmed = confirmedSegments.joined()
            // Partials replace the current segment; each manual commit starts a new segment.
            // Repeated words from earlier committed segments are genuine new speech.
            let partialOnly = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let punctuated = ScriptPunctuationNormalizer.normalizeIfNeeded(
                languageCode: languageCode,
                text: partialOnly
            )
            let normalized = normalize(segment: punctuated, after: confirmed)
            let transcript = RecognitionTranscript(
                confirmedSegments: confirmedSegments,
                partialText: normalized,
                authoritativeText: (confirmedSegments + [normalized]).joined(),
                isFinal: false
            )
            return ElevenLabsTranscriptUpdate(
                transcript: transcript, confirmedSegments: confirmedSegments, isCommitAcknowledgment: false
            )

        case "committed_transcript":
            let trimmed = message.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let confirmed = confirmedSegments.joined()
            var next = confirmedSegments
            if !trimmed.isEmpty {
                let punctuated = ScriptPunctuationNormalizer.normalizeIfNeeded(
                    languageCode: languageCode,
                    text: trimmed
                )
                next.append(normalize(segment: punctuated, after: confirmed))
            }
            // Only the unique endAudio() commit finalizes this complete recording.
            // Intermediate manual commits retain their text while capture continues.
            let transcript = RecognitionTranscript(
                confirmedSegments: next,
                partialText: "",
                authoritativeText: next.joined(),
                isFinal: isFinalCommit
            )
            return ElevenLabsTranscriptUpdate(
                transcript: transcript, confirmedSegments: next, isCommitAcknowledgment: true
            )

        case "commit_throttled":
            // This is a rejected commit, not evidence that the audio was processed.
            throw ElevenLabsProtocolError.serverError(type: message.messageType, message: message.message)

        case "unaccepted_terms":
            // Surface this as a real error — user must accept terms at elevenlabs.io/app/product-terms
            throw ElevenLabsTermsError()

        case "session_time_limit_exceeded", "error", "auth_error", "quota_exceeded",
             "transcriber_error", "input_error", "invalid_request", "rate_limited",
             "queue_overflow", "resource_exhausted", "insufficient_audio_activity", "chunk_size_exceeded":
            throw ElevenLabsProtocolError.serverError(type: message.messageType, message: message.message)

        default:
            return nil
        }
    }

    // MARK: - Helpers

    private static func jsonString(_ payload: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private static func normalize(segment: String, after existingText: String) -> String {
        guard !segment.isEmpty, let last = existingText.last, let first = segment.first else {
            return segment
        }
        if last.isWhitespace || first.isWhitespace { return segment }
        if first.isClosingPunctuation || last.isOpeningPunctuation { return segment }
        if last.isCJKUnifiedIdeograph || first.isCJKUnifiedIdeograph { return segment }
        return " " + segment
    }
}
