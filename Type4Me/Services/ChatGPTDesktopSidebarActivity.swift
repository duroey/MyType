import AppKit
import ApplicationServices
import Foundation

/// Reads the ChatGPT desktop sidebar's rendered Working indicator without activating an application or chat.
struct ChatGPTDesktopSidebarActivity {
    typealias Observation = ChatGPTDesktopActivityLog.Observation

    struct TitleObservation: Equatable, Sendable {
        let title: String
        let row: RenderedRow
        let timestamp: Date
        let activity: ChatGPTDesktopActivityLog.Activity
    }

    /// Identifies one rendered row, never a conversation. Chromium's node number is local to its window.
    struct RenderedRow: Equatable, Sendable {
        let window: CFHashCode
        let node: Int64
    }

    struct Configuration {
        var maximumWindows = 5
        var maximumNodes = 960
        var maximumChildren = 192
        var maximumDepth = 36
        var maximumPollSeconds: TimeInterval = 0.48
        var messagingTimeout: Float = 0.035
        var maximumTracked = 128
        var maximumTitleCharacters = 256
        var maximumEvidenceAge: TimeInterval = 5 * 60
    }

    enum Scope { case windows, shell, sidebar, row }
    enum Presentation { case visible, hovered, outsideWindow, unavailable }

    struct Metadata {
        let role: String
        var subrole: String? = nil
        var row = false
        var hidden = false
        var url: URL? = nil
        var label: String? = nil
        var masksIndicator = false
        var rendererNavigation = false
        var nativeThreadRow = false
        var primaryTitleControl = false
    }

    /// Limits the platform adapter to roles, links, and indicator labels within the relevant tree.
    struct Access<Element> {
        let metadata: (Element, Scope) -> Metadata?
        let children: (Element, Int) -> [Element]?
        var presentation: (Element, Element) -> Presentation = { _, _ in .visible }
        var title: (Element) -> String? = { _ in nil }
        var identity: (Element, Element) -> RenderedRow? = { _, _ in nil }
    }

    private enum Indicator: Int { case absent, uncertain, working }
    private struct Row<Element> {
        var ids = Set<String>()
        var complete = true
        var indicator = Indicator.absent
        var titleControls: [Element] = []
    }

    private struct TitleCandidate<Element> {
        let element: Element
        let window: Element
        let row: Row<Element>
    }

    private struct NamedIndicator { let state: Indicator; let row: RenderedRow }
    private struct WorkingTitle { let row: RenderedRow; let observedAt: Date }

    private static let navigation = Set(["Chat history", "聊天记录", "對話紀錄", "Home", "首页", "首頁",
                                         "Activity", "活动", "活動紀錄"])
    private static let working = Set(["Working", "处理中", "處理中"])
    private static let containers = Set(["AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXTabGroup",
                                         "AXList", "AXOutline", "AXRow", "AXCell", "AXToolbar", "AXLayoutArea"])
    private static let blocked = Set(["AXLandmarkMain", "AXDocumentArticle", "AXDocument", "AXApplicationDialog",
                                      "AXApplicationAlertDialog", "AXLandmarkSearch", "AXLandmarkBanner",
                                      "AXLandmarkContentInfo", "AXLandmarkForm", "AXTabPanel"])
    private let configuration: Configuration
    private var process: Int32?
    private var lastWorking: [String: Date] = [:]
    private var absentOnLastRead = Set<String>()
    private var workingTitles: [String: WorkingTitle] = [:]
    private var absentTitles = Set<String>()
    private(set) var titleObservations: [TitleObservation] = []

    /// Creates a reader with caps on AX IPC, tree traversal and previously rendered working rows.
    init(configuration: Configuration = .init()) { self.configuration = configuration }

    /// Reads the native application with its existing Accessibility authorization.
    ///
    /// Args:
    ///   pid: Sign-verified ChatGPT desktop PID supplied by the owning monitor.
    ///   now: Observation time shared with the other native sources.
    /// Returns:
    ///   Visible Working observations and withdrawals of previously seen indicators.
    mutating func snapshot(pid: Int32, now: Date = Date()) -> [Observation] {
        titleObservations.removeAll(keepingCapacity: true)
        guard AXIsProcessTrusted(), !Task.isCancelled,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !app.isHidden,
              app.bundleIdentifier == "com.openai.codex" else {
            absentOnLastRead.removeAll()
            absentTitles.removeAll()
            return []
        }
        let adapter = Native(timeout: configuration.messagingTimeout, budget: configuration.maximumPollSeconds)
        let application = AXUIElementCreateApplication(pid)
        guard let windows = adapter.elements(application, kAXWindowsAttribute, configuration.maximumWindows) else {
            absentOnLastRead.removeAll()
            absentTitles.removeAll()
            return []
        }
        return snapshot(windows: windows, pid: pid, now: now,
                        access: .init(metadata: adapter.metadata, children: adapter.children, presentation: adapter.presentation,
                                      title: adapter.primaryTitle, identity: adapter.identity))
    }

    /// Combines duplicate sidebar appearances and withdraws only a previously visible indicator.
    ///
    /// Args:
    ///   windows: Native top-level windows belonging to the verified process.
    ///   pid: Process that owns this snapshot.
    ///   now: Observation time.
    ///   access: Role-scoped, read-only tree adapter.
    mutating func snapshot<Element>(windows: [Element], pid: Int32, now: Date, access: Access<Element>) -> [Observation] {
        if process != pid {
            process = pid
            lastWorking.removeAll()
            absentOnLastRead.removeAll()
            workingTitles.removeAll()
            absentTitles.removeAll()
        }
        titleObservations.removeAll(keepingCapacity: true)
        lastWorking = lastWorking.filter { now.timeIntervalSince($0.value) <= configuration.maximumEvidenceAge }
        workingTitles = workingTitles.filter { now.timeIntervalSince($0.value.observedAt) <= configuration.maximumEvidenceAge }
        let scan = Scan(access: access, configuration: configuration)
        for window in windows.prefix(configuration.maximumWindows) {
            scan.visit(window, window: window, scope: .windows, depth: 0)
        }
        observeTitles(scan.namedIndicators(previouslyWorking: Set(workingTitles.keys)), now: now)
        var absent = Set<String>()
        var events: [Observation] = []
        for (id, state) in scan.indicators.sorted(by: { $0.key < $1.key }) {
            switch state {
            case .working:
                lastWorking[id] = now
                events.append(.init(conversationID: id, timestamp: now, activity: .running))
            case .absent where lastWorking[id] != nil && !scan.truncated:
                // A React rerender or hover can briefly remove an indicator. Confirm the same visible row twice.
                if absentOnLastRead.contains(id) {
                    lastWorking.removeValue(forKey: id)
                    events.append(.init(conversationID: id, timestamp: now, activity: .idle))
                } else {
                    absent.insert(id)
                }
            default:
                break
            }
        }
        absentOnLastRead = absent
        if lastWorking.count > configuration.maximumTracked {
            for (id, _) in lastWorking.sorted(by: { $0.value < $1.value }).prefix(lastWorking.count - configuration.maximumTracked) {
                lastWorking.removeValue(forKey: id)
                absentOnLastRead.remove(id)
            }
        }
        return events
    }

    /// Emits transient titles for a separate account-scoped, all-source exact-uniqueness lookup.
    /// A different rendered row with the same title has no authority to end the original row's work.
    private mutating func observeTitles(_ indicators: [String: NamedIndicator], now: Date) {
        var absent = Set<String>()
        for (title, result) in indicators.sorted(by: { $0.key < $1.key }) {
            switch result.state {
            case .working:
                workingTitles[title] = .init(row: result.row, observedAt: now)
                titleObservations.append(.init(title: title, row: result.row, timestamp: now, activity: .running))
            case .absent where workingTitles[title]?.row == result.row:
                if absentTitles.contains(title) {
                    workingTitles.removeValue(forKey: title)
                    titleObservations.append(.init(title: title, row: result.row, timestamp: now, activity: .idle))
                } else { absent.insert(title) }
            default: break
            }
        }
        absentTitles = absent
        if workingTitles.count > configuration.maximumTracked {
            for (title, _) in workingTitles.sorted(by: { $0.value.observedAt < $1.value.observedAt })
                .prefix(workingTitles.count - configuration.maximumTracked) {
                workingTitles.removeValue(forKey: title)
                absentTitles.remove(title)
            }
        }
    }

    private final class Scan<Element> {
        let access: Access<Element>
        let configuration: Configuration
        let deadline: TimeInterval
        var remaining: Int
        var indicators: [String: Indicator] = [:]
        var truncated = false
        var candidates: [TitleCandidate<Element>] = []

        init(access: Access<Element>, configuration: Configuration) {
            self.access = access
            self.configuration = configuration
            remaining = configuration.maximumNodes
            deadline = ProcessInfo.processInfo.systemUptime + configuration.maximumPollSeconds
        }

        /// Prunes documents and unrelated landmarks before requesting any children or content.
        func visit(_ node: Element, window: Element, scope: Scope, depth: Int) {
            guard let data = metadata(node, scope: scope, depth: depth), !data.hidden else { return }
            if data.role == "AXWebArea" {
                if scope == .windows, let url = data.url, ChatGPTDesktopSidebarActivity.isShell(url) {
                    descend(node, window: window, scope: .shell, depth: depth)
                }
                return
            }
            if let subrole = data.subrole {
                if ChatGPTDesktopSidebarActivity.blocked.contains(subrole) { return }
                if subrole == "AXLandmarkNavigation" {
                    if scope == .shell, data.rendererNavigation,
                       let label = data.label, ChatGPTDesktopSidebarActivity.navigation.contains(label) {
                        descend(node, window: window, scope: .sidebar, depth: depth)
                    }
                    return
                }
                if subrole.hasPrefix("AXLandmark"), scope == .shell, subrole != "AXLandmarkComplementary" { return }
            }
            if scope == .sidebar, data.row {
                var row = Row<Element>()
                readRow(node, data: data, depth: depth, row: &row, outer: true)
                if data.nativeThreadRow { candidates.append(.init(element: node, window: window, row: row)) }
                guard row.ids.count == 1, let id = row.ids.first else { return }
                let presentation = access.presentation(node, window)
                guard presentation == .visible || presentation == .hovered else { return }
                var state = row.indicator
                if !row.complete || (presentation == .hovered && state == .absent) { state = .uncertain }
                if (indicators[id]?.rawValue ?? -1) < state.rawValue { indicators[id] = state }
                return
            }
            if ChatGPTDesktopSidebarActivity.containers.contains(data.role) {
                descend(node, window: window, scope: scope, depth: depth)
            }
        }

        private func descend(_ node: Element, window: Element, scope: Scope, depth: Int) {
            guard let nodes = access.children(node, configuration.maximumChildren) else { truncated = true; return }
            for child in nodes {
                if remaining <= 0 { truncated = true; break }
                visit(child, window: window, scope: scope, depth: depth + 1)
            }
        }

        private func metadata(_ node: Element, scope: Scope, depth: Int) -> Metadata? {
            guard depth <= configuration.maximumDepth, remaining > 0, !Task.isCancelled,
                  ProcessInfo.processInfo.systemUptime <= deadline else { remaining = 0; truncated = true; return nil }
            remaining -= 1
            let result = access.metadata(node, scope)
            if result == nil { truncated = true }
            return result
        }

        /// Reads only the current row. Links, names or statuses in siblings or nested documents cannot match it.
        private func readRow(_ node: Element, data: Metadata, depth: Int, row: inout Row<Element>, outer: Bool = false) {
            guard !data.hidden, !data.row || outer else { return }
            if let subrole = data.subrole, subrole.hasPrefix("AXLandmark") || ChatGPTDesktopSidebarActivity.blocked.contains(subrole) { return }
            if data.primaryTitleControl { row.titleControls.append(node) }
            if data.masksIndicator || data.role == "AXImage" || data.role == "AXProgressIndicator"
                || data.subrole == "AXApplicationAlert" {
                if row.indicator == .absent { row.indicator = .uncertain }
            }
            if data.subrole == "AXApplicationStatus" || data.role == "AXStatusBar" {
                if let label = data.label, ChatGPTDesktopSidebarActivity.working.contains(label) { row.indicator = .working }
                else if row.indicator == .absent { row.indicator = .uncertain }
                return
            }
            if data.role == "AXLink" {
                if let url = data.url, let id = ChatGPTDesktopSidebarActivity.conversationID(url) { row.ids.insert(id) }
                else { row.complete = false }
            }
            guard ChatGPTDesktopSidebarActivity.containers.contains(data.role) || data.role == "AXLink"
                    || (data.role == "AXButton" && outer) else { return }
            guard let children = access.children(node, configuration.maximumChildren) else { row.complete = false; return }
            for child in children {
                guard let childData = metadata(child, scope: .row, depth: depth + 1) else { row.complete = false; return }
                readRow(child, data: childData, depth: depth + 1, row: &row)
            }
        }

        /// Reads primary title buttons only when a current or previously rendered Working state needs identity.
        /// The complete sidebar must be observable to veto another row with the same title.
        func namedIndicators(previouslyWorking: Set<String>) -> [String: NamedIndicator] {
            guard !truncated, !previouslyWorking.isEmpty || candidates.contains(where: { $0.row.indicator == .working && $0.row.ids.isEmpty })
            else { return [:] }
            var seen = Set<String>()
            var result: [String: NamedIndicator] = [:]
            for candidate in candidates {
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline, candidate.row.complete else { return [:] }
                // Chromium keeps off-window copies in the AX tree. Missing geometry cannot rule out a duplicate.
                let presentation = access.presentation(candidate.element, candidate.window)
                if presentation == .outsideWindow { continue }
                guard candidate.row.titleControls.count == 1, let button = candidate.row.titleControls.first,
                      let title = access.title(button), !title.isEmpty else { return [:] }
                guard title.count <= configuration.maximumTitleCharacters else { continue }
                guard seen.insert(title).inserted else { result.removeValue(forKey: title); continue }
                guard candidate.row.ids.isEmpty, candidate.row.indicator == .working || previouslyWorking.contains(title),
                      presentation != .unavailable, presentation != .hovered || candidate.row.indicator == .working,
                      let row = access.identity(candidate.element, candidate.window) else { continue }
                result[title] = .init(state: candidate.row.indicator, row: row)
            }
            return result
        }
    }

    private static func shellComponents(_ url: URL) -> URLComponents? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "app", c.host == "-", c.port == nil, c.user == nil, c.password == nil else { return nil }
        return c
    }

    private static func isShell(_ url: URL) -> Bool {
        shellComponents(url)?.percentEncodedPath == "/index.html"
    }

    /// Recognizes the renderer’s two exact conversation route forms in its own app origin.
    private static func conversationID(_ url: URL) -> String? {
        guard let c = shellComponents(url) else { return nil }
        let route: String
        if c.percentEncodedPath == "/index.html", let fragment = c.percentEncodedFragment {
            route = String(fragment.prefix { $0 != "?" })
        } else {
            guard c.fragment == nil else { return nil }
            route = c.percentEncodedPath
        }
        let parts = route.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == "", let last = parts.last, last.count == 36,
              let id = UUID(uuidString: String(last)), id.uuidString.lowercased() == last.lowercased() else { return nil }
        if parts.count == 3, parts[1] == "c" { return id.uuidString.lowercased() }
        if parts.count == 5, parts[1] == "g", !parts[2].isEmpty, parts[3] == "c",
           parts[2].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) {
            return id.uuidString.lowercased()
        }
        return nil
    }

    /// Distinguishes a genuine empty Chromium collection from a stale element or failed AX request.
    static func confirmedEmptyRange(_ error: AXError, readCount: () -> (AXError, Int)) -> Bool {
        guard error == .illegalArgument else { return false }
        let (status, count) = readCount()
        return status == .success && count == 0
    }

    /// Accepts Chromium's positive decimal AX node identifier, including the native CFString representation.
    static func renderedNodeNumber(_ value: Any) -> Int64? {
        let digits: String
        if let string = value as? String { digits = string }
        else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { digits = number.stringValue }
        else { return nil }
        guard let first = digits.utf8.first, (49...57).contains(first), digits.utf8.count <= 19,
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(digits)
    }

    /// Confirms Chromium's zero-height virtualized copy lies on or beyond its native window edge.
    static func collapsedOutsideWindow(_ row: CGRect, window: CGRect, frame: CGRect?) -> Bool {
        guard frame == row, row.width > 0, row.height == 0, !window.isEmpty, !window.isInfinite else { return false }
        return row.maxY <= window.minY || row.minY >= window.maxY || row.maxX <= window.minX || row.minX >= window.maxX
    }

    private final class Native {
        let timeout: Float
        private let deadline: TimeInterval
        private let pointer = CGEvent(source: nil)?.location
        private var windows: [CFHashCode: CGRect] = [:]

        init(timeout: Float, budget: TimeInterval) {
            self.timeout = timeout
            self.deadline = ProcessInfo.processInfo.systemUptime + budget
        }

        /// Reads only identifiers appropriate for the current role; the bodies and titles of chats are never requested.
        func metadata(_ node: AXUIElement, _ scope: Scope) -> Metadata? {
            let fields = [kAXRoleAttribute, kAXSubroleAttribute, "AXDOMClassList", "AXHidden"]
            guard let values = attributes(node, fields), let role = values[0] as? String else { return nil }
            let subrole = values[1] as? String
            let classes = values[2] as? [String] ?? []
            let isRow = (role == "AXGroup" || role == "AXButton" || role == "AXRow" || role == "AXLink")
                && classes.contains("sidebar-item")
            var data = Metadata(role: role, subrole: subrole, row: isRow, hidden: values[3] as? Bool == true
                                || classes.contains("hidden") || classes.contains("invisible"))
            data.nativeThreadRow = scope == .sidebar && isRow && role == "AXGroup" && subrole == "AXApplicationGroup"
                && classes.contains("data-[app-action-sidebar-thread-selected=true]:bg-secondary-ghost-hover")
            data.primaryTitleControl = scope == .row && (role == "AXButton" || role == "AXLink")
                && classes.contains("before:sidebar-item")
            if scope == .windows, role == "AXWindow" {
                data.hidden = data.hidden || attributes(node, [kAXMinimizedAttribute])?.first as? Bool == true
            }
            if (scope == .windows && role == "AXWebArea") || (role == "AXLink" && (scope == .row || (scope == .sidebar && isRow))) {
                if let value = attributes(node, [kAXURLAttribute])?.first {
                    data.url = value as? URL ?? (value as? String).flatMap(URL.init(string:))
                }
            }
            // The desktop uses the same styled Navigation component on Home, Activity and Chat history.
            data.rendererNavigation = subrole == "AXLandmarkNavigation" && classes.contains { token in
                guard token.hasPrefix("Navigation-") else { return false }
                let suffix = token.dropFirst("Navigation-".count)
                return (4...12).contains(suffix.count) && suffix.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) }
            }
            if (scope == .shell && data.rendererNavigation)
                || (scope == .row && (subrole == "AXApplicationStatus" || role == "AXStatusBar")) {
                if let names = attributes(node, [kAXDescriptionAttribute, kAXTitleAttribute]) {
                    data.label = (names[0] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? names[1] as? String
                }
            }
            if scope == .row { data.masksIndicator = classes.contains("text-danger") || classes.contains("animate-pulse") }
            return data
        }

        func children(_ node: AXUIElement, _ limit: Int) -> [AXUIElement]? {
            elements(node, kAXChildrenAttribute, limit)
        }

        /// Fetches no more than one extra reference to detect oversized or partial child lists.
        func elements(_ node: AXUIElement, _ name: String, _ limit: Int) -> [AXUIElement]? {
            guard limit > 0, prepare(node) else { return nil }
            var value: CFArray?
            let result = AXUIElementCopyAttributeValues(node, name as CFString, 0, limit + 1, &value)
            if result == .noValue { return [] }
            if ChatGPTDesktopSidebarActivity.confirmedEmptyRange(result, readCount: {
                guard prepare(node) else { return (.cannotComplete, 0) }
                var count = 0
                let status = AXUIElementGetAttributeValueCount(node, name as CFString, &count)
                return (status, count)
            }) { return [] }
            guard result == .success, let nodes = value as? [AXUIElement], nodes.count <= limit else { return nil }
            return nodes
        }

        /// Ensures a rendered row intersects the window and treats hover-replaced indicators as unknown.
        func presentation(_ row: AXUIElement, _ window: AXUIElement) -> Presentation {
            let key = CFHash(window)
            if windows[key] == nil { windows[key] = bounds(window) }
            guard let window = windows[key], let frame = bounds(row), !frame.isInfinite,
                  !window.isEmpty, !window.isInfinite else { return .unavailable }
            if frame.isEmpty {
                guard let raw = attributes(row, ["AXFrame"])?.first,
                      CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID() else { return .unavailable }
                var complete = CGRect.null
                guard AXValueGetValue(raw as! AXValue, .cgRect, &complete),
                      ChatGPTDesktopSidebarActivity.collapsedOutsideWindow(frame, window: window, frame: complete) else { return .unavailable }
                return .outsideWindow
            }
            guard frame.intersects(window) else { return .outsideWindow }
            if let pointer, frame.contains(pointer) { return .hovered }
            return .visible
        }

        /// Reads only the renderer's primary thread button after row provenance has been verified.
        func primaryTitle(_ control: AXUIElement) -> String? {
            guard let names = attributes(control, [kAXTitleAttribute, kAXDescriptionAttribute]),
                  let title = names[0] as? String, !title.isEmpty, let label = names[1] as? String,
                  title == label else { return nil }
            return title
        }

        /// Scopes a Chromium renderer node number to its native AX window for disappearance tracking.
        func identity(_ node: AXUIElement, _ window: AXUIElement) -> RenderedRow? {
            guard let value = attributes(node, ["ChromeAXNodeId"])?.first,
                  let number = ChatGPTDesktopSidebarActivity.renderedNodeNumber(value) else { return nil }
            return .init(window: CFHash(window), node: number)
        }

        private func bounds(_ node: AXUIElement) -> CGRect? {
            guard let geometry = attributes(node, [kAXPositionAttribute, kAXSizeAttribute]),
                  CFGetTypeID(geometry[0] as CFTypeRef) == AXValueGetTypeID(),
                  CFGetTypeID(geometry[1] as CFTypeRef) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(geometry[0] as! AXValue, .cgPoint, &point),
                  AXValueGetValue(geometry[1] as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: point, size: size)
        }

        private func attributes(_ node: AXUIElement, _ names: [String]) -> [Any]? {
            guard prepare(node) else { return nil }
            var raw: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(node, names as CFArray, [], &raw)
            guard result == .success, let list = raw as? [Any], list.count == names.count else { return nil }
            return list
        }

        /// Bounds each messaging call by both the per-element and the remaining wall-clock budget.
        private func prepare(_ node: AXUIElement) -> Bool {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard !Task.isCancelled, remaining > 0 else { return false }
            return AXUIElementSetMessagingTimeout(node, min(timeout, Float(remaining))) == .success
        }
    }
}
