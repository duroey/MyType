import Foundation
import NaturalLanguage

/// A replacement in the submitted dictation. Offsets stay local, so the model
/// can propose a word but cannot choose which text will be attributed to it.
struct DictationCorrectionEvidence: Encodable, Equatable, Sendable {
    struct Pair: Equatable, Sendable {
        let wrong: String
        let corrected: String
        let originalRange: Range<Int>
        let editedRange: Range<Int>

        /// Editing a polishing or snippet artifact does not teach ASR a new word.
        func replacesRecognition(in transcript: String) -> Bool {
            let caseOnly = wrong.caseInsensitiveCompare(corrected) == .orderedSame
            return ProperNounPromptReferences.containsTerm(wrong, in: transcript, caseSensitive: caseOnly)
                && !ProperNounPromptReferences.containsTerm(corrected, in: transcript, caseSensitive: caseOnly)
        }
    }

    let originalContext: String
    let editedContext: String
    let removed: String
    let inserted: String
    private let originalRange: Range<Int>
    private let editedRange: Range<Int>

    private enum CodingKeys: String, CodingKey {
        case originalContext, editedContext, removed, inserted
    }

    private static let margin = 24

    static func collect(original: String, edited: String) async -> [Self] {
        guard SemanticCorrectionAnalyzer.inputRejection(original: original, edited: edited) == nil else { return [] }
        let old = Array(original)
        let new = Array(edited)
        guard let hunks = CorrectionDiffAnalyzer.editHunks(old: old, new: new) else { return [] }
        var evidence: [Self] = []
        for hunk in hunks {
            guard !Task.isCancelled else { return [] }
            var before = hunk.oldStart..<hunk.oldEnd
            var after = hunk.newStart..<hunk.newEnd
            guard before.count <= 64, after.count <= 64 else { continue }

            // A missing letter inside a Latin token is a spelling change. Appending
            // another word (even without a space) is not a replacement.
            if before.isEmpty || after.isEmpty {
                let change = before.isEmpty ? new[after] : old[before]
                guard before.lowerBound > 0, after.lowerBound > 0,
                      isLatinCharacter(old[before.lowerBound - 1]),
                      (before.upperBound < old.count && isLatinCharacter(old[before.upperBound]))
                        || (change.count == 1 && change.first == old[before.lowerBound - 1]),
                      change.allSatisfy(isLatinCharacter) || change.allSatisfy(\.isWhitespace) else { continue }
            }
            if !old[before].contains(where: isHan) { before = expandLatinToken(before, in: old) }
            if !new[after].contains(where: isHan) { after = expandLatinToken(after, in: new) }
            let removed = String(old[before])
            let inserted = String(new[after])
            guard removed != inserted,
                  removed.contains(where: \.isLetter), inserted.contains(where: \.isLetter) else { continue }
            if removed.allSatisfy(isHan), inserted.allSatisfy(isHan) {
                guard inserted.count == 1 || SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(inserted)
                else { continue }
            } else {
                guard isTerm(removed), isTerm(inserted),
                      SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(removed),
                      SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(inserted),
                      !isTokenExtension(removed, inserted),
                      removed.filter(\.isLetter) != inserted.filter(\.isLetter)
                        || removed.contains(" ") != inserted.contains(" ") else { continue }
            }
            let edit = Self(originalContext: excerpt(old, around: before), editedContext: excerpt(new, around: after),
                            removed: removed, inserted: inserted, originalRange: before, editedRange: after)
            if !evidence.contains(edit) { evidence.append(edit) }
            if evidence.count == 8 { break }
        }
        return evidence
    }

    /// Reconstructs the old spelling from the same aligned location, never from
    /// model output. Only the final word is eligible for the personal dictionary.
    func verifiedWord(_ word: String) -> Pair? {
        guard SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(word) else { return nil }
        guard removed.allSatisfy(Self.isHan), inserted.allSatisfy(Self.isHan) else {
            guard word == inserted else { return nil }
            if word.allSatisfy(Self.isHan) {
                let start = editedContext.index(editedContext.startIndex, offsetBy: min(Self.margin, editedRange.lowerBound))
                let range = start..<editedContext.index(start, offsetBy: word.count)
                guard hasWordBoundaries(range, in: editedContext, replacing: range, homophone: false) else { return nil }
            }
            return Pair(wrong: removed, corrected: inserted, originalRange: originalRange, editedRange: editedRange)
        }
        guard word.allSatisfy(Self.isHan),
              let range = editedContext.range(of: word, options: .literal),
              editedContext.range(of: word, options: .literal,
                                  range: editedContext.index(after: range.lowerBound)..<editedContext.endIndex) == nil
        else { return nil }

        let start = editedContext.distance(from: editedContext.startIndex, to: range.lowerBound)
        let changeStart = min(Self.margin, editedRange.lowerBound)
        let left = changeStart - start
        let right = word.count - inserted.count - left
        // The word must include the replacement. Only a neighboring insertion
        // can make the actual word shorter than the changed span (记 → 骥再).
        let prefixLength = max(0, left)
        let suffixLength = max(0, right)
        let oldStart = min(Self.margin, originalRange.lowerBound) - prefixLength
        let oldEnd = min(Self.margin, originalRange.lowerBound) + removed.count + suffixLength
        let old = Array(originalContext)
        guard oldStart >= 0, oldEnd <= old.count, left >= 0 || right >= 0,
              max(0, -left) + max(0, -right) <= max(0, inserted.count - removed.count) else { return nil }
        let wrong = String(old[oldStart..<oldEnd])
        guard wrong != word, wrong.allSatisfy(Self.isHan),
              SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(wrong),
              wrong.prefix(prefixLength) == word.prefix(prefixLength),
              wrong.suffix(suffixLength) == word.suffix(suffixLength) else { return nil }

        let homophone = CorrectionAffinityAnalyzer.evaluate(wrong: wrong, corrected: word).isHighConfidence
        let changed = editedContext.index(editedContext.startIndex, offsetBy: changeStart)
        let changeRange = changed..<editedContext.index(changed, offsetBy: inserted.count)
        guard (left >= 0 && right >= 0) || homophone,
              hasWordBoundaries(range, in: editedContext, replacing: changeRange, homophone: homophone)
        else { return nil }
        return Pair(wrong: wrong, corrected: word,
                    originalRange: (originalRange.lowerBound - prefixLength)..<(originalRange.upperBound + suffixLength),
                    editedRange: (editedRange.lowerBound - left)..<(editedRange.upperBound + right))
    }

    /// Segment the sentence, not the proposed substring. A standalone word may
    /// still truncate the next token in context. Named entities count as a unit.
    private func hasWordBoundaries(
        _ range: Range<String.Index>, in text: String, replacing change: Range<String.Index>, homophone: Bool
    ) -> Bool {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        tagger.setLanguage(.simplifiedChinese, range: text.startIndex..<text.endIndex)
        let tokens = tagger.tags(in: text.startIndex..<text.endIndex, unit: .word,
                                 scheme: .nameType, options: [.joinNames]).filter { $0.1.overlaps(range) }
        guard let first = tokens.first, let last = tokens.last,
              first.1.lowerBound == range.lowerBound, last.1.upperBound == range.upperBound else { return false }
        if tokens.count == 1 { return true }
        // A single-syllable homophone can repair part of an unfamiliar name.
        // A replacement of an entire modifier can also form a compound with
        // one intact word (语音 | 共享 → 云 | 共享). Never take part of that word.
        if range != change {
            let replacedModifier = tokens.count == 2 && first.1 == change && text[last.1].count > 1
                && inserted.count == 1 && removed.count > 1
                && TechnicalTokenBoundaryResolver.isSingleStableToken(removed)
            let repairedName = homophone && !tokens.contains { _, token in
                token.overlaps(change) && text[token].count > 1
            }
            guard replacedModifier || repairedName else { return false }
        }
        let connectors: Set<Substring> = [
            "我", "我们", "你", "你们", "他", "她", "它", "这", "那", "请", "把", "被", "是",
            "都", "也", "要", "的", "了", "再", "和", "一下", "呢", "吧", "吗", "啊",
        ]
        guard !connectors.contains(text[first.1]), !connectors.contains(text[last.1]) else { return false }
        if range != change, ["去", "来", "用", "给", "找", "到", "在"].contains(text[first.1]) { return false }
        // A recognized name embedded in prose cannot justify the entire phrase.
        return !tokens.contains { tag, _ in
            tag == .personalName || tag == .organizationName || tag == .placeName
        }
    }

    private static func isTokenExtension(_ original: String, _ edited: String) -> Bool {
        guard original.allSatisfy(isLatinCharacter), edited.allSatisfy(isLatinCharacter),
              original.count != edited.count else { return false }
        let shorter = original.count < edited.count ? original : edited
        let longer = original.count < edited.count ? edited : original
        if let last = shorter.last, longer == shorter + String(last) { return false }
        // A case correction inside the original token is independent evidence
        // for a completed spelling. Appended CamelCase words remain excluded.
        if original.count < edited.count, edited.lowercased().hasPrefix(original.lowercased()),
           !edited.hasPrefix(original),
           edited.dropFirst(original.count).allSatisfy(\.isLowercase) { return false }
        return longer.lowercased().hasPrefix(shorter.lowercased())
            || longer.lowercased().hasSuffix(shorter.lowercased())
    }

    private static func expandLatinToken(_ range: Range<Int>, in text: [Character]) -> Range<Int> {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower > 0, isLatinCharacter(text[lower - 1]) { lower -= 1 }
        while upper < text.count, isLatinCharacter(text[upper]) { upper += 1 }
        while lower < upper, text[lower].isWhitespace || text[lower] == "." { lower += 1 }
        while lower < upper, text[upper - 1].isWhitespace || text[upper - 1] == "." { upper -= 1 }
        return lower..<upper
    }

    private static func isTerm(_ text: String) -> Bool {
        text.allSatisfy(isHan) || TechnicalTokenBoundaryResolver.isSingleStableToken(text)
    }

    private static func isLatinCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
            || "._+#-'".contains(character)
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }

    private static func excerpt(_ text: [Character], around range: Range<Int>) -> String {
        String(text[max(0, range.lowerBound - margin)..<min(text.count, range.upperBound + margin)])
    }
}
