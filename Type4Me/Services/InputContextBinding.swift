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
              identity.matches(ContextInputIdentity.read(from: element, reader: budget.reader)) else { return false }
        if let selection {
            guard ContextTextRevision.sameRange(selection, budget.reader.selectedRange(from: element)) else { return false }
        }
        if recheckText, let revision {
            guard let current = ContextTextRevision.read(from: element, selection: revision.selection, budget: budget),
                  revision == current else { return false }
        }
        guard !budget.expired,
              FocusedInputResolver.isCurrent(focus, configuration: budget.focusConfiguration),
              identity.matches(ContextInputIdentity.read(from: element, reader: budget.reader)) else { return false }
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
    static func read(from element: AXUIElement, reader: ContextAXReader) -> Self {
        let window = reader.element(kAXWindowAttribute, from: element)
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

    /// Reads bounded windows, filling either failed side from a size-checked value fallback.
    ///
    /// Args:
    ///   element: Exact original input control.
    ///   selection: Validated selection captured before the text read.
    ///   budget: Shared deadline and configured window limits.
    /// Returns:
    ///   A complete bounded revision, or nil when safe sampling cannot be established.
    static func read(from element: AXUIElement, selection: CFRange, budget: ContextCaptureBudget) -> Self? {
        guard ContextUTF16Window.valid(selection),
              selection.length <= budget.configuration.selectedUTF16Limit,
              !budget.expired else { return nil }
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
    ///   configuration: Window and whole-value fallback limits.
    ///   characterCount: Optional AX character count; required before any whole-value fallback.
    ///   stringForRange: Parameterized range reader.
    ///   boundedValue: Whole value reader, invoked only after its size was established as safe.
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
        guard ContextUTF16Window.valid(selection), selection.length <= config.selectedUTF16Limit,
              characterCount.map({ $0 >= 0 }) ?? true, !expired() else { return nil }
        let selectedEnd = selection.location + selection.length
        if let characterCount, selectedEnd > characterCount { return nil }
        let beforeStart = max(0, selection.location - config.beforeUTF16Limit)
        let ranges = [
            CFRange(location: beforeStart, length: selection.location - beforeStart),
            CFRange(location: selection.location, length: min(selection.length, config.selectedUTF16Limit)),
            CFRange(location: selectedEnd, length: min(config.afterUTF16Limit, characterCount.map { $0 - selectedEnd } ?? config.afterUTF16Limit)),
        ]
        guard ranges.allSatisfy(ContextUTF16Window.valid) else { return nil }
        var values = ranges.map { range in
            readWindow(range, characterCount: characterCount, stringForRange: stringForRange)
        }
        if values.contains(where: { $0 == nil }),
           let characterCount, characterCount <= config.maximumFallbackUTF16Length,
           !expired(), let value = boundedValue(),
           value.utf16.count == characterCount {
            for index in values.indices where values[index] == nil {
                values[index] = ContextUTF16Window.slice(value, range: ranges[index])
            }
        }
        guard !expired(), let before = values[0], let selected = values[1], let after = values[2],
              selected.utf16.count == selection.length else { return nil }
        return Self(
            selectionLocation: selection.location, selectionLength: selection.length,
            characterCount: characterCount, before: before, selected: selected, after: after,
            wasTruncated: beforeStart > 0 || selection.length > config.selectedUTF16Limit
                || characterCount.map { $0 - selectedEnd > config.afterUTF16Limit } == true
        )
    }

    /// Compares range values while avoiding overflow-prone endpoint arithmetic.
    static func sameRange(_ expected: CFRange, _ actual: CFRange?) -> Bool {
        actual.map { $0.location == expected.location && $0.length == expected.length } ?? false
    }

    /// Adds one code unit of padding, then trims inward without splitting a surrogate pair.
    private static func readWindow(
        _ range: CFRange, characterCount: Int?, stringForRange: (CFRange) -> String?
    ) -> String? {
        if range.length == 0 { return "" }
        let paddedStart = max(0, range.location - 1)
        let end = range.location + range.length
        let paddedEnd = end == Int.max ? end : min(end + 1, characterCount ?? (end + 1))
        let padded = CFRange(location: paddedStart, length: paddedEnd - paddedStart)
        guard let value = stringForRange(padded), value.utf16.count == padded.length else { return nil }
        return ContextUTF16Window.slice(
            value, range: CFRange(location: range.location - paddedStart, length: range.length)
        )
    }
}
