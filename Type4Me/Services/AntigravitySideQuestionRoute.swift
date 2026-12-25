import Foundation

/// Resolves one user-authored side question against the native owner's overview order.
struct AntigravitySideQuestionRoute: Equatable, Sendable {
    /// Native labels belong to the Hub's locale, independently of MyType's language.
    enum Control {
        case newTab, togglePane, search, section, seeAll, overview, untitled
        case editTitle(String), deleteRow(String)

        func matches(_ label: String?) -> Bool {
            guard let label else { return false }
            switch self {
            case .newTab: return label == "New Tab" || label == "New tab" || label == "新标签页"
            case .togglePane: return label == "Toggle Side Panel" || label == "显示/隐藏侧边栏" || label == "切换侧边面板"
            case .search: return label == "Search for content to open" || label == "搜索要打开的内容"
            case .section: return label == "Side Questions" || label == "分支问题"
            case .seeAll: return label == "See all" || label == "查看全部"
            case .overview: return label == "Overview" || label == "概览"
            case .untitled: return label == "Side Question" || label == "支线提问"
            case .editTitle(let title):
                return label == "Edit side question title: " + title || label == "编辑支线提问标题：" + title
            case .deleteRow(let title):
                return label == "Delete side question: " + title || label == "删除分支问题：" + title
            }
        }
    }

    struct TabState {
        let active: Bool
        let directTitle: String?

        /// Include file and artifact tabs in the ambiguity check. The label alone
        /// cannot distinguish a document from a side question with the same name.
        func mountedTabIndex(in titles: [String?]) -> Int? {
            guard let directTitle else { return nil }
            let matches = titles.indices.filter { index in
                titles[index].map(AntigravitySideQuestionRoute.normalizedLabel) == directTitle
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    private struct Row: Equatable, Sendable {
        let id: String
        let label: String
    }

    static let trajectoryType = "CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION"

    let ownerID: String
    let sessionID: String
    private let rows: [Row]
    private let selectedIndex: Int

    var count: Int { rows.count }
    var selectedLabel: String { rows[selectedIndex].label }

    /// Resolves the exact child ID and exactly one local owner from the full native catalog.
    ///
    /// Args:
    ///   sessionID: Selected inbox conversation UUID.
    ///   summaries: Fresh catalog from the verified Antigravity runtime.
    ///   maximumRows: Bound on the number of entries in the native overview.
    /// Returns:
    ///   The side question route, or nil for a standard conversation.
    /// Raises:
    ///   AntigravityRuntimeError: A side question's exact owner or position cannot be established.
    static func resolve(sessionID: String, summaries: [String: AntigravityNativeSummary],
                        maximumRows: Int) throws -> Self? {
        guard let id = canonicalID(sessionID),
              AntigravityDesktopNavigator.confirmsMembership(sessionID: id, summaries: summaries) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        let ownerMatches = summaries.filter { entry in
            entry.value.annotations?.sideQuestionCascadeIds?.contains(where: { canonicalID($0) == id }) == true
        }
        if ownerMatches.isEmpty,
           summaries.first(where: { canonicalID($0.key) == id })?.value.trajectoryType != trajectoryType { return nil }
        guard ownerMatches.count == 1, let owner = ownerMatches.first,
              let ownerID = canonicalID(owner.key), ownerID != id,
              AntigravityDesktopNavigator.confirmsMembership(sessionID: ownerID, summaries: summaries),
              owner.value.trajectoryType != trajectoryType,
              let annotations = owner.value.annotations, let nativeIDs = annotations.sideQuestionCascadeIds,
              nativeIDs.count <= maximumRows else {
            throw AntigravityRuntimeError.navigationUnavailable
        }

        // Antigravity displays the owner's saved side questions in reverse order.
        let rows = nativeIDs.reversed().compactMap { value -> Row? in
            guard let rowID = canonicalID(value), rowID != ownerID else { return nil }
            let title = normalizedLabel(annotations.sideQuestionTitles?[value] ?? "")
            return Row(id: rowID, label: title.isEmpty ? "Side Question" : title)
        }
        guard rows.count == nativeIDs.count, Set(rows.map(\.id)).count == rows.count,
              let index = rows.firstIndex(where: { $0.id == id }) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        return Self(ownerID: ownerID, sessionID: id, rows: rows, selectedIndex: index)
    }

    /// Checks the visible overview prefix before translating the selected UUID to a button position.
    ///
    /// Args:
    ///   labels: Ordered row labels read from the owner's native Side Questions section.
    /// Returns:
    ///   The selected row's position when the visible list agrees with the native catalog.
    func matchingRowIndex(_ labels: [String]) -> Int? {
        guard labels.indices.contains(selectedIndex), matchesVisibleRows(labels) else { return nil }
        return selectedIndex
    }

    /// Checks the order of either the initial or fully expanded native list.
    func matchesVisibleRows(_ labels: [String]) -> Bool {
        !labels.isEmpty && labels.count <= rows.count
            && labels.map(Self.normalizedLabel) == rows.prefix(labels.count).map(\.label)
    }

    /// Identifies the active saved side question to corroborate against its visible heading.
    ///
    /// Args:
    ///   ownerID: Conversation ID from the focused window's native page.
    ///   data: Bounded native layout data.
    ///   summaries: Current catalog of native conversation identities.
    ///   maximumRows: Maximum size of the owner's side question list.
    /// Returns:
    ///   A route with an exact active tab and an unambiguous heading, if available.
    static func activeViewingRoute(ownerID: String, data: Data,
                                   summaries: [String: AntigravityNativeSummary], maximumRows: Int) throws -> Self? {
        guard let pane = try pane(ownerID: ownerID, from: data),
              let tab = pane.tabs.first(where: { $0.id == pane.activeTabId }),
              let id = boundID(tab, ownerID: ownerID),
              let route = try resolve(sessionID: id, summaries: summaries, maximumRows: maximumRows),
              route.ownerID == ownerID,
              route.rows.lazy.filter({ $0.label == route.selectedLabel }).count == 1 else { return nil }
        let tabState = route.tabState(in: pane)
        return tabState.active && tabState.directTitle != nil ? route : nil
    }

    /// Confirms that the persisted active tab is bound to this exact owner and side question.
    ///
    /// Args:
    ///   data: Bounded Antigravity app storage from the current local user.
    /// Returns:
    ///   Whether the known layout schema records the selected tab as active.
    func confirmsActiveTab(_ data: Data) throws -> Bool {
        try tabState(data).active
    }

    /// Resolves an already-mounted side tab using its saved ID and unambiguous native label.
    ///
    /// Args:
    ///   data: Bounded Antigravity app storage from the current local user.
    /// Returns:
    ///   The active-ID receipt and any label suitable for selecting the existing tab.
    func tabState(_ data: Data) throws -> TabState {
        guard let pane = try Self.pane(ownerID: ownerID, from: data) else {
            return TabState(active: false, directTitle: nil)
        }
        return tabState(in: pane)
    }

    /// Checks the decoded owner's pane for an exact tab identity and unique rendered label.
    private func tabState(in pane: Layout.Pane) -> TabState {
        let target = "side_question__" + sessionID
        let matches = pane.tabs.filter { $0.id == target }
        guard matches.count == 1, let tab = matches.first, Self.boundID(tab, ownerID: ownerID) == sessionID else {
            return TabState(active: false, directTitle: nil)
        }
        let mounted = pane.tabs.filter { $0.content.type == "sideQuestionView" }
        let labels = mounted.compactMap { tab in
            Self.boundID(tab, ownerID: ownerID).flatMap { id in rows.first(where: { $0.id == id })?.label }
        }
        let title = labels.count == mounted.count && labels.filter { $0 == selectedLabel }.count == 1
            ? selectedLabel : nil
        return TabState(active: pane.activeTabId == target, directTitle: title)
    }

    /// Selects the requested owner's pane from the known layout version.
    private static func pane(ownerID: String, from data: Data) throws -> Layout.Pane? {
        let decoder = JSONDecoder()
        guard let stored = try decoder.decode(Preferences.self, from: data).auxiliaryPane else { return nil }
        let layout = try decoder.decode(Layout.self, from: Data(stored.utf8))
        return layout.version == 1 ? layout.conversationPanes[ownerID] : nil
    }

    /// Accepts only a saved side-question tab whose content agrees with its key and owner.
    private static func boundID(_ tab: Layout.Pane.Tab, ownerID: String) -> String? {
        guard tab.content.type == "sideQuestionView", let question = tab.content.sideQuestionView,
              let id = canonicalID(question.cascadeId), tab.id == "side_question__" + id,
              question.parentCascadeId == nil || canonicalID(question.parentCascadeId) == ownerID else { return nil }
        return id
    }

    /// Normalizes the whitespace display used by Antigravity overview labels.
    static func normalizedLabel(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Normalizes a native catalog or layout identifier for exact comparisons.
    private static func canonicalID(_ value: String?) -> String? {
        value.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    private struct Preferences: Decodable {
        let auxiliaryPane: String?

        enum CodingKeys: String, CodingKey { case auxiliaryPane = "aux-pane-v2-session" }
    }

    private struct Layout: Decodable {
        struct Pane: Decodable {
            struct Tab: Decodable {
                struct Content: Decodable {
                    struct SideQuestion: Decodable {
                        let cascadeId: String?
                        let parentCascadeId: String?
                    }

                    let type: String
                    let sideQuestionView: SideQuestion?
                }

                let id: String
                let content: Content
            }

            let activeTabId: String?
            let tabs: [Tab]
        }

        let version: Int?
        let conversationPanes: [String: Pane]
    }
}
