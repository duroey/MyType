import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Opens an existing conversation through the verified app's own accessibility controls.
enum AntigravityAccessibilityNavigator {
    private struct WindowSnapshot {
        var displaysConversation = false
        var conversationLink: AXUIElement?
        var hasNativePage = false
        var searchButton: AXUIElement?
        var searchField: AXUIElement?
        var matchingPickerItem: AXUIElement?
        var ambiguousPickerItems = false
    }

    /// Activates the signed app and opens its exact local conversation link.
    ///
    /// Args:
    ///   sessionID: Selected local conversation, verified against the native summary catalog.
    ///   searchTitle: Unambiguous native title for finding a conversation outside the visible sidebar.
    ///   endpoint: Verified Antigravity application and language server connection.
    ///   configuration: Bounds for window discovery, traversal, and navigation confirmation.
    /// Raises:
    ///   Error: The window, conversation link, or displayed destination cannot be verified.
    static func open(sessionID: String, searchTitle: String?, endpoint: AntigravityLocalRuntime.Endpoint,
                     configuration: AgentNotificationConfiguration) async throws {
        try AntigravityLocalRuntime.requireAccess()
        guard AXIsProcessTrusted(), endpoint.isCurrent() else { throw AntigravityRuntimeError.navigationUnavailable }
        try await MainActor.run {
            try AntigravityLocalRuntime.requireAccess()
            guard let app = NSRunningApplication(processIdentifier: endpoint.appProcessID),
                  app.bundleIdentifier == "com.google.antigravity",
                  app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == endpoint.applicationURL,
                  app.isActive || app.activate(options: []) else {
                throw AntigravityRuntimeError.navigationUnavailable
            }
        }

        let application = AXUIElementCreateApplication(endpoint.appProcessID)
        AXUIElementSetMessagingTimeout(application, Float(configuration.socketPollSeconds))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(configuration.ioTimeoutSeconds * Double(configuration.maximumSnapshotRetries))
        var pressed = false
        var openedPicker = false
        var enteredSearch = false
        while clock.now < deadline {
            try AntigravityLocalRuntime.requireAccess()
            guard endpoint.isCurrent() else { throw AntigravityRuntimeError.untrustedRuntime }
            if let value = attribute(application, kAXFocusedWindowAttribute),
               CFGetTypeID(value) == AXUIElementGetTypeID() {
                // Core Foundation has established the element type.
                let window = value as! AXUIElement
                if attribute(window, kAXRoleAttribute) as? String == kAXWindowRole {
                    let snapshot = inspect(window, sessionID: sessionID, httpsPort: endpoint.httpsPort,
                                           searchTitle: pressed ? nil : searchTitle,
                                           limit: configuration.maximumAntigravityNavigationElements, deadline: deadline)
                    if snapshot.displaysConversation {
                        try AntigravityLocalRuntime.requireAccess()
                        guard await isActive(endpoint), endpoint.isCurrent() else {
                            throw AntigravityRuntimeError.navigationUnavailable
                        }
                        try AntigravityLocalRuntime.requireAccess()
                        return
                    }
                    if !pressed, snapshot.hasNativePage, clock.now < deadline {
                        try AntigravityLocalRuntime.requireAccess()
                        guard await isActive(endpoint), endpoint.isCurrent(), clock.now < deadline else {
                            throw AntigravityRuntimeError.navigationUnavailable
                        }
                        try AntigravityLocalRuntime.requireAccess()
                        if let link = snapshot.conversationLink, let url = url(of: link),
                           AntigravityDesktopNavigator.matchesConversationURL(url, sessionID: sessionID,
                                                                              httpsPort: endpoint.httpsPort) {
                            try press(link)
                            pressed = true
                        } else if let searchTitle {
                            if let field = snapshot.searchField {
                                let current = attribute(field, kAXValueAttribute) as? String ?? ""
                                if !enteredSearch, openedPicker || current.isEmpty {
                                    try enterSearch(searchTitle, in: field)
                                    enteredSearch = true
                                } else if enteredSearch, current == searchTitle,
                                          let item = snapshot.matchingPickerItem, !snapshot.ambiguousPickerItems {
                                    try press(item)
                                    pressed = true
                                }
                            } else if !openedPicker {
                                try openPicker(button: snapshot.searchButton, pid: endpoint.appProcessID)
                                openedPicker = true
                            }
                        }
                    }
                }
            }
            try await clock.sleep(until: min(deadline, clock.now + .seconds(configuration.socketPollSeconds)))
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Inspects the focused window for its native app surface and exact conversation links.
    ///
    /// Args:
    ///   window: Focused accessibility window of the verified Antigravity process.
    ///   sessionID: Requested conversation UUID.
    ///   httpsPort: Current verified renderer origin.
    ///   searchTitle: The selected conversation's unique picker label.
    ///   limit: Hard maximum number of accessibility elements to visit.
    ///   deadline: Monotonic bound on scanning.
    /// Returns:
    ///   Exact destination evidence and a selectable native link, when present.
    private static func inspect(_ window: AXUIElement, sessionID: String, httpsPort: Int,
                                searchTitle: String?, limit: Int,
                                deadline: ContinuousClock.Instant) -> WindowSnapshot {
        var result = WindowSnapshot()
        var elements = [(element: window, insideNativePage: false, insidePicker: false, insideOptions: false)]
        var seen: Set<AXUIElement> = []
        var cursor = 0

        while cursor < elements.count, ContinuousClock.now < deadline, !Task.isCancelled {
            let (element, insideNativePage, insidePicker, insideOptions) = elements[cursor]
            cursor += 1
            guard seen.insert(element).inserted,
                  let role = attribute(element, kAXRoleAttribute) as? String else { continue }
            var trusted = insideNativePage
            if role == "AXWebArea" {
                // A nested web area cannot prove the Hub view or supply a native conversation link.
                guard !insideNativePage, let page = url(of: element),
                      AntigravityDesktopNavigator.isNativePage(page, httpsPort: httpsPort) else { continue }
                trusted = true
                result.hasNativePage = true
                if AntigravityDesktopNavigator.matchesConversationURL(page, sessionID: sessionID, httpsPort: httpsPort) {
                    result.displaysConversation = true
                    return result
                }
            }
            if trusted, role == "AXLink", let link = url(of: element),
               AntigravityDesktopNavigator.matchesConversationURL(link, sessionID: sessionID, httpsPort: httpsPort) {
                result.conversationLink = element
                return result
            }
            var picker = insidePicker
            var options = insideOptions
            if trusted, let searchTitle {
                picker = insidePicker || role == "AXDialog"
                    || attribute(element, kAXSubroleAttribute) as? String == "AXApplicationDialog"
                options = insideOptions || (picker && (role == kAXListRole || role == "AXListBox"))
                if role == kAXButtonRole, label(of: element) == "Search Conversations" {
                    result.searchButton = element
                } else if picker, role == kAXTextFieldRole || role == "AXComboBox",
                          let placeholder = attribute(element, kAXPlaceholderValueAttribute) as? String,
                          searchPlaceholders.contains(placeholder) {
                    result.searchField = element
                } else if options, pickerItemRoles.contains(role), canPress(element),
                          pickerLabel(of: element) == searchTitle {
                    result.ambiguousPickerItems = result.matchingPickerItem != nil
                    result.matchingPickerItem = element
                }
            }
            guard role != kAXApplicationRole, elements.count < limit,
                  let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            elements.append(contentsOf: children.prefix(limit - elements.count).map { ($0, trusted, picker, options) })
        }
        return result
    }

    private static let searchPlaceholders: Set<String> = [
        "Search for conversations...", "Search conversations, commands, and code...", "Search conversations...",
    ]
    // Chromium exposes macOS listbox options as menu items or static text, depending on its version.
    private static let pickerItemRoles: Set<String> = ["AXListBoxOption", "AXMenuItem", kAXStaticTextRole]

    /// Opens the app's conversation picker using its button or documented macOS shortcut.
    ///
    /// Args:
    ///   button: Verified Hub toolbar button, when visible.
    ///   pid: Active signed Antigravity process.
    private static func openPicker(button: AXUIElement?, pid: pid_t) throws {
        if let button {
            try press(button)
            return
        }
        guard CGPreflightPostEventAccess(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_K), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_K), keyDown: false) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
    }

    /// Writes a title only into a verified conversation picker input.
    private static func enterSearch(_ title: String, in field: AXUIElement) throws {
        let placeholder = attribute(field, kAXPlaceholderValueAttribute) as? String
        let query = placeholder == "Search conversations, commands, and code..." ? "conversations: " + title : title
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
    }

    /// Performs the element's default user-visible action once.
    private static func press(_ element: AXUIElement) throws {
        let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
    }

    /// Reads accessibility metadata allowing only explicitly pressable picker items.
    private static func canPress(_ element: AXUIElement) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(element, &actions) == .success
            && (actions as? [String])?.contains(kAXPressAction) == true
    }

    /// Uses the accessibility value of a static-text option or its native label.
    private static func pickerLabel(of element: AXUIElement) -> String? {
        (attribute(element, kAXValueAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? label(of: element)
    }

    /// Reads a native control label without retaining it.
    private static func label(of element: AXUIElement) -> String? {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let value = attribute(element, name) as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// Checks whether the verified application still owns the active window.
    @MainActor
    private static func isActive(_ endpoint: AntigravityLocalRuntime.Endpoint) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == endpoint.appProcessID
    }

    /// Reads only a typed accessibility property from an element.
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    /// Gets the native document or link URL without inspecting conversation text.
    private static func url(of element: AXUIElement) -> URL? {
        let value = attribute(element, kAXURLAttribute)
        return (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
    }
}
