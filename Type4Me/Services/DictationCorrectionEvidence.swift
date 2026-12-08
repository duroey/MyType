import Foundation

/// Locates compact alternatives for independent edits in one attributed dictation span.
struct DictationCorrectionEvidence: Encodable, Equatable, Sendable {
    struct Pair: Encodable, Equatable, Sendable {
        let wrong: String
        let corrected: String
        let originalRange: Range<Int>
        let editedRange: Range<Int>

        private enum CodingKeys: String, CodingKey {
            case wrong, corrected
        }
    }

    let originalContext: String
    let editedContext: String
    let pairs: [Pair]

    static func collect(original: String, edited: String) async -> [Self] {
        guard SemanticCorrectionAnalyzer.inputRejection(original: original, edited: edited) == nil else { return [] }
        let old = Array(original)
        let new = Array(edited)
        guard let hunks = CorrectionDiffAnalyzer.editHunks(old: old, new: new) else { return [] }
        var evidence: [Self] = []
        for hunk in hunks {
            guard !Task.isCancelled else { return [] }
            let oldRange = hunk.oldStart..<hunk.oldEnd
            let newRange = hunk.newStart..<hunk.newEnd
            let pairs = alternatives(old: old, new: new, oldRange: oldRange, newRange: newRange)
            guard !pairs.isEmpty else { continue }
            if !evidence.contains(where: { $0.pairs == pairs }) {
                evidence.append(Self(originalContext: excerpt(old, around: oldRange),
                                     editedContext: excerpt(new, around: newRange), pairs: pairs))
            }
            if evidence.count == 8 { break }
        }
        return evidence
    }

    private static func alternatives(
        old: [Character], new: [Character], oldRange: Range<Int>, newRange: Range<Int>
    ) -> [Pair] {
        let removed = old[oldRange]
        let inserted = new[newRange]
        guard removed.count <= 64, inserted.count <= 64 else { return [] }
        if removed.isEmpty || inserted.isEmpty {
            let beforeWord = oldRange.lowerBound > 0 && newRange.lowerBound > 0
                && isLatinCharacter(old[oldRange.lowerBound - 1]) && isLatinCharacter(new[newRange.lowerBound - 1])
            let afterWord = oldRange.upperBound < old.count && newRange.upperBound < new.count
                && isLatinCharacter(old[oldRange.upperBound]) && isLatinCharacter(new[newRange.upperBound])
            let changed = removed.isEmpty ? inserted : removed
            guard (changed.allSatisfy(isLatinCharacter) && (beforeWord || afterWord))
                || (changed.allSatisfy(\.isWhitespace) && beforeWord && afterWord) else { return [] }
        }
        if !removed.isEmpty, !inserted.isEmpty, removed.allSatisfy(isHan), inserted.allSatisfy(isHan) {
            var pairs: [Pair] = []
            // An adjoining insertion or deletion may belong to the sentence
            // rather than the name. Offer aligned alternatives within the edit.
            let difference = oldRange.count - newRange.count
            if (1...3).contains(abs(difference)) {
                for offset in 0...abs(difference) {
                    let oldStart = oldRange.lowerBound + offset
                    let newStart = newRange.lowerBound + offset
                    let alignedOld = difference > 0 ? oldStart..<(oldStart + newRange.count) : oldRange
                    let alignedNew = difference < 0 ? newStart..<(newStart + oldRange.count) : newRange
                    pairs.append(contentsOf: hanAlternatives(old: old, new: new, oldRange: alignedOld, newRange: alignedNew))
                }
            }
            pairs.append(contentsOf: hanAlternatives(old: old, new: new, oldRange: oldRange, newRange: newRange))
            var seen: Set<String> = []
            return Array(pairs.filter { seen.insert($0.wrong + "\n" + $0.corrected).inserted }.prefix(20))
        }

        let expandedOld = removed.contains(where: isHan) ? oldRange : expandLatinToken(oldRange, in: old)
        let expandedNew = inserted.contains(where: isHan) ? newRange : expandLatinToken(newRange, in: new)
        guard let pair = pair(old: old, new: new,
                              oldRange: trim(expandedOld, in: old), newRange: trim(expandedNew, in: new)),
              isTerm(pair.wrong), isTerm(pair.corrected) else { return [] }
        return [pair]
    }

    private static func hanAlternatives(
        old: [Character], new: [Character], oldRange: Range<Int>, newRange: Range<Int>
    ) -> [Pair] {
        var pairs: [Pair] = []
        // One Han character often changes inside a name. Share only unchanged
        // neighbors with the validator, so it can select the exact name boundary.
        for extra in 0...3 {
            for left in 0...extra {
                let right = extra - left
                guard oldRange.lowerBound >= left, newRange.lowerBound >= left,
                      oldRange.upperBound + right <= old.count, newRange.upperBound + right <= new.count,
                      old[(oldRange.lowerBound - left)..<oldRange.lowerBound]
                        == new[(newRange.lowerBound - left)..<newRange.lowerBound],
                      old[oldRange.upperBound..<(oldRange.upperBound + right)]
                        == new[newRange.upperBound..<(newRange.upperBound + right)] else { continue }
                let expandedOld = (oldRange.lowerBound - left)..<(oldRange.upperBound + right)
                let expandedNew = (newRange.lowerBound - left)..<(newRange.upperBound + right)
                guard old[expandedOld].allSatisfy(isHan), new[expandedNew].allSatisfy(isHan),
                      let pair = pair(old: old, new: new, oldRange: expandedOld, newRange: expandedNew) else { continue }
                pairs.append(pair)
            }
        }
        return pairs
    }

    private static func expandLatinToken(_ range: Range<Int>, in text: [Character]) -> Range<Int> {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower > 0, isLatinCharacter(text[lower - 1]) { lower -= 1 }
        while upper < text.count, isLatinCharacter(text[upper]) { upper += 1 }
        return lower..<upper
    }

    private static func trim(_ range: Range<Int>, in text: [Character]) -> Range<Int> {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, text[lower].isWhitespace || text[lower] == "." { lower += 1 }
        while lower < upper, text[upper - 1].isWhitespace || text[upper - 1] == "." { upper -= 1 }
        return lower..<upper
    }

    private static func pair(
        old: [Character], new: [Character], oldRange: Range<Int>, newRange: Range<Int>
    ) -> Pair? {
        let wrong = String(old[oldRange])
        let corrected = String(new[newRange])
        guard wrong != corrected, SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(wrong),
              SemanticCorrectionAnalyzer.isAutomaticVocabularyTerm(corrected) else { return nil }
        return Pair(wrong: wrong, corrected: corrected, originalRange: oldRange, editedRange: newRange)
    }

    private static func isTerm(_ text: String) -> Bool {
        text.allSatisfy(isHan) || TechnicalTokenBoundaryResolver.isSingleStableToken(text)
    }

    private static func isLatinCharacter(_ character: Character) -> Bool {
        // Keep separators such as the hyphen in Wi-Fi inside the same term.
        character.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
            || "._+#-'".contains(character)
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }

    private static func excerpt(_ text: [Character], around range: Range<Int>) -> String {
        String(text[max(0, range.lowerBound - 24)..<min(text.count, range.upperBound + 24)])
    }
}
