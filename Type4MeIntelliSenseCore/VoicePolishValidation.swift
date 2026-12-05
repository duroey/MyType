import Foundation

/// Checks for obvious losses in the built-in polishing mode. A failed check can
/// be retried from the transcript, which is also the fallback if the retry fails.
public struct VoicePolishValidation {
    public enum Issue: String {
        case missingContent
        case retainedCorrection
    }

    public let source: String
    private let passages: [Set<String>]
    private let requiredFacts: Set<String>
    private let supersededFacts: Set<String>
    private let correctionMarkers: [String]

    public init(transcript: String) {
        source = SpokenTranscriptRepair.clean(transcript, supportedBy: transcript)
        let quoted = transcript.rangeOfCharacter(from: Self.quotes) != nil
        let tokens = ProtectedFactExtractor.tokensWithRanges(in: Self.withoutListMarkers(transcript))
        let counts = Dictionary(grouping: tokens, by: { Self.normalizedFact($0.token) })
        let correctedSentences = Self.sentences(in: transcript).filter { sentence in
            Self.repairMarkers.contains(where: sentence.contains)
                || sentence.components(separatedBy: Self.clauseBreaks).contains("不对")
        }
        let correctedTokens = Set(correctedSentences.flatMap {
            CorrectionIntentAnalysis.analyze($0).supersededProtectedTokens
        })
        supersededFacts = quoted ? [] : Self.hardFacts(correctedTokens)
            .filter { counts[$0]?.count == 1 }
        let protectedSentences = Self.protectedSentences(in: source, allowWithdrawal: !quoted)
        let protectedText = Self.withoutListMarkers(protectedSentences.joined(separator: "\n"))
        requiredFacts = Self.hardFacts(ProtectedFactExtractor.tokens(in: Self.withoutListMarkers(source)))
            .subtracting(supersededFacts)
        correctionMarkers = quoted ? [] : Self.repairMarkers.filter(transcript.contains)
        passages = Self.contentPassages(in: protectedText, allowRepairs: !quoted).map { Set(Self.trigrams($0)) }
    }

    public func issue(in candidate: String) -> Issue? {
        let words = Self.letters(in: candidate)
        if words.isEmpty && source.contains(where: { $0.isLetter || $0.isNumber }) {
            return .missingContent
        }

        let facts = Self.hardFacts(ProtectedFactExtractor.tokens(in: Self.withoutListMarkers(candidate)))
        if !requiredFacts.isSubset(of: facts) { return .missingContent }
        if !facts.isDisjoint(with: supersededFacts) || correctionMarkers.contains(where: candidate.contains) {
            return .retainedCorrection
        }

        let candidatePhrases = Set(Self.trigrams(words))
        if passages.contains(where: { $0.intersection(candidatePhrases).count * 5 < $0.count }) {
            return .missingContent
        }
        return nil
    }

    private static let quotes = CharacterSet(charactersIn: "\"“”‘’「」『』`")
    private static let repairMarkers = ["哦不", "噢不", "啊不", "我改口", "说错了"]
    private static let clauseRepairMarkers = repairMarkers + ["不对", "算了"]
    private static let sentenceBreaks = CharacterSet(charactersIn: "。！？!?；;\n")
    private static let clauseBreaks = CharacterSet(charactersIn: "，,")

    private static func withoutListMarkers(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?m)^[ \t]*[0-9]+[.)、][ \t]+"#, with: "", options: .regularExpression)
    }

    private static func hardFacts(_ values: Set<String>) -> Set<String> {
        Set(values.filter(ProtectedFactExtractor.isHardProtectedToken).map(normalizedFact))
    }

    private static func normalizedFact(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: #"^(?:星期|礼拜)(?=[一二三四五六日天]$)"#, with: "周", options: .regularExpression)
            .replacingOccurrences(of: #"^周天$"#, with: "周日", options: .regularExpression)
    }

    private static func letters(in text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func sentences(in text: String) -> [String] {
        text.components(separatedBy: sentenceBreaks)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func protectedSentences(in text: String, allowWithdrawal: Bool) -> [String] {
        let sentences = sentences(in: text)
        guard allowWithdrawal else { return sentences }
        return sentences.enumerated().compactMap { index, sentence in
            if index + 1 < sentences.count,
               ["本来想", "原本想", "原计划"].contains(where: sentence.hasPrefix),
               !["但", "另外", "仍", "必须", "至少"].contains(where: sentence.contains),
               ["这事算了", "这件事算了", "这事撤回"].contains(where: { sentences[index + 1].prefix(24).contains($0) }) {
                return nil
            }
            return sentence
        }
    }

    private static func contentPassages(in text: String, allowRepairs: Bool) -> [String] {
        var passages: [String] = []
        for sentence in sentences(in: text) {
            let clauses = sentence.components(separatedBy: clauseBreaks)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for (index, clause) in clauses.enumerated() {
                if allowRepairs, index + 1 < clauses.count, clauseRepairMarkers.contains(clauses[index + 1]) {
                    continue
                }
                let letters = Array(Self.letters(in: clause))
                // Inspect pieces of a long unpunctuated passage as well as complete clauses.
                for start in stride(from: 0, to: letters.count, by: 24) {
                    let end = min(start + 24, letters.count)
                    if end - start >= 12 {
                        passages.append(String(letters[start..<end]))
                    }
                }
            }
        }
        return passages
    }

    private static func trigrams(_ text: String) -> [String] {
        let letters = Array(text)
        guard letters.count >= 3 else { return [] }
        return (0..<(letters.count - 2)).map { String(letters[$0..<($0 + 3)]) }
    }
}
