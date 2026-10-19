import AppKit
import ApplicationServices
import Foundation

/// Reads an already authorized control for correction learning without manipulating its UI.
enum CorrectionInputReader {
    enum Source: String, Sendable {
        case textMarkers
        case accessibilityValue
    }

    struct Snapshot: Sendable {
        let value: String
        let selectedRange: NSRange?
        let source: Source
    }

    private static let defaultConfiguration = try? TextDeliveryConfiguration.bundled()

    /// Prefers coherent text-marker coordinates, falling back to the control's AXValue.
    ///
    /// Args:
    ///   element: Exact input control authorized by the caller; no ancestor is searched.
    ///   configuration: Shared delivery limits, or the bundled configuration when omitted.
    ///   deadline: Optional shared deadline expressed as system uptime in seconds.
    /// Returns:
    ///   A bounded text snapshot, or nil for protected, oversized, unavailable, or expired reads.
    ///
    /// This reader does not establish focus or delivery identity. Callers must retain those
    /// checks and must not use a learning-only snapshot as automatic replacement authority.
    static func read(
        element: AXUIElement,
        configuration: TextDeliveryConfiguration? = nil,
        deadline: TimeInterval? = nil
    ) -> Snapshot? {
        guard let configuration = configuration ?? defaultConfiguration,
              configuration.maximumValueUTF16Length > 0,
              configuration.accessibilityTimeoutSeconds.isFinite,
              configuration.accessibilityTimeoutSeconds > 0,
              configuration.verificationTimeoutSeconds.isFinite,
              configuration.verificationTimeoutSeconds > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let requestedDeadline = deadline ?? (now + configuration.verificationTimeoutSeconds)
        guard requestedDeadline.isFinite, requestedDeadline > now else { return nil }
        let reader = Reader(
            element: element, configuration: configuration,
            deadline: min(requestedDeadline, now + configuration.verificationTimeoutSeconds)
        )
        defer {
            AXUIElementSetMessagingTimeout(element, Float(configuration.accessibilityTimeoutSeconds))
        }
        guard reader.permitsTextRead(), reader.permitsValueSize() else { return nil }
        if let snapshot = reader.textMarkerSnapshot() { return snapshot }
        guard reader.permitsTextRead() else { return nil }
        return reader.valueSnapshot()
    }

    /// Derives selection offsets only when marker fragments describe the same complete field.
    ///
    /// Args:
    ///   value: Complete text returned for the input element's marker range.
    ///   prefixToStart: Text from the field start to the selection's first marker.
    ///   prefixToEnd: Text from the field start to the selection's other marker.
    ///   selectedText: Text returned for the selected marker range.
    ///   followingText: Text from the later selection marker to the field end.
    /// Returns:
    ///   An ordered UTF-16 selection, including backwards selections, or nil if inconsistent.
    static func inferredSelectionRange(
        value: String,
        prefixToStart: String,
        prefixToEnd: String,
        selectedText: String,
        followingText: String
    ) -> NSRange? {
        let units = Array(value.utf16)
        let firstLength = prefixToStart.utf16.count
        let secondLength = prefixToEnd.utf16.count
        let lower = min(firstLength, secondLength)
        let upper = max(firstLength, secondLength)
        guard upper <= units.count,
              prefixToStart.utf16.elementsEqual(units.prefix(firstLength)),
              prefixToEnd.utf16.elementsEqual(units.prefix(secondLength)),
              selectedText.utf16.elementsEqual(units[lower..<upper]),
              followingText.utf16.elementsEqual(units[upper...]) else { return nil }
        let range = NSRange(location: lower, length: upper - lower)
        return Range(range, in: value) == nil ? nil : range
    }

    /// Maintains one shared budget across the finite sequence of Accessibility reads.
    private final class Reader {
        let element: AXUIElement
        let configuration: TextDeliveryConfiguration
        let deadline: TimeInterval
        private var rejectedOversizedValue = false

        /// Captures the control and the caller's already bounded read budget.
        init(element: AXUIElement, configuration: TextDeliveryConfiguration, deadline: TimeInterval) {
            self.element = element
            self.configuration = configuration
            self.deadline = deadline
        }

        /// Checks control metadata before reading any text, including before a fallback.
        ///
        /// Returns:
        ///   Whether the exact control is a non-protected text input.
        func permitsTextRead() -> Bool {
            let roleResult = attribute(kAXRoleAttribute as String)
            guard roleResult.error == .success, let role = roleResult.value as? String,
                  [kAXTextFieldRole as String, kAXTextAreaRole as String,
                   kAXComboBoxRole as String, "AXSearchField"].contains(role) else { return false }
            let subroleResult = attribute(kAXSubroleAttribute as String)
            guard subroleResult.error == .success || subroleResult.error == .attributeUnsupported
                || subroleResult.error == .noValue else { return false }
            if subroleResult.error == .success, let value = subroleResult.value,
               !(value is String) { return false }
            let subrole = subroleResult.value as? String
            return ![role, subrole].compactMap { $0?.lowercased() }.contains {
                $0.contains("secure") || $0.contains("password")
            }
        }

        /// Rejects an advertised oversized field before requesting its complete text.
        ///
        /// Returns:
        ///   Whether the count is within budget or the control does not advertise a count.
        func permitsValueSize() -> Bool {
            let result = attribute(kAXNumberOfCharactersAttribute as String)
            if result.error == .attributeUnsupported || result.error == .noValue { return true }
            guard result.error == .success, let value = result.value,
                  CFGetTypeID(value) == CFNumberGetTypeID() else { return false }
            var count: Int64 = 0
            guard CFNumberGetValue(unsafeBitCast(value, to: CFNumber.self), .sInt64Type, &count),
                  count >= 0 else { return false }
            if count > Int64(configuration.maximumValueUTF16Length) {
                rejectedOversizedValue = true
                return false
            }
            return true
        }

        /// Reads coherent field, selection, prefix, and suffix fragments using native markers.
        ///
        /// Returns:
        ///   A marker-coordinate snapshot only when all fragments and a repeat value agree.
        func textMarkerSnapshot() -> Snapshot? {
            guard let fieldRange = parameter("AXTextMarkerRangeForUIElement", element),
                  let selectionRange = attribute("AXSelectedTextMarkerRange").value,
                  let fieldStart = parameter("AXStartTextMarkerForTextMarkerRange", fieldRange),
                  let fieldEnd = parameter("AXEndTextMarkerForTextMarkerRange", fieldRange),
                  let selectionStart = parameter("AXStartTextMarkerForTextMarkerRange", selectionRange),
                  let selectionEnd = parameter("AXEndTextMarkerForTextMarkerRange", selectionRange),
                  let value = markerText(fieldRange),
                  let prefixToStart = textBetween(fieldStart, selectionStart),
                  let prefixToEnd = textBetween(fieldStart, selectionEnd),
                  let selectedText = markerText(selectionRange) else { return nil }

            let laterSelectionMarker = prefixToStart.utf16.count <= prefixToEnd.utf16.count
                ? selectionEnd : selectionStart
            guard let followingText = textBetween(laterSelectionMarker, fieldEnd),
                  let selectedRange = CorrectionInputReader.inferredSelectionRange(
                    value: value, prefixToStart: prefixToStart, prefixToEnd: prefixToEnd,
                    selectedText: selectedText, followingText: followingText
                  ),
                  let repeatedFieldRange = parameter("AXTextMarkerRangeForUIElement", element),
                  let repeatedValue = markerText(repeatedFieldRange),
                  value.utf16.elementsEqual(repeatedValue.utf16), isWithinBudget else { return nil }
            return Snapshot(value: value, selectedRange: selectedRange, source: .textMarkers)
        }

        /// Reads the fallback value and accepts a selection only in that value's raw coordinates.
        ///
        /// Returns:
        ///   A raw AXValue snapshot, optionally without selection when that attribute is absent.
        func valueSnapshot() -> Snapshot? {
            guard let value = boundedString(attribute(kAXValueAttribute as String).value) else { return nil }
            let rangeResult = attribute(kAXSelectedTextRangeAttribute as String)
            var selection: NSRange?
            if rangeResult.error == .success, let raw = rangeResult.value,
               CFGetTypeID(raw) == AXValueGetTypeID() {
                let rangeValue = unsafeBitCast(raw, to: AXValue.self)
                var range = CFRange()
                if AXValueGetType(rangeValue) == .cfRange, AXValueGetValue(rangeValue, .cfRange, &range),
                   range.location >= 0, range.length >= 0, range.location <= value.utf16.count,
                   range.length <= value.utf16.count - range.location {
                    let candidate = NSRange(location: range.location, length: range.length)
                    if Range(candidate, in: value) != nil { selection = candidate }
                }
            }
            guard let repeatedValue = boundedString(attribute(kAXValueAttribute as String).value),
                  value.utf16.elementsEqual(repeatedValue.utf16), isWithinBudget else { return nil }
            return Snapshot(value: value, selectedRange: selection, source: .accessibilityValue)
        }

        /// Reports whether another read may start or a completed snapshot may be returned.
        private var isWithinBudget: Bool {
            !rejectedOversizedValue && !Task<Never, Never>.isCancelled
                && ProcessInfo.processInfo.systemUptime < deadline
        }

        /// Limits the next synchronous AX request to the remaining shared time budget.
        private func prepareRead() -> Bool {
            guard isWithinBudget else { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            AXUIElementSetMessagingTimeout(element, Float(min(configuration.accessibilityTimeoutSeconds, remaining)))
            return true
        }

        /// Reads one attribute without retrying or changing focus.
        ///
        /// Args:
        ///   name: Accessibility attribute on this exact input element.
        /// Returns:
        ///   Its status and value; failed reads never expose a partial value.
        private func attribute(_ name: String) -> (error: AXError, value: CFTypeRef?) {
            guard prepareRead() else { return (.cannotComplete, nil) }
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return (result, result == .success ? value : nil)
        }

        /// Reads one parameterized attribute under the same deadline.
        ///
        /// Args:
        ///   name: Marker operation supplied by the target app.
        ///   argument: Marker, range, marker pair, or exact input element for that operation.
        /// Returns:
        ///   A complete result on success, or nil without retrying.
        private func parameter(_ name: String, _ argument: CFTypeRef) -> CFTypeRef? {
            guard prepareRead() else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, argument, &value)
                == .success else { return nil }
            return value
        }

        /// Reads the complete text of an existing marker range, bounded by the shared size limit.
        private func markerText(_ range: CFTypeRef) -> String? {
            boundedString(parameter("AXStringForTextMarkerRange", range))
        }

        /// Gets an ordered fragment while accepting either direction of native selection.
        private func textBetween(_ first: CFTypeRef, _ second: CFTypeRef) -> String? {
            guard let range = parameter("AXTextMarkerRangeForUnorderedTextMarkers", [first, second] as CFArray)
            else { return nil }
            return markerText(range)
        }

        /// Rejects oversized returned text and prevents another full-value fallback read.
        private func boundedString(_ value: CFTypeRef?) -> String? {
            guard isWithinBudget, let text = value as? String else { return nil }
            guard text.utf16.count <= configuration.maximumValueUTF16Length else {
                rejectedOversizedValue = true
                return nil
            }
            return text
        }
    }
}
