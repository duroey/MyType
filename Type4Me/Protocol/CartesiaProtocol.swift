import Foundation

enum CartesiaProtocolError: Error, LocalizedError, Equatable {
    case invalidEndpoint
    case serverError(title: String, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return L("无法生成 Cartesia WebSocket URL", "Failed to build Cartesia WebSocket URL")
        case let .serverError(title, message):
            return "Cartesia \(title): \(message)"
        }
    }
}

struct CartesiaTranscriptUpdate: Sendable, Equatable {
    let transcript: RecognitionTranscript
    let confirmedSegments: [String]
}

enum CartesiaServerEvent: Sendable, Equatable {
    case transcript(CartesiaTranscriptUpdate)
    case flushDone
    case done
}

/// Keeps transcript chunks separate from the server's explicit recording-end acknowledgments.
struct CartesiaRecordingState: Sendable {
    struct Update: Sendable {
        let transcript: RecognitionTranscript?
        let isComplete: Bool
    }

    private var confirmedSegments: [String] = []
    private var latestTranscript = RecognitionTranscript.empty
    private var awaitingFinalization = false
    private var didComplete = false

    /// Records the finalize request before its acknowledgment can arrive.
    mutating func requestFinalization() { awaitingFinalization = true }

    /// Accumulates every block and completes only after a requested flush_done or done.
    ///
    /// Args:
    ///   data: One server JSON response, including acknowledgments without transcript fields.
    /// Returns:
    ///   A display update or terminal acknowledgment; unfinished partials never become successful.
    /// Throws:
    ///   Decoding or server errors, without changing completed state.
    mutating func consume(_ data: Data) throws -> Update? {
        guard !didComplete,
              let event = try CartesiaProtocol.parseServerEvent(from: data, confirmedSegments: confirmedSegments)
        else { return nil }
        switch event {
        case .transcript(let update):
            confirmedSegments = update.confirmedSegments
            latestTranscript = update.transcript
            return Update(transcript: update.transcript, isComplete: false)
        case .flushDone, .done:
            guard awaitingFinalization else { return nil }
            awaitingFinalization = false
            didComplete = true
            let final = latestTranscript.partialText.isEmpty ? latestTranscript.completingSession() : nil
            return Update(transcript: final, isComplete: true)
        }
    }
}

enum CartesiaProtocol {
    static let endpoint = "wss://api.cartesia.ai/stt/websocket"
    static let apiVersion = "2026-08-14"

    static func buildWebSocketURL(config: CartesiaASRConfig, options: ASRRequestOptions) throws -> URL {
        guard var components = URLComponents(string: endpoint) else { throw CartesiaProtocolError.invalidEndpoint }
        var queryItems = [
            URLQueryItem(name: "model", value: CartesiaASRConfig.model),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "cartesia_version", value: apiVersion),
            URLQueryItem(name: "language", value: CartesiaASRConfig.language),
        ]
        queryItems.append(contentsOf: options.hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(100)
            .map { URLQueryItem(name: "keyterm", value: $0) })
        components.queryItems = queryItems
        guard let url = components.url else { throw CartesiaProtocolError.invalidEndpoint }
        return url
    }

    static func makeTranscriptUpdate(from data: Data, confirmedSegments: [String]) throws -> CartesiaTranscriptUpdate? {
        guard let event = try parseServerEvent(from: data, confirmedSegments: confirmedSegments),
              case .transcript(let update) = event
        else { return nil }
        return update
    }

    /// Parses native acknowledgments independently of transcript block-final flags.
    ///
    /// Args:
    ///   data: A transcript, flush_done, done, error, or unrelated server response.
    ///   confirmedSegments: Previous confirmed blocks used to accumulate visible text.
    /// Returns:
    ///   A typed server event, or nil for an unsupported response.
    /// Throws:
    ///   Decoding or server errors; acknowledgments need no text or is_final field.
    static func parseServerEvent(from data: Data, confirmedSegments: [String]) throws -> CartesiaServerEvent? {
        let response = try JSONDecoder().decode(Response.self, from: data)
        if response.type == "error" {
            throw CartesiaProtocolError.serverError(title: response.title ?? "Error", message: response.message ?? "Unknown server error")
        }
        if response.type == "flush_done" { return .flushDone }
        if response.type == "done" { return .done }
        guard response.type == "transcript" else { return nil }
        let text = response.text ?? ""
        var confirmed = confirmedSegments
        let partial: String
        if response.isFinal == true {
            if !text.isEmpty { confirmed.append(text) }
            partial = ""
        } else {
            partial = text
        }
        let transcript = RecognitionTranscript(
            confirmedSegments: confirmed,
            partialText: partial,
            authoritativeText: (confirmed + (partial.isEmpty ? [] : [partial])).joined(),
            isFinal: response.isFinal ?? false
        )
        return .transcript(CartesiaTranscriptUpdate(transcript: transcript, confirmedSegments: confirmed))
    }

    private struct Response: Decodable {
        let type: String
        let isFinal: Bool?
        let text: String?
        let title: String?
        let message: String?
        enum CodingKeys: String, CodingKey { case type; case isFinal = "is_final"; case text; case title; case message }
    }
}
