import Foundation

/// Locates newly observed output for learning without proving an editable delivery receipt.
enum CorrectionObservationBaseline {
    struct Match: Equatable, Sendable {
        let rawRange: NSRange
        let observedText: String
    }

    /// Finds one new occurrence while tolerating editor line separators and known sentinels.
    ///
    /// Args:
    ///   beforeValue: Value from the authorized control before dispatch.
    ///   postValue: Value subsequently read from that same control.
    ///   insertedText: Original text dispatched by this recognition session.
    ///   configuration: Shared bound on the complete values that may be inspected.
    /// Returns:
    ///   A raw UTF-16 range for read-only learning, or nil when the output is ambiguous.
    ///
    /// The caller must establish the same control and authorization before calling this
    /// function. This weaker observation evidence must never authorize automatic replacement.
    static func locate(
        beforeValue: String,
        postValue: String,
        insertedText: String,
        configuration: TextDeliveryConfiguration = .init()
    ) -> Match? {
        let limit = configuration.maximumValueUTF16Length
        guard limit > 0,
              beforeValue.utf16.count <= limit,
              postValue.utf16.count <= limit,
              insertedText.utf16.count <= limit else { return nil }

        let expected = normalizedText(insertedText)
        guard !expected.isEmpty,
              (normalizedText(beforeValue) as NSString).range(of: expected, options: .literal)
                .location == NSNotFound else { return nil }

        let projected = VisibleTextProjection.project(postValue)
        let mapping = NormalizedMapping(source: postValue, projection: projected)
        let normalizedValue = mapping.text as NSString
        let first = normalizedValue.range(of: expected, options: .literal)
        guard first.location != NSNotFound else { return nil }
        let nextStart = first.location + 1
        if nextStart < normalizedValue.length,
           normalizedValue.range(
            of: expected, options: .literal,
            range: NSRange(location: nextStart, length: normalizedValue.length - nextStart)
           ).location != NSNotFound { return nil }

        guard let rawStart = mapping.rawStarts[first.location],
              let rawEnd = mapping.rawEnds[NSMaxRange(first)], rawEnd >= rawStart else { return nil }
        let rawRange = NSRange(location: rawStart, length: rawEnd - rawStart)
        guard let stringRange = Range(rawRange, in: postValue) else { return nil }
        let observedText = String(postValue[stringRange])
        guard normalizedText(observedText).utf16.elementsEqual(expected.utf16) else { return nil }
        return Match(rawRange: rawRange, observedText: observedText)
    }

    /// Applies the existing visible-text policy, removing only its remaining CR/LF separators.
    ///
    /// Args:
    ///   value: Raw input text with possible editor artifacts.
    /// Returns:
    ///   Comparable visible text with emoji joiners, spaces, and other real characters intact.
    private static func normalizedText(_ value: String) -> String {
        let units = VisibleTextProjection.project(value).text.utf16.filter { $0 != 0x0D && $0 != 0x0A }
        return String(decoding: units, as: UTF16.self)
    }

    /// Maps normalized character boundaries back to the complete raw grapheme boundaries.
    private struct NormalizedMapping {
        let text: String
        let rawStarts: [Int: Int]
        let rawEnds: [Int: Int]

        /// Builds a reversible map without removing emoji joiners or splitting surrogate pairs.
        ///
        /// Args:
        ///   source: Complete raw value to locate the output within.
        ///   projection: Existing visible-text projection of exactly that source.
        init(source: String, projection: VisibleTextProjection) {
            var units: [UInt16] = []
            var filteredBoundaries = [0]
            for unit in projection.text.utf16 {
                if unit != 0x0D && unit != 0x0A { units.append(unit) }
                filteredBoundaries.append(units.count)
            }

            var starts: [Int: Int] = [:]
            var ends: [Int: Int] = [:]
            var rawOffset = 0
            for character in source {
                let rawLength = String(character).utf16.count
                let rawRange = NSRange(location: rawOffset, length: rawLength)
                if let visibleRange = projection.projectedRange(from: rawRange),
                   visibleRange.location < filteredBoundaries.count,
                   NSMaxRange(visibleRange) < filteredBoundaries.count {
                    let lower = filteredBoundaries[visibleRange.location]
                    let upper = filteredBoundaries[NSMaxRange(visibleRange)]
                    if upper > lower {
                        starts[lower] = rawOffset
                        ends[upper] = rawOffset + rawLength
                    }
                }
                rawOffset += rawLength
            }
            text = String(decoding: units, as: UTF16.self)
            rawStarts = starts
            rawEnds = ends
        }
    }
}
