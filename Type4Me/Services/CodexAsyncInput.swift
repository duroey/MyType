import Foundation

/// Common identities for questions delivered by Codex desktop and its local event log.
enum CodexAsyncInput {
    static let waitingFlagPrefix = "codex:waitingOnUserInput:"
    private static let requestPrefix = "async:"

    private struct QuestionReply: Decodable {
        let questionItemId: String
        let question: String
        let answer: String
    }

    /// Creates the exact composite ID used by native asynchronous question cards.
    ///
    /// Args:
    ///   sourceID: Agent message owning the questions.
    ///   index: Zero-based question position within that message.
    /// Returns:
    ///   JavaScript-compatible JSON identity, or nil if it cannot be represented.
    static func identity(sourceID: String, index: Int) -> String? {
        guard let bytes = try? JSONSerialization.data(
            withJSONObject: ["request_user_input_async", sourceID, index], options: [.withoutEscapingSlashes]
        ) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func requestID(sourceID: String, index: Int) -> String { "\(requestPrefix)\(sourceID):\(index)" }

    /// Only the asynchronous tool and its desktop card share this namespace.
    static func isQuestion(_ request: AgentInboxRequest) -> Bool {
        request.kind == .input && request.id.hasPrefix(requestPrefix)
    }

    static func requestID(for identity: String) -> String? {
        guard let components = try? JSONSerialization.jsonObject(with: Data(identity.utf8)) as? [Any],
              components.count == 3, components[0] as? String == "request_user_input_async",
              let sourceID = components[1] as? String, !sourceID.isEmpty,
              sourceID.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters,
              let index = CodexInboxProtocolCompatibility.nonnegativeInteger(components[2]),
              identity == Self.identity(sourceID: sourceID, index: index) else { return nil }
        return requestID(sourceID: sourceID, index: index)
    }

    static func answeredIdentities(in raw: String, maximumBytes: Int) -> [String] {
        guard raw.utf8.count <= maximumBytes else { return [] }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let opening = "<send_user_message_question_reply>"
        let closing = "</send_user_message_question_reply>"
        guard text.hasPrefix(opening), text.hasSuffix(closing) else { return [] }
        let payload = Data(text.dropFirst(opening.count).dropLast(closing.count).utf8)
        let decoder = JSONDecoder()
        if let replies = try? decoder.decode([QuestionReply].self, from: payload), !replies.isEmpty {
            return replies.map(\.questionItemId).filter { requestID(for: $0) != nil }
        }
        return (try? decoder.decode(QuestionReply.self, from: payload))
            .map { [$0.questionItemId].filter { requestID(for: $0) != nil } } ?? []
    }
}
