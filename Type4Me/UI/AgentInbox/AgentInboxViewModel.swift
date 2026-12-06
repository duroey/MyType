import Foundation
import Combine

enum AgentInboxCopy {
    enum Label: CaseIterable {
        case title, close, emptyTitle, emptyDetail, unread, open, opening
        case openFailed, cannotOpen, openApplication, openedApplicationOnly, monitoringUnavailable, dismiss, dismissHint, showInbox, entryDetail
        case acknowledge, acknowledgeHint
        case running, waiting, idle, completed, interrupted, failed, unknown, input, approval
    }

    /// Renders queue copy without translating conversation titles or native messages.
    ///
    /// Args:
    ///   label: Semantic UI label.
    ///   language: Currently selected interface language.
    ///
    /// Returns:
    ///   Chinese or English display text.
    static func text(_ label: Label, language: AppLanguage, application: AgentDesktopApplication? = nil) -> String {
        let values: (String, String)
        switch label {
        case .title: values = ("Agent 消息", "Agent inbox")
        case .showInbox: values = ("打开消息队列", "Open agent inbox")
        case .entryDetail: values = ("查看 Agent 进度、完成消息和待办请求", "View agent progress, results, and requests")
        case .close: values = ("收起消息队列", "Hide inbox")
        case .emptyTitle: values = ("消息会出现在这里", "Your agents’ updates appear here")
        case .emptyDetail: values = ("开启本地会话后，这里会显示 ChatGPT、Codex、Claude、Antigravity 和 WorkBuddy 的工作进度，以及需要你处理的消息。", "With local conversations enabled, see progress from ChatGPT, Codex, Claude, Antigravity, and WorkBuddy, along with updates that need your attention.")
        case .unread: values = ("未读", "Unread")
        case .open: values = ("打开会话继续回复", "Open conversation to reply")
        case .opening: values = ("正在打开会话…", "Opening conversation…")
        case .openFailed: values = ("会话未能打开，请检查对应应用后重试。", "Could not open this conversation. Check its app and try again.")
        case .cannotOpen: values = ("暂时无法定位原会话，请到对应应用查看。", "This conversation cannot be opened directly yet. Check its app.")
        case .openApplication: values = ("在官方客户端中打开", "Open in the official app")
        case .openedApplicationOnly:
            return AgentConversationOpenResult.applicationOnlyMessage(application, language: language)
        case .monitoringUnavailable: values = ("消息监听暂不可用，请检查应用配置。", "Live updates are unavailable. Check the app configuration.")
        case .dismiss: values = ("从队列移除", "Remove from inbox")
        case .dismissHint: values = ("仅隐藏这条消息，不会结束会话或批准操作。", "Hides this update without stopping the conversation or approving anything.")
        case .acknowledge: values = ("我知道了", "Got it")
        case .acknowledgeHint: values = ("移除这条消息，不打开会话。", "Remove this update without opening the conversation.")
        case .running: values = ("正在运行", "Working")
        case .waiting: values = ("等待中", "Waiting")
        case .idle: values = ("空闲", "Idle")
        case .completed: values = ("已完成", "Completed")
        case .interrupted: values = ("已中断", "Interrupted")
        case .failed: values = ("遇到问题", "Failed")
        case .unknown: values = ("状态暂不可用", "Status unavailable")
        case .input: values = ("需要你回复", "Needs your reply")
        case .approval: values = ("需要你批准", "Needs approval")
        }
        return language == .zh ? values.0 : values.1
    }

    /// Renders source health without exposing protocol details or native conversation content.
    ///
    /// Args:
    ///   issue: Semantic compatibility issue reported by an observer.
    ///   application: Desktop application affected by this issue.
    ///   language: Current interface language, resolved on each render.
    ///
    /// Returns:
    ///   A short localized warning independent of queue messages.
    static func sourceIssue(
        _ issue: AgentInboxSourceIssue, application: AgentDesktopApplication, language: AppLanguage
    ) -> String {
        switch issue {
        case .incompatibleFormat:
            return language == .zh
                ? "暂不支持 \(application.displayName) 的消息格式，无法确认最新状态。"
                : "\(application.displayName) updates use an unsupported format. The latest status cannot be confirmed."
        }
    }

    /// Prioritizes outstanding requests over a completed or idle execution state.
    ///
    /// Args:
    ///   item: Current session state with independent outstanding requests.
    ///
    /// Returns:
    ///   One or more semantic status labels, with approval first when both are pending.
    static func statusLabels(for item: AgentInboxItem) -> [Label] {
        var pending: [Label] = []
        if item.pendingRequests.contains(where: { $0.kind == .approval }) { pending.append(.approval) }
        if item.pendingRequests.contains(where: { $0.kind == .input }) { pending.append(.input) }
        if !pending.isEmpty { return item.status == .unknown ? [.unknown] + pending : pending }
        switch item.status {
        case .running: return [.running]
        case .waiting: return [.waiting]
        case .idle: return [.idle]
        case .completed: return [.completed]
        case .interrupted: return [.interrupted]
        case .failed: return [.failed]
        case .unknown: return [.unknown]
        }
    }

    /// Builds an accessible row label in the active UI language.
    ///
    /// Args:
    ///   item: Queue item whose original title is preserved.
    ///   language: Active interface language.
    ///
    /// Returns:
    ///   Provider, title, statuses and unread information.
    static func accessibilityLabel(for item: AgentInboxItem, language: AppLanguage) -> String {
        var parts = [item.session.sourceDisplayName,
                     AgentSessionDescriptor.displayTitle(item.session.title, language: language)]
        parts += statusLabels(for: item).map { text($0, language: language) }
        if item.isUnread { parts.append(text(.unread, language: language)) }
        return parts.joined(separator: ", ")
    }
}

@MainActor
final class AgentInboxViewModel: ObservableObject {
    typealias Opener = @MainActor (AgentSessionDescriptor) async throws -> AgentConversationOpenResult

    @Published private(set) var openingID: String?
    @Published private(set) var failedID: String?
    @Published private(set) var failure: AgentInboxCopy.Label?
    private let opener: Opener
    private let markRead: (AgentInboxItem) -> Void
    private var navigationTask: Task<AgentConversationOpenResult, Error>?
    private var generation = 0
    var isBusy: Bool { openingID != nil }

    /// Creates a queue navigator with replaceable app launching and read receipts.
    ///
    /// Args:
    ///   opener: Opens the selected conversation or its official application.
    ///   markRead: Acknowledges the selected snapshot after navigation or an explicit Got it action.
    init(
        opener: @escaping Opener = { session in
            try await AgentDesktopLauncherService.shared.openConversation(.session(session), waitForReadReceipt: true)
        },
        markRead: @escaping (AgentInboxItem) -> Void
    ) {
        self.opener = opener
        self.markRead = markRead
    }

    /// Acknowledges a completed or failed update without opening or modifying its native conversation.
    ///
    /// Args:
    ///   item: Exact displayed snapshot; the store preserves any newer native update.
    func acknowledge(_ item: AgentInboxItem) {
        guard !isBusy, item.canAcknowledge else { return }
        failedID = nil
        failure = nil
        markRead(item)
    }

    /// Opens the selected queue conversation, falling back to its official application.
    ///
    /// Args:
    ///   item: Selected queue snapshot, including its native identity.
    ///
    /// Returns:
    ///   Nothing. Failed launches retain the unread state and display localized feedback.
    func open(_ item: AgentInboxItem) async {
        guard !isBusy else { return }
        failure = nil
        failedID = nil
        guard !item.session.isChatGPTConversation || item.session.canOpenExistingConversation else {
            failedID = item.id
            failure = .cannotOpen
            return
        }
        openingID = item.id
        let token = generation
        let opener = opener
        let task = Task {
            try Task.checkCancellation()
            return try await opener(item.session)
        }
        navigationTask = task
        defer {
            if generation == token {
                openingID = nil
                navigationTask = nil
            }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == token else { return }
            if result == .conversation {
                markRead(item)
            } else {
                failedID = item.id
                failure = .openedApplicationOnly
            }
        } catch {
            guard generation == token else { return }
            if error is WorkBuddyNavigationNotice { return }
            if error is CancellationError { return }
            if !Task.isCancelled, (error as? URLError)?.code != .cancelled {
                DebugFileLogger.log("[AgentInbox] open_failed source=\(item.session.application.rawValue) "
                    + "error_type=\(String(describing: type(of: error))) error_code=\((error as NSError).code)")
            }
            failedID = item.id
            failure = .openFailed
        }
    }

    /// Invalidates pending presentation callbacks when the panel is explicitly closed.
    ///
    /// Returns:
    ///   Nothing. Native sessions and in-memory queue items remain unchanged.
    func resetPresentation() {
        generation &+= 1
        navigationTask?.cancel()
        navigationTask = nil
        openingID = nil
        failedID = nil
        failure = nil
    }
}
