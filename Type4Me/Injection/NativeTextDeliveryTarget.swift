import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

/// Delivers to the original focused control without retaining its contents beyond a delivery.
final class NativeTextDeliveryTarget: TextDeliveryTarget, ClipboardFreeTextDeliveryTarget {
    typealias ControlAccess = TextInputControlEligibility.Access

    enum FocusEvidence {
        case matched, unknown, changed, blocked

        /// A foreground application alone is not evidence of an editable input destination.
        var permitsSystemPaste: Bool { self == .matched }

        /// Reading or writing a cached control requires positive evidence of its current focus.
        var permitsControlAccess: Bool { self == .matched }
    }

    private enum FocusLookup {
        case element(AXUIElement)
        case unavailable
        case otherApplication
    }

    private struct DiagnosticState: Sendable {
        var reason: InputDeliveryDiagnostics.DeliveryReason?
        var role: InputDeliveryDiagnostics.ControlRole = .unknown
        var isEditable: Bool?
        var isSecure: Bool?
        var focusLookup: InputDeliveryDiagnostics.FocusLookupSnapshot?
    }

    private let application: NSRunningApplication
    private let text: String
    private let configuration: TextDeliveryConfiguration
    private let preferredWebPage: FocusedInputResolver.WebPage?
    private var focusedElement: AXUIElement?
    private var beforeValue: String?
    private var beforeRange: NSRange?
    private var expectedValue: String?
    private var blocked = false
    private var focusSnapshot: FocusedInputResolver.Snapshot?
    private let contextBinding: InputContextBinding?
    private var hasDispatched = false
    private let diagnosticState = OSAllocatedUnfairLock(initialState: DiagnosticState())
    private(set) var contextBecameInvalid = false

    /// Captures only the exact focused, non-secure text control and its insertion range.
    ///
    /// Args:
    ///   application: Application selected for this dictated output.
    ///   text: Text to insert once.
    ///   configuration: Limits on accessibility work and temporary text snapshots.
    ///   focus: The original input identity, if already resolved by the caller.
    ///   contextBinding: Context revision that must still match before the first write.
    ///   preferredWebPage: The original page when its URL selects paste.
    init(
        application: NSRunningApplication,
        text: String,
        configuration: TextDeliveryConfiguration,
        focus: FocusedInputResolver.Snapshot? = nil,
        contextBinding: InputContextBinding? = nil,
        preferredWebPage: FocusedInputResolver.WebPage? = nil
    ) {
        self.application = application
        self.text = text
        self.configuration = configuration
        self.contextBinding = contextBinding
        self.preferredWebPage = preferredWebPage
        defer { logTargetDiagnostics() }
        focusSnapshot = contextBinding?.focus ?? focus ?? FocusedInputResolver.resolve(configuration: configuration)
        diagnosticState.withLock { $0.focusLookup = focusSnapshot?.lookupDiagnostics }
        guard AXIsProcessTrusted() else {
            blocked = true
            noteFailure(.missingAX)
            return
        }
        guard focusSnapshot != nil else {
            blocked = true
            noteFailure(.noFocus)
            return
        }
        guard focusSnapshot?.application.processIdentifier == application.processIdentifier,
              ownsKeyboardFocus() else {
            blocked = true
            noteFailure(.targetChanged)
            return
        }
        switch currentFocus() {
        case .otherApplication:
            blocked = true
            noteFailure(.targetChanged)
        case .unavailable:
            blocked = true
            noteFailure(.noFocus)
        case .element(let element):
            focusedElement = element
            let access = controlAccess(of: element)
            guard access != .blocked else {
                blocked = true
                return
            }
            guard access == .verifiableText, let value = boundedValue(of: element),
                  let range = selectedRange(of: element),
                  range.location <= value.utf16.count,
                  range.length <= value.utf16.count - range.location,
                  text.utf16.count <= configuration.maximumValueUTF16Length,
                  value.utf16.count - range.length <= configuration.maximumValueUTF16Length - text.utf16.count
            else { return }
            beforeValue = value
            beforeRange = range
            expectedValue = (value as NSString).replacingCharacters(in: range, with: text)
        }
    }

    /// Returns whether the original application and, when available, control still own focus.
    func isCurrent() -> Bool {
        guard focusEvidence().permitsSystemPaste else { return false }
        guard hasDispatched || preferredWebPage?.isCurrent(configuration: configuration) != false else {
            blocked = true
            noteFailure(.targetChanged)
            return false
        }
        return true
    }

    /// Distinguishes absent focus metadata from evidence that the user selected another destination.
    private func focusEvidence() -> FocusEvidence {
        guard !blocked else { return .blocked }
        guard ownsKeyboardFocus() else {
            noteFailure(.targetChanged)
            return .changed
        }
        switch currentFocus() {
        case .otherApplication:
            noteFailure(.targetChanged)
            return .changed
        case .unavailable:
            noteFailure(AXIsProcessTrusted() ? .noFocus : .missingAX)
            return ownsKeyboardFocus() ? .unknown : .changed
        case .element(let current):
            guard controlAccess(of: current) != .blocked else { return .blocked }
            guard ownsKeyboardFocus() else {
                noteFailure(.targetChanged)
                return .changed
            }
            guard let focusedElement else {
                noteFailure(.noFocus)
                return .unknown
            }
            guard CFEqual(focusedElement, current) else {
                noteFailure(.targetChanged)
                return .changed
            }
            return .matched
        }
    }

    /// Compares the exact resulting field value, never a substring or another input control.
    func observation() -> TextDeliveryObservation {
        let evidence = focusEvidence()
        guard evidence.permitsSystemPaste else { return .targetChanged }
        guard evidence.permitsControlAccess else { return .unavailable }
        guard let element = focusedElement, let beforeValue, let beforeRange, let expectedValue,
              let value = boundedValue(of: element)
        else { return .unavailable }
        let range = selectedRange(of: element)
        let afterRead = focusEvidence()
        guard afterRead.permitsSystemPaste else { return .targetChanged }
        guard afterRead.permitsControlAccess else { return .unavailable }
        return Self.compareReceipt(
            beforeValue: beforeValue, beforeRange: beforeRange, expectedValue: expectedValue,
            insertedUTF16Length: text.utf16.count, currentValue: value, currentRange: range
        )
    }

    /// Compares a receipt without considering equal pre-existing text proof of delivery.
    ///
    /// Args:
    ///   beforeValue: Original complete text value.
    ///   beforeRange: Original UTF-16 selection.
    ///   expectedValue: Expected complete value after replacing that selection.
    ///   insertedUTF16Length: Length of the inserted text in UTF-16 code units.
    ///   currentValue: Complete value read from the same focused control.
    ///   currentRange: Its current selection, if available.
    /// Returns:
    ///   Whether delivery is confirmed, unchanged, changed otherwise, or unverifiable.
    static func compareReceipt(
        beforeValue: String, beforeRange: NSRange, expectedValue: String,
        insertedUTF16Length: Int, currentValue: String, currentRange: NSRange?
    ) -> TextDeliveryObservation {
        if currentValue == expectedValue {
            if beforeValue != expectedValue { return .inserted }
            guard let range = currentRange, beforeRange.location >= 0, insertedUTF16Length >= 0 else { return .unavailable }
            let (caret, overflow) = beforeRange.location.addingReportingOverflow(insertedUTF16Length)
            guard !overflow else { return .unavailable }
            let expectedCaret = NSRange(location: caret, length: 0)
            if range == expectedCaret && range != beforeRange { return .inserted }
            return range == beforeRange ? .unchanged : .selectionChanged
        }
        guard currentValue == beforeValue else { return .changed }
        guard let range = currentRange else { return .unavailable }
        return range == beforeRange ? .unchanged : .selectionChanged
    }

    /// Invokes an enabled native Paste command without depending on its keyboard shortcut.
    ///
    /// Args:
    ///   shouldDispatch: Final clipboard ownership check immediately before the action.
    func pasteUsingMenu(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        guard isCurrent(), AXIsProcessTrusted() else {
            if !AXIsProcessTrusted() { noteFailure(.missingAX) }
            return .unavailable
        }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        setTimeout(on: appElement)
        let deadline = ProcessInfo.processInfo.systemUptime + configuration.maximumMenuSearchSeconds
        guard let menuBar = elementAttribute(kAXMenuBarAttribute as CFString, from: appElement),
              let paste = findPaste(in: menuBar, deadline: deadline),
              isCurrent(), ProcessInfo.processInfo.systemUptime < deadline,
              contextPermitsFirstDispatch(), shouldDispatch()
        else {
            noteFailure(.notDispatched)
            return .unavailable
        }
        let result = AXUIElementPerformAction(paste, kAXPressAction as CFString)
        // A timeout or other ambiguous result may already have inserted text. Do not retry.
        let attempt: TextDeliveryAttempt = result == .actionUnsupported ? .unavailable : .dispatched
        if result != .success && result != .actionUnsupported { noteFailure(.uncertainDispatch) }
        hasDispatched = attempt.mayHaveDispatched
        return attempt
    }

    /// Replaces the original selection only when its field, value and range remain unchanged.
    ///
    /// Args:
    ///   shouldDispatch: Final clipboard ownership check immediately before the write.
    func insertDirectly(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        guard focusEvidence().permitsControlAccess, let element = focusedElement, let beforeValue, let beforeRange,
              boundedValue(of: element) == beforeValue,
              selectedRange(of: element) == beforeRange
        else { return .unavailable }
        var settable = DarwinBoolean(false)
        let capabilityResult = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        DebugFileLogger.log("injection: directAX capability result=\(capabilityResult.rawValue) selectedTextSettable=\(settable.boolValue)")
        guard capabilityResult == .success,
              settable.boolValue, boundedValue(of: element) == beforeValue,
              selectedRange(of: element) == beforeRange, focusEvidence().permitsControlAccess,
              contextPermitsFirstDispatch(), shouldDispatch()
        else { return .unavailable }
        let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        let attempt = Self.classifyAXWrite(result)
        hasDispatched = attempt.mayHaveDispatched
        DebugFileLogger.log("injection: directAX write result=\(result.rawValue) dispatch=\(attempt)")
        return attempt
    }

    /// Distinguishes explicit AX rejection from a write whose effects are unknown.
    ///
    /// Args:
    ///   error: Result returned by the selected-text setter.
    /// Returns:
    ///   A successful call, a definitive rejection, or an ambiguous call that must not be retried.
    static func classifyAXWrite(_ error: AXError) -> TextDeliveryAttempt {
        switch error {
        case .success: return .dispatched
        case .attributeUnsupported, .actionUnsupported, .parameterizedAttributeUnsupported,
             .illegalArgument, .invalidUIElement, .apiDisabled, .notImplemented:
            return .rejected
        default:
            // In particular, cannotComplete can be a timed-out write that arrives later.
            return .uncertain
        }
    }

    /// Sends Unicode text events without a Paste command or clipboard access.
    ///
    /// Args:
    ///   shouldDispatch: Final unchanged-input check before the first event.
    /// Returns:
    ///   Whether all events were sent, delivery stopped partway, or nothing was sent.
    func insertUsingUnicode(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        guard !text.isEmpty, Self.permitsUnicodeEvents(text), text.utf16.count <= configuration.maximumValueUTF16Length else {
            noteFailure(.unsupported)
            return .unavailable
        }
        guard CGPreflightPostEventAccess() else {
            noteFailure(.postEventNotReady)
            return .unavailable
        }
        guard isCurrent(), contextPermitsFirstDispatch() else { return .unavailable }
        guard shouldDispatch() else {
            noteFailure(.contextChanged)
            return .unavailable
        }
        var sentChunks = 0
        let chunks = Self.unicodeChunks(text, maximumUTF16Length: configuration.unicodeChunkUTF16Length)
        var stopReason = "complete"
        defer {
            DebugFileLogger.log("injection: unicode chunks=\(sentChunks)/\(chunks.count) stop=\(stopReason)")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + configuration.maximumUnicodeDeliverySeconds
        for chunk in chunks {
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            else {
                stopReason = "deadlineOrEventUnavailable"
                noteFailure(sentChunks > 0 ? .partiallyDispatched : .notDispatched)
                return sentChunks > 0 ? .partiallyDispatched : .unavailable
            }
            for event in [down, up] {
                event.flags = []
                chunk.withUnsafeBufferPointer { buffer in
                    event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!)
                }
                TextInjectionEngine.markAsSyntheticInput(event)
            }
            guard ownsKeyboardFocus(), sentChunks > 0 || shouldDispatch() else {
                stopReason = "focusOrPreflightChanged"
                noteFailure(sentChunks > 0 ? .partiallyDispatched : .targetChanged)
                return sentChunks > 0 ? .partiallyDispatched : .unavailable
            }
            // Pin queued events to the original process so a later application switch cannot receive them.
            hasDispatched = true
            down.postToPid(application.processIdentifier)
            up.postToPid(application.processIdentifier)
            sentChunks += 1
            if sentChunks < chunks.count {
                Thread.sleep(forTimeInterval: configuration.unicodeChunkIntervalSeconds)
            }
        }
        return sentChunks > 0 ? .dispatched : .unavailable
    }

    /// Records only target capabilities and identifiers, never input values or selected text.
    private func logTargetDiagnostics() {
        let role = focusedElement.flatMap { attribute(kAXRoleAttribute as CFString, from: $0) as? String }
        let proof = focusSnapshot.map { String(describing: $0.proof) } ?? "none"
        DebugFileLogger.log(
            "injection: target bundle=\(application.bundleIdentifier ?? "unknown") pid=\(application.processIdentifier) "
                + "proof=\(proof) role=\(role ?? "unavailable") blocked=\(blocked) "
                + "receiptValueCaptured=\(beforeValue != nil) receiptRangeCaptured=\(beforeRange != nil) "
                + "unicodeAllowed=\(Self.permitsUnicodeEvents(text))"
        )
    }

    /// Keeps Return, Tab and other control characters out of synthetic keyboard events.
    ///
    /// Args:
    ///   text: Proposed event payload.
    /// Returns:
    ///   False for control text, which must use selected-text insertion or remain in history.
    static func permitsUnicodeEvents(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// Splits UTF-16 into bounded event payloads without breaking a surrogate pair.
    ///
    /// Args:
    ///   text: Complete text, including line breaks and non-BMP characters.
    ///   maximumUTF16Length: Event payload bound, at least two UTF-16 units.
    /// Returns:
    ///   Ordered payloads which concatenate to the original UTF-16 sequence.
    static func unicodeChunks(_ text: String, maximumUTF16Length: Int) -> [[UInt16]] {
        let limit = max(2, maximumUTF16Length)
        var chunks: [[UInt16]] = []
        var chunk: [UInt16] = []
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if chunk.count + units.count > limit {
                chunks.append(chunk)
                chunk = []
            }
            chunk.append(contentsOf: units)
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    /// Posts one Command-V pair through the system event stream used by the original working injector.
    ///
    /// Args:
    ///   shouldDispatch: Final clipboard ownership check before posting either key event.
    func pasteUsingShortcut(shouldDispatch: () -> Bool) -> Bool {
        Self.dispatchShortcutIfReady(
            canPostEvents: {
                let ready = CGPreflightPostEventAccess()
                if !ready { noteFailure(.postEventNotReady) }
                return ready
            },
            dispatch: {
                guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                      let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
                      isCurrent() else {
                    noteFailure(.notDispatched)
                    return false
                }
                keyDown.flags = .maskCommand
                keyUp.flags = .maskCommand
                TextInjectionEngine.markAsSyntheticInput(keyDown)
                TextInjectionEngine.markAsSyntheticInput(keyUp)
                guard ownsKeyboardFocus(), contextPermitsFirstDispatch(), shouldDispatch() else {
                    noteFailure(.targetChanged)
                    return false
                }
                hasDispatched = true
                keyDown.post(tap: .cghidEventTap)
                keyUp.post(tap: .cghidEventTap)
                return true
            }
        )
    }

    /// Checks read-only kernel readiness before preparing or posting shortcut events.
    ///
    /// Args:
    ///   canPostEvents: Read-only readiness probe, replaceable by an isolated test.
    ///   dispatch: Existing focused-target event route, called at most once.
    ///
    /// Returns:
    ///   Whether the route dispatched a complete shortcut after a successful preflight.
    static func dispatchShortcutIfReady(canPostEvents: () -> Bool, dispatch: () -> Bool) -> Bool {
        guard canPostEvents() else { return false }
        return dispatch()
    }

    /// Checks the generation-time revision only before any action may have written text.
    ///
    /// Returns:
    ///   True for ordinary delivery or an unchanged context; receipts use the new value.
    private func contextPermitsFirstDispatch() -> Bool {
        guard !hasDispatched, let contextBinding else { return true }
        guard contextBinding.isCurrent() else {
            // No action was sent. Stop all remaining routes instead of retrying
            // the same stale result through another injection mechanism.
            contextBecameInvalid = true
            blocked = true
            noteFailure(.contextChanged)
            return false
        }
        return true
    }

    /// Revalidates the keyboard owner, including a proven non-activating input panel.
    private func ownsKeyboardFocus() -> Bool {
        guard let focusSnapshot, !application.isTerminated else { return false }
        return FocusedInputResolver.isCurrent(focusSnapshot, configuration: configuration)
    }

    /// Uses the same bounded exact-focus recovery as automatic listening, then rechecks ownership.
    private func currentFocus() -> FocusLookup {
        guard AXIsProcessTrusted() else { return .unavailable }
        guard let current = FocusedInputResolver.resolve(configuration: configuration) else { return .otherApplication }
        diagnosticState.withLock { $0.focusLookup = current.lookupDiagnostics }
        guard current.application.processIdentifier == application.processIdentifier else { return .otherApplication }
        if let element = current.element {
            setTimeout(on: element)
            return .element(element)
        }
        return .unavailable
    }

    /// Classifies metadata before reading values, requiring editing evidence for opaque controls.
    private func controlAccess(of element: AXUIElement) -> ControlAccess {
        let role = attribute(kAXRoleAttribute as CFString, from: element) as? String
        var subroleValue: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
        let subrole = subroleValue as? String
        let isEnabled = attribute(kAXEnabledAttribute as CFString, from: element) as? Bool
        let isEditable = attribute("AXEditable" as CFString, from: element) as? Bool
        let access = Self.controlAccess(
            role: role, subrole: subrole, isEnabled: isEnabled, isEditable: isEditable,
            metadataReadable: role != nil && (
                (result == .success && subroleValue is String) || result == .attributeUnsupported || result == .noValue
            ),
            allowsOpaqueWebArea: preferredWebPage?.isSameElement(as: element) == true && !IsSecureEventInputEnabled()
        )
        let isSecure = [role, subrole].compactMap { $0 }.contains {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }
        diagnosticState.withLock {
            $0.role = .init(whitelisting: role)
            $0.isEditable = isEditable ?? (access == .verifiableText ? true : nil)
            $0.isSecure = result == .success || result == .attributeUnsupported || result == .noValue ? isSecure : nil
        }
        if access == .blocked { noteFailure(isSecure ? .secureInput : .unsupported) }
        return access
    }

    /// Retains the specific failure without retaining any editor text.
    ///
    /// Args:
    ///   reason: Fixed category observed before or during dispatch.
    private func noteFailure(_ reason: InputDeliveryDiagnostics.DeliveryReason) {
        diagnosticState.withLock { state in
            if reason == .partiallyDispatched || reason == .uncertainDispatch {
                state.reason = reason
            } else if state.reason == nil {
                state.reason = reason
            }
        }
    }

    /// Publishes only cached, allowlisted metadata after the delivery decision.
    ///
    /// Args:
    ///   result: Coordinator result, including a manual-paste recovery if needed.
    func recordDeliveryDiagnostics(for result: TextDeliveryResult) {
        let metadata = diagnosticState.withLock { $0 }
        if let focusSnapshot {
            InputDeliveryDiagnostics.shared.recordExternalFocus(
                bundleIdentifier: application.bundleIdentifier, proof: .init(focusSnapshot.proof),
                role: metadata.role, isEditable: metadata.isEditable, isSecure: metadata.isSecure
            )
        }
        InputDeliveryDiagnostics.shared.recordDelivery(
            reason: Self.diagnosticReason(for: result, failureReason: metadata.reason),
            focusLookup: metadata.focusLookup
        )
    }

    /// Keeps partial and uncertain sends visible after their result was copied for recovery.
    ///
    /// Args:
    ///   result: Final coordinator result.
    ///   failureReason: Specific category retained by the attempted route.
    ///
    /// Returns:
    ///   A fixed, content-free explanation for the diagnostic UI.
    static func diagnosticReason(
        for result: TextDeliveryResult, failureReason: InputDeliveryDiagnostics.DeliveryReason?
    ) -> InputDeliveryDiagnostics.DeliveryReason {
        switch result {
        case .inserted, .inputDispatched:
            return failureReason == .uncertainDispatch ? .uncertainDispatch : .success
        case .pasteAttempted:
            return failureReason == .uncertainDispatch ? .uncertainDispatch : .success
        case .inputPartiallyDispatched: return .partiallyDispatched
        case .inputAttempted: return .uncertainDispatch
        case .clipboardChanged: return .clipboardChanged
        case .clipboardBackupUnavailable: return .clipboardBackupUnavailable
        case .clipboardWriteFailed: return .clipboardWriteFailed
        case .inputTargetChanged: return failureReason ?? .targetChanged
        case .inputChanged: return failureReason ?? .contextChanged
        case .inputUnchanged, .inputRejected, .notDelivered, .clipboardOnly:
            return failureReason ?? .notDispatched
        }
    }

    /// Classifies the focused control from its metadata and any verified web page.
    ///
    /// Args:
    ///   role: Accessibility role, if exposed.
    ///   subrole: Accessibility subrole, checked for secure fields before allowing value reads.
    ///   isEnabled: Explicit enabled state; missing metadata does not establish a prohibition.
    ///   isEditable: False blocks all controls; true is required for a custom input role.
    ///   metadataReadable: Whether role and security metadata could be read reliably.
    ///   allowsOpaqueWebArea: Whether the exact focused web area is a preferred paste destination.
    /// Returns:
    ///   Blocked, an opaque editor, or eligible for temporary text verification.
    static func controlAccess(
        role: String?, subrole: String?, isEnabled: Bool?, isEditable: Bool?,
        metadataReadable: Bool = true, allowsOpaqueWebArea: Bool = false
    ) -> ControlAccess {
        if allowsOpaqueWebArea, role == "AXWebArea", metadataReadable,
           isEnabled != false, isEditable == nil, !TextInputControlEligibility.isProtectedRole(subrole) {
            return .opaque
        }
        return TextInputControlEligibility.classify(
            role: role, subrole: subrole, isEnabled: isEnabled, isEditable: isEditable,
            metadataReadable: metadataReadable
        )
    }

    /// Reads a short-lived value only after the control passes the secure-field check.
    private func boundedValue(of element: AXUIElement) -> String? {
        guard controlAccess(of: element) == .verifiableText,
              let value = attribute(kAXValueAttribute as CFString, from: element) as? String,
              value.utf16.count <= configuration.maximumValueUTF16Length
        else { return nil }
        return value
    }

    /// Reads and validates the accessibility selection's UTF-16 range.
    private func selectedRange(of element: AXUIElement) -> NSRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute as CFString, from: element),
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// Searches only existing menu nodes within the configured count, depth and time limits.
    private func findPaste(in menuBar: AXUIElement, deadline: TimeInterval) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(menuBar, 0)]
        var index = 0
        while index < queue.count, index < configuration.maximumMenuNodes,
              ProcessInfo.processInfo.systemUptime < deadline {
            let (element, depth) = queue[index]
            index += 1
            setTimeout(on: element)
            if isPasteMenuItem(element), ProcessInfo.processInfo.systemUptime < deadline { return element }
            guard depth < configuration.maximumMenuDepth,
                  ProcessInfo.processInfo.systemUptime < deadline else { continue }
            let remaining = configuration.maximumMenuNodes - queue.count
            guard remaining > 0 else { continue }
            var children: CFArray?
            if AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, remaining, &children) == .success,
               let elements = children as? [AXUIElement] {
                queue.append(contentsOf: elements.map { ($0, depth + 1) })
            }
        }
        return nil
    }

    /// Matches only enabled standard Paste, excluding variants such as Paste and Match Style.
    private func isPasteMenuItem(_ element: AXUIElement) -> Bool {
        let role = attribute(kAXRoleAttribute as CFString, from: element) as? String
        guard role == kAXMenuItemRole as String,
              let enabled = attribute(kAXEnabledAttribute as CFString, from: element) as? Bool, enabled
        else { return false }
        return Self.isStandardPasteMenuItem(
            role: role, isEnabled: enabled,
            title: attribute(kAXTitleAttribute as CFString, from: element) as? String
        )
    }

    /// Recognizes a Paste command by its exact standard title, never by a remappable shortcut.
    ///
    /// Args:
    ///   role: Accessibility role of the candidate menu node.
    ///   isEnabled: Whether the command is currently enabled.
    ///   title: Exact native menu title in a supported application language.
    /// Returns:
    ///   True only for an enabled standard Paste command, including one without a shortcut.
    static func isStandardPasteMenuItem(role: String?, isEnabled: Bool?, title: String?) -> Bool {
        guard role == kAXMenuItemRole as String, isEnabled == true, let title else { return false }
        return ["Paste", "粘贴", "貼上"].contains(title)
    }

    /// Copies one accessibility attribute without logging its value.
    private func attribute(_ name: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    /// Checks an attribute's type before treating it as an accessibility element.
    private func elementAttribute(_ name: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, from: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let result = unsafeDowncast(value, to: AXUIElement.self)
        setTimeout(on: result)
        return result
    }

    /// Bounds each cross-process accessibility request independently.
    private func setTimeout(on element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, Float(configuration.accessibilityTimeoutSeconds))
    }
}
