import AppKit
import ApplicationServices
import Foundation
import Type4MeIntelliSenseCore

/// Context data and its private, in-memory destination proof travel together until delivery.
struct CapturedIntelliSenseContext: Sendable {
    let snapshot: IntelliSenseContextSnapshot
    let binding: InputContextBinding?
}

/// A local proof only: it is deliberately neither Codable nor part of prompts or history.
struct InputContextBinding: @unchecked Sendable {
    let focus: FocusedInputResolver.Snapshot
    let identity: ContextInputIdentity
    let selection: CFRange?
    let revision: ContextTextRevision?
    let configuration: ContextCaptureConfiguration

    /// Validates the original control, window/document metadata, selection, and captured text.
    ///
    /// Returns:
    ///   False on any change, unavailable evidence, timeout, or exhausted reader capacity.
    func isCurrent() -> Bool {
        ContextCaptureExecutor.synchronously(configuration: configuration) { budget in
            matches(using: budget, recheckText: true)
        } ?? false
    }

    /// Reuses an existing capture budget without extending its deadline during final checks.
    ///
    /// Args:
    ///   budget: Shared deadline and AX reader.
    ///   recheckText: Whether the captured text windows must also be reread.
    /// Returns:
    ///   True only when the original evidence remains current at the end of this check.
    func matches(using budget: ContextCaptureBudget, recheckText: Bool) -> Bool {
        guard !budget.expired,
              FocusedInputResolver.isCurrent(focus, configuration: budget.focusConfiguration),
              let element = focus.element,
              let role = budget.reader.string(kAXRoleAttribute, from: element),
              let subrole = IntelliSenseContextCapturer.readOptionalSubrole(from: element, reader: budget.reader),
              !IntelliSenseContextCapturer.isProtectedControl(role: role, subrole: subrole),
              identity.matches(ContextInputIdentity.read(from: element, reader: budget.reader,
                                                        resolvedWindow: focus.floatingWindow)) else { return false }
        if let selection {
            guard ContextTextRevision.sameRange(selection, budget.reader.selectedRange(from: element)) else { return false }
        }
        if recheckText, let revision {
            guard let current = ContextTextRevision.read(from: element, selection: revision.selection, budget: budget),
                  revision == current else { return false }
        }
        guard !budget.expired,
              FocusedInputResolver.isCurrent(focus, configuration: budget.focusConfiguration),
              identity.matches(ContextInputIdentity.read(from: element, reader: budget.reader,
                                                        resolvedWindow: focus.floatingWindow)) else { return false }
        if let selection {
            guard ContextTextRevision.sameRange(selection, budget.reader.selectedRange(from: element)) else { return false }
        }
        return !budget.expired
    }
}

/// Available window/document metadata helps detect an editor reusing one AX control.
struct ContextInputIdentity: @unchecked Sendable {
    let window: AXUIElement?
    let controlIdentifier: String?
    let controlDocument: String?
    let windowDocument: String?
    let windowTitle: String?
    var document: String? { controlDocument ?? windowDocument }

    /// Captures metadata only, without requesting the control's value or selected text.
    ///
    /// Args:
    ///   element: The original focused input control.
    ///   reader: AX reader bounded by the capture deadline.
    ///   resolvedWindow: Independently identified floating window that owns this control.
    /// Returns:
    ///   The available control, document and window identifiers.
    static func read(from element: AXUIElement, reader: ContextAXReader, resolvedWindow: AXUIElement? = nil) -> Self {
        let window = resolvedWindow ?? reader.element(kAXWindowAttribute, from: element)
        return Self(
            window: window,
            controlIdentifier: reader.string(kAXIdentifierAttribute, from: element),
            controlDocument: reader.string(kAXDocumentAttribute, from: element),
            windowDocument: window.flatMap { reader.string(kAXDocumentAttribute, from: $0) },
            windowTitle: window.flatMap { reader.string(kAXTitleAttribute, from: $0) }
        )
    }

    /// Requires previously available metadata to remain available and unchanged.
    func matches(_ other: Self) -> Bool {
        let sameWindow: Bool
        switch (window, other.window) {
        case (nil, nil): sameWindow = true
        case (let left?, let right?): sameWindow = CFEqual(left, right)
        default: sameWindow = false
        }
        return sameWindow && controlIdentifier == other.controlIdentifier
            && controlDocument == other.controlDocument && windowDocument == other.windowDocument
            && windowTitle == other.windowTitle
    }
}

/// Bounded local revision evidence; changes outside these windows are not a whole-document hash.
struct ContextTextRevision: Equatable, Sendable {
    let selectionLocation: Int
    let selectionLength: Int
    let characterCount: Int?
    let before: String
    let selected: String
    let after: String
    let wasTruncated: Bool
    var selection: CFRange { CFRange(location: selectionLocation, length: selectionLength) }

    /// Reads character-bounded context and the complete selection under one shared deadline.
    ///
    /// Args:
    ///   element: Exact original input control.
    ///   selection: Validated selection captured before the text read.
    ///   budget: Shared deadline and configured window limits.
    /// Returns:
    ///   A complete bounded revision, or nil when safe sampling cannot be established.
    static func read(from element: AXUIElement, selection: CFRange, budget: ContextCaptureBudget) -> Self? {
        guard ContextUTF16Window.valid(selection), !budget.expired else { return nil }
        let reader = budget.reader
        let config = budget.configuration
        let characterCount = (reader.attribute(kAXNumberOfCharactersAttribute, from: element) as? NSNumber)
            .flatMap { value -> Int? in
                let number = value.int64Value
                return number >= 0 && number <= Int64(Int.max) ? Int(number) : nil
            }
        return sample(
            selection: selection, configuration: config, characterCount: characterCount,
            stringForRange: { reader.stringForRange($0, from: element) },
            boundedValue: { reader.string(kAXValueAttribute, from: element) },
            expired: { budget.expired }
        )
    }

    /// Samples with injectable reads so fallback and Unicode bounds are verifiable without AX access.
    ///
    /// Args:
    ///   selection: Nonnegative original selection.
    ///   configuration: Character windows and UTF-16 fallback limits.
    ///   characterCount: Optional total UTF-16 length reported by AX.
    ///   stringForRange: Parameterized range reader.
    ///   boundedValue: Whole value reader; unknown lengths are checked immediately after reading.
    ///   expired: Shared deadline check.
    /// Returns:
    ///   The complete bounded revision, or nil without incomplete context.
    static func sample(
        selection: CFRange,
        configuration config: ContextCaptureConfiguration,
        characterCount: Int?,
        stringForRange: (CFRange) -> String?,
        boundedValue: () -> String?,
        expired: () -> Bool
    ) -> Self? {
        guard ContextUTF16Window.valid(selection),
              characterCount.map({ $0 >= 0 }) ?? true, !expired() else { return nil }
        let selectedEnd = selection.location + selection.length
        if let characterCount, selectedEnd > characterCount { return nil }

        var attemptedValueRead = false
        /// Samples a single whole-value fallback without repeating a failed or excessive read.
        ///
        /// Returns:
        ///   Complete character windows and selection, or nil when the value cannot be verified.
        func wholeValueRevision() -> Self? {
            guard !attemptedValueRead, !expired(),
                  characterCount.map({ $0 <= config.maximumFallbackUTF16Length }) ?? true else { return nil }
            attemptedValueRead = true
            guard let value = boundedValue(), !expired() else { return nil }
            let count = value.utf16.count
            guard count <= config.maximumFallbackUTF16Length,
                  characterCount.map({ $0 == count }) ?? true,
                  let range = Range(NSRange(location: selection.location, length: selection.length), in: value) else { return nil }
            let selected = String(value[range])
            guard selected.utf16.count == selection.length else { return nil }
            let before = value[..<range.lowerBound]
            let after = value[range.upperBound...]
            let result = Self(
                selectionLocation: selection.location, selectionLength: selection.length,
                characterCount: count,
                before: String(before.suffix(config.beforeCharacterLimit)), selected: selected,
                after: String(after.prefix(config.afterCharacterLimit)),
                wasTruncated: before.count > config.beforeCharacterLimit || after.count > config.afterCharacterLimit
            )
            return expired() ? nil : result
        }

        // A successful AXValue resolves missing total-length metadata, including a caret at EOF.
        if characterCount == nil, let revision = wholeValueRevision() { return revision }
        guard !expired() else { return nil }
        guard let selected = readSelectedText(
            selection, characterCount: characterCount, stringForRange: stringForRange, expired: expired
        ), !expired() else {
            return wholeValueRevision()
        }
        guard let before = readCharacterWindow(
            anchor: selection.location, before: true, availableUTF16: selection.location,
            characterLimit: config.beforeCharacterLimit, maximumUTF16Length: config.maximumFallbackUTF16Length,
            stringForRange: stringForRange, expired: expired
        ), let after = readCharacterWindow(
            anchor: selectedEnd, before: false, availableUTF16: characterCount.map { $0 - selectedEnd },
            characterLimit: config.afterCharacterLimit, maximumUTF16Length: config.maximumFallbackUTF16Length,
            stringForRange: stringForRange, expired: expired
        ), !expired() else { return wholeValueRevision() }
        return Self(
            selectionLocation: selection.location, selectionLength: selection.length,
            characterCount: characterCount, before: before.text, selected: selected, after: after.text,
            wasTruncated: before.wasTruncated || after.wasTruncated
        )
    }

    /// Compares range values while avoiding overflow-prone endpoint arithmetic.
    static func sameRange(_ expected: CFRange, _ actual: CFRange?) -> Bool {
        actual.map { $0.location == expected.location && $0.length == expected.length } ?? false
    }

    /// Verifies both surrogate boundaries while retaining the entire selected range.
    ///
    /// Args:
    ///   selection: Original UTF-16 selection, with no independent text-length limit.
    ///   characterCount: Optional total UTF-16 length.
    ///   stringForRange: Reader for the selected range plus neighboring code units.
    ///   expired: Shared deadline check.
    /// Returns:
    ///   Complete selected text, or nil for a partial response or split surrogate pair.
    private static func readSelectedText(
        _ selection: CFRange, characterCount: Int?, stringForRange: (CFRange) -> String?, expired: () -> Bool
    ) -> String? {
        guard !expired() else { return nil }
        let start = max(0, selection.location - 1)
        let end = selection.location + selection.length
        let paddedEnd = end == Int.max ? end : min(end + 1, characterCount ?? (end + 1))
        let range = CFRange(location: start, length: paddedEnd - start)
        if range.length == 0 { return "" }
        guard let value = stringForRange(range), !expired() else { return nil }
        let count = value.utf16.count
        guard count == range.length || (characterCount == nil && count < range.length) else { return nil }
        let offset = selection.location - start
        if selection.length == 0 {
            let units = Array(value.utf16)
            guard offset <= units.count else { return nil }
            if offset > 0, offset < units.count,
               (0xD800...0xDBFF).contains(units[offset - 1]), (0xDC00...0xDFFF).contains(units[offset]) { return nil }
            return ""
        }
        guard let text = ContextUTF16Window.slice(
                value, range: CFRange(location: selection.location - start, length: selection.length)
              ), text.utf16.count == selection.length else { return nil }
        return text
    }

    /// Reads from a verifiable field or line boundary before applying Swift Character limits.
    ///
    /// Args:
    ///   anchor: Cursor or selection edge in UTF-16 units.
    ///   before: Whether to retain the suffix preceding the anchor or the prefix following it.
    ///   availableUTF16: Known distance to the field edge, or nil for an unknown trailing edge.
    ///   characterLimit: Maximum number of complete characters to return.
    ///   maximumUTF16Length: Finite ceiling for each nearby-text request.
    ///   stringForRange: AX range reader; nil is a failure, never proof of an empty field.
    ///   expired: Shared deadline check.
    /// Returns:
    ///   A complete character window and truncation flag, or nil when its boundary is unverified.
    private static func readCharacterWindow(
        anchor: Int, before: Bool, availableUTF16: Int?, characterLimit: Int, maximumUTF16Length: Int,
        stringForRange: (CFRange) -> String?, expired: () -> Bool
    ) -> (text: String, wasTruncated: Bool)? {
        guard !expired() else { return nil }
        if availableUTF16 == 0 { return ("", false) }
        let maximumLength = min(maximumUTF16Length, availableUTF16 ?? (Int.max - anchor))
        guard maximumLength > 0 else { return nil }
        let range = CFRange(location: before ? anchor - maximumLength : anchor, length: maximumLength)
        guard ContextUTF16Window.valid(range), let value = stringForRange(range), !expired() else { return nil }
        let returnedLength = value.utf16.count
        let clippedAtUnknownEnd = !before && availableUTF16 == nil && returnedLength < maximumLength
        guard returnedLength == maximumLength || clippedAtUnknownEnd else { return nil }

        // A one-unit short response may be an adapter dropping half a surrogate at our read cap.
        // Without a known field edge, only a hard line boundary proves the outer grapheme is whole.
        let reachedEdge = availableUTF16 == maximumLength
            || (clippedAtUnknownEnd && returnedLength < maximumLength - 1)
        var complete = value[...]
        if !reachedEdge {
            let scalars = value.unicodeScalars
            let boundary = before ? scalars.firstIndex(of: "\n") : scalars.lastIndex(of: "\n")
            guard let boundary else { return nil }
            let afterLineFeed = scalars.index(after: boundary)
            complete = before ? value[afterLineFeed...] : value[..<afterLineFeed]
            // A partial source must contain the full requested window beyond the proven boundary.
            guard complete.count >= characterLimit else { return nil }
        }
        let text = before ? String(complete.suffix(characterLimit)) : String(complete.prefix(characterLimit))
        return expired() ? nil : (text, !reachedEdge || text.utf16.count < returnedLength)
    }
}
