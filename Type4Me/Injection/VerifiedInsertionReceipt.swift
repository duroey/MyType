import Foundation

/// Verifies one insertion from captured values without reading or changing an editor.
enum VerifiedInsertionReceipt {
    /// Locates the exact delivered text in the resulting field's raw UTF-16 coordinates.
    ///
    /// Args:
    ///   beforeValue: Complete value captured before dispatch in the original control.
    ///   afterValue: One complete value captured after dispatch in that same control.
    ///   beforeSelectedRange: Original raw UTF-16 selection, when the editor exposes it.
    ///   afterSelectedRange: Selection captured with the resulting value.
    ///   insertedText: Original delivered text, before any subsequent user correction.
    ///
    /// Returns:
    ///   A verified raw range, or nil for changed, ambiguous, or unproven contents.
    static func insertedRange(
        beforeValue: String,
        afterValue: String,
        beforeSelectedRange: NSRange?,
        afterSelectedRange: NSRange?,
        insertedText: String
    ) -> NSRange? {
        guard !insertedText.isEmpty else { return nil }
        guard let selection = beforeSelectedRange,
              valid(selection, in: beforeValue) else {
            return exactChangedRange(beforeValue: beforeValue, afterValue: afterValue, insertedText: insertedText)
        }

        let insertedLength = insertedText.utf16.count
        let expectedRaw = (beforeValue as NSString).replacingCharacters(in: selection, with: insertedText)
        let beforeProjection = VisibleTextProjection.project(beforeValue)
        let afterProjection = VisibleTextProjection.project(afterValue)
        let unchangedVisibleValue = sameUTF16(beforeProjection.text, afterProjection.text)

        if sameUTF16(expectedRaw, afterValue) {
            let range = NSRange(location: selection.location, length: insertedLength)
            guard !unchangedVisibleValue || confirmsEqualReplacement(
                beforeSelection: selection, afterSelection: afterSelectedRange, insertedRange: range
            ) else { return nil }
            return range
        }

        // Only the existing projection's known editor artifacts are tolerated.
        // The entire resulting value still has to equal this original selection replacement.
        let projectedText = VisibleTextProjection.project(insertedText).text
        guard !projectedText.isEmpty,
              let selectedVisibleRange = beforeProjection.projectedRange(from: selection),
              valid(selectedVisibleRange, in: beforeProjection.text) else { return nil }
        let expectedVisible = (beforeProjection.text as NSString).replacingCharacters(
            in: selectedVisibleRange, with: projectedText
        )
        guard sameUTF16(expectedVisible, afterProjection.text),
              let rawRange = uniqueRawRange(of: insertedText, in: afterValue),
              afterProjection.projectedRange(from: rawRange) == NSRange(
                location: selectedVisibleRange.location, length: projectedText.utf16.count
              ),
              !unchangedVisibleValue || confirmsEqualReplacement(
                beforeSelection: selection, afterSelection: afterSelectedRange, insertedRange: rawRange
              ) else { return nil }
        return rawRange
    }

    /// Requires a collapsed caret after a selected same-text replacement.
    ///
    /// Args:
    ///   beforeSelection: Nonempty selection that was replaced.
    ///   afterSelection: Selection observed after dispatch.
    ///   insertedRange: Verified raw location of the delivered text.
    /// Returns:
    ///   Whether the selection movement supplies otherwise missing delivery evidence.
    private static func confirmsEqualReplacement(
        beforeSelection: NSRange, afterSelection: NSRange?, insertedRange: NSRange
    ) -> Bool {
        beforeSelection.length > 0
            && afterSelection == NSRange(location: NSMaxRange(insertedRange), length: 0)
            && afterSelection != beforeSelection
    }

    /// Finds a unique exact spelling rather than accepting any matching substring.
    ///
    /// Args:
    ///   text: Exact delivered spelling.
    ///   value: Complete post-dispatch value.
    /// Returns:
    ///   The raw range only when the spelling occurs once, including overlapping matches.
    private static func uniqueRawRange(of text: String, in value: String) -> NSRange? {
        let string = value as NSString
        let first = string.range(of: text, options: .literal)
        guard first.location != NSNotFound, valid(first, in: value),
              sameUTF16(string.substring(with: first), text) else { return nil }
        let nextStart = first.location + 1
        if nextStart < string.length,
           string.range(
            of: text, options: .literal,
            range: NSRange(location: nextStart, length: string.length - nextStart)
           ).location != NSNotFound { return nil }
        return first
    }

    /// Retains the original exact single-change fallback only when selection is unavailable.
    ///
    /// Args:
    ///   beforeValue: Complete value before dispatch.
    ///   afterValue: Complete value after dispatch.
    ///   insertedText: Exact text sent by this delivery.
    /// Returns:
    ///   The changed raw range when that entire change equals the inserted text.
    private static func exactChangedRange(
        beforeValue: String, afterValue: String, insertedText: String
    ) -> NSRange? {
        guard !sameUTF16(beforeValue, afterValue) else { return nil }
        let before = beforeValue as NSString
        let after = afterValue as NSString
        var prefix = 0
        while prefix < min(before.length, after.length),
              before.character(at: prefix) == after.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < before.length - prefix, suffix < after.length - prefix,
              before.character(at: before.length - suffix - 1) == after.character(at: after.length - suffix - 1) {
            suffix += 1
        }
        let range = NSRange(location: prefix, length: after.length - prefix - suffix)
        guard range.length == insertedText.utf16.count, valid(range, in: afterValue),
              sameUTF16(after.substring(with: range), insertedText) else { return nil }
        return range
    }

    /// Rejects overflowing ranges and positions inside UTF-16 surrogate pairs.
    private static func valid(_ range: NSRange, in value: String) -> Bool {
        let count = value.utf16.count
        return range.location >= 0 && range.length >= 0 && range.location <= count
            && range.length <= count - range.location && Range(range, in: value) != nil
    }

    /// Keeps receipt offsets exact even for canonically equivalent Unicode spellings.
    private static func sameUTF16(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.elementsEqual(rhs.utf16)
    }
}
