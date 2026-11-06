import SwiftUI

/// One session count shared by the status item, menu entry, and inbox heading.
struct AgentInboxSummary {
    private static let maximumDisplayedCount = 99
    let count: Int

    /// Counts active or actionable sessions once, independently of unread flags.
    ///
    /// Args:
    ///   items: Provider-qualified, unique rows from the current inbox snapshot.
    init(items: [AgentInboxItem]) {
        count = items.lazy.filter {
            $0.status == .running || $0.status == .waiting || $0.needsAttention
        }.count
    }

    var countText: String {
        count > Self.maximumDisplayedCount ? "\(Self.maximumDisplayedCount)+" : String(count)
    }

    /// Names the destination and carries the same visible count as its status item.
    ///
    /// Args:
    ///   language: Current interface language, resolved on every render.
    ///
    /// Returns:
    ///   A localized menu title, omitting the count when there are no active rows.
    func menuTitle(language: AppLanguage) -> String {
        let title = language == .zh ? "Agent 消息队列" : "Agent Inbox"
        guard count > 0 else { return title }
        return language == .zh ? "\(title)（\(countText)）" : "\(title) (\(countText))"
    }

    /// Explains the exact total without presenting it as an unread-message badge.
    ///
    /// Args:
    ///   language: Current interface language.
    ///
    /// Returns:
    ///   The accessible label and hover description for this inbox snapshot.
    func accessibilityLabel(language: AppLanguage) -> String {
        if language == .zh { return "Agent 消息队列：\(count) 个会话正在工作或待处理" }
        let noun = count == 1 ? "conversation" : "conversations"
        return "Agent Inbox: \(count) \(noun) working or needing attention"
    }
}

/// A live, counted inbox destination in the native menu, matching the status item.
struct AgentInboxMenuEntry: View {
    @ObservedObject var inbox: AgentInboxStore
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault
    let onOpen: () -> Void

    var body: some View {
        let language = AppLanguage(rawValue: languageRaw) ?? .en
        let summary = AgentInboxSummary(items: inbox.items)
        Button(action: onOpen) {
            Text(summary.menuTitle(language: language))
        }
        .help(summary.accessibilityLabel(language: language))
    }
}
