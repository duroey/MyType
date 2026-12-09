import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

/// Resolves the keyboard destination, including panels that do not activate their app.
enum FocusedInputResolver {
    enum Proof: Equatable {
        case system
        case floatingPanel
        case frontmostFallback
    }

    struct Snapshot {
        let application: NSRunningApplication
        let element: AXUIElement?
        let proof: Proof
        var floatingWindow: AXUIElement?
        var floatingWindowID: CGWindowID?
        var floatingWindowFrame: CGRect?
        var foregroundPID: pid_t?
        var lookupDiagnostics: InputDeliveryDiagnostics.FocusLookupSnapshot?
    }

    struct WebPage {
        fileprivate let element: AXUIElement
        let url: URL

        func isSameElement(as control: AXUIElement) -> Bool {
            CFEqual(element, control)
        }

        func isCurrent(configuration: TextDeliveryConfiguration) -> Bool {
            Reader(configuration: configuration).url(of: element) == url
        }
    }

    struct RevalidationEvidence {
        let proof: Proof
        let ownerMatches: Bool
        let elementsMatch: Bool
        var representsContainer = false
    }

    /// Metadata required before an inactive application's control can own input.
    struct PanelEvidence {
        var ownerMatches = false
        var windowMatches = false
        var matchingWindowCount = 0
        var focusedWindowMatches = false
        var controlIsFocused = false
        var controlIsEditable = false
        var controlIsSecure = false
        var controlIsEnabled = true
        var controlIsInsideWindow = false
        var hitTestMatches = false
    }

    private enum PanelLookup {
        case found(Snapshot)
        case absent
        case unconfirmed
    }

    private struct FocusContainer {
        let element: AXUIElement
        let kind: FocusedInputRecovery.ContainerKind
    }

    private struct WeChatFocusHint: @unchecked Sendable {
        let id = UUID()
        let pid: pid_t
        let window: AXUIElement
        var element: AXUIElement
        let source: InputDeliveryDiagnostics.FocusLookupSource
        var lastSeenAt = ProcessInfo.processInfo.systemUptime
    }

    private static let weChatFocusHint = OSAllocatedUnfairLock<WeChatFocusHint?>(initialState: nil)
    private static let defaultConfiguration = (try? TextDeliveryConfiguration.bundled()) ?? .init()

    static func clearWeChatFocusHint() {
        weChatFocusHint.withLock { $0 = nil }
    }

    static func rememberWeChatFocusNotification(_ element: AXUIElement) {
        guard let application = foregroundWeChat() else { return }
        rememberWeChatFocusHint(
            element, from: application, source: .notification, reader: Reader(configuration: defaultConfiguration)
        )
    }

    /// Uses the topmost accessibility object under a normal user click, without moving the cursor.
    static func rememberWeChatClick(at point: CGPoint) {
        guard let application = foregroundWeChat() else { return }
        clearWeChatFocusHint()
        let reader = Reader(configuration: defaultConfiguration)
        let system = AXUIElementCreateSystemWide()
        reader.setTimeout(on: system)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element, !reader.expired else { return }
        rememberWeChatFocusHint(element, from: application, source: .click, reader: reader)
    }

    private static func foregroundWeChat() -> NSRunningApplication? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let application = frontmostApplication(), !application.isTerminated,
              application.bundleIdentifier == WeChatHotkeyPasteTarget.bundleIdentifier else { return nil }
        return application
    }

    private static func rememberWeChatFocusHint(
        _ element: AXUIElement, from application: NSRunningApplication,
        source: InputDeliveryDiagnostics.FocusLookupSource, reader: Reader
    ) {
        let pid = application.processIdentifier
        guard self.application(owning: element)?.processIdentifier == pid,
              let window = reader.element(kAXFocusedWindowAttribute, from: AXUIElementCreateApplication(pid)),
              self.application(owning: window)?.processIdentifier == pid,
              foregroundWeChat()?.processIdentifier == pid else { return }
        if source == .notification, (try? reader.focusState(of: element, within: window, owner: pid).get()) != .eligible {
            // Generic app or window notifications should not replace a clicked control.
            return
        }
        guard foregroundWeChat()?.processIdentifier == pid else { return }
        let hint = WeChatFocusHint(pid: pid, window: window, element: element, source: source)
        weChatFocusHint.withLock { $0 = hint }
    }

    /// A click or notification seeds the search. Only live keyboard focus on its editor grants access.
    private static func recoverWeChatFocusHint(
        in application: NSRunningApplication, app: AXUIElement,
        configuration: TextDeliveryConfiguration, container: FocusContainer? = nil
    ) -> Snapshot? {
        guard application.bundleIdentifier == WeChatHotkeyPasteTarget.bundleIdentifier,
              let hint = weChatFocusHint.withLock({ $0 }), hint.pid == application.processIdentifier,
              !IsSecureEventInputEnabled() else { return nil }
        var confirmed = false
        defer {
            // Keep a just-captured hint through the next ordinary focus probe.
            if !confirmed {
                weChatFocusHint.withLock {
                    if let current = $0, current.id == hint.id,
                       ProcessInfo.processInfo.systemUptime - current.lastSeenAt > 1 {
                        $0 = nil
                    }
                }
            }
        }
        var hintConfiguration = configuration
        hintConfiguration.maximumFocusResolutionSeconds = min(
            configuration.maximumFocusResolutionSeconds, configuration.accessibilityTimeoutSeconds * 2
        )
        let reader = Reader(configuration: hintConfiguration)
        guard reader.element(kAXFocusedWindowAttribute, from: app).map({ CFEqual($0, hint.window) }) == true else { return nil }
        let editor = FocusedInputRecovery.focusedAncestor(
            from: hint.element, maximumDepth: reader.configuration.maximumFocusSearchDepth,
            inspect: { reader.focusHintState(of: $0, within: hint.window, owner: hint.pid) },
            parent: { reader.element(kAXParentAttribute, from: $0) }
        )
        guard let editor else { return nil }
        if let container {
            switch container.kind {
            case .application: break
            case .window:
                guard CFEqual(container.element, hint.window) else { return nil }
            case .subtree:
                guard CFEqual(container.element, editor) || reader.isDescendant(editor, of: container.element) else { return nil }
            }
        }
        guard reader.attribute(kAXFocusedAttribute, from: editor) as? Bool == true,
              reader.element(kAXFocusedWindowAttribute, from: app).map({ CFEqual($0, hint.window) }) == true,
              foregroundWeChat()?.processIdentifier == hint.pid
        else { return nil }
        confirmed = weChatFocusHint.withLock {
            guard $0?.id == hint.id else { return false }
            $0?.element = editor
            $0?.lastSeenAt = ProcessInfo.processInfo.systemUptime
            return true
        }
        guard confirmed else { return nil }
        return Snapshot(application: application, element: editor, proof: .frontmostFallback,
                        lookupDiagnostics: .init(source: hint.source, hasElement: true))
    }

    /// Resolves the current destination using the bundled bounds.
    ///
    /// Returns:
    ///   A positively identified input owner, a foreground fallback, or nil when ambiguous.
    static func resolve() -> Snapshot? {
        resolve(configuration: defaultConfiguration)
    }

    /// Resolves focus without reading any input text or activating an application.
    ///
    /// Args:
    ///   configuration: Limits for individual AX calls and the overall panel search.
    /// Returns:
    ///   The current keyboard destination; an unconfirmed floating panel fails closed.
    static func resolve(configuration: TextDeliveryConfiguration) -> Snapshot? {
        let frontmost = frontmostApplication()
        guard AXIsProcessTrusted() else {
            return frontmost.map {
                Snapshot(application: $0, element: nil, proof: .frontmostFallback,
                         lookupDiagnostics: .init(failure: .untrusted))
            }
        }
        let reader = Reader(configuration: configuration)
        let system = AXUIElementCreateSystemWide()
        if let focused = reader.element("AXFocusedUIElement", from: system),
           let application = application(owning: focused) {
            if application.processIdentifier == frontmost?.processIdentifier,
               application.bundleIdentifier != Bundle.main.bundleIdentifier,
               let container = reader.focusContainer(of: focused) {
                let app = AXUIElementCreateApplication(application.processIdentifier)
                let recovery = recoverFocusedWindow(
                    application: application, app: app, reader: reader, container: container,
                    applicationFocus: reader.element("AXFocusedUIElement", from: app)
                )
                guard frontmostApplication()?.processIdentifier == application.processIdentifier,
                      !application.isTerminated else { return nil }
                if recovery.element == nil,
                   let hinted = recoverWeChatFocusHint(in: application, app: app, configuration: configuration, container: container) {
                    return hinted
                }
                return Snapshot(
                    application: application, element: recovery.element ?? focused,
                    proof: recovery.element == nil ? .system : .frontmostFallback,
                    lookupDiagnostics: recovery.diagnostics
                )
            }
            return Snapshot(application: application, element: focused, proof: .system,
                            lookupDiagnostics: .init(source: .system, hasElement: true))
        }
        // Request the foreground app's accessibility tree before a panel search can
        // exhaust this pass. The flag alone never authorizes a keyboard destination.
        let activation: FocusAccessibilityActivation.Outcome
        if let frontmost, !frontmost.isTerminated, !reader.expired,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            activation = FocusAccessibilityActivation.shared.request(
                for: frontmost, configuration: configuration,
                timeout: min(configuration.accessibilityTimeoutSeconds, reader.remaining)
            )
        } else {
            activation = .notRequested
        }
        switch floatingPanel(reader: reader, system: system) {
        case .found(let snapshot): return snapshot
        case .unconfirmed: return nil
        case .absent:
            guard let frontmost, !frontmost.isTerminated else { return nil }
            let app = AXUIElementCreateApplication(frontmost.processIdentifier)
            var recovery = FocusedInputRecovery.recover(
                readApplication: {
                    guard frontmostApplication()?.processIdentifier == frontmost.processIdentifier else {
                        return .failure(.targetChanged)
                    }
                    return reader.elementResult("AXFocusedUIElement", from: app).flatMap { element in
                        guard application(owning: element)?.processIdentifier == frontmost.processIdentifier else {
                            return .failure(.targetChanged)
                        }
                        return .success(element)
                    }
                },
                activate: {
                    if activation != .notRequested { return activation }
                    guard !reader.expired else { return .notRequested }
                    return FocusAccessibilityActivation.shared.request(
                        for: frontmost, configuration: configuration,
                        timeout: min(configuration.accessibilityTimeoutSeconds, reader.remaining)
                    )
                },
                recoverWindow: { recoverFocusedWindow(application: frontmost, app: app, reader: reader) },
                recoverContainer: { element in
                    guard let container = reader.focusContainer(of: element) else { return nil }
                    return recoverFocusedWindow(application: frontmost, app: app, reader: reader, container: container)
                }
            )
            if activation != .notRequested { recovery.diagnostics.activation = activation }
            guard frontmostApplication()?.processIdentifier == frontmost.processIdentifier,
                  !frontmost.isTerminated else { return nil }
            if recovery.element == nil,
               let hinted = recoverWeChatFocusHint(in: frontmost, app: app, configuration: configuration) { return hinted }
            return Snapshot(
                application: frontmost, element: recovery.element, proof: .frontmostFallback,
                lookupDiagnostics: recovery.diagnostics
            )
        }
    }

    /// Returns the app owning current keyboard focus, rather than the menu bar alone.
    static func currentApplication() -> NSRunningApplication? {
        resolve()?.application
    }

    /// Reads the outermost web area that contains the focused control.
    static func webPage(for focus: Snapshot, configuration: TextDeliveryConfiguration) -> WebPage? {
        guard AXIsProcessTrusted(), var current = focus.element else { return nil }
        let reader = Reader(configuration: configuration)
        var webArea: AXUIElement?
        for _ in 0...configuration.maximumFocusSearchDepth {
            switch reader.attribute(kAXRoleAttribute, from: current) as? String {
            case kAXWindowRole, kAXApplicationRole:
                guard let webArea, let url = reader.url(of: webArea) else { return nil }
                return WebPage(element: webArea, url: url)
            case "AXWebArea":
                webArea = current
            case nil:
                return nil
            default:
                break
            }
            guard let parent = reader.element(kAXParentAttribute, from: current) else { return nil }
            current = parent
        }
        return nil
    }

    /// Revalidates the original destination before reading or sending to its control.
    ///
    /// Args:
    ///   snapshot: Original input owner and exact control, when exposed.
    ///   configuration: Bounds shared with the delivery operation.
    /// Returns:
    ///   True only while the original target retains sufficient focus evidence.
    static func isCurrent(
        _ snapshot: Snapshot,
        configuration: TextDeliveryConfiguration
    ) -> Bool {
        guard !snapshot.application.isTerminated else { return false }
        let reader = Reader(configuration: configuration)
        if snapshot.proof == .floatingPanel {
            return revalidatePanel(snapshot, reader: reader)
        }
        let system = AXUIElementCreateSystemWide()
        return revalidateDestination(
            originalProof: snapshot.proof, originalHasElement: snapshot.element != nil,
            readSystemEvidence: {
                guard let current = reader.element("AXFocusedUIElement", from: system) else { return nil }
                let ownerMatches = application(owning: current)?.processIdentifier == snapshot.application.processIdentifier
                let elementsMatch = snapshot.element.map { CFEqual($0, current) } ?? false
                let representsContainer = snapshot.element != nil && ownerMatches && !elementsMatch
                    && frontmostApplication()?.processIdentifier == snapshot.application.processIdentifier
                    && reader.focusContainer(of: current) != nil
                return RevalidationEvidence(
                    proof: .system, ownerMatches: ownerMatches, elementsMatch: elementsMatch,
                    representsContainer: representsContainer
                )
            },
            resolveFallbackEvidence: {
                guard !reader.expired else { return nil }
                var fallbackConfiguration = configuration
                fallbackConfiguration.maximumFocusResolutionSeconds = reader.deadline - ProcessInfo.processInfo.systemUptime
                guard let current = resolve(configuration: fallbackConfiguration) else { return nil }
                return RevalidationEvidence(
                    proof: current.proof,
                    ownerMatches: current.application.processIdentifier == snapshot.application.processIdentifier,
                    elementsMatch: snapshot.element.flatMap { original in
                        current.element.map { CFEqual(original, $0) }
                    } ?? false
                )
            }
        )
    }

    /// Uses fallback proof when the system query gives no exact control for the same owner.
    ///
    /// Args:
    ///   originalProof: Original keyboard destination's evidence.
    ///   originalHasElement: Whether the destination included an exact control.
    ///   readSystemEvidence: Current system-wide owner and control comparison.
    ///   resolveFallbackEvidence: Fresh bounded resolution, returning nil for ambiguous panels.
    ///
    /// Returns:
    ///   Whether fresh evidence still proves the original destination.
    static func revalidateDestination(
        originalProof: Proof, originalHasElement: Bool,
        readSystemEvidence: () -> RevalidationEvidence?,
        resolveFallbackEvidence: () -> RevalidationEvidence?
    ) -> Bool {
        if let evidence = readSystemEvidence(),
           !evidence.representsContainer || !evidence.ownerMatches || evidence.elementsMatch || !originalHasElement {
            return retainsDestination(
                originalProof: originalProof, currentProof: evidence.proof,
                ownerMatches: evidence.ownerMatches, originalHasElement: originalHasElement,
                elementsMatch: evidence.elementsMatch
            )
        }
        guard originalProof != .floatingPanel, let evidence = resolveFallbackEvidence() else { return false }
        return retainsDestination(
            originalProof: originalProof, currentProof: evidence.proof,
            ownerMatches: evidence.ownerMatches, originalHasElement: originalHasElement,
            elementsMatch: evidence.elementsMatch
        )
    }

    /// Revalidates an input snapshot with the bundled focus limits.
    static func isCurrent(_ snapshot: Snapshot) -> Bool {
        isCurrent(snapshot, configuration: defaultConfiguration)
    }

    /// Keeps unavailable normal-app AX metadata distinct from lost floating-panel proof.
    ///
    /// Args:
    ///   originalProof: Evidence captured for the intended destination.
    ///   currentProof: Evidence currently available for the same app.
    ///   ownerMatches: Whether both snapshots identify the same process.
    ///   originalHasElement: Whether a precise control was originally captured.
    ///   elementsMatch: Whether the original and current AX controls are equal.
    /// Returns:
    ///   Whether the destination remains safe for this operation.
    static func retainsDestination(
        originalProof: Proof, currentProof: Proof, ownerMatches: Bool,
        originalHasElement: Bool, elementsMatch: Bool
    ) -> Bool {
        guard ownerMatches else { return false }
        if originalProof == .floatingPanel {
            return currentProof != .frontmostFallback && originalHasElement && elementsMatch
        }
        return originalHasElement ? elementsMatch : currentProof != .floatingPanel
    }

    /// Requires independent window, explicit focus, and visible hit-test evidence together.
    ///
    /// Args:
    ///   evidence: Metadata collected without reading the control's contents.
    /// Returns:
    ///   True only for a uniquely bound, visible, non-secure editable control.
    static func validatesPanel(_ evidence: PanelEvidence) -> Bool {
        evidence.ownerMatches && evidence.windowMatches && evidence.matchingWindowCount == 1
            && evidence.focusedWindowMatches && evidence.controlIsFocused
            && evidence.controlIsEditable && !evidence.controlIsSecure
            && evidence.controlIsEnabled && evidence.controlIsInsideWindow && evidence.hitTestMatches
    }

    /// Recovers only explicit focus in the same foreground application's focused window.
    ///
    /// Args:
    ///   application: Live foreground process captured for this resolution pass.
    ///   app: Accessibility application object for that same process.
    ///   reader: Shared deadline and per-call bounds.
    ///   container: Structural object to which the existing focus report is scoped.
    ///   applicationFocus: Fresh application-level focus reported after observing a container.
    /// Returns:
    ///   One positively focused editor, or the category that prevented confirmation.
    private static func recoverFocusedWindow(
        application: NSRunningApplication, app: AXUIElement, reader: Reader,
        container: FocusContainer? = nil, applicationFocus: AXUIElement? = nil
    ) -> FocusedInputRecovery.Resolution<AXUIElement> {
        typealias Failure = InputDeliveryDiagnostics.FocusLookupFailure
        let window: AXUIElement
        switch reader.elementResult("AXFocusedWindow", from: app) {
        case .success(let value): window = value
        case .failure(let failure):
            return .init(element: nil, diagnostics: .init(source: .window, failure: failure))
        }
        let pid = application.processIdentifier
        guard self.application(owning: window)?.processIdentifier == pid else {
            return .init(element: nil, diagnostics: .init(source: .window, failure: .targetChanged))
        }
        let root: AXUIElement
        if let container, container.kind != .application {
            if container.kind == .window {
                guard CFEqual(container.element, window) else {
                    return .init(element: nil, diagnostics: .init(source: .window, failure: .targetChanged))
                }
            } else {
                guard reader.element("AXWindow", from: container.element).map({ CFEqual($0, window) }) == true else {
                    return .init(element: nil, diagnostics: .init(source: .window, failure: .targetChanged))
                }
            }
            root = container.element
        } else {
            root = window
        }
        let rootIsWindow = CFEqual(root, window)
        let revalidate: (AXUIElement) -> Result<Bool, Failure> = { element in
            guard !application.isTerminated, frontmostApplication()?.processIdentifier == pid else {
                return .failure(.targetChanged)
            }
            switch reader.elementResult("AXFocusedWindow", from: app) {
            case .failure(let error): return .failure(error)
            case .success(let current) where !CFEqual(current, window): return .failure(.targetChanged)
            case .success: break
            }
            return reader.focusState(of: element, within: window, owner: pid).flatMap { state in
                if state == .blocked { return .failure(.unsupported) }
                guard state == .eligible else { return .success(false) }
                guard rootIsWindow || reader.isDescendant(element, of: root) else { return .failure(.targetChanged) }
                return .success(true)
            }
        }
        let isContainer = { (element: AXUIElement) in
            CFEqual(element, window) || container.map { CFEqual(element, $0.element) } == true
        }
        if let element = applicationFocus, !isContainer(element) {
            switch revalidate(element) {
            case .success(true):
                return .init(element: element, diagnostics: .init(source: .application, hasElement: true))
            case .failure(let failure):
                return .init(element: nil, diagnostics: .init(source: .application, failure: failure))
            case .success(false): break
            }
        }
        switch reader.elementResult("AXFocusedUIElement", from: window) {
        case .success(let element) where !isContainer(element):
            switch revalidate(element) {
            case .success(true):
                return .init(element: element, diagnostics: .init(source: .window, hasElement: true))
            case .failure(let failure):
                return .init(element: nil, diagnostics: .init(source: .window, failure: failure))
            case .success(false): break
            }
        case .success: break
        case .failure(let failure) where !failure.isAbsent:
            return .init(element: nil, diagnostics: .init(source: .window, failure: failure))
        case .failure: break
        }
        let search = FocusedInputRecovery.search(
            root: ElementIdentity(root),
            maximumNodes: reader.configuration.maximumFocusSearchNodes,
            maximumDepth: reader.configuration.maximumFocusSearchDepth,
            isExpired: { reader.expired },
            inspect: { node in
                if CFEqual(node.element, root) { return .success(.unfocused) }
                return reader.focusState(of: node.element, within: window, owner: pid)
            },
            children: { node, limit in reader.children(of: node.element, maximumCount: limit).map { $0.map(ElementIdentity.init) } },
            revalidate: { revalidate($0.element) }
        )
        switch search {
        case .success(let found):
            return .init(element: found.element, diagnostics: .init(source: .descendant, hasElement: true))
        case .failure(let failure):
            return .init(element: nil, diagnostics: .init(source: .descendant, failure: failure))
        }
    }

    /// Uses AX identity for cycle detection without retaining names, values or descriptions.
    private struct ElementIdentity: Hashable {
        let element: AXUIElement

        /// Wraps one reference used only for this bounded search pass.
        init(_ element: AXUIElement) { self.element = element }

        /// Matches two references to the same accessibility object.
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }

        /// Hashes the accessibility object's opaque identity.
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    /// Rechecks one already identified panel without enumerating unrelated apps or windows.
    private static func revalidatePanel(_ snapshot: Snapshot, reader: Reader) -> Bool {
        guard let original = snapshot.element, let window = snapshot.floatingWindow,
              let windowID = snapshot.floatingWindowID, let expectedFrame = snapshot.floatingWindowFrame,
              frontmostApplication()?.processIdentifier == snapshot.foregroundPID else { return false }
        let system = AXUIElementCreateSystemWide()
        if let focused = reader.element("AXFocusedUIElement", from: system), !CFEqual(focused, original) {
            return false
        }
        let app = AXUIElementCreateApplication(snapshot.application.processIdentifier)
        guard reader.element("AXFocusedUIElement", from: app).map({ CFEqual($0, original) }) == true,
              reader.attribute("AXFocused", from: original) as? Bool == true,
              reader.element("AXWindow", from: original).map({ CFEqual($0, window) }) == true,
              reader.element("AXFocusedWindow", from: app).map({ CFEqual($0, window) }) == true,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let entry = windows.first,
              entry[kCGWindowNumber as String] as? CGWindowID == windowID,
              entry[kCGWindowOwnerPID as String] as? pid_t == snapshot.application.processIdentifier,
              entry[kCGWindowIsOnscreen as String] as? Bool == true,
              let value = entry[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: value as CFDictionary),
              boundsMatch(bounds, expectedFrame, tolerance: reader.configuration.focusWindowMatchTolerance),
              let frame = reader.frame(of: original), validBounds(frame), bounds.contains(frame),
              !reader.expired else { return false }
        reader.setTimeout(on: system)
        var hit: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(system, Float(frame.midX), Float(frame.midY), &hit)
        return result == .success && hit.map { CFEqual($0, original) } == true
            && !reader.expired && reader.attribute("AXFocused", from: original) as? Bool == true
    }

    /// Examines only visible elevated windows, with no traversal of arbitrary text fields.
    private static func floatingPanel(reader: Reader, system: AXUIElement) -> PanelLookup {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return .unconfirmed }
        var candidates = 0
        for entry in windows {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer > 0,
                  let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  app.activationPolicy != .prohibited,
                  let boundsValue = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsValue as CFDictionary),
                  validBounds(bounds),
                  bounds.width >= reader.configuration.minimumFloatingWindowDimension,
                  bounds.height >= reader.configuration.minimumFloatingWindowDimension
            else { continue }
            candidates += 1
            guard candidates <= reader.configuration.maximumFocusWindowCandidates, !reader.expired else {
                return .unconfirmed
            }
            let axApp = AXUIElementCreateApplication(pid)
            guard let focused = reader.element("AXFocusedUIElement", from: axApp),
                  let window = reader.element("AXWindow", from: focused),
                  let frame = reader.frame(of: window),
                  boundsMatch(frame, bounds, tolerance: reader.configuration.focusWindowMatchTolerance)
            else { continue }
            let role = reader.attribute("AXRole", from: focused) as? String ?? ""
            let controlSubrole = reader.attribute("AXSubrole", from: focused) as? String ?? ""
            let editable = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role)
            guard editable else { continue }
            // A tooltip or notification is not keyboard-focus evidence. Only a control
            // explicitly focused inside this visible elevated window becomes a candidate.
            guard reader.attribute("AXFocused", from: focused) as? Bool == true else { continue }
            guard let appWindows = reader.attribute("AXWindows", from: axApp) as? [AXUIElement],
                  appWindows.count <= reader.configuration.maximumFocusWindowCandidates else { return .unconfirmed }
            let matches = appWindows.filter { candidate in
                guard let frame = reader.frame(of: candidate) else { return false }
                return boundsMatch(frame, bounds, tolerance: reader.configuration.focusWindowMatchTolerance)
            }
            guard !reader.expired, matches.count == 1, matches.first.map({ CFEqual($0, window) }) == true else {
                return .unconfirmed
            }
            var evidence = PanelEvidence()
            evidence.ownerMatches = application(owning: focused)?.processIdentifier == pid
            evidence.windowMatches = true
            evidence.matchingWindowCount = matches.count
            evidence.focusedWindowMatches = reader.element("AXFocusedWindow", from: axApp).map {
                CFEqual($0, window)
            } ?? false
            evidence.controlIsFocused = reader.attribute("AXFocused", from: focused) as? Bool == true
            evidence.controlIsEditable = editable && reader.attribute("AXEditable", from: focused) as? Bool != false
            evidence.controlIsSecure = [role, controlSubrole].contains {
                $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
            }
            evidence.controlIsEnabled = reader.attribute("AXEnabled", from: focused) as? Bool != false
            guard let controlFrame = reader.frame(of: focused) else { return .unconfirmed }
            evidence.controlIsInsideWindow = validBounds(controlFrame) && bounds.contains(controlFrame)
            guard evidence.controlIsInsideWindow, !reader.expired else { return .unconfirmed }
            var hit: AXUIElement?
            reader.setTimeout(on: system)
            let result = AXUIElementCopyElementAtPosition(system, Float(controlFrame.midX), Float(controlFrame.midY), &hit)
            evidence.hitTestMatches = result == .success && hit.map { CFEqual($0, focused) } == true
            guard validatesPanel(evidence), !reader.expired,
                  reader.attribute("AXFocused", from: focused) as? Bool == true,
                  reader.element("AXFocusedUIElement", from: axApp).map({ CFEqual($0, focused) }) == true
            else { return .unconfirmed }
            return .found(Snapshot(
                application: app, element: focused, proof: .floatingPanel,
                floatingWindow: window, floatingWindowID: windowID,
                floatingWindowFrame: bounds, foregroundPID: frontmostApplication()?.processIdentifier,
                lookupDiagnostics: .init(source: .floatingPanel, hasElement: true)
            ))
        }
        return reader.expired ? .unconfirmed : .absent
    }

    /// Rejects invalid geometry before hit-testing an exact visible control.
    private static func validBounds(_ bounds: CGRect) -> Bool {
        [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite)
            && bounds.width > 0 && bounds.height > 0
    }

    /// Matches AX and WindowServer rectangles within a configured point tolerance.
    private static func boundsMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: Double) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
    }

    /// Gets an AX element's owning process without inspecting its text.
    private static func application(owning element: AXUIElement) -> NSRunningApplication? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return app
    }

    /// Reads AppKit's foreground app on its owning thread.
    private static func frontmostApplication() -> NSRunningApplication? {
        let read = { NSWorkspace.shared.frontmostApplication }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    /// Bounds AX requests by both a per-call timeout and a shared search deadline.
    private struct Reader {
        typealias Failure = InputDeliveryDiagnostics.FocusLookupFailure
        let configuration: TextDeliveryConfiguration
        let deadline: TimeInterval
        var expired: Bool { ProcessInfo.processInfo.systemUptime >= deadline }
        var remaining: TimeInterval { max(0, deadline - ProcessInfo.processInfo.systemUptime) }

        /// Starts one bounded resolution pass.
        init(configuration: TextDeliveryConfiguration) {
            self.configuration = configuration
            deadline = ProcessInfo.processInfo.systemUptime + configuration.maximumFocusResolutionSeconds
        }

        /// Applies the smaller of the remaining budget and the per-request timeout.
        func setTimeout(on element: AXUIElement) {
            let remaining = max(Double(Float.leastNormalMagnitude), deadline - ProcessInfo.processInfo.systemUptime)
            AXUIElementSetMessagingTimeout(element, Float(min(configuration.accessibilityTimeoutSeconds, remaining)))
        }

        /// Reads an attribute only while the common deadline remains open.
        func attribute(_ name: String, from element: AXUIElement) -> CFTypeRef? {
            try? read(name, from: element).get()
        }

        func url(of element: AXUIElement) -> URL? {
            let value = attribute(kAXURLAttribute, from: element)
            return (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
        }

        /// Preserves fixed AX errors while respecting the shared deadline.
        func read(_ name: String, from element: AXUIElement) -> Result<CFTypeRef, Failure> {
            guard !expired else { return .failure(.deadlineExceeded) }
            setTimeout(on: element)
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            guard !expired else { return .failure(.deadlineExceeded) }
            guard result == .success else { return .failure(Self.failure(for: result)) }
            guard let value else { return .failure(.noValue) }
            return .success(value)
        }

        /// Converts optional metadata without turning a timeout into a missing attribute.
        func optional<Value>(_ name: String, from element: AXUIElement, as type: Value.Type) -> Result<Value?, Failure> {
            switch read(name, from: element) {
            case .success(let value):
                guard let typed = value as? Value else { return .failure(.invalidValue) }
                return .success(typed)
            case .failure(let error) where error.isAbsent: return .success(nil)
            case .failure(let error): return .failure(error)
            }
        }

        /// Reads only genuine AX objects, preserving missing and failed-query categories.
        func elementResult(_ name: String, from element: AXUIElement) -> Result<AXUIElement, Failure> {
            read(name, from: element).flatMap { value in
                guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return .failure(.invalidValue) }
                return .success(unsafeBitCast(value, to: AXUIElement.self))
            }
        }

        /// Recognizes a structural focus report without inspecting input text.
        func focusContainer(of element: AXUIElement) -> FocusContainer? {
            let role = attribute("AXRole", from: element) as? String
            guard let kind = FocusedInputRecovery.ContainerKind(role: role) else { return nil }
            do {
                let subrole = try optional("AXSubrole", from: element, as: String.self).get()
                let enabled = try optional("AXEnabled", from: element, as: Bool.self).get()
                let editable = try optional("AXEditable", from: element, as: Bool.self).get()
                guard FocusedInputRecovery.acceptsContainerFallback(
                    subrole: subrole, isEnabled: enabled, isEditable: editable
                ) else { return nil }
                return FocusContainer(element: element, kind: kind)
            } catch { return nil }
        }

        /// Rechecks the selected editor's ancestry within the original focus container.
        func isDescendant(_ element: AXUIElement, of root: AXUIElement) -> Bool {
            guard configuration.maximumFocusSearchDepth > 0 else { return false }
            var current = element
            for _ in 0..<configuration.maximumFocusSearchDepth {
                guard let parent = self.element("AXParent", from: current) else { return false }
                if CFEqual(parent, root) { return true }
                current = parent
            }
            return false
        }

        /// Reads a bounded child array and rejects truncation before claiming uniqueness.
        func children(of element: AXUIElement, maximumCount: Int) -> Result<[AXUIElement], Failure> {
            guard !expired else { return .failure(.deadlineExceeded) }
            setTimeout(on: element)
            var count: CFIndex = 0
            let countResult = AXUIElementGetAttributeValueCount(element, "AXChildren" as CFString, &count)
            guard !expired else { return .failure(.deadlineExceeded) }
            if countResult == .attributeUnsupported || countResult == .noValue { return .success([]) }
            guard countResult == .success else { return .failure(Self.failure(for: countResult)) }
            guard count >= 0, count <= maximumCount else { return .failure(.budgetExceeded) }
            guard count > 0 else { return .success([]) }
            var values: CFArray?
            setTimeout(on: element)
            let result = AXUIElementCopyAttributeValues(element, "AXChildren" as CFString, 0, maximumCount, &values)
            guard !expired else { return .failure(.deadlineExceeded) }
            guard result == .success else { return .failure(Self.failure(for: result)) }
            guard let children = values as? [AXUIElement], children.count == count else { return .failure(.invalidValue) }
            return .success(children)
        }

        /// Requires explicit focus, the same process/window and known non-secure editing metadata.
        func focusState(of element: AXUIElement, within window: AXUIElement, owner pid: pid_t) -> Result<FocusedInputRecovery.FocusState, Failure> {
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success else { return .failure(.invalidElement) }
            guard owner == pid else { return .failure(.targetChanged) }
            do {
                guard try optional("AXFocused", from: element, as: Bool.self).get() == true else { return .success(.unfocused) }
                let role = try optional("AXRole", from: element, as: String.self).get()
                let subrole = try optional("AXSubrole", from: element, as: String.self).get()
                let enabled = try optional("AXEnabled", from: element, as: Bool.self).get()
                let editable = try optional("AXEditable", from: element, as: Bool.self).get()
                let state = FocusedInputRecovery.focusedState(
                    role: role, subrole: subrole, isEnabled: enabled, isEditable: editable
                )
                guard state == .eligible else { return .success(state) }
                let actualWindow = try elementResult("AXWindow", from: element).get()
                guard CFEqual(actualWindow, window) else { return .failure(.targetChanged) }
                return .success(.eligible)
            } catch { return .failure(error) }
        }

        /// Stops at a protected control or at the edge of the captured window.
        func focusHintState(of element: AXUIElement, within window: AXUIElement, owner pid: pid_t)
            -> Result<FocusedInputRecovery.FocusState, Failure> {
            guard !CFEqual(element, window) else { return .success(.blocked) }
            switch focusState(of: element, within: window, owner: pid) {
            case .success(.unfocused):
                do {
                    let role = try optional(kAXRoleAttribute, from: element, as: String.self).get()
                    let subrole = try optional(kAXSubroleAttribute, from: element, as: String.self).get()
                    let protected = TextInputControlEligibility.isProtectedRole(role)
                        || TextInputControlEligibility.isProtectedRole(subrole)
                    return .success(protected ? .blocked : .unfocused)
                } catch { return .failure(error) }
            case let result:
                return result
            }
        }

        /// Maps AX status codes to bounded diagnostic values instead of arbitrary messages.
        static func failure(for error: AXError) -> Failure {
            switch error {
            case .noValue: return .noValue
            case .attributeUnsupported, .notImplemented: return .unsupported
            case .cannotComplete: return .cannotComplete
            case .invalidUIElement: return .invalidElement
            case .apiDisabled: return .untrusted
            default: return .failed
            }
        }

        /// Returns only genuine accessibility elements, never unchecked casts.
        func element(_ name: String, from element: AXUIElement) -> AXUIElement? {
            guard let value = attribute(name, from: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }

        /// Reads a control or window rectangle without requesting its value or title.
        func frame(of element: AXUIElement) -> CGRect? {
            guard let point = attribute("AXPosition", from: element), CFGetTypeID(point) == AXValueGetTypeID(),
                  let size = attribute("AXSize", from: element), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var dimensions = CGSize.zero
            guard AXValueGetValue(unsafeBitCast(point, to: AXValue.self), .cgPoint, &origin),
                  AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions) else { return nil }
            return CGRect(origin: origin, size: dimensions)
        }
    }
}
