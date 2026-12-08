import Cocoa
import Foundation

final class TextInjectionEngine: @unchecked Sendable {

    /// Per-process randomized marker tagged onto synthetic events (e.g. Cmd+V)
    /// so HotkeyManager recognizes them as internal and avoids re-triggering hotkeys.
    private static let syntheticInputEventMarker = Int64.random(in: 1...Int64.max)

    static func markAsSyntheticInput(_ event: CGEvent) {
        event.setIntegerValueField(
            .eventSourceUserData,
            value: syntheticInputEventMarker
        )
    }

    static func isSyntheticInput(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == syntheticInputEventMarker
    }

    enum ClipboardRetention: Sendable, Equatable {
        /// Keep the dictated result in the system clipboard after the paste attempt.
        case retainResult
        /// Keep the clipboard on successful input; failed input is copied for manual recovery.
        case restoreOriginal
    }
    typealias ClipboardSnapshot = Type4Me.ClipboardSnapshot

    enum DeliveryTarget: Equatable {
        case app(NSRunningApplication)
        case fallbackToClipboard
    }

    static func resolveDeliveryTarget(
        frontmost: NSRunningApplication?,
        selfBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> DeliveryTarget {
        guard let frontmost,
              frontmost.bundleIdentifier != selfBundleIdentifier,
              !frontmost.isTerminated
        else {
            return .fallbackToClipboard
        }
        return .app(frontmost)
    }

    /// The editable text view inside Type4Me's own key window that should receive
    /// dictated text, or `nil` when Type4Me is not active or nothing editable has
    /// keyboard focus. Covers SwiftUI `TextEditor` and the field editor of a
    /// `TextField` that is currently being edited.
    @MainActor
    static func ownEditableTextView(
        isAppActive: Bool,
        firstResponder: NSResponder?
    ) -> NSTextView? {
        guard isAppActive,
              let textView = firstResponder as? NSTextView,
              textView.isEditable
        else { return nil }
        return textView
    }

    /// Inserts at the app's own focused text view after the final main-thread context check.
    ///
    /// Args:
    ///   text: Final text to insert.
    ///   contextBinding: Optional original input identity and contextual revision.
    /// Returns:
    ///   False without editing when focus or the contextual revision no longer matches.
    static func insertIntoOwnFocusedTextView(
        _ text: String, contextBinding: InputContextBinding? = nil
    ) -> Bool {
        let insert: @MainActor () -> Bool = {
            guard let textView = ownEditableTextView(
                isAppActive: NSApp.isActive,
                firstResponder: NSApp.keyWindow?.firstResponder
            ) else { return false }
            let range = textView.selectedRange()
            guard contextBinding?.isCurrent() != false,
                  NSApp.keyWindow?.firstResponder === textView,
                  textView.selectedRange() == range else { return false }
            textView.insertText(text, replacementRange: range)
            return true
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated(insert)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(insert) }
    }


    struct FocusedElementSnapshot {
        var element: AXUIElement? = nil
        var processIdentifier: pid_t? = nil
        var bundleIdentifier: String? = nil
        var role: String? = nil
        var subrole: String? = nil
        var value: String? = nil
        var placeholder: String? = nil
        var accessibilityDescription: String? = nil
        var selectedRange: NSRange? = nil
        var isEditable: Bool = false
        var hasFocusedElement: Bool = false
        var isLearningSnapshotOnly: Bool = false
        var observationReadSource: CorrectionInputReader.Source? = nil
    }

    /// Whether successful input retains the result or restores the previous clipboard.
    /// Failed automatic input always attempts to retain the result for manual paste.
    var clipboardRetention: ClipboardRetention = .restoreOriginal
    /// Injects text once, retaining any input identity used to generate it.
    ///
    /// Args:
    ///   text: Final text for this delivery.
    ///   contextBinding: Optional control and revision frozen before generation.
    ///   expectedTarget: Generation-time app identity, even when AX context was unavailable.
    /// Returns:
    ///   A verified, explicitly unconfirmed, or rejected delivery outcome.
    func inject(
        _ text: String, contextBinding: InputContextBinding? = nil,
        expectedTarget: TargetApplicationContext? = nil, weChatPasteTarget: WeChatHotkeyPasteTarget? = nil
    ) -> InjectionOutcome {
        guard !text.isEmpty else { return .inserted }
        return deliverText(
            text, trackingMetadata: nil, contextBinding: contextBinding,
            expectedTarget: expectedTarget, weChatPasteTarget: weChatPasteTarget
        ).outcome
    }

    /// Inject text while capturing enough Accessibility context to observe a
    /// later correction in the exact field Type4Me wrote into.
    func injectTracked(
        _ text: String,
        sourceText: String,
        sourceRecordID: String,
        modeID: UUID,
        shouldCaptureApp: @escaping @Sendable (String?) -> Bool,
        contextBinding: InputContextBinding? = nil,
        expectedTarget: TargetApplicationContext? = nil,
        weChatPasteTarget: WeChatHotkeyPasteTarget? = nil
    ) -> TrackedInjectionResult {
        guard !text.isEmpty else {
            return TrackedInjectionResult(outcome: .inserted, observationContext: nil)
        }
        return deliverText(
            text,
            trackingMetadata: (
                sourceText: sourceText,
                sourceRecordID: sourceRecordID,
                modeID: modeID
            ),
            authorizeCapture: shouldCaptureApp,
            contextBinding: contextBinding,
            expectedTarget: expectedTarget,
            weChatPasteTarget: weChatPasteTarget
        )
    }

    /// Copies text atomically with its marker and verifies the pasteboard write.
    @discardableResult
    func copyToClipboard(_ text: String, transient: Bool = false) -> Bool {
        let succeeded = SystemTextDeliveryClipboard().write(text, transient: transient) != nil
        if !succeeded { DebugFileLogger.log("injection: clipboard write could not be verified") }
        return succeeded
    }

    /// Preserves failed dictation for manual paste after earlier clipboard cleanup.
    ///
    /// Args:
    ///   text: Complete result that could not be automatically entered.
    ///   reason: Optional fixed cause from a caller that rejected automatic input.
    /// Returns:
    ///   A verified copy or an error leaving history as recovery. Call from the recognition worker.
    func copyForManualPaste(
        _ text: String, reason: InputDeliveryDiagnostics.DeliveryReason? = nil
    ) -> InjectionOutcome {
        if let reason { InputDeliveryDiagnostics.shared.recordDelivery(reason: reason) }
        let result = TextDeliveryCoordinator().copyForManualPaste(text)
        let hasAccessibility = PermissionManager.hasAccessibilityPermission
        if result == .clipboardOnly {
            InputDeliveryDiagnostics.shared.recordDelivery(
                reason: hasAccessibility ? .notDispatched : .missingAX,
                preservingSpecificFailure: hasAccessibility
            )
        } else {
            InputDeliveryDiagnostics.shared.recordDelivery(reason: .clipboardWriteFailed)
        }
        return Self.deliveryOutcome(result, hasAccessibilityPermission: hasAccessibility)
    }

    /// Delivers to the original input, with optional authorized correction-learning snapshots.
    private func deliverText(
        _ text: String,
        trackingMetadata: (sourceText: String, sourceRecordID: String, modeID: UUID)?,
        authorizeCapture: @escaping (String?) -> Bool = { _ in false },
        contextBinding: InputContextBinding? = nil,
        expectedTarget: TargetApplicationContext? = nil,
        weChatPasteTarget: WeChatHotkeyPasteTarget? = nil
    ) -> TrackedInjectionResult {
        let shouldRestoreClipboard = Self.shouldRestoreClipboard(retention: clipboardRetention)
        // Reject a stale generated result before input or learning reads.
        // Keep it on the clipboard so the user chooses where to paste it.
        guard contextBinding?.isCurrent() != false else {
            return TrackedInjectionResult(
                outcome: copyForManualPaste(text, reason: .contextChanged), observationContext: nil
            )
        }
        let focus = contextBinding?.focus ?? FocusedInputResolver.resolve()
        let frontmost = focus?.application
        if let expectedTarget, !expectedTarget.matchesDeliveryTarget(TargetApplicationContext(
            processIdentifier: frontmost?.processIdentifier,
            bundleIdentifier: frontmost?.bundleIdentifier, displayName: frontmost?.localizedName
        )) {
            return TrackedInjectionResult(
                outcome: copyForManualPaste(text, reason: .targetChanged), observationContext: nil
            )
        }
        let deliveryTarget = Self.resolveDeliveryTarget(frontmost: frontmost)
        guard case .app(let application) = deliveryTarget else {
            // Type4Me itself is frontmost (e.g. Settings → About → Report an Issue).
            // Insert in-process into our own focused text view instead of posting
            // Cmd+V, so we never paste into another app and never touch the clipboard.
            if Self.mayInsertIntoOwnApp(targetPID: frontmost?.processIdentifier,
                                       ownPID: ProcessInfo.processInfo.processIdentifier),
               Self.insertIntoOwnFocusedTextView(text, contextBinding: contextBinding) {
                if !shouldRestoreClipboard {
                    copyToClipboard(text, transient: false)
                }
                DebugFileLogger.log("injection: inserted into Type4Me's own focused text view")
                InputDeliveryDiagnostics.shared.recordDelivery(reason: .success)
                return TrackedInjectionResult(outcome: .inserted, observationContext: nil)
            }
            DebugFileLogger.log("injection: no valid input target; preparing manual-paste fallback")
            return TrackedInjectionResult(
                outcome: copyForManualPaste(text, reason: .noFocus),
                observationContext: nil
            )
        }

        let configuration: TextDeliveryConfiguration
        do { configuration = try .bundled() }
        catch {
            DebugFileLogger.log("injection: invalid delivery configuration; automatic delivery skipped")
            return TrackedInjectionResult(
                outcome: copyForManualPaste(text, reason: .configurationInvalid), observationContext: nil
            )
        }
        let coordinator = TextDeliveryCoordinator(configuration: configuration)
        if contextBinding == nil, let weChatPasteTarget, let focus, weChatPasteTarget.acceptsMissingEditor(focus) {
            let result = coordinator.pasteIntoUnverifiableEditor(text) {
                DispatchQueue.main.sync {
                    PostInjectionLearningCoordinator.shared.finalizeBeforeNextInjection()
                }
                return weChatPasteTarget
            }
            let reason: InputDeliveryDiagnostics.DeliveryReason = result == .pasteAttempted ? .uncertainDispatch : .noFocus
            InputDeliveryDiagnostics.shared.recordDelivery(
                reason: NativeTextDeliveryTarget.diagnosticReason(for: result, failureReason: reason),
                focusLookup: focus.lookupDiagnostics
            )
            DebugFileLogger.log("injection: WeChat hotkey paste result=\(result)")
            return TrackedInjectionResult(
                outcome: Self.deliveryOutcome(result, hasAccessibilityPermission: PermissionManager.hasAccessibilityPermission),
                observationContext: nil
            )
        }
        let preferredWebPage = focus
            .flatMap { FocusedInputResolver.webPage(for: $0, configuration: configuration) }
            .flatMap { TextDeliveryCoordinator.prefersPaste(on: $0.url) ? $0 : nil }
        var before: FocusedElementSnapshot?
        var target: NativeTextDeliveryTarget?
        let result = coordinator.deliver(
            text, retainResult: !shouldRestoreClipboard, bundleIdentifier: application.bundleIdentifier,
            pageURL: preferredWebPage?.url
        ) { [self] in
            // Settle the previous edit before this delivery can change the field.
            DispatchQueue.main.sync {
                PostInjectionLearningCoordinator.shared.finalizeBeforeNextInjection()
            }
            // Keep the original focus identity, but capture content after the previous paste.
            // The coordinator finishes this preparation before returning a dispatch result.
            before = trackingMetadata != nil
                ? captureFocusedElementSnapshot(isPrePaste: true, authorize: authorizeCapture, expectedFocus: focus)
                : nil
            let preparedTarget = NativeTextDeliveryTarget(
                application: application, text: text, configuration: configuration,
                focus: focus, contextBinding: contextBinding, preferredWebPage: preferredWebPage
            )
            target = preparedTarget
            return preparedTarget
        }
        let outcome = Self.deliveryOutcome(
            result, hasAccessibilityPermission: PermissionManager.hasAccessibilityPermission
        )
        if let target {
            target.recordDeliveryDiagnostics(for: result)
        } else {
            InputDeliveryDiagnostics.shared.recordDelivery(reason: .notDispatched)
        }
        DebugFileLogger.log("injection: delivery result=\(result) contextChanged=\(target?.contextBecameInvalid == true)")

        guard let metadata = trackingMetadata else {
            return TrackedInjectionResult(outcome: outcome, observationContext: nil)
        }
        guard let before, before.value != nil, before.element != nil,
              before.hasFocusedElement, before.isEditable else {
            DebugFileLogger.log(
                "correction context skipped: reason=before_snapshot_missing record=\(metadata.sourceRecordID) "
                    + "bundle=\(application.bundleIdentifier ?? "unknown") insertedLength=\(text.utf16.count)"
            )
            return TrackedInjectionResult(outcome: outcome, observationContext: nil)
        }
        guard outcome == .inserted || outcome == .inputDispatched else {
            DebugFileLogger.log(
                "correction context skipped: reason=delivery_not_confirmable record=\(metadata.sourceRecordID) "
                    + "bundle=\(application.bundleIdentifier ?? "unknown")"
            )
            return TrackedInjectionResult(outcome: outcome, observationContext: nil)
        }
        return TrackedInjectionResult(outcome: outcome, observationContext: nil, deferredObservation: { [self] in
            // Observation evidence is independent of both delivery feedback and rewrite authority.
            // This closure is only resolved off-actor after the finalized event has been emitted.
            return resolveTrackedObservation(
                before: before, focus: focus, pastedText: text,
                sourceText: metadata.sourceText, sourceRecordID: metadata.sourceRecordID,
                modeID: metadata.modeID, authorize: authorizeCapture, configuration: configuration
            )
        })
    }

    /// Verifies one after-snapshot and uses that same value to begin edit observation.
    ///
    /// Args:
    ///   before: Original authorized input value and selection captured before dispatch.
    ///   focus: Original focused control; no replacement field is searched.
    ///   pastedText: Exact text already dispatched once.
    ///   sourceText: Original recognition result retained by history.
    ///   sourceRecordID: History identity used only as diagnostic metadata.
    ///   modeID: Processing mode attached to this insertion.
    ///   authorize: Current policy for reading this application's text.
    ///   configuration: Existing bounds for verification and individual AX calls.
    /// Returns:
    ///   A same-control baseline with explicit rewrite authority, or a metadata-only rejection.
    private func resolveTrackedObservation(
        before: FocusedElementSnapshot,
        focus: FocusedInputResolver.Snapshot?,
        pastedText: String,
        sourceText: String,
        sourceRecordID: String,
        modeID: UUID,
        authorize: (String?) -> Bool,
        configuration: TextDeliveryConfiguration
    ) -> CorrectionObservationContext? {
        let bundle = before.bundleIdentifier ?? "unknown"
        let beforeLength = before.value?.utf16.count ?? 0
        guard let focus, let beforeElement = before.element,
              focus.element.map({ CFEqual($0, beforeElement) }) == true,
              focus.application.processIdentifier == before.processIdentifier,
              beforeLength <= configuration.maximumValueUTF16Length,
              pastedText.utf16.count <= configuration.maximumValueUTF16Length else {
            DebugFileLogger.log(
                "correction context skipped: reason=before_snapshot_unverifiable record=\(sourceRecordID) "
                    + "bundle=\(bundle) beforeLength=\(beforeLength)"
            )
            return nil
        }

        let deadline = ProcessInfo.processInfo.systemUptime + configuration.verificationTimeoutSeconds
        defer {
            // A near-deadline read must not leave the subsequent observer using a tiny AX timeout.
            AXUIElementSetMessagingTimeout(beforeElement, Float(configuration.accessibilityTimeoutSeconds))
        }
        var lastReason = "after_read_failed"
        var afterLength = 0
        while !Task.isCancelled,
              let readConfiguration = Self.remainingReceiptConfiguration(configuration, deadline: deadline) {
            guard authorize(before.bundleIdentifier),
                  FocusedInputResolver.isCurrent(focus, configuration: readConfiguration) else {
                lastReason = "target_or_policy_changed"
                break
            }
            let after = snapshotFromElement(
                beforeElement, authorize: authorize,
                timeout: Float(configuration.accessibilityTimeoutSeconds), deadline: deadline
            )
            guard !Task.isCancelled,
                  let finalConfiguration = Self.remainingReceiptConfiguration(configuration, deadline: deadline) else { break }
            guard FocusedInputResolver.isCurrent(focus, configuration: finalConfiguration) else {
                lastReason = "target_changed"
                break
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }

            if let after, let afterValue = after.value {
                afterLength = afterValue.utf16.count
                guard after.processIdentifier == before.processIdentifier,
                      after.bundleIdentifier == before.bundleIdentifier else {
                    lastReason = "target_changed"
                    break
                }
                guard afterLength <= configuration.maximumValueUTF16Length else {
                    lastReason = "after_value_limit"
                    break
                }
                if let context = Self.makeObservationContext(
                    before: before, after: after, pastedText: pastedText,
                    sourceText: sourceText, sourceRecordID: sourceRecordID,
                    modeID: modeID, outcome: .inserted
                ), !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
                    DebugFileLogger.log(
                        "correction context ready: record=\(sourceRecordID) bundle=\(bundle) "
                            + "beforeLength=\(beforeLength) afterLength=\(afterLength) insertedLength=\(context.injectedRange.length)"
                    )
                    return context
                }
                if let compatible = CorrectionInputReader.read(
                    element: beforeElement, configuration: configuration, deadline: deadline
                ) {
                    var observationSnapshot = after
                    observationSnapshot.value = compatible.value
                    observationSnapshot.selectedRange = compatible.selectedRange
                    observationSnapshot.isLearningSnapshotOnly = true
                    observationSnapshot.observationReadSource = compatible.source
                    if let context = Self.makeObservationContext(
                        before: before, after: observationSnapshot, pastedText: pastedText,
                        sourceText: sourceText, sourceRecordID: sourceRecordID,
                        modeID: modeID, outcome: .inserted, allowLearningBaseline: true
                    ), !Task.isCancelled, authorize(before.bundleIdentifier),
                       let finalBounds = Self.remainingReceiptConfiguration(configuration, deadline: deadline),
                       FocusedInputResolver.isCurrent(focus, configuration: finalBounds),
                       ProcessInfo.processInfo.systemUptime < deadline {
                        DebugFileLogger.log(
                            "correction context ready: record=\(sourceRecordID) bundle=\(bundle) "
                                + "evidence=observation_only beforeLength=\(beforeLength) "
                                + "afterLength=\(compatible.value.utf16.count) insertedLength=\(context.injectedRange.length)"
                        )
                        return context
                    }
                }
                lastReason = "receipt_mismatch"
            } else {
                lastReason = "after_read_failed"
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(configuration.verificationPollIntervalSeconds, remaining))
        }
        let reason = Task.isCancelled ? "cancelled" : lastReason
        let timedOut = ProcessInfo.processInfo.systemUptime >= deadline
        DebugFileLogger.log(
            "correction context skipped: reason=\(reason) timedOut=\(timedOut) record=\(sourceRecordID) "
                + "bundle=\(bundle) beforeLength=\(beforeLength) afterLength=\(afterLength)"
        )
        return nil
    }

    /// Restricts each focus check to the remaining shared receipt deadline.
    ///
    /// Args:
    ///   configuration: Normal delivery limits.
    ///   deadline: Monotonic end of this optional verification operation.
    /// Returns:
    ///   Bounded read limits, or nil once the overall verification period ends.
    private static func remainingReceiptConfiguration(
        _ configuration: TextDeliveryConfiguration, deadline: TimeInterval
    ) -> TextDeliveryConfiguration? {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        var bounded = configuration
        bounded.accessibilityTimeoutSeconds = min(configuration.accessibilityTimeoutSeconds, remaining)
        bounded.maximumFocusResolutionSeconds = min(configuration.maximumFocusResolutionSeconds, remaining)
        return bounded
    }

    static func shouldRestoreClipboard(retention: ClipboardRetention) -> Bool {
        retention == .restoreOriginal
    }

    /// Allows in-process editing only after focus resolution positively names this process.
    ///
    /// Args:
    ///   targetPID: Resolved keyboard owner; nil includes ambiguous floating panels.
    ///   ownPID: This application's process identifier.
    /// Returns:
    ///   Whether the app's own first responder can be used as the destination.
    static func mayInsertIntoOwnApp(targetPID: pid_t?, ownPID: pid_t) -> Bool {
        targetPID == ownPID
    }


    /// Maps delivery evidence while keeping complete dispatch distinct from verified insertion.
    ///
    /// Args:
    ///   result: Observed delivery or verified clipboard fallback result.
    ///   hasAccessibilityPermission: This process's current ability to inspect another app's input.
    /// Returns:
    ///   Truthful completion feedback, including a recovery action for manual paste.
    static func deliveryOutcome(
        _ result: TextDeliveryResult, hasAccessibilityPermission: Bool = true
    ) -> InjectionOutcome {
        switch result {
        case .inserted: return .inserted
        case .pasteAttempted: return .pasteAttemptedClipboardRetained
        case .clipboardOnly:
            return hasAccessibilityPermission ? .copiedToClipboard : .copiedToClipboardNeedsAccessibility
        case .clipboardChanged:
            return .actionFailed(L("剪贴板已变化，文本可从历史记录恢复", "Clipboard changed; recover the text from history"))
        case .clipboardBackupUnavailable:
            return .actionFailed(InputReadinessReport.deliveryMessage(.clipboardBackupUnavailable, language: AppLanguage.current))
        case .clipboardWriteFailed:
            return .actionFailed(L("无法写入剪贴板，文本可从历史记录恢复", "Could not write to clipboard; recover the text from history"))
        case .inputDispatched: return .inputDispatched
        case .inputAttempted: return .inputAttempted
        case .inputUnchanged:
            return .actionFailed(L("未检测到输入，已存历史", "No input observed; saved in history"))
        case .inputTargetChanged:
            return .actionFailed(L("输入位置已变，已存历史", "Input target changed; saved in history"))
        case .inputChanged:
            return .actionFailed(L("输入内容已变，请核对", "Input changed; please check"))
        case .inputPartiallyDispatched:
            return .actionFailed(L("输入中断，已存历史", "Input interrupted; saved in history"))
        case .inputRejected:
            return .actionFailed(L("无法输入，已存历史", "Could not insert; saved in history"))
        case .notDelivered: return .notInserted
        }
    }

    /// Requests the shared bounded AX activation only after correction capture is authorized.
    ///
    /// Args:
    ///   app: Existing correction-observation target, without changing its input focus.
    private func enableEnhancedAX(for app: NSRunningApplication) {
        let configuration = (try? TextDeliveryConfiguration.bundled()) ?? .init()
        _ = FocusAccessibilityActivation.shared.request(
            for: app, configuration: configuration, timeout: configuration.accessibilityTimeoutSeconds
        )
    }

    private func captureFocusedElementSnapshot(
        isPrePaste: Bool,
        authorize: (String?) -> Bool,
        expectedFocus: FocusedInputResolver.Snapshot? = nil
    ) -> FocusedElementSnapshot? {
        if let expectedFocus {
            guard authorize(expectedFocus.application.bundleIdentifier),
                  FocusedInputResolver.isCurrent(expectedFocus),
                  let element = expectedFocus.element else { return nil }
            let snapshot = snapshotFromElement(element, authorize: authorize, timeout: 0.05)
            guard FocusedInputResolver.isCurrent(expectedFocus),
                  snapshot?.processIdentifier == expectedFocus.application.processIdentifier else { return nil }
            return snapshot
        }
        let frontmostApp = FocusedInputResolver.currentApplication()
        let frontmostBundleID = frontmostApp?.bundleIdentifier
        return Self.authorizedSnapshot(
            bundleIdentifier: frontmostBundleID,
            authorize: authorize
        ) {
            focusedElementSnapshot(
                frontmostApp: frontmostApp,
                frontmostBundleID: frontmostBundleID,
                isPrePaste: isPrePaste,
                authorize: authorize
            )
        }
    }

    private func focusedElementSnapshot(
        frontmostApp: NSRunningApplication?,
        frontmostBundleID: String?,
        isPrePaste: Bool,
        authorize: (String?) -> Bool
    ) -> FocusedElementSnapshot? {
        guard AXIsProcessTrusted() else {
            return FocusedElementSnapshot(
                element: nil,
                processIdentifier: frontmostApp?.processIdentifier,
                bundleIdentifier: frontmostBundleID,
                role: nil,
                subrole: nil,
                value: nil,
                placeholder: nil,
                accessibilityDescription: nil,
                selectedRange: nil,
                isEditable: false,
                hasFocusedElement: false
            )
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, isPrePaste ? 0.05 : 0.25)
        var focusedValue: CFTypeRef?
        var status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        )

        // Pre-paste snapshot is on the critical path: keep it strictly bounded and fast.
        // If system-wide query fails initially, allow a fast enhanced-AX retry without sleeping,
        // but never perform 30ms sleep or window tree traversal before Cmd+V is dispatched.
        if isPrePaste {
            if status == .success, let focusedValue {
                let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
                return snapshotFromElement(element, authorize: authorize, timeout: 0.05)
            }
            if let frontmostApp {
                enableEnhancedAX(for: frontmostApp)
                status = AXUIElementCopyAttributeValue(
                    systemWide,
                    kAXFocusedUIElementAttribute as CFString,
                    &focusedValue
                )
                if status == .success, let focusedValue {
                    let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
                    return snapshotFromElement(element, authorize: authorize, timeout: 0.05)
                }
            }
            return nil
        }

        // Post-paste snapshot is off the critical path: allow enhanced AX retry and tree traversal.
        if status != .success || focusedValue == nil, let frontmostApp {
            enableEnhancedAX(for: frontmostApp)
            usleep(30_000) // 30ms for Chromium to build AX tree
            status = AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
        }

        // System-wide query still failed — try traversing the app's window tree
        // to find an editable element. Common for WeChat, Feishu, etc.
        if status != .success || focusedValue == nil, let frontmostApp {
            if let found = findEditableElementInApp(frontmostApp) {
                return snapshotFromElement(found, authorize: authorize, timeout: 0.25)
            }
            return FocusedElementSnapshot(
                element: nil,
                processIdentifier: frontmostApp.processIdentifier,
                bundleIdentifier: frontmostBundleID,
                role: nil,
                subrole: nil,
                value: nil,
                placeholder: nil,
                accessibilityDescription: nil,
                selectedRange: nil,
                isEditable: false,
                hasFocusedElement: false
            )
        }

        let element = unsafeDowncast(focusedValue!, to: AXUIElement.self)
        return snapshotFromElement(element, authorize: authorize, timeout: 0.25)
    }

    private func snapshotFromElement(
        _ element: AXUIElement,
        authorize: (String?) -> Bool,
        timeout: Float = 0.05,
        deadline: TimeInterval? = nil
    ) -> FocusedElementSnapshot? {
        /// Keeps every attribute read within the shared optional receipt deadline.
        func prepareRead() -> Bool {
            guard !Task.isCancelled else { return false }
            let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime } ?? Double(timeout)
            guard remaining > 0 else { return false }
            AXUIElementSetMessagingTimeout(element, Float(min(Double(timeout), remaining)))
            return true
        }

        guard prepareRead() else { return nil }
        var processIdentifier: pid_t = 0
        let pidStatus = AXUIElementGetPid(element, &processIdentifier)
        let actualBundleID = Self.resolveElementBundleIdentifier(
            pidStatus: pidStatus,
            pid: processIdentifier
        )
        return Self.authorizedSnapshot(
            bundleIdentifier: actualBundleID,
            authorize: authorize
        ) {
            guard prepareRead() else { return nil }
            let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element)
            guard prepareRead() else { return nil }
            let subrole = copyStringAttribute(kAXSubroleAttribute as CFString, from: element)
            guard !Self.isSecureTextRole(role: role, subrole: subrole), prepareRead() else { return nil }
            var rawValue = Self.trackedValue(role: role, subrole: subrole) {
                copyStringAttribute(kAXValueAttribute as CFString, from: element)
            }
            let compatible = rawValue == nil ? CorrectionInputReader.read(
                element: element,
                deadline: deadline ?? ProcessInfo.processInfo.systemUptime + Double(timeout)
            ) : nil
            if let compatible { rawValue = compatible.value }
            guard prepareRead() else { return nil }
            let placeholder = copyStringAttribute(kAXPlaceholderValueAttribute as CFString, from: element)
            guard prepareRead() else { return nil }
            let accessibilityDescription = copyStringAttribute(kAXDescriptionAttribute as CFString, from: element)
            guard prepareRead() else { return nil }
            let selectedRange = compatible?.selectedRange
                ?? copyRangeAttribute(kAXSelectedTextRangeAttribute as CFString, from: element)
            var isEditable = [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                kAXComboBoxRole as String,
                "AXSearchField",
            ].contains(role)
            if !isEditable {
                guard prepareRead() else { return nil }
                isEditable = isAttributeSettable(kAXSelectedTextRangeAttribute as CFString, on: element)
                if !isEditable {
                    guard prepareRead() else { return nil }
                    isEditable = isAttributeSettable(kAXValueAttribute as CFString, on: element)
                }
            }
            guard prepareRead() else { return nil }
            let value = rawValue.map { rawValue in
                // Preserve raw boundary offsets and real whitespace. Only a nonempty
                // placeholder label is treated as an empty field for insertion proof.
                guard !VisibleTextProjection.project(rawValue).text
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return rawValue }
                return UserEditObservedValueSanitizer.contentValue(
                    rawValue, placeholderCandidates: [placeholder, accessibilityDescription]
                )
            }

            return FocusedElementSnapshot(
                element: element,
                processIdentifier: pidStatus == .success ? processIdentifier : nil,
                bundleIdentifier: actualBundleID,
                role: role,
                subrole: subrole,
                value: value,
                placeholder: placeholder,
                accessibilityDescription: accessibilityDescription,
                selectedRange: selectedRange,
                isEditable: isEditable,
                hasFocusedElement: true,
                isLearningSnapshotOnly: compatible != nil,
                observationReadSource: compatible?.source
            )
        }
    }

    /// Traverse the app's focused window tree to find the first editable element.
    /// Used as fallback when system-wide kAXFocusedUIElementAttribute fails.
    private func findEditableElementInApp(_ app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &windowValue
        ) == .success, let windowValue else { return nil }

        let window = unsafeDowncast(windowValue, to: AXUIElement.self)
        return findEditableChild(in: window, maxDepth: 8)
    }

    private func findEditableChild(in element: AXUIElement, depth: Int = 0, maxDepth: Int) -> AXUIElement? {
        if depth > maxDepth { return nil }

        let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element)
        let editableRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField",
        ]
        if editableRoles.contains(role ?? "") {
            return element
        }
        if isAttributeSettable(kAXSelectedTextRangeAttribute as CFString, on: element)
            || isAttributeSettable(kAXValueAttribute as CFString, on: element) {
            return element
        }

        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &childrenValue
        ) == .success, let children = childrenValue as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let found = findEditableChild(in: child, depth: depth + 1, maxDepth: maxDepth) {
                return found
            }
        }
        return nil
    }

    private func isAttributeSettable(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, attribute, &settable)
        return status == .success && settable.boolValue
    }

    private func copyStringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyRangeAttribute(_ attribute: CFString, from element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    /// Creates a same-control baseline while keeping rewrite authority tied to an exact receipt.
    ///
    /// Args:
    ///   before: Authorized snapshot captured before this delivery.
    ///   after: Same-control snapshot used for receipt verification.
    ///   pastedText: Text originally dispatched by MyType.
    ///   sourceText: Original recognition result for the history record.
    ///   sourceRecordID: Owning history record.
    ///   modeID: Mode used for the insertion.
    ///   outcome: Delivery outcome eligible for observation.
    ///   allowLearningBaseline: Allows a unique post-insertion match for observation only.
    /// Returns:
    ///   A raw UTF-16 context, or nil when identity, policy, or receipt evidence fails.
    static func makeObservationContext(
        before: FocusedElementSnapshot?,
        after: FocusedElementSnapshot?,
        pastedText: String,
        sourceText: String,
        sourceRecordID: String,
        modeID: UUID,
        outcome: InjectionOutcome,
        allowLearningBaseline: Bool = false
    ) -> CorrectionObservationContext? {
        guard outcome == .inserted,
              let before,
              let after,
              before.hasFocusedElement,
              after.hasFocusedElement,
              before.isEditable,
              after.isEditable,
              let beforeElement = before.element,
              let afterElement = after.element,
              CFEqual(beforeElement, afterElement),
              let processIdentifier = after.processIdentifier,
              processIdentifier > 0,
              before.processIdentifier == processIdentifier,
              let bundleIdentifier = after.bundleIdentifier,
              !bundleIdentifier.isEmpty,
              before.bundleIdentifier == bundleIdentifier,
              let beforeValue = before.value,
              let afterValue = after.value,
              !Self.isSecureTextRole(role: before.role, subrole: before.subrole),
              !Self.isSecureTextRole(role: after.role, subrole: after.subrole)
        else { return nil }
        let exactRange = before.isLearningSnapshotOnly || after.isLearningSnapshotOnly
            ? nil : VerifiedInsertionReceipt.insertedRange(
                  beforeValue: beforeValue,
                  afterValue: afterValue,
                  beforeSelectedRange: before.selectedRange,
                  afterSelectedRange: after.selectedRange,
                  insertedText: pastedText
              )
        let learningRange = allowLearningBaseline && exactRange == nil
            ? CorrectionObservationBaseline.locate(
                beforeValue: beforeValue, postValue: afterValue, insertedText: pastedText
            )?.rawRange : nil
        guard let insertedRange = exactRange ?? learningRange else { return nil }

        return CorrectionObservationContext(
            element: afterElement,
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            baselineValue: afterValue,
            injectedRange: insertedRange,
            beforeSelectedRange: before.selectedRange,
            afterSelectedRange: after.selectedRange,
            placeholderCandidates: [
                before.placeholder,
                after.placeholder,
                before.accessibilityDescription,
                after.accessibilityDescription,
            ].compactMap { $0 },
            sourceText: sourceText,
            injectedText: pastedText,
            sourceRecordID: sourceRecordID,
            modeID: modeID,
            permitsAutomaticReplacement: exactRange != nil,
            observationReadSource: after.observationReadSource
        )
    }

    /// Resolve the bundle identifier of the application owning the AX element.
    /// Fails closed (returns `nil`) if the PID cannot be retrieved or the owning
    /// application bundle identifier cannot be resolved, avoiding fail-open
    /// access to an element from an unknown or excluded process.
    static func resolveElementBundleIdentifier(
        pidStatus: AXError,
        pid: pid_t,
        appLookup: (pid_t) -> String? = { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    ) -> String? {
        guard pidStatus == .success else { return nil }
        return appLookup(pid)
    }

    /// Gate every focused-element read on the app that actually holds focus
    /// right now. Fails closed (returns `nil` without invoking `read`) when
    /// the app identity is unknown or empty, or when no tracking consumer is
    /// allowed to observe that app's text.
    static func authorizedSnapshot(
        bundleIdentifier: String?,
        authorize: (String?) -> Bool,
        read: () -> FocusedElementSnapshot?
    ) -> FocusedElementSnapshot? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty, authorize(bundleIdentifier) else { return nil }
        return read()
    }

    static func trackedValue(
        role: String?,
        subrole: String?,
        read: () -> String?
    ) -> String? {
        guard !isSecureTextRole(role: role, subrole: subrole) else { return nil }
        return read()
    }

    private static func isSecureTextRole(role: String?, subrole: String?) -> Bool {
        [role, subrole]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains("secure") || $0.contains("password") }
    }

}
