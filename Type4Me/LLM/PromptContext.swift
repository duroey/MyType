import AppKit
import ApplicationServices
import os
import Type4MeIntelliSenseCore

/// Captures context variables available for LLM prompt template expansion.
/// Captured at recording start so `{selected}` reflects the user's selection
/// before any text injection occurs.
struct PromptContext: Sendable {
    struct CaptureRequirements: OptionSet, Sendable {
        let rawValue: UInt8

        static let selected = CaptureRequirements(rawValue: 1 << 0)
        static let clipboard = CaptureRequirements(rawValue: 1 << 1)

        var logDescription: String {
            var names: [String] = []
            if contains(.selected) { names.append("selected") }
            if contains(.clipboard) { names.append("clipboard") }
            return names.isEmpty ? "none" : names.joined(separator: ",")
        }
    }

    let selectedText: String
    let clipboardText: String

    static let empty = PromptContext(selectedText: "", clipboardText: "")

    /// Return only the context fields referenced by a prompt. Some modes use
    /// selection outside their prompt template and can request it explicitly.
    static func captureRequirements(
        for prompt: String,
        requiresSelection: Bool = false
    ) -> CaptureRequirements {
        var requirements: CaptureRequirements = []
        if requiresSelection || prompt.contains("{selected}") {
            requirements.insert(.selected)
        }
        if prompt.contains("{clipboard}") {
            requirements.insert(.clipboard)
        }
        return requirements
    }

    /// Captures explicit Selection Ask data from one verified input owner.
    ///
    /// Args:
    ///   requirements: Fields explicitly requested by the active Selection Ask mode.
    ///   settings: Session privacy policy; nil loads it asynchronously from the store.
    ///   expectedTarget: Input identity captured by the session, if already available.
    /// Returns:
    ///   Bounded, non-sensitive fields, or empty context when focus or safety is unknown.
    static func capture(
        requirements: CaptureRequirements = [.selected, .clipboard],
        settings: IntelliSenseSettings? = nil,
        expectedTarget: FocusedInputResolver.Snapshot? = nil
    ) async -> PromptContext {
        guard !requirements.isEmpty, !Task.isCancelled, AXIsProcessTrusted(),
              let configuration = try? ContextCaptureConfiguration.bundled() else { return .empty }
        let resolvedSettings: IntelliSenseSettings
        if let settings {
            resolvedSettings = settings
        } else {
            resolvedSettings = await IntelliSenseSettingsStore.shared.load()
        }
        let foregroundPID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        let request = CaptureRequest(
            requirements: requirements, settings: resolvedSettings,
            expectedTarget: expectedTarget, foregroundPID: foregroundPID
        )
        let result = await ContextCaptureExecutor.run(configuration: configuration) { budget in
            readCaptureProbe(request: request, budget: budget)
        }
        guard case .value(let optionalProbe) = result, let probe = optionalProbe,
              !probe.budget.expired, !Task.isCancelled else { return .empty }

        // Read the user-requested clipboard before any temporary copy replaces it.
        let clipboard = requirements.contains(.clipboard)
            ? await readClipboard(probe: probe)
            : ""
        var selected = probe.selectedText ?? ""
        if requirements.contains(.selected), shouldUseTemporaryCopy(
            axSelectedText: probe.selectedText, selectionRange: probe.selectionRange,
            selectionUnavailable: probe.selectionUnavailable,
            targetIsCurrent: true, budgetExpired: probe.budget.expired
        ) {
            selected = await readSelectedTextByTemporaryCopy(probe: probe)
        }
        guard await revalidate(probe), !Task.isCancelled else { return .empty }
        return PromptContext(
            selectedText: filteredText(selected, maximumUTF16Length: configuration.maximumPromptSelectionUTF16Length),
            clipboardText: filteredText(clipboard, maximumUTF16Length: configuration.maximumPromptClipboardUTF16Length)
        )
    }

    func merging(_ other: PromptContext) -> PromptContext {
        PromptContext(
            selectedText: other.selectedText.isEmpty ? selectedText : other.selectedText,
            clipboardText: other.clipboardText.isEmpty ? clipboardText : other.clipboardText
        )
    }

    /// Requires positive selection evidence before a temporary copy can be considered.
    ///
    /// Args:
    ///   axSelectedText: Successful AX text, including an empty successful selection.
    ///   selectionRange: Exact range captured from the original control.
    ///   selectionUnavailable: True only for unsupported or absent selection text.
    ///   targetIsCurrent: Whether the original control still owns input.
    ///   budgetExpired: Whether the original capture deadline has elapsed.
    /// Returns:
    ///   False for timeouts, unknown selections, focus changes, and empty selections.
    internal static func shouldUseTemporaryCopy(
        axSelectedText: String?, selectionRange: NSRange?, selectionUnavailable: Bool,
        targetIsCurrent: Bool, budgetExpired: Bool
    ) -> Bool {
        guard axSelectedText == nil, selectionUnavailable, targetIsCurrent, !budgetExpired,
              let selectionRange else { return false }
        return selectionRange.location >= 0 && selectionRange.length > 0
            && !selectionRange.location.addingReportingOverflow(selectionRange.length).overflow
    }

    /// Distinguishes unsupported selection APIs from an interrupted or timed-out AX connection.
    ///
    /// Args:
    ///   status: Result of either direct selection-text or parameterized range access.
    /// Returns:
    ///   True only when an API is explicitly unsupported or has no value.
    internal static func isUnsupportedSelectionRead(_ status: AXError) -> Bool {
        status == .attributeUnsupported || status == .parameterizedAttributeUnsupported || status == .noValue
    }

    enum CaptureAccess: Equatable { case allowed, blacklisted, sensitive, unavailable }

    /// Applies the same application exclusions and secure-control boundary to both fields.
    ///
    /// Args:
    ///   bundleIdentifier: Verified owner of the focused control.
    ///   role: Readable accessibility role.
    ///   subrole: Readable or explicitly absent subrole.
    ///   metadataReadable: Whether AX returned metadata rather than a connection failure.
    ///   settings: Session exclusion policy; an unreadable policy denies external reads.
    /// Returns:
    ///   A distinct reason for denial, or permission for explicit Selection Ask capture.
    internal static func captureAccess(
        bundleIdentifier: String?, role: String?, subrole: String?,
        metadataReadable: Bool, settings: IntelliSenseSettings
    ) -> CaptureAccess {
        guard settings.privacyPolicyAvailable else { return .unavailable }
        if settings.isBlacklisted(bundleIdentifier: bundleIdentifier) { return .blacklisted }
        if IntelliSenseContextCapturer.isProtectedControl(role: role ?? "", subrole: subrole ?? "") {
            return .sensitive
        }
        let publicTextRoles: Set<String> = [
            "axtextarea", "axtextfield", "axcombobox", "axsearchfield", "axwebarea", "axstatictext",
        ]
        guard let bundleIdentifier, !bundleIdentifier.isEmpty,
              metadataReadable, let role, publicTextRoles.contains(role.lowercased()) else { return .unavailable }
        return .allowed
    }

    /// Rejects oversized or credential-like text without exporting a truncated secret.
    ///
    /// Args:
    ///   text: One explicitly requested external field.
    ///   maximumUTF16Length: Field-specific maximum allowed size.
    /// Returns:
    ///   The original field, or an empty string when it exceeds the shared privacy boundary.
    internal static func filteredText(_ text: String, maximumUTF16Length: Int) -> String {
        guard text.utf16.count <= maximumUTF16Length,
              !IntelliSenseSensitiveTextScanner.containsSensitiveContent(text) else { return "" }
        return text
    }

    /// Restores only a single copy generation that still belongs to the verified selection.
    ///
    /// Args:
    ///   previousChangeCount: Clipboard generation before dispatching Copy.
    ///   copiedChangeCount: First generation observed after dispatch.
    ///   currentChangeCount: Generation immediately before restoration.
    ///   selectionStillMatches: Whether the exact original control and range still match.
    /// Returns:
    ///   False when another clipboard writer or a focus change makes ownership ambiguous.
    internal static func shouldRestoreTemporaryCopy(
        previousChangeCount: Int, copiedChangeCount: Int, currentChangeCount: Int,
        selectionStillMatches: Bool
    ) -> Bool {
        let next = previousChangeCount.addingReportingOverflow(1)
        return !next.overflow && next.partialValue == copiedChangeCount
            && currentChangeCount == copiedChangeCount && selectionStillMatches
    }

    /// Expand context variables (`{selected}`, `{clipboard}`, `{tools_json}`) in
    /// a prompt string. Uses single-pass replacement to prevent user content
    /// containing `{clipboard}` or `{text}` from being expanded as variables.
    func expandContextVariables(_ prompt: String) -> String {
        var result = ""
        var remaining = prompt[...]

        while let openRange = remaining.range(of: "{") {
            result += remaining[remaining.startIndex..<openRange.lowerBound]
            remaining = remaining[openRange.lowerBound...]

            if remaining.hasPrefix("{selected}") {
                result += selectedText
                remaining = remaining[remaining.index(remaining.startIndex, offsetBy: 10)...]
            } else if remaining.hasPrefix("{clipboard}") {
                result += clipboardText
                remaining = remaining[remaining.index(remaining.startIndex, offsetBy: 11)...]
            } else if remaining.hasPrefix("{tools_json}") {
                result += ActionRegistry.toolsJSON()
                remaining = remaining[remaining.index(remaining.startIndex, offsetBy: 12)...]
            } else {
                result += "{"
                remaining = remaining[remaining.index(after: remaining.startIndex)...]
            }
        }
        result += remaining
        return result
    }

    /// Expand only app-controlled prompt variables that are safe to keep in a
    /// system message. User-controlled selection and clipboard values remain
    /// as placeholders so the LLM layer can place them in user/data blocks.
    func expandTrustedContextVariables(_ prompt: String) -> String {
        prompt.replacingOccurrences(of: "{tools_json}", with: ActionRegistry.toolsJSON())
    }

    // MARK: - Private

    /// AX objects stay inside bounded workers; the immutable snapshot is only passed between phases.
    private struct CaptureRequest: @unchecked Sendable {
        let requirements: CaptureRequirements
        let settings: IntelliSenseSettings
        let expectedTarget: FocusedInputResolver.Snapshot?
        let foregroundPID: pid_t?
    }

    private struct CaptureProbe: @unchecked Sendable {
        let request: CaptureRequest
        let target: FocusedInputResolver.Snapshot
        let selectionRange: NSRange?
        let selectedText: String?
        let selectionUnavailable: Bool
        let selectedTextCameFromRange: Bool
        let budget: ContextCaptureBudget
    }

    private static let temporaryCopyInProgress = OSAllocatedUnfairLock(initialState: false)

    /// Resolves one original control and reads only fields allowed by its metadata and settings.
    ///
    /// Args:
    ///   request: Explicit fields, session policy, and optional original focus snapshot.
    ///   budget: Shared deadline, per-call timeout, and globally bounded reader admission.
    /// Returns:
    ///   An immutable probe, or nil without reading clipboard data when access is uncertain.
    private static func readCaptureProbe(
        request: CaptureRequest, budget: ContextCaptureBudget
    ) -> CaptureProbe? {
        guard !budget.expired,
              let target = request.expectedTarget ?? FocusedInputResolver.resolve(configuration: budget.focusConfiguration),
              let element = target.element,
              access(for: target, settings: request.settings, budget: budget) == .allowed,
              FocusedInputResolver.isCurrent(target, configuration: budget.focusConfiguration),
              !budget.expired else { return nil }

        let range = budget.reader.selectedRange(from: element).map {
            NSRange(location: $0.location, length: $0.length)
        }
        var selectedText: String?
        var selectionUnavailable = false
        var selectedTextCameFromRange = false
        if request.requirements.contains(.selected) {
            if let range, range.length > budget.configuration.maximumPromptSelectionUTF16Length { return nil }
            let selected = budget.reader.readAttribute(kAXSelectedTextAttribute, from: element)
            if selected.status == .success, let value = selected.value as? String {
                guard value.utf16.count <= budget.configuration.maximumPromptSelectionUTF16Length else { return nil }
                selectedText = value
            } else if isUnsupportedSelectionRead(selected.status) {
                selectionUnavailable = true
                if let range {
                    let ranged = budget.reader.readStringForRange(
                        CFRange(location: range.location, length: range.length), from: element
                    )
                    if ranged.status == .success, let value = ranged.value as? String {
                        guard value.utf16.count <= budget.configuration.maximumPromptSelectionUTF16Length else { return nil }
                        selectedText = value
                        selectedTextCameFromRange = true
                    } else if !isUnsupportedSelectionRead(ranged.status) {
                        return nil
                    }
                }
            } else {
                // A connection failure or timeout is not evidence that copying is safe.
                return nil
            }
        }
        let probe = CaptureProbe(
            request: request, target: target, selectionRange: range,
            selectedText: selectedText, selectionUnavailable: selectionUnavailable,
            selectedTextCameFromRange: selectedTextCameFromRange, budget: budget
        )
        return selectionMatches(probe) ? probe : nil
    }

    /// Reads control classification without treating missing metadata as a public field.
    ///
    /// Args:
    ///   target: Exact input owner, including floating-panel proof when applicable.
    ///   settings: Application exclusion policy captured for this session.
    ///   budget: Existing common deadline; this check cannot extend the capture.
    /// Returns:
    ///   A denial reason or permission to inspect the explicitly requested fields.
    private static func access(
        for target: FocusedInputResolver.Snapshot,
        settings: IntelliSenseSettings, budget: ContextCaptureBudget
    ) -> CaptureAccess {
        if settings.isBlacklisted(bundleIdentifier: target.application.bundleIdentifier) { return .blacklisted }
        guard !budget.expired, let element = target.element else { return .unavailable }
        let role = budget.reader.readAttribute(kAXRoleAttribute, from: element)
        let subrole = budget.reader.readAttribute(kAXSubroleAttribute, from: element)
        let metadataReadable = role.status == .success && role.value is String
            && ((subrole.status == .success && subrole.value is String)
                || subrole.status == .attributeUnsupported || subrole.status == .noValue)
        return captureAccess(
            bundleIdentifier: target.application.bundleIdentifier,
            role: role.value as? String, subrole: subrole.value as? String,
            metadataReadable: metadataReadable && !budget.expired, settings: settings
        )
    }

    /// Rechecks control identity, privacy metadata, and the original selection revision.
    ///
    /// Args:
    ///   probe: Proof captured before any clipboard access or Copy event.
    /// Returns:
    ///   True only while the original focus and observable selection still match.
    private static func selectionMatches(_ probe: CaptureProbe) -> Bool {
        let budget = probe.budget
        guard !budget.expired, let element = probe.target.element,
              access(for: probe.target, settings: probe.request.settings, budget: budget) == .allowed,
              FocusedInputResolver.isCurrent(probe.target, configuration: budget.focusConfiguration),
              !budget.expired else { return false }
        if let expected = probe.selectionRange {
            guard let range = budget.reader.selectedRange(from: element),
                  range.location == expected.location, range.length == expected.length else { return false }
        }
        if let expected = probe.selectedText {
            if probe.selectedTextCameFromRange, let range = probe.selectionRange {
                guard budget.reader.stringForRange(
                    CFRange(location: range.location, length: range.length), from: element
                ) == expected else { return false }
            } else if !probe.selectionUnavailable {
                guard budget.reader.string(kAXSelectedTextAttribute, from: element) == expected else { return false }
            }
        }
        return !budget.expired
            && FocusedInputResolver.isCurrent(probe.target, configuration: budget.focusConfiguration)
            && !budget.expired
    }

    /// Performs an off-main-thread recheck using only the original operation's remaining time.
    ///
    /// Args:
    ///   probe: Immutable capture and its original deadline.
    /// Returns:
    ///   False on timeout, cancellation, saturation, focus loss, or a changed selection.
    private static func revalidate(_ probe: CaptureProbe) async -> Bool {
        guard !probe.budget.expired, !Task.isCancelled else { return false }
        let result = await ContextCaptureExecutor.run(
            configuration: probe.budget.configuration,
            timeout: .seconds(probe.budget.remainingSeconds)
        ) { _ in selectionMatches(probe) }
        guard case .value(true) = result, !probe.budget.expired, !Task.isCancelled else { return false }
        return true
    }

    /// Reads the clipboard only after target validation and before any temporary copy begins.
    ///
    /// Args:
    ///   probe: Verified public control and the session exclusion policy.
    /// Returns:
    ///   Explicit clipboard text, or an empty value if another temporary copy owns it.
    private static func readClipboard(probe: CaptureProbe) async -> String {
        guard await revalidate(probe) else { return "" }
        return await MainActor.run {
            guard !probe.budget.expired, !Task.isCancelled,
                  !temporaryCopyInProgress.withLock({ $0 }), foregroundMatches(probe) else { return "" }
            let pasteboard = NSPasteboard.general
            guard pasteboard.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) != true else {
                return ""
            }
            return filteredText(
                pasteboard.string(forType: .string) ?? "",
                maximumUTF16Length: probe.budget.configuration.maximumPromptClipboardUTF16Length
            )
        }
    }

    /// Copies only an exact, still-selected range after unsupported AX selection-text access.
    ///
    /// Args:
    ///   probe: Original control and nonempty range, with a shared unextended deadline.
    /// Returns:
    ///   Verified copied text; ambiguous or late clipboard changes are never exported.
    private static func readSelectedTextByTemporaryCopy(probe: CaptureProbe) async -> String {
        guard temporaryCopyInProgress.withLock({ busy in
            guard !busy else { return false }
            busy = true
            return true
        }) else { return "" }
        var requiresDrain = false
        defer {
            // A dispatched Copy can arrive late. Keep subsequent captures away from
            // the clipboard until this attempt's original deadline has drained.
            if requiresDrain, probe.budget.remainingSeconds > 0 {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + probe.budget.remainingSeconds
                ) { temporaryCopyInProgress.withLock { $0 = false } }
            } else {
                temporaryCopyInProgress.withLock { $0 = false }
            }
        }
        let configuration = probe.budget.configuration
        guard probe.budget.remainingSeconds >= configuration.temporaryCopyTimeoutSeconds,
              await revalidate(probe) else { return "" }
        let snapshot = await MainActor.run {
            guard !probe.budget.expired, foregroundMatches(probe) else { return nil as PasteboardSnapshot? }
            return PasteboardSnapshot.capture(from: .general, configuration: configuration)
        }
        guard let snapshot, await revalidate(probe) else { return "" }
        let dispatched = await MainActor.run {
            guard !probe.budget.expired, !Task.isCancelled, foregroundMatches(probe),
                  NSPasteboard.general.changeCount == snapshot.changeCount else { return false }
            return postCopyShortcut(to: probe.target.application.processIdentifier)
        }
        guard dispatched else { return "" }
        requiresDrain = true

        let copiedChangeCount = await waitForCopy(probe: probe, previousChangeCount: snapshot.changeCount)
        guard let copiedChangeCount, await revalidate(probe) else { return "" }
        let copied = await MainActor.run { () -> String? in
            let pasteboard = NSPasteboard.general
            guard !probe.budget.expired, foregroundMatches(probe),
                  shouldRestoreTemporaryCopy(
                    previousChangeCount: snapshot.changeCount,
                    copiedChangeCount: copiedChangeCount,
                    currentChangeCount: pasteboard.changeCount,
                    selectionStillMatches: true
                  ), let value = pasteboard.string(forType: .string),
                  value.utf16.count == probe.selectionRange?.length,
                  value.utf16.count <= configuration.maximumPromptSelectionUTF16Length,
                  pasteboard.changeCount == copiedChangeCount else { return nil }
            // The receipt now has focus/range, generation, and content evidence. Restore
            // it immediately, even if a later final focus check makes the result unusable.
            snapshot.restore(to: pasteboard, expectedChangeCount: copiedChangeCount, expectedText: value)
            return value
        }
        if copied != nil { requiresDrain = false }
        return copied ?? ""
    }

    /// Waits for one clipboard generation without permitting a new read after the deadline.
    ///
    /// Args:
    ///   probe: Original target and overall capture budget.
    ///   previousChangeCount: Clipboard generation immediately before dispatch.
    /// Returns:
    ///   The first changed generation, or nil on cancellation or exhausted time.
    @MainActor
    private static func waitForCopy(probe: CaptureProbe, previousChangeCount: Int) async -> Int? {
        let configuration = probe.budget.configuration
        let deadline = min(
            probe.budget.deadline,
            ProcessInfo.processInfo.systemUptime + configuration.temporaryCopyTimeoutSeconds
        )
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            try? await Task.sleep(for: .seconds(min(configuration.temporaryCopyPollIntervalSeconds, remaining)))
            guard !probe.budget.expired, !Task.isCancelled, foregroundMatches(probe) else { return nil }
            let count = NSPasteboard.general.changeCount
            if count != previousChangeCount { return count }
        }
        return nil
    }

    /// Rechecks the foreground owner on AppKit's thread immediately before clipboard side effects.
    @MainActor
    private static func foregroundMatches(_ probe: CaptureProbe) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == probe.request.foregroundPID
    }

    /// Sends a synthetic Copy pair to the verified process, never the newly foreground app.
    ///
    /// Args:
    ///   pid: Owner of the exact control validated immediately before dispatch.
    /// Returns:
    ///   Whether a complete event pair was created and dispatched.
    @MainActor
    private static func postCopyShortcut(to pid: pid_t) -> Bool {
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0x08, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0x08, keyDown: false) else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        TextInjectionEngine.markAsSyntheticInput(keyDown)
        TextInjectionEngine.markAsSyntheticInput(keyUp)
        keyDown.postToPid(pid)
        keyUp.postToPid(pid)
        return true
    }

    private struct PasteboardSnapshot: Sendable {
        private static let safeTypes: Set<NSPasteboard.PasteboardType> = [
            .string, .URL, .html,
            NSPasteboard.PasteboardType("public.utf8-plain-text"),
            NSPasteboard.PasteboardType("public.utf16-plain-text"),
            PasteboardHistoryPolicy.transientType,
        ]
        private let items: [[NSPasteboard.PasteboardType: Data]]
        let changeCount: Int

        /// Captures all original types only when a bounded, lossless text snapshot is possible.
        ///
        /// Args:
        ///   pasteboard: Clipboard to preserve; binary and lazy formats prevent fallback.
        ///   configuration: Limits on item count and retained bytes.
        /// Returns:
        ///   A stable snapshot, or nil without changing a clipboard that cannot be preserved.
        @MainActor
        static func capture(
            from pasteboard: NSPasteboard, configuration: ContextCaptureConfiguration
        ) -> PasteboardSnapshot? {
            let changeCount = pasteboard.changeCount
            let originalItems = pasteboard.pasteboardItems ?? []
            guard originalItems.count <= configuration.maximumTemporaryPasteboardItems else { return nil }
            var items: [[NSPasteboard.PasteboardType: Data]] = []
            var totalBytes = 0
            for item in originalItems {
                guard item.types.allSatisfy({ safeTypes.contains($0) }) else { return nil }
                var values: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    guard let data = item.data(forType: type),
                          data.count <= configuration.maximumTemporaryPasteboardBytes - totalBytes else { return nil }
                    totalBytes += data.count
                    values[type] = data
                }
                items.append(values)
            }
            guard pasteboard.changeCount == changeCount else { return nil }
            return PasteboardSnapshot(items: items, changeCount: changeCount)
        }

        /// Restores verified Copy content only while its generation and text are unchanged.
        ///
        /// Args:
        ///   pasteboard: Clipboard that received the temporary copy.
        ///   expectedChangeCount: Generation verified against the original selection.
        ///   expectedText: Content belonging to that verified generation.
        @MainActor
        func restore(to pasteboard: NSPasteboard, expectedChangeCount: Int, expectedText: String) {
            guard pasteboard.changeCount == expectedChangeCount,
                  pasteboard.string(forType: .string) == expectedText,
                  pasteboard.changeCount == expectedChangeCount else { return }
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restoredItems = items.map { storedItem in
                let item = NSPasteboardItem()
                for (type, data) in storedItem { item.setData(data, forType: type) }
                PasteboardHistoryPolicy.markTransient(item)
                return item
            }
            pasteboard.writeObjects(restoredItems)
        }
    }
}
