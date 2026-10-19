import AppKit
import ApplicationServices
import Foundation
import Type4MeIntelliSenseCore

struct TargetApplicationContext: Equatable, Sendable {
    let processIdentifier: pid_t?
    let bundleIdentifier: String?
    let displayName: String?

    /// Checks the known process and bundle identity without treating missing identity as a match.
    ///
    /// Args:
    ///   current: Keyboard owner resolved for the pending delivery.
    /// Returns:
    ///   True only when every available application identifier agrees.
    func matchesDeliveryTarget(_ current: Self) -> Bool {
        if let processIdentifier, current.processIdentifier != processIdentifier { return false }
        if let bundleIdentifier {
            return current.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        }
        return processIdentifier != nil && current.processIdentifier == processIdentifier
    }
}

extension IntelliSenseContextSnapshot {
    static func appOnly(_ target: TargetApplicationContext) -> Self {
        Self(
            bundleIdentifier: target.bundleIdentifier,
            appName: target.displayName,
            appCategory: AppContextClassifier.classify(
                bundleIdentifier: target.bundleIdentifier,
                appName: target.displayName
            ),
            controlCategory: .unknown,
            contextBeforeCursor: "",
            contextAfterCursor: "",
            availability: target.bundleIdentifier == nil ? .unavailable : .appOnly,
            wasTruncated: false
        )
    }
}

enum IntelliSenseSensitiveTextScanner {
    private static let expressions: [NSRegularExpression] = [
        #"(?i)\b(?:api[_-]?key|secret|access[_-]?token|refresh[_-]?token|client[_-]?secret)\b\s*[:=]"#,
        #"(?i)\bBearer\s+[A-Za-z0-9._~+/-]{12,}={0,2}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#,
        #"-----BEGIN(?: [A-Z0-9]+)? (?:PRIVATE KEY|CERTIFICATE)-----"#,
        #"\b(?:AKIA|ASIA|AIza|ghp_|github_pat_|sk-|xox[baprs]-)[A-Za-z0-9_\-]{12,}\b"#,
        #"\b[a-fA-F0-9]{48,}\b"#,
        #"\b[A-Za-z0-9+/]{64,}={0,2}\b"#,
        #"(?i)\b(?:password|passwd|verification[_ -]?code|验证码)\b\s*[:=：]"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func containsSensitiveContent(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expressions.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}

enum IntelliSenseContextCapturer {
    /// Retains the previous snapshot API for callers that do not deliver contextual output.
    ///
    /// Args:
    ///   target: Expected application, resolved when processing begins.
    ///   settings: Awareness and privacy policy frozen for this request.
    ///   timeout: Optional smaller total budget.
    /// Returns:
    ///   Context only when a matching private destination binding was also captured.
    static func capture(
        target: TargetApplicationContext,
        settings: IntelliSenseSettings,
        timeout: Duration = .milliseconds(300)
    ) async -> IntelliSenseContextSnapshot {
        await captureBound(target: target, settings: settings, timeout: timeout).snapshot
    }

    /// Captures context and the exact input destination under one bounded read operation.
    ///
    /// Args:
    ///   target: Expected application; a changed destination is never silently adopted.
    ///   settings: Awareness and blacklist policy for this request.
    ///   focus: Optional exact input owner already resolved by the caller.
    ///   timeout: Caller budget, capped by the configuration's total timeout.
    /// Returns:
    ///   A snapshot with its in-memory binding, or a text-free degraded snapshot.
    static func captureBound(
        target: TargetApplicationContext,
        settings: IntelliSenseSettings,
        focus: FocusedInputResolver.Snapshot? = nil,
        timeout: Duration? = nil
    ) async -> CapturedIntelliSenseContext {
        var base = IntelliSenseContextSnapshot.appOnly(target)
        if settings.isBlacklisted(bundleIdentifier: target.bundleIdentifier) {
            base.availability = .blacklisted
            base.captureReason = .blacklisted
            return .init(snapshot: base, binding: nil)
        }
        guard settings.applicationAwarenessEnabled || settings.contextAwarenessEnabled
                || settings.expressionLearningEnabled || settings.correctionDetectionEnabled else {
            base.captureReason = .disabled
            return .init(snapshot: base, binding: nil)
        }
        guard target.processIdentifier != nil else {
            base.captureReason = .targetUnavailable
            return .init(snapshot: base, binding: nil)
        }
        guard AXIsProcessTrusted() else {
            base.captureReason = .permissionDenied
            return .init(snapshot: base, binding: nil)
        }
        let configuration: ContextCaptureConfiguration
        do {
            configuration = try .bundled()
        } catch {
            DebugFileLogger.log("context capture: unavailable because configuration could not be loaded: \(error)")
            base.captureReason = .invalidConfiguration
            return .init(snapshot: base, binding: nil)
        }
        // AX and NSRunningApplication are passed only to the bounded synchronous worker.
        let original = ContextFocusReference(focus: focus)
        let result = await ContextCaptureExecutor.run(configuration: configuration, timeout: timeout) { budget in
            captureSynchronously(target: target, settings: settings, focus: original.focus, budget: budget)
        }
        switch result {
        case .value(let captured): return captured
        case .timedOut: base.captureReason = .timeout
        case .busy: base.captureReason = .busy
        case .cancelled: base.captureReason = .cancelled
        }
        return .init(snapshot: base, binding: nil)
    }

    /// Resolves metadata before any text read and rereads the bounded revision before returning.
    private static func captureSynchronously(
        target: TargetApplicationContext,
        settings: IntelliSenseSettings,
        focus suppliedFocus: FocusedInputResolver.Snapshot?,
        budget: ContextCaptureBudget
    ) -> CapturedIntelliSenseContext {
        var snapshot = IntelliSenseContextSnapshot.appOnly(target)
        guard !budget.expired,
              let focus = suppliedFocus ?? FocusedInputResolver.resolve(configuration: budget.focusConfiguration),
              focus.application.processIdentifier == target.processIdentifier,
              target.bundleIdentifier.map({ $0.caseInsensitiveCompare(focus.application.bundleIdentifier ?? "") == .orderedSame }) ?? true,
              FocusedInputResolver.isCurrent(focus, configuration: budget.focusConfiguration),
              let element = focus.element else {
            snapshot.captureReason = .targetUnavailable
            return .init(snapshot: snapshot, binding: nil)
        }
        let reader = budget.reader
        guard let role = reader.string(kAXRoleAttribute, from: element),
              let subrole = readOptionalSubrole(from: element, reader: reader) else {
            snapshot.captureReason = .unsupportedControl
            return .init(snapshot: snapshot, binding: nil)
        }
        if isProtectedControl(role: role, subrole: subrole) {
            snapshot.availability = .sensitive
            snapshot.captureReason = .protectedControl
            return .init(snapshot: snapshot, binding: nil)
        }
        snapshot.controlCategory = classifyControl(
            role: role, subrole: subrole,
            title: reader.string(kAXTitleAttribute, from: element),
            description: reader.string(kAXDescriptionAttribute, from: element),
            identifier: reader.string(kAXIdentifierAttribute, from: element),
            placeholder: reader.string(kAXPlaceholderValueAttribute, from: element),
            help: reader.string(kAXHelpAttribute, from: element),
            appCategory: snapshot.appCategory
        )
        snapshot.availability = .appAndControl
        let identity = ContextInputIdentity.read(from: element, reader: reader)
        let metadataBinding = InputContextBinding(
            focus: focus, identity: identity, selection: nil,
            revision: nil, configuration: budget.configuration
        )
        guard settings.contextAwarenessEnabled,
              allowsTextRead(appCategory: snapshot.appCategory, controlCategory: snapshot.controlCategory) else {
            snapshot.captureReason = settings.contextAwarenessEnabled ? .unsupportedControl : .disabled
            return verifiedMetadata(snapshot, binding: metadataBinding, budget: budget)
        }
        let selection = reader.selectedRange(from: element)
        guard let selection else {
            snapshot.captureReason = .selectionUnavailable
            return verifiedMetadata(snapshot, binding: metadataBinding, budget: budget)
        }
        guard selection.length <= budget.configuration.selectedUTF16Limit else {
            snapshot.captureReason = .selectionUnavailable
            snapshot.wasTruncated = true
            return verifiedMetadata(snapshot, binding: metadataBinding, budget: budget)
        }
        guard let revision = ContextTextRevision.read(from: element, selection: selection, budget: budget) else {
            snapshot.captureReason = .textUnavailable
            return verifiedMetadata(snapshot, binding: metadataBinding, budget: budget)
        }
        let before = sanitize(revision.before)
        let selected = sanitize(revision.selected)
        let after = sanitize(revision.after)
        guard !IntelliSenseSensitiveTextScanner.containsSensitiveContent(before + selected + after) else {
            snapshot.availability = .sensitive
            snapshot.captureReason = .sensitiveContent
            return .init(snapshot: snapshot, binding: nil)
        }
        guard !before.isEmpty || !selected.isEmpty || !after.isEmpty else {
            snapshot.captureReason = .captured
            return verifiedMetadata(snapshot, binding: metadataBinding, budget: budget)
        }
        let binding = InputContextBinding(
            focus: focus, identity: identity, selection: selection,
            revision: revision, configuration: budget.configuration
        )
        guard binding.matches(using: budget, recheckText: true) else {
            // A torn read must not leave text in a prompt after its destination proof failed.
            snapshot.captureReason = budget.expired ? .timeout : .targetChanged
            snapshot.controlCategory = .unknown
            snapshot.availability = .appOnly
            return .init(snapshot: snapshot, binding: nil)
        }
        snapshot.contextBeforeCursor = before
        snapshot.selectedText = selected
        snapshot.contextAfterCursor = after
        snapshot.wasTruncated = revision.wasTruncated
        snapshot.availability = .full
        snapshot.captureReason = .captured
        return .init(snapshot: snapshot, binding: binding)
    }

    /// Checks a metadata-only destination without reading its text or changing ordinary input.
    private static func verifiedMetadata(
        _ snapshot: IntelliSenseContextSnapshot, binding: InputContextBinding, budget: ContextCaptureBudget
    ) -> CapturedIntelliSenseContext {
        guard binding.matches(using: budget, recheckText: false) else {
            var degraded = snapshot
            degraded.captureReason = budget.expired ? .timeout : .targetChanged
            degraded.controlCategory = .unknown
            degraded.availability = .appOnly
            return .init(snapshot: degraded, binding: nil)
        }
        return .init(snapshot: snapshot, binding: binding)
    }

    /// Distinguishes an absent optional subrole from a failed protection metadata read.
    static func readOptionalSubrole(from element: AXUIElement, reader: ContextAXReader) -> String? {
        let result = reader.readAttribute(kAXSubroleAttribute, from: element)
        switch result.status {
        case .success: return result.value as? String ?? ""
        case .attributeUnsupported, .noValue: return ""
        default: return nil
        }
    }

    /// Refuses protected controls before requesting descriptions, selected text, or values.
    static func isProtectedControl(role: String, subrole: String) -> Bool {
        [role, subrole].contains {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }
    }

    /// Allows only classified text inputs; development tools require explicit chat metadata.
    static func allowsTextRead(appCategory: ApplicationCategory, controlCategory: InputControlCategory) -> Bool {
        guard appCategory != .terminal else { return false }
        switch controlCategory {
        case .singleLine, .multiLine, .search, .title: return true
        case .code, .terminal, .unknown: return false
        }
    }

    /// Classifies the focused control from accessibility metadata without reading its contents.
    ///
    /// Args:
    ///   role: Accessibility role.
    ///   subrole: Accessibility subrole.
    ///   title: Optional control title.
    ///   description: Optional control description.
    ///   identifier: Optional semantic identifier.
    ///   placeholder: Optional placeholder text.
    ///   help: Optional accessibility help.
    ///   appCategory: Broad application category used only as a conservative default.
    /// Returns:
    ///   A control category; unmarked editors in development applications remain code.
    static func classifyControl(
        role: String,
        subrole: String,
        title: String? = nil,
        description: String? = nil,
        identifier: String? = nil,
        placeholder: String? = nil,
        help: String? = nil,
        appCategory: ApplicationCategory
    ) -> InputControlCategory {
        let combined = [role, subrole, title, description, identifier, placeholder, help]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        if appCategory == .terminal || combined.contains("terminal") || combined.contains("终端") { return .terminal }
        if isProtectedControl(role: role, subrole: subrole) { return .unknown }
        let textRole = ["axtextarea", "axtextfield", "axcombobox", "axsearchfield"].contains(role.lowercased())
        if appCategory == .development {
            let codeMarkers = ["code editor", "source editor", "source code", "monaco-editor", "代码编辑", "源码"]
            if codeMarkers.contains(where: combined.contains) { return .code }
            let chatMarkers = [
                "chat input", "chat-input", "chat_input", "chatinput", "chattextbox", "chat composer", "chat-composer",
                "message input", "message-input", "message composer", "message-composer", "prompt input", "prompt-input",
                "ask codex", "message codex", "message claude", "ask copilot", "ask anything", "ask a follow-up",
                "ask a followup", "聊天输入", "消息输入", "输入消息", "发送消息", "向 codex", "向 claude",
            ]
            return textRole && chatMarkers.contains(where: combined.contains) ? .multiLine : .code
        }
        guard textRole else { return .unknown }
        if combined.contains("search") || combined.contains("搜索") { return .search }
        if combined.contains("title") { return .title }
        if combined.contains("textarea") || combined.contains("text area") { return .multiLine }
        if combined.contains("textfield") || combined.contains("text field") || role == "AXComboBox" { return .singleLine }
        return .unknown
    }

    /// Removes control characters while retaining normal multiline input and indentation.
    private static func sanitize(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
        })
    }
}

/// Transfers an immutable focus snapshot to the bounded worker without exposing it to serialization.
private struct ContextFocusReference: @unchecked Sendable {
    let focus: FocusedInputResolver.Snapshot?
}
