import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Binds an explicit recording to the same WeChat window when the editor is absent from AX.
struct WeChatHotkeyPasteTarget: TextDeliveryTarget, @unchecked Sendable {
    private static let bundleIdentifier = "com.tencent.xinWeChat"

    private let application: NSRunningApplication
    private let window: AXUIElement
    private let configuration: TextDeliveryConfiguration
    private var inputCountsAtStop: [UInt32]?

    static func capture(in application: NSRunningApplication?) -> Self? {
        guard let application, application.bundleIdentifier == bundleIdentifier,
              let configuration = try? TextDeliveryConfiguration.bundled(),
              let window = currentWindow(of: application, configuration: configuration) else { return nil }
        return Self(application: application, window: window, configuration: configuration)
    }

    /// Freezes ordinary keyboard and click counters once the user finishes the recording.
    func bindAtStop() -> Self? {
        guard matchesCurrentWindow() else { return nil }
        var target = self
        target.inputCountsAtStop = Self.inputCounts()
        return target
    }

    func acceptsMissingEditor(_ focus: FocusedInputResolver.Snapshot) -> Bool {
        focus.application.processIdentifier == application.processIdentifier
            && Self.permitsFallback(
                attemptedInWeChat: focus.application.bundleIdentifier == Self.bundleIdentifier,
                isForegroundFallback: focus.proof == .frontmostFallback,
                hasExactControl: focus.element != nil,
                lookup: focus.lookupDiagnostics
            )
    }

    /// The fallback applies only after the current window search completed without a focused editor.
    static func permitsFallback(
        attemptedInWeChat: Bool, isForegroundFallback: Bool, hasExactControl: Bool,
        lookup: InputDeliveryDiagnostics.FocusLookupSnapshot?
    ) -> Bool {
        attemptedInWeChat && isForegroundFallback && !hasExactControl
            && lookup?.source == .descendant && lookup?.failure == .noValue && lookup?.hasElement == false
    }

    func isCurrent() -> Bool {
        guard let inputCountsAtStop, matchesCurrentWindow() else { return false }
        return inputCountsAtStop == Self.inputCounts()
    }

    func observation() -> TextDeliveryObservation {
        .unavailable
    }

    func pasteUsingMenu(shouldDispatch: () -> Bool) -> TextDeliveryAttempt {
        .unavailable
    }

    func pasteUsingShortcut(shouldDispatch: () -> Bool) -> Bool {
        guard CGPreflightPostEventAccess(), isCurrent(),
              let focus = FocusedInputResolver.resolve(configuration: configuration), acceptsMissingEditor(focus),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            TextInjectionEngine.markAsSyntheticInput(event)
        }
        guard isCurrent(), shouldDispatch() else { return false }
        down.postToPid(application.processIdentifier)
        up.postToPid(application.processIdentifier)
        return true
    }

    private func matchesCurrentWindow() -> Bool {
        Self.currentWindow(of: application, configuration: configuration).map { CFEqual(window, $0) } == true
    }

    private static func currentWindow(
        of application: NSRunningApplication, configuration: TextDeliveryConfiguration
    ) -> AXUIElement? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), !application.isTerminated,
              isForeground(application) else { return nil }
        let root = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, Float(configuration.accessibilityTimeoutSeconds))
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = unsafeBitCast(value, to: AXUIElement.self)
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == application.processIdentifier else { return nil }
        return window
    }

    private static func isForeground(_ application: NSRunningApplication) -> Bool {
        let read = { NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    private static func inputCounts() -> [UInt32] {
        let events: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        return events.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
    }
}
