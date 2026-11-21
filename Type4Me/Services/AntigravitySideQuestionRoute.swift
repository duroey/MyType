import Foundation

/// Resolves one user-authored side question against the native owner's overview order.
struct AntigravitySideQuestionRoute: Equatable, Sendable {
    struct TabState {
        let active: Bool
        let directTitle: String?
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
        let unavailable = TabState(active: false, directTitle: nil)
        let decoder = JSONDecoder()
        guard let stored = try decoder.decode(Preferences.self, from: data).auxiliaryPane else { return unavailable }
        let layout = try decoder.decode(Layout.self, from: Data(stored.utf8))
        let target = "side_question__" + sessionID
        guard layout.version == 1, let pane = layout.conversationPanes[ownerID] else { return unavailable }
        let matches = pane.tabs.filter { $0.id == target }
        guard matches.count == 1, let tab = matches.first, boundID(tab) == sessionID else {
            return unavailable
        }
        let mounted = pane.tabs.filter { $0.content.type == "sideQuestionView" }
        let labels = mounted.compactMap { tab in
            boundID(tab).flatMap { id in rows.first(where: { $0.id == id })?.label }
        }
        let title = labels.count == mounted.count && labels.filter { $0 == selectedLabel }.count == 1
            ? selectedLabel : nil
        return TabState(active: pane.activeTabId == target, directTitle: title)
    }

    /// Accepts only a saved side-question tab whose content agrees with its key and owner.
    private func boundID(_ tab: Layout.Pane.Tab) -> String? {
        guard tab.content.type == "sideQuestionView", let question = tab.content.sideQuestionView,
              let id = Self.canonicalID(question.cascadeId), tab.id == "side_question__" + id,
              question.parentCascadeId == nil || Self.canonicalID(question.parentCascadeId) == ownerID else { return nil }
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
