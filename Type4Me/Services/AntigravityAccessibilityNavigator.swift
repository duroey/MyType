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

extension AntigravityAccessibilityNavigator {
    private struct SideQuestionSection {
        let header: AXUIElement
        let rows: [(element: AXUIElement, label: String)]
        let seeAll: AXUIElement?

        var labels: [String] { rows.map(\.label) }
    }

    /// Opens the exact side question in the verified owner's native Overview and side panel.
    ///
    /// Args:
    ///   route: Target UUID and expected row order from the native owner's annotations.
    ///   endpoint: Verified current local Antigravity runtime.
    ///   configuration: Bounds on native reads, accessibility inspection and polling.
    ///   storageDirectory: Standard local Antigravity app data directory.
    static func openSideQuestion(_ route: AntigravitySideQuestionRoute, endpoint: AntigravityLocalRuntime.Endpoint,
                                 configuration: AgentNotificationConfiguration, storageDirectory: URL) async throws {
        try AntigravityLocalRuntime.validateDirectoryTree(home: FileManager.default.homeDirectoryForCurrentUser,
                                                          directory: storageDirectory)
        let storage = storageDirectory.appendingPathComponent("app_storage.json")
        let application = AXUIElementCreateApplication(endpoint.appProcessID)
        AXUIElementSetMessagingTimeout(application, Float(configuration.socketPollSeconds))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(configuration.ioTimeoutSeconds * Double(configuration.maximumSnapshotRetries))
        let limit = configuration.maximumAntigravityNavigationElements
        var openedOverview = false
        var expandedSection = false
        var expandedList = false
        var selected = false

        while clock.now < deadline {
            try await requireActiveRuntime(endpoint)
            if let page = focusedOwnerPage(application, route: route, endpoint: endpoint, deadline: deadline, limit: limit) {
                let nodes = accessibleChildren(of: page, limit: limit, deadline: deadline)
                if selected {
                    if showsSideQuestion(route, in: nodes),
                       let data = try? AntigravityLocalRuntime.readOwnedFile(storage,
                            maximumBytes: configuration.maximumAntigravityResponseBytes, privatePermissions: false),
                       (try? route.confirmsActiveTab(data)) == true {
                        try await requireActiveRuntime(endpoint)
                        guard focusedOwnerPage(application, route: route, endpoint: endpoint, deadline: deadline,
                                               limit: limit) == page else {
                            throw AntigravityRuntimeError.navigationUnavailable
                        }
                        return
                    }
                } else if let section = sideQuestionSection(in: nodes, rowCount: route.count) {
                    if route.matchingRowIndex(section.labels) != nil {
                        try await selectSideQuestion(route, application: application, endpoint: endpoint,
                                                     configuration: configuration, deadline: deadline)
                        selected = true
                    } else if !expandedSection, section.rows.isEmpty {
                        try await requireActiveRuntime(endpoint)
                        try press(section.header)
                        expandedSection = true
                    } else if !expandedList, route.matchesVisibleRows(section.labels), let seeAll = section.seeAll {
                        try await requireActiveRuntime(endpoint)
                        try press(seeAll)
                        expandedList = true
                    }
                } else if !openedOverview, let toggle = overviewToggle(in: nodes) {
                    try await requireActiveRuntime(endpoint)
                    try press(toggle)
                    openedOverview = true
                }
            }
            try await clock.sleep(until: min(deadline, clock.now + .seconds(configuration.socketPollSeconds)))
        }
        throw AntigravityRuntimeError.navigationUnavailable
    }

    /// Reloads the native list and checks the current overview again before pressing one mapped row.
    private static func selectSideQuestion(_ route: AntigravitySideQuestionRoute, application: AXUIElement,
                                           endpoint: AntigravityLocalRuntime.Endpoint,
                                           configuration: AgentNotificationConfiguration,
                                           deadline: ContinuousClock.Instant) async throws {
        let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
        let summaries = try AntigravityInboxProjection.decodeSummaries(data)
        let limit = configuration.maximumAntigravityNavigationElements
        try await requireActiveRuntime(endpoint)
        guard try AntigravitySideQuestionRoute.resolve(sessionID: route.sessionID, summaries: summaries,
                                                     maximumRows: configuration.maximumSessions) == route,
              let page = focusedOwnerPage(application, route: route, endpoint: endpoint, deadline: deadline, limit: limit),
              let section = sideQuestionSection(in: accessibleChildren(of: page, limit: limit, deadline: deadline),
                                               rowCount: route.count),
              let index = route.matchingRowIndex(section.labels), ContinuousClock.now < deadline else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        try await requireActiveRuntime(endpoint)
        guard focusedOwnerPage(application, route: route, endpoint: endpoint, deadline: deadline, limit: limit) == page else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        try press(section.rows[index].element)
    }

    /// Requires current consent and the same active signed app before using a native UI control.
    private static func requireActiveRuntime(_ endpoint: AntigravityLocalRuntime.Endpoint) async throws {
        try Task.checkCancellation()
        try AntigravityLocalRuntime.requireAccess()
        guard endpoint.isCurrent(), await isActive(endpoint) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
    }

    /// Finds the exact owner route in the active window, outside embedded browser documents.
    private static func focusedOwnerPage(_ application: AXUIElement, route: AntigravitySideQuestionRoute,
                                         endpoint: AntigravityLocalRuntime.Endpoint, deadline: ContinuousClock.Instant,
                                         limit: Int) -> AXUIElement? {
        guard let window = attribute(application, kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return accessibleChildren(of: window as! AXUIElement, limit: limit, deadline: deadline).first { node in
            guard attribute(node, kAXRoleAttribute) as? String == "AXWebArea", let url = url(of: node) else {
                return false
            }
            return AntigravityDesktopNavigator.matchesConversationURL(url, sessionID: route.ownerID,
                                                                     httpsPort: endpoint.httpsPort)
        }
    }

    /// Inspects a bounded AX subtree without descending into another web document.
    private static func accessibleChildren(of root: AXUIElement, limit: Int,
                                           deadline: ContinuousClock.Instant) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var nodes = [root]
        var seen: Set<AXUIElement> = []
        var cursor = 0
        while cursor < nodes.count, ContinuousClock.now < deadline, !Task.isCancelled {
            let node = nodes[cursor]
            cursor += 1
            guard seen.insert(node).inserted else { continue }
            let role = attribute(node, kAXRoleAttribute) as? String
            if node != root, role == "AXWebArea" {
                // Only a window scan returns document roots. A page scan excludes nested documents.
                if attribute(root, kAXRoleAttribute) as? String != "AXWebArea" { found.append(node) }
                continue
            }
            found.append(node)
            if nodes.count < limit, let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                nodes.append(contentsOf: children.prefix(limit - nodes.count))
            }
        }
        return found
    }

    /// Identifies the native Overview toggle only while the popover is closed.
    private static func overviewToggle(in nodes: [AXUIElement]) -> AXUIElement? {
        let matches = nodes.filter { node in
            guard let role = attribute(node, kAXRoleAttribute) as? String,
                  [kAXButtonRole, kAXCheckBoxRole].contains(role), label(of: node) == "Toggle Overview Panel" else {
                return false
            }
            return (attribute(node, kAXValueAttribute) as? NSNumber)?.boolValue != true && canPress(node)
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Reads native row controls immediately after the Side Questions header for this owner.
    private static func sideQuestionSection(in nodes: [AXUIElement], rowCount: Int) -> SideQuestionSection? {
        let heading = "Side Questions \(rowCount)"
        let headers = nodes.filter { node in
            attribute(node, kAXRoleAttribute) as? String == kAXButtonRole && label(of: node) == heading && canPress(node)
        }
        guard headers.count == 1, let header = headers.first,
              let group = attribute(header, kAXParentAttribute), CFGetTypeID(group) == AXUIElementGetTypeID(),
              let overview = attribute(group as! AXUIElement, kAXParentAttribute),
              CFGetTypeID(overview) == AXUIElementGetTypeID(), label(of: overview as! AXUIElement) == "Overview",
              let siblings = attribute(group as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
              let headerIndex = siblings.firstIndex(of: header) else { return nil }

        var rows: [(element: AXUIElement, label: String)] = []
        var seeAll: AXUIElement?
        for sibling in siblings.dropFirst(headerIndex + 1) {
            if label(of: sibling) == "See all", canPress(sibling) { seeAll = sibling; break }
            guard rows.count < rowCount, let title = sideQuestionRowLabel(sibling) else { break }
            rows.append((element: sibling, label: title))
        }
        return SideQuestionSection(header: header, rows: rows, seeAll: seeAll)
    }

    /// Recognizes native question rows without using their delete controls as navigation actions.
    private static func sideQuestionRowLabel(_ element: AXUIElement) -> String? {
        guard attribute(element, kAXRoleAttribute) as? String == kAXButtonRole, canPress(element),
              let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement],
              let first = children.first, attribute(first, kAXRoleAttribute) as? String == kAXStaticTextRole,
              let title = attribute(first, kAXValueAttribute) as? String else { return nil }
        let deleteLabel = "Delete side question: " + title
        let hasQuestionActions = children.contains { child in
            guard attribute(child, kAXRoleAttribute) as? String == kAXGroupRole,
                  let actions = attribute(child, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            return actions.contains { label(of: $0) == deleteLabel }
        }
        return hasQuestionActions ? title : nil
    }

    /// Verifies the active side pane is visibly rendering a Side Question heading.
    private static func showsSideQuestion(_ route: AntigravitySideQuestionRoute, in nodes: [AXUIElement]) -> Bool {
        nodes.contains { node in
            guard let role = attribute(node, kAXRoleAttribute) as? String, let title = label(of: node) else { return false }
            if role == kAXButtonRole,
               AntigravitySideQuestionRoute.normalizedLabel(title) == "Edit side question title: " + route.selectedLabel {
                return true
            }
            return role == kAXGroupRole && route.selectedLabel == "Side Question" && title == "Side Question"
        }
    }
}
