import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

/// Opens an existing conversation through the verified app's own accessibility controls.
enum AntigravityAccessibilityNavigator {
    private typealias NativePage = (element: AXUIElement, address: URL)

    private struct WindowSnapshot {
        var displaysConversation = false
        var conversationLink: AXUIElement?
        var nativePage: NativePage?
        var searchButton: AXUIElement?
        var searchField: AXUIElement?
        var matchingPickerItem: AXUIElement?
        var ambiguousPickerItems = false
    }

    /// Reads the exact conversation displayed by the frontmost Antigravity window.
    ///
    /// Args:
    ///   candidates: Retained completed sessions without a native view receipt.
    ///   summaries: Current native catalog for verifying conversation and side-pane identity.
    ///   endpoint: Verified Antigravity runtime and renderer origin.
    ///   configuration: Bounds for the local layout and accessibility inspection.
    ///   home: User home containing Antigravity's verified layout directory.
    /// Returns:
    ///   The exact visible candidate ID when the focused window and native identity agree.
    static func viewedConversationID(candidates: Set<String>, summaries: [String: AntigravityNativeSummary],
                                     endpoint: AntigravityLocalRuntime.Endpoint,
                                     configuration: AgentNotificationConfiguration, home: URL) async -> String? {
        guard !candidates.isEmpty, !Task.isCancelled, AgentSessionPrivacy.isAllowed, AXIsProcessTrusted(),
              await isForegroundOnUnlockedConsole(endpoint.appProcessID), endpoint.isCurrent() else { return nil }

        let application = AXUIElementCreateApplication(endpoint.appProcessID)
        AXUIElementSetMessagingTimeout(application, Float(configuration.socketPollSeconds))
        guard let window = axElement(attribute(application, kAXFocusedWindowAttribute)),
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXMinimizedAttribute) as? Bool != true else { return nil }

        let deadline = ContinuousClock.now + .seconds(configuration.viewingEvidenceMaxAgeSeconds)
        let limit = configuration.maximumAntigravityNavigationElements
        guard let (page, address) = nativePage(in: window, renderer: endpoint.renderer,
                                               limit: limit, deadline: deadline) else { return nil }
        let pageID = address.lastPathComponent
        guard endpoint.renderer.matchesConversationURL(address, sessionID: pageID),
              let summary = summaries[pageID], summary.isTopLevelLocal else { return nil }

        let viewedID: String
        if summary.annotations?.sideQuestionCascadeIds?.isEmpty == false {
            // The owner's page remains loaded while a side question is displayed in its auxiliary pane.
            let directory = home.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
            let layout = directory.appendingPathComponent("app_storage.json")
            guard (try? AntigravityLocalRuntime.validateDirectoryTree(home: home, directory: directory)) != nil,
                  let data = try? AntigravityLocalRuntime.readOwnedFile(layout,
                      maximumBytes: configuration.maximumAntigravityResponseBytes, privatePermissions: false),
                  let route = try? AntigravitySideQuestionRoute.activeViewingRoute(ownerID: pageID, data: data,
                      summaries: summaries, maximumRows: configuration.maximumSessions),
                  candidates.contains(route.sessionID),
                  showsSideQuestion(route, in: accessibleChildren(of: page, limit: limit, deadline: deadline),
                                    deadline: deadline) else { return nil }
            viewedID = route.sessionID
        } else {
            viewedID = pageID
        }

        guard candidates.contains(viewedID),
              axElement(attribute(application, kAXFocusedWindowAttribute)) == window, url(of: page) == address,
              await isForegroundOnUnlockedConsole(endpoint.appProcessID), endpoint.isCurrent(),
              ContinuousClock.now < deadline, !Task.isCancelled, AgentSessionPrivacy.isAllowed else { return nil }
        return viewedID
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

        // Activation is itself the launcher's fallback. A delayed or stale AX document URL
        // must never cause another activation after the user has switched away.
        do {
            try await locateConversation(sessionID: sessionID, searchTitle: searchTitle,
                                         endpoint: endpoint, configuration: configuration)
        } catch is AntigravityRuntimeError {
            try AntigravityLocalRuntime.requireAccess()
            throw AntigravityRuntimeError.conversationUnconfirmedAfterActivation
        }
    }

    private static func locateConversation(sessionID: String, searchTitle: String?,
                                           endpoint: AntigravityLocalRuntime.Endpoint,
                                           configuration: AgentNotificationConfiguration) async throws {
        let application = AXUIElementCreateApplication(endpoint.appProcessID)
        AXUIElementSetMessagingTimeout(application, Float(configuration.socketPollSeconds))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(configuration.ioTimeoutSeconds * Double(configuration.maximumSnapshotRetries))
        var pressed = false
        var openedPicker = false
        var query: String?
        while clock.now < deadline {
            try AntigravityLocalRuntime.requireAccess()
            guard endpoint.isCurrent() else { throw AntigravityRuntimeError.untrustedRuntime }
            if let value = attribute(application, kAXFocusedWindowAttribute),
               CFGetTypeID(value) == AXUIElementGetTypeID() {
                // Core Foundation has established the element type.
                let window = value as! AXUIElement
                if attribute(window, kAXRoleAttribute) as? String == kAXWindowRole {
                    let snapshot = inspect(window, sessionID: sessionID, renderer: endpoint.renderer,
                                           searchTitle: pressed ? nil : searchTitle,
                                           limit: configuration.maximumAntigravityNavigationElements, deadline: deadline)
                    if snapshot.displaysConversation {
                        try AntigravityLocalRuntime.requireAccess()
                        guard await isActive(endpoint), endpoint.isCurrent() else {
                            throw AntigravityRuntimeError.navigationUnavailable
                        }
                        try AntigravityLocalRuntime.requireAccess()
                        DebugFileLogger.log("agent navigation provider=antigravity route=ax confirmed=true selected=\(pressed)")
                        return
                    }
                    if !pressed, let page = snapshot.nativePage, clock.now < deadline {
                        try AntigravityLocalRuntime.requireAccess()
                        guard await isActive(endpoint), endpoint.isCurrent(), clock.now < deadline else {
                            throw AntigravityRuntimeError.navigationUnavailable
                        }
                        try AntigravityLocalRuntime.requireAccess()
                        // The window can finish switching while we inspect its sidebar. Never click
                        // an old link or open a picker against the newly displayed document.
                        guard axElement(attribute(application, kAXFocusedWindowAttribute)) == window,
                              url(of: page.element) == page.address else { continue }
                        // Reinspect immediately after each one-shot action. Only poll when waiting
                        // for the native window to change, never between already available controls.
                        if let link = snapshot.conversationLink, let url = url(of: link),
                           url.scheme == page.address.scheme,
                           endpoint.renderer.matchesConversationURL(url, sessionID: sessionID) {
                            try press(link)
                            pressed = true
                            continue
                        } else if let searchTitle {
                            if let field = snapshot.searchField {
                                let current = attribute(field, kAXValueAttribute) as? String ?? ""
                                if query == nil, openedPicker || current.isEmpty {
                                    query = try enterSearch(searchTitle, in: field)
                                    continue
                                } else if let query, current == query,
                                          let item = snapshot.matchingPickerItem, !snapshot.ambiguousPickerItems {
                                    try press(item)
                                    pressed = true
                                    continue
                                }
                            } else if !openedPicker {
                                try openPicker(button: snapshot.searchButton, pid: endpoint.appProcessID)
                                openedPicker = true
                                continue
                            }
                        }
                    }
                }
            }
            try await clock.sleep(until: min(deadline, clock.now + .seconds(configuration.socketPollSeconds)))
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Stop at top-level web areas. A sidebar link, splash screen or embedded document
    /// must never take precedence over the conversation already shown in the window.
    private static func nativePage(in window: AXUIElement, renderer: AntigravityRenderer, limit: Int,
                                   deadline: ContinuousClock.Instant) -> NativePage? {
        let pages = accessibleChildren(of: window, limit: limit, deadline: deadline).compactMap { node -> NativePage? in
            guard ContinuousClock.now < deadline, attribute(node, kAXRoleAttribute) as? String == "AXWebArea",
                  let address = url(of: node), renderer.contains(address) else { return nil }
            return (node, address)
        }
        return pages.count == 1 ? pages.first : nil
    }

    /// Inspects the focused window for its native app surface and exact conversation links.
    ///
    /// Args:
    ///   window: Focused accessibility window of the verified Antigravity process.
    ///   sessionID: Requested conversation UUID.
    ///   renderer: Current verified renderer listeners.
    ///   searchTitle: The selected conversation's unique picker label.
    ///   limit: Hard maximum number of accessibility elements to visit.
    ///   deadline: Monotonic bound on scanning.
    /// Returns:
    ///   Exact destination evidence and a selectable native link, when present.
    private static func inspect(_ window: AXUIElement, sessionID: String, renderer: AntigravityRenderer,
                                searchTitle: String?, limit: Int,
                                deadline: ContinuousClock.Instant) -> WindowSnapshot {
        var result = WindowSnapshot()
        guard let page = nativePage(in: window, renderer: renderer, limit: limit, deadline: deadline) else { return result }
        result.nativePage = page
        if renderer.matchesConversationURL(page.address, sessionID: sessionID) {
            result.displaysConversation = true
            return result
        }
        var elements = [(element: page.element, insidePicker: false, insideOptions: false)]
        var seen: Set<AXUIElement> = []
        var cursor = 0

        while cursor < elements.count, ContinuousClock.now < deadline, !Task.isCancelled {
            let (element, insidePicker, insideOptions) = elements[cursor]
            cursor += 1
            guard seen.insert(element).inserted,
                  let role = attribute(element, kAXRoleAttribute) as? String else { continue }
            if role == "AXWebArea", element != page.element { continue }
            if role == "AXLink", let link = url(of: element), link.scheme == page.address.scheme,
               renderer.matchesConversationURL(link, sessionID: sessionID) {
                result.conversationLink = element
                return result
            }
            var picker = insidePicker
            var options = insideOptions
            if let searchTitle {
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
            elements.append(contentsOf: children.prefix(limit - elements.count).map { ($0, picker, options) })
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
    @discardableResult
    private static func enterSearch(_ title: String, in field: AXUIElement) throws -> String {
        let placeholder = attribute(field, kAXPlaceholderValueAttribute) as? String
        let query = placeholder == "Search conversations, commands, and code..." ? "conversations: " + title : title
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        return query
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

extension AntigravityAccessibilityNavigator {
    private typealias SideControl = AntigravitySideQuestionRoute.Control
    private static let sideQuestionNavigation = OSAllocatedUnfairLock(initialState: false)

    private struct SideQuestionWindow {
        let route: AntigravitySideQuestionRoute
        let runtime: AntigravityLocalRuntime.Endpoint
        let configuration: AgentNotificationConfiguration
        let application: AXUIElement
        let window: AXUIElement
        let storage: URL
        let deadline: ContinuousClock.Instant

        var limit: Int { configuration.maximumAntigravityNavigationElements }

        /// Gets the exact owner page of the window being navigated.
        func page() -> AXUIElement? {
            guard let page = nativePage(in: window, renderer: runtime.renderer, limit: limit, deadline: deadline),
                  runtime.renderer.matchesConversationURL(page.address, sessionID: route.ownerID) else { return nil }
            return page.element
        }

        /// Reads only the bounded layout needed to identify the selected side tab.
        func tabState() -> AntigravitySideQuestionRoute.TabState? {
            guard let data = try? AntigravityLocalRuntime.readOwnedFile(storage,
                maximumBytes: configuration.maximumAntigravityResponseBytes, privatePermissions: false) else { return nil }
            return try? route.tabState(data)
        }

        /// Checks the current runtime and the window which was selected for this navigation.
        func requireForeground(_ expected: pid_t) async throws {
            try Task.checkCancellation()
            try AntigravityLocalRuntime.requireAccess()
            guard runtime.isCurrent(), await foregroundPID() == expected,
                  let current = navigationWindow(application), current == window else {
                throw AntigravityRuntimeError.navigationUnavailable
            }
        }

        /// Applies the shared polling budget to each stage of navigation.
        func poll() async throws {
            let clock = ContinuousClock()
            try await clock.sleep(until: min(deadline, clock.now + .seconds(configuration.socketPollSeconds)))
        }
    }

    private struct SideQuestionList {
        let rows: [(element: AXUIElement, label: String)]
        let seeAll: AXUIElement?

        var labels: [String] { rows.map(\.label) }
    }

    /// Selects the exact side question and presents its window only when the active ID is verified.
    ///
    /// Args:
    ///   route: Target UUID and native owner/list order.
    ///   ownerSearchTitle: An unambiguous owner title if its exact sidebar link is unavailable.
    ///   endpoint: Current verified local Antigravity runtime.
    ///   configuration: Bounds for native reads, accessibility inspection and polling.
    ///   storageDirectory: Standard local Antigravity app directory.
    static func openSideQuestion(_ route: AntigravitySideQuestionRoute, ownerSearchTitle: String?,
                                 endpoint: AntigravityLocalRuntime.Endpoint,
                                 configuration: AgentNotificationConfiguration, storageDirectory: URL) async throws {
        try AntigravityLocalRuntime.requireAccess()
        let available = sideQuestionNavigation.withLock { active in
            if active { return false }
            active = true
            return true
        }
        guard available else { throw AntigravityRuntimeError.navigationUnavailable }
        defer { sideQuestionNavigation.withLock { $0 = false } }

        try AntigravityLocalRuntime.validateDirectoryTree(home: FileManager.default.homeDirectoryForCurrentUser,
                                                          directory: storageDirectory)
        guard AXIsProcessTrusted(), endpoint.isCurrent(),
              let app = NSRunningApplication(processIdentifier: endpoint.appProcessID),
              app.bundleIdentifier == "com.google.antigravity",
              app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == endpoint.applicationURL,
              let originallyFront = await foregroundPID() else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        let wasHidden = app.isHidden
        let application = AXUIElementCreateApplication(endpoint.appProcessID)
        AXUIElementSetMessagingTimeout(application, Float(configuration.socketPollSeconds))
        guard let window = navigationWindow(application) else { throw AntigravityRuntimeError.navigationUnavailable }
        let deadline = ContinuousClock.now + .seconds(configuration.ioTimeoutSeconds * Double(configuration.maximumSnapshotRetries))
        let context = SideQuestionWindow(route: route, runtime: endpoint, configuration: configuration,
                                         application: application, window: window,
                                         storage: storageDirectory.appendingPathComponent("app_storage.json"), deadline: deadline)

        var revealed = false
        do {
            try await context.requireForeground(originallyFront)
            // Keep a visible Hub in place. Changing apps just to refresh the accessibility
            // tree makes a side question look like an application restart.
            if wasHidden, app.isHidden {
                try setHidden(false, for: application)
                revealed = true
                while app.isHidden, ContinuousClock.now < deadline { try await context.poll() }
            }
            guard !app.isHidden, ContinuousClock.now < deadline else { throw AntigravityRuntimeError.navigationUnavailable }
            if try await selectMountedSideQuestion(context, foreground: originallyFront) == false {
                try await navigateSideQuestionOwner(context, searchTitle: ownerSearchTitle, foreground: originallyFront)
                if try await selectMountedSideQuestion(context, foreground: originallyFront) == false {
                    try await selectFromNewSideTab(context, foreground: originallyFront)
                }
            }
            try await presentSideQuestion(context, app: app, foreground: originallyFront)
            DebugFileLogger.log("agent navigation provider=antigravity route=ax-side-question confirmed=true")
        } catch {
            if revealed, !app.isHidden, await foregroundPID() == originallyFront, endpoint.isCurrent() {
                try? setHidden(true, for: application)
            }
            if originallyFront == endpoint.appProcessID, !(error is CancellationError), !(error is AgentSessionPrivacyError) {
                try AntigravityLocalRuntime.requireAccess()
                throw AntigravityRuntimeError.conversationUnconfirmedAfterActivation
            }
            throw error
        }
    }

    /// Switches immediately to a mounted tab when its local layout and visible control agree.
    private static func selectMountedSideQuestion(_ context: SideQuestionWindow, foreground: pid_t) async throws -> Bool {
        try await context.requireForeground(foreground)
        guard let page = context.page(), let tab = context.tabState() else { return false }
        let nodes = accessibleChildren(of: page, limit: context.limit, deadline: context.deadline)
        if tab.active, showsSideQuestion(context.route, in: nodes, deadline: context.deadline) { return true }
        guard let title = tab.directTitle,
              let control = mountedTabControl(in: nodes, state: tab, deadline: context.deadline) else { return false }
        try await context.requireForeground(foreground)
        guard context.page() == page, context.tabState()?.directTitle == title, ContinuousClock.now < context.deadline else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        try press(control)
        try await waitForSideQuestion(context, foreground: foreground)
        return true
    }

    /// Inspect the tab containers directly. The adjacent New Tab button can be
    /// renamed, localized or hidden without changing the mounted tabs.
    private static func mountedTabControl(in nodes: [AXUIElement], state: AntigravitySideQuestionRoute.TabState,
                                          deadline: ContinuousClock.Instant) -> AXUIElement? {
        var buttons: [AXUIElement] = []
        for node in nodes {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            guard (attribute(node, "AXDOMClassList") as? [String])?.contains("agy-aux-tab") == true else { continue }
            // Only the leading button selects a tab. Siblings can close or unpin it.
            guard let button = (attribute(node, kAXChildrenAttribute) as? [AXUIElement])?.first,
                  attribute(button, kAXRoleAttribute) as? String == kAXButtonRole else { return nil }
            buttons.append(button)
        }
        guard let index = state.mountedTabIndex(in: buttons.map { label(of: $0) }),
              canPress(buttons[index]), ContinuousClock.now < deadline else { return nil }
        return buttons[index]
    }

    /// Loads the owner's conversation in the same window using its exact link or verified picker.
    private static func navigateSideQuestionOwner(_ context: SideQuestionWindow, searchTitle: String?,
                                                  foreground: pid_t) async throws {
        var openedPicker = false
        var query: String?
        var selected = false
        while ContinuousClock.now < context.deadline {
            try await context.requireForeground(foreground)
            let snapshot = inspect(context.window, sessionID: context.route.ownerID, renderer: context.runtime.renderer,
                                   searchTitle: selected ? nil : searchTitle, limit: context.limit, deadline: context.deadline)
            if snapshot.displaysConversation { return }
            if !selected, let page = snapshot.nativePage {
                try await context.requireForeground(foreground)
                guard url(of: page.element) == page.address else { continue }
                if let link = snapshot.conversationLink, let address = url(of: link),
                   address.scheme == page.address.scheme,
                   context.runtime.renderer.matchesConversationURL(address, sessionID: context.route.ownerID) {
                    try press(link)
                    selected = true
                } else if let searchTitle {
                    if let field = snapshot.searchField {
                        let current = attribute(field, kAXValueAttribute) as? String ?? ""
                        if query == nil, openedPicker || current.isEmpty {
                            query = try enterSearch(searchTitle, in: field)
                        } else if current == query, let item = snapshot.matchingPickerItem, !snapshot.ambiguousPickerItems {
                            try press(item)
                            selected = true
                        }
                    } else if !openedPicker, let button = snapshot.searchButton {
                        try press(button)
                        openedPicker = true
                    }
                }
            }
            try await context.poll()
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Uses the New Tab page's native Side Questions list to open a closed target.
    private static func selectFromNewSideTab(_ context: SideQuestionWindow, foreground: pid_t) async throws {
        var openedPane = false
        var requestedNewTab = false
        var expandedList = false
        while ContinuousClock.now < context.deadline {
            try await context.requireForeground(foreground)
            if openedPane, !requestedNewTab, try await selectMountedSideQuestion(context, foreground: foreground) {
                return
            }
            if let page = context.page() {
                let nodes = accessibleChildren(of: page, limit: context.limit, deadline: context.deadline)
                if hasNewTabPage(in: nodes) {
                    if let section = newTabSideQuestions(in: nodes, context: context) {
                        if context.route.matchingRowIndex(section.labels) != nil {
                            try await pressNewSideQuestion(context, foreground: foreground)
                            try await waitForSideQuestion(context, foreground: foreground)
                            return
                        }
                        if !expandedList, context.route.matchesVisibleRows(section.labels), let all = section.seeAll {
                            try await context.requireForeground(foreground)
                            try press(all)
                            expandedList = true
                        }
                    }
                } else if !requestedNewTab, let add = onlyControl(in: nodes, matching: .newTab) {
                    try await context.requireForeground(foreground)
                    try press(add)
                    requestedNewTab = true
                } else if !openedPane, !requestedNewTab, let toggle = onlyControl(in: nodes, matching: .togglePane) {
                    try await context.requireForeground(foreground)
                    try press(toggle)
                    openedPane = true
                }
            }
            try await context.poll()
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Reloads the native list and validates the same row before performing its selection.
    private static func pressNewSideQuestion(_ context: SideQuestionWindow, foreground: pid_t) async throws {
        let configuration = context.configuration
        let fresh = try await AntigravityLocalRuntime.summaries(endpoint: context.runtime, configuration: configuration)
        let summaries = try AntigravityInboxProjection.decodeSummaries(fresh)
        try await context.requireForeground(foreground)
        guard try AntigravitySideQuestionRoute.resolve(sessionID: context.route.sessionID, summaries: summaries,
                                                     maximumRows: configuration.maximumSessions) == context.route,
              let page = context.page() else { throw AntigravityRuntimeError.navigationUnavailable }
        let nodes = accessibleChildren(of: page, limit: context.limit, deadline: context.deadline)
        guard hasNewTabPage(in: nodes), let list = newTabSideQuestions(in: nodes, context: context),
              let index = context.route.matchingRowIndex(list.labels) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        try await context.requireForeground(foreground)
        guard context.page() == page, ContinuousClock.now < context.deadline else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        try press(list.rows[index].element)
    }

    /// Waits for the display and the saved active-tab ID to agree.
    private static func waitForSideQuestion(_ context: SideQuestionWindow, foreground: pid_t) async throws {
        while ContinuousClock.now < context.deadline {
            try await context.requireForeground(foreground)
            if context.tabState()?.active == true, let page = context.page() {
                let nodes = accessibleChildren(of: page, limit: context.limit, deadline: context.deadline)
                if showsSideQuestion(context.route, in: nodes, deadline: context.deadline) { return }
            }
            try await context.poll()
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Brings forward the fully resolved target and verifies the resulting focused window.
    private static func presentSideQuestion(_ context: SideQuestionWindow, app: NSRunningApplication,
                                            foreground: pid_t) async throws {
        try await context.requireForeground(foreground)
        guard context.tabState()?.active == true, let page = context.page(),
              showsSideQuestion(context.route, in: accessibleChildren(of: page, limit: context.limit,
                                                                       deadline: context.deadline),
                                deadline: context.deadline) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        if foreground != context.runtime.appProcessID {
            guard await MainActor.run(body: { app.activate(options: []) }) else {
                throw AntigravityRuntimeError.navigationUnavailable
            }
            while ContinuousClock.now < context.deadline, await foregroundPID() != context.runtime.appProcessID {
                try await context.poll()
            }
        }
        do {
            try await waitForSideQuestion(context, foreground: context.runtime.appProcessID)
        } catch is AntigravityRuntimeError {
            try AntigravityLocalRuntime.requireAccess()
            throw AntigravityRuntimeError.conversationUnconfirmedAfterActivation
        }
    }

    /// Gets the normal app window without requiring Antigravity to be frontmost.
    private static func navigationWindow(_ application: AXUIElement) -> AXUIElement? {
        axElement(attribute(application, kAXFocusedWindowAttribute))
            ?? axElement(attribute(application, kAXMainWindowAttribute))
    }

    /// Reads the running app that currently owns macOS focus.
    @MainActor
    private static func foregroundPID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Checks that the verified process owns the active unlocked console.
    @MainActor
    private static func isForegroundOnUnlockedConsole(_ pid: pid_t) -> Bool {
        guard foregroundPID() == pid else { return false }
        let console = CGSessionCopyCurrentDictionary() as? [String: Any]
        return console?["kCGSSessionOnConsoleKey"] as? Bool == true
            && console?["CGSSessionScreenIsLocked"] as? Bool != true
    }

    /// Applies temporary macOS app visibility to the verified application.
    private static func setHidden(_ hidden: Bool, for application: AXUIElement) throws {
        let status = AXUIElementSetAttributeValue(application, kAXHiddenAttribute as CFString,
                                                 hidden ? kCFBooleanTrue : kCFBooleanFalse)
        guard status == .success || status == .cannotComplete else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
    }

    /// Extracts a type-checked accessibility element.
    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Inspects a bounded AX subtree without descending into another web document.
    private static func accessibleChildren(of root: AXUIElement, limit: Int,
                                           deadline: ContinuousClock.Instant) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var nodes = [root]
        var seen: Set<AXUIElement> = []
        var cursor = 0
        let rootIsPage = attribute(root, kAXRoleAttribute) as? String == "AXWebArea"
        while cursor < nodes.count, ContinuousClock.now < deadline, !Task.isCancelled {
            let node = nodes[cursor]
            cursor += 1
            guard seen.insert(node).inserted else { continue }
            if node != root, attribute(node, kAXRoleAttribute) as? String == "AXWebArea" {
                if !rootIsPage { found.append(node) }
                continue
            }
            found.append(node)
            if nodes.count < limit, let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                nodes.append(contentsOf: children.prefix(limit - nodes.count))
            }
        }
        return found
    }

    /// Recognizes a single named action in the verified native view.
    private static func onlyControl(in nodes: [AXUIElement], matching control: SideControl) -> AXUIElement? {
        let matches = nodes.filter { node in
            attribute(node, kAXRoleAttribute) as? String == kAXButtonRole && control.matches(label(of: node)) && canPress(node)
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Verifies that the native auxiliary New Tab page is visible.
    private static func hasNewTabPage(in nodes: [AXUIElement]) -> Bool {
        nodes.contains { node in
            attribute(node, kAXRoleAttribute) as? String == kAXTextFieldRole && SideControl.search.matches(label(of: node))
        }
    }

    /// Finds the native Side Questions section and its ordered rows in the New Tab page.
    private static func newTabSideQuestions(in nodes: [AXUIElement], context: SideQuestionWindow) -> SideQuestionList? {
        let headings = nodes.filter {
            attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole
                && SideControl.section.matches(attribute($0, kAXValueAttribute) as? String)
        }
        guard headings.count == 1, let heading = headings.first else { return nil }
        var parent = axElement(attribute(heading, kAXParentAttribute))
        for _ in 0..<5 {
            guard let container = parent else { break }
            let views = accessibleChildren(of: container, limit: 220, deadline: context.deadline)
            let rows = views.compactMap { node in sideQuestionRowLabel(node).map { (element: node, label: $0) } }
            if !rows.isEmpty {
                return SideQuestionList(rows: rows, seeAll: onlyControl(in: views, matching: .seeAll))
            }
            parent = axElement(attribute(container, kAXParentAttribute))
        }
        return nil
    }

    /// Recognizes a native side-question row using its label and row controls.
    private static func sideQuestionRowLabel(_ element: AXUIElement) -> String? {
        guard attribute(element, kAXRoleAttribute) as? String == kAXButtonRole, canPress(element),
              let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement],
              let first = children.first, attribute(first, kAXRoleAttribute) as? String == kAXStaticTextRole,
              let title = attribute(first, kAXValueAttribute) as? String else { return nil }
        let deleteLabel = SideControl.deleteRow(title)
        let hasQuestionActions = children.contains { child in
            guard attribute(child, kAXRoleAttribute) as? String == kAXGroupRole,
                  let actions = attribute(child, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            return actions.contains { deleteLabel.matches(label(of: $0)) }
        }
        return hasQuestionActions ? title : nil
    }

    /// Verifies the active side pane is visibly rendering a Side Question heading.
    private static func showsSideQuestion(_ route: AntigravitySideQuestionRoute, in nodes: [AXUIElement],
                                          deadline: ContinuousClock.Instant) -> Bool {
        var headingVisible = false
        for node in nodes {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            guard let role = attribute(node, kAXRoleAttribute) as? String,
                  role == kAXGroupRole || role == kAXButtonRole, let title = label(of: node) else { continue }
            if role == kAXGroupRole {
                if SideControl.overview.matches(title) { return false }
                if route.selectedLabel == "Side Question", SideControl.untitled.matches(title) { headingVisible = true }
            } else if SideControl.editTitle(route.selectedLabel).matches(AntigravitySideQuestionRoute.normalizedLabel(title)) {
                headingVisible = true
            }
        }
        return headingVisible
    }
}
