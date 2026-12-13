import Foundation

extension Notification.Name {
    static let agentActivityRoutingFinished = Notification.Name("mytype.agentActivityRoutingFinished")
}

enum AgentHistorySearchPreference {
    static let storageKey = "tf_agentHistorySearchEnabled"
    static let defaultEnabled = false

    /// Reads the user's history-search preference without changing saved settings.
    ///
    /// Returns:
    ///   Whether spoken activity queries should search historical messages.
    static var isEnabled: Bool {
        AgentSessionPrivacy.isAllowed
    }
}

struct AgentRouterResult: Equatable, Sendable {
    enum Outcome: String, Sendable {
        case requestedOpen, openedWithoutContinuation, matchedPreview, selectionRequired, noMatch, noSessions
        case noPreviousActivity, noPendingSelection, unsupported, cancelled, failed, catalogUnavailable
        case historySearchUnavailable, historyMappingUnavailable, handoffPrepared, handoffBusy
        case historyIndexUpdating, historyTimeUnavailable, openedProviderOnly
        case newTaskPrepared, newTaskBusy
        case sessionAccessRequired
    }

    let outcome: Outcome
    let activityTitle: String?
    let application: AgentDesktopApplication?
    let isChatGPTWork: Bool
    let unavailableApplications: [AgentDesktopApplication]

    /// Creates semantic feedback that can be rendered after a language change.
    ///
    /// Args:
    ///   outcome: Routing action or reason it could not proceed.
    ///   activityTitle: User or application title, kept verbatim.
    ///   application: Provider of the selected session.
    ///   unavailableApplications: Providers whose catalog or navigation is unavailable.
    init(
        outcome: Outcome, activityTitle: String? = nil,
        application: AgentDesktopApplication? = nil,
        unavailableApplications: [AgentDesktopApplication] = [], isChatGPTWork: Bool = false
    ) {
        self.outcome = outcome
        self.activityTitle = activityTitle
        self.application = application
        self.isChatGPTWork = isChatGPTWork
        self.unavailableApplications = unavailableApplications
    }

    var handled: Bool { outcome == .requestedOpen || outcome == .openedWithoutContinuation }
    var message: String { message(language: AppLanguage.current) }
    var historyStatus: String {
        switch outcome {
        case .requestedOpen, .openedWithoutContinuation: return "agent_launched"
        case .openedProviderOnly: return "agent_app_opened"
        case .matchedPreview: return "agent_matched"
        case .selectionRequired: return "agent_selection_required"
        case .handoffPrepared: return "agent_handoff_prepared"
        case .handoffBusy: return "agent_handoff_busy"
        case .newTaskPrepared: return "agent_new_task_prepared"
        case .sessionAccessRequired: return "agent_session_access_required"
        case .newTaskBusy: return "agent_new_task_busy"
        case .historyIndexUpdating: return "agent_index_updating"
        case .cancelled: return "discarded"
        case .unsupported: return "agent_session_unsupported"
        case .failed, .catalogUnavailable, .historySearchUnavailable, .historyMappingUnavailable, .historyTimeUnavailable: return "agent_launch_failed"
        default: return "agent_no_match"
        }
    }

    /// Renders feedback without claiming that a desktop chat or message was verified.
    ///
    /// Args:
    ///   language: Current UI language.
    ///
    /// Returns:
    ///   Localized action feedback.
    func message(language: AppLanguage) -> String {
        let zh = language == .zh
        let title = activityTitle.map { AgentSessionDescriptor.displayTitle($0, language: language) }
            ?? (zh ? "这件事" : "this activity")
        let app = isChatGPTWork ? "ChatGPT Work" : application?.displayName ?? "Agent"
        switch outcome {
        case .requestedOpen:
            return zh ? "已请求打开「\(title)」的 \(app) 会话。" : "Requested the \(app) conversation for “\(title)”."
        case .openedWithoutContinuation:
            return zh ? "已请求打开「\(title)」，但无法记住继续目标。" : "Requested “\(title)”, but could not remember it for continuation."
        case .matchedPreview:
            return zh ? "匹配到「\(title)」的 \(app) 会话。" : "Matched the \(app) conversation for “\(title)”."
        case .selectionRequired:
            return zh ? "再按 Agent 快捷键说“第一条”，或点击列表中的会话。"
                : "Press the Agent shortcut again and say “the first one”, or click a conversation in the list."
        case .openedProviderOnly:
            return AgentConversationOpenResult.applicationOnlyMessage(application, language: language)
        case .noMatch:
            let base = zh ? "没有找到足够匹配的事情，请换个称呼或查看事情列表。" : "No confident activity match. Try another name or browse activities."
            guard !unavailableApplications.isEmpty else { return base }
            let names = unavailableApplications.map(\.displayName).joined(separator: ", ")
            return base + (zh ? " \(names) 的会话列表或原会话定位暂不可用。" : " \(names) catalog or existing-chat navigation is unavailable.")
        case .noSessions:
            return zh ? "没有找到可用的会话，请先在 Agent 中开始一项任务。" : "No available conversations were found. Start a task in your agent first."
        case .noPreviousActivity:
            return zh ? "没有可继续的上次会话，请先查找这件事。" : "There is no previous conversation to continue. Find the activity first."
        case .noPendingSelection:
            return zh ? "当前没有这个编号，请按列表中的编号选择。" : "That number is unavailable. Choose a number shown in the list."
        case .unsupported:
            return zh ? "暂不能从外部定位 \(app) 的这个原会话。" : "This existing \(app) conversation cannot be located externally yet."
        case .cancelled:
            return zh ? "已取消 Agent 操作。" : "Agent action cancelled."
        case .sessionAccessRequired:
            return zh ? "请先在 Agent 设置中允许读取本机会话。" : "Allow access to local conversations in Agent settings first."
        case .failed:
            return zh ? "无法打开该会话或保存事情索引，请检查应用后重试。" : "Could not open the conversation or save the activities index. Check the app and try again."
        case .catalogUnavailable:
            return zh ? "会话列表暂不可读，原有事情索引已保留。" : "The conversation catalog is unavailable. Existing activity associations were preserved."
        case .handoffPrepared:
            return zh ? "已带入交接要求，请选择来源和接收会话。" : "Handoff request prepared. Choose the source and receiving conversations."
        case .handoffBusy:
            return zh ? "交接窗口正在处理另一项操作，请完成后再试。" : "The handoff window is busy. Finish its current operation and try again."
        case .newTaskPrepared:
            return zh ? "请确认新任务的项目。" : "Review the project for the new task."
        case .newTaskBusy:
            return zh ? "正在打开另一个新任务，请稍后再试。" : "Another new task is opening. Try again shortly."
        case .historySearchUnavailable:
            return zh ? "历史内容搜索暂不可用，请稍后再试。" : "History search is unavailable. Try again later."
        case .historyTimeUnavailable:
            return zh ? "暂时无法按对话时间查找，请稍后再试。" : "Searching by conversation time is unavailable. Try again later."
        case .historyIndexUpdating:
            return zh ? "暂未找到匹配；会话索引尚未确认完整，请查看设置中的索引状态。" : "No match found yet. Index coverage is not confirmed; check its status in Settings."
        case .historyMappingUnavailable:
            return zh ? "找到了历史记录，但暂时无法定位它的桌面原会话。" : "History was found, but its original desktop conversation could not be located."
        }
    }
}

struct AgentActivityQuery: Equatable, Sendable {
    enum Intent: Equatable, Sendable {
        case search(String, continuing: Bool), browse, continueLast, ordinal(Int), cancel
    }
    let intent: Intent

    /// Parses navigation words without treating directories or arbitrary text as commands.
    ///
    /// Args:
    ///   text: Final spoken transcript.
    ///
    /// Returns:
    ///   Activity search or an explicit continuation/selection command.
    static func parse(_ text: String) -> AgentActivityQuery {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！?？"))
        let lower = value.lowercased()
        if ["取消", "取消选择", "算了", "cancel"].contains(lower) { return Self(intent: .cancel) }
        if ["查看事情", "查看所有事情", "事情列表", "show activities", "list activities"].contains(lower) {
            return Self(intent: .browse)
        }
        if ["继续", "继续上次", "继续刚才", "继续刚才那个", "刚才那个", "继续这件事", "回到刚才",
            "continue", "continue last", "continue the last one"].contains(lower) {
            return Self(intent: .continueLast)
        }
        if let number = ordinalNumber(in: value) { return Self(intent: .ordinal(number)) }
        for prefix in ["继续", "continue "] where lower.hasPrefix(prefix) {
            let query = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(intent: .search(query, continuing: true))
        }
        for prefix in ["切换到", "打开", "查找", "搜索", "找到", "进入", "找", "go to ", "open ", "find ", "search for "]
        where lower.hasPrefix(prefix) {
            return Self(intent: .search(
                String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines), continuing: false
            ))
        }
        return Self(intent: .search(value, continuing: false))
    }

    /// Parses a complete list-selection phrase without consuming a title's ordinal prefix.
    ///
    /// Args:
    ///   text: Transcript after the existing outer command normalization.
    ///
    /// Returns:
    ///   A bare digit from one through nine or an explicitly marked positive row number;
    ///   nil when extra text or whitespace inside its numeric body remains.
    private static func ordinalNumber(in text: String) -> Int? {
        let edges = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？，,、；;：:\"“”‘’")
        )
        let normalized = text.trimmingCharacters(in: edges).lowercased()
        let englishValue = normalized.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let english = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth"]
        for (index, word) in english.enumerated() where englishValue == word || englishValue == "the \(word) one" {
            return index + 1
        }

        var numberText = normalized
        var hasSelectionMarker = false
        for prefix in ["选择", "打开", "选"] where numberText.hasPrefix(prefix) {
            numberText = String(numberText.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            hasSelectionMarker = true
            break
        }
        if numberText.hasPrefix("第") {
            numberText = String(numberText.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            hasSelectionMarker = true
        }
        if ["个", "条", "项"].contains(where: { numberText.hasSuffix($0) }) {
            numberText = String(numberText.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            hasSelectionMarker = true
        }
        guard !numberText.isEmpty else { return nil }
        if numberText.utf8.allSatisfy({ (48...57).contains($0) }),
           let number = Int(numberText), number > 0 {
            guard hasSelectionMarker || (numberText.utf8.count == 1 && number <= english.count) else { return nil }
            return number
        }
        guard hasSelectionMarker else { return nil }
        return chineseOrdinalNumber(numberText)
    }

    /// Converts the Chinese row numbers needed by the bounded candidate list.
    ///
    /// Args:
    ///   text: The complete numeric body after selection markers were removed.
    ///
    /// Returns:
    ///   A value from one through ninety-nine, or nil for additional words or malformed numerals.
    private static func chineseOrdinalNumber(_ text: String) -> Int? {
        let digits = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
                      "六": 6, "七": 7, "八": 8, "九": 9]
        if let value = digits[text] { return value }
        let parts = text.components(separatedBy: "十")
        guard parts.count == 2 else { return nil }
        let tens = parts[0].isEmpty ? 1 : digits[parts[0]]
        let units = parts[1].isEmpty ? 0 : digits[parts[1]]
        guard let tens, let units else { return nil }
        return tens * 10 + units
    }
}

/// Routes activities to stable existing-session identities, independently of directories.
actor AgentRouterService {
    typealias CatalogProvider = @Sendable () async throws -> AgentSessionCatalogSnapshot
    typealias SessionOpener = @Sendable (AgentConversationDestination) async throws -> AgentConversationOpenResult
    typealias RenameHandler = @Sendable (UUID, String) async throws -> Void
    typealias LinkHandler = @Sendable (String, UUID) async throws -> Void
    typealias CandidateChooser = @MainActor @Sendable (
        String, [AgentActivityCandidate], @escaping RenameHandler, @escaping LinkHandler
    ) async -> AgentActivityCandidate?
    typealias ResultSink = @Sendable (AgentRouterResult) -> Void
    typealias ContentSearchProvider = @Sendable (AgentSearchQuery) async throws -> [AgentsViewSearchHit]?

    struct Configuration: Sendable {
        var maximumCandidates = 40
        var maximumSuggestedCandidates = 5
        var maximumRecentSuggestions = 2
    }
    private struct PendingSelection {
        let id: UUID
        let query: String
        let queryAlias: String?
        var candidates: [AgentActivityCandidate]
        let launch: Bool
    }

    static let shared = AgentRouterService(contentSearchProvider: { query in
        guard AgentHistorySearchPreference.isEnabled else { return nil }
        let hits = try await AgentsViewSearchService.shared.search(query)
        if hits.isEmpty, await MainActor.run(body: { AgentIndexService.shared.searchMayBeIncomplete }) {
            throw AgentsViewSearchError.indexUpdating
        }
        return hits
    })
    private let store: AgentActivityStore
    private let accessCheck: @Sendable () throws -> Void
    private let accessRequester: @MainActor @Sendable () -> Void
    private let catalogProvider: CatalogProvider
    private let opener: SessionOpener
    private let chooser: CandidateChooser
    private let resultSink: ResultSink
    private let matcher: AgentFuzzyMatcher
    private let configuration: Configuration
    private let contentSearchProvider: ContentSearchProvider?
    private let queryConfiguration: Result<AgentSearchQuery.Configuration, Error>
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private var lastSearch: (query: AgentSearchQuery, date: Date)?
    private var generation = 0
    private var pendingSelection: PendingSelection?
    private var chooserTask: Task<Void, Never>?
    private var openingTask: Task<AgentRouterResult.Outcome, Error>?
    private var openingOwner: Int?
    private var editTask: Task<Void, Error>?
    private var editTaskID: UUID?

    /// Creates a router with replaceable metadata, UI, and navigation boundaries.
    ///
    /// Args:
    ///   accessCheck: Current permission checked before providers and after asynchronous boundaries.
    ///   accessRequester: Opens the permission explanation only for an explicit user operation.
    ///   store: Serialized persistent activity associations.
    ///   catalogProvider: Bounded metadata-only session loader.
    ///   opener: Session navigation or official application fallback.
    ///   chooser: Asynchronous candidate panel.
    ///   resultSink: Receives the later outcome of a panel choice.
    ///   matcher: Existing similarity scores and confidence limits.
    ///   configuration: Candidate list bound.
    ///   contentSearchProvider: Optional history lookup; nil keeps isolated metadata routing.
    ///   queryConfiguration: Local ownership/date rules and follow-up lifetime.
    ///   now: Clock for resolving relative dates and expiring in-memory context.
    ///   calendar: User calendar and time zone for conversation-date constraints.
    init(
        accessCheck: @escaping @Sendable () throws -> Void = { try AgentSessionPrivacy.requireAccess() },
        accessRequester: @escaping @MainActor @Sendable () -> Void = { _ = AgentSessionPrivacy.requestAccess() },
        store: AgentActivityStore = .shared,
        catalogProvider: @escaping CatalogProvider = {
            let worker = Task.detached(priority: .utility) {
                try AgentSessionCatalog.shared.loadSessions(includingChatGPTWork: true)
            }
            let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            return try await AntigravitySessionCatalog().enrich(snapshot)
        },
        opener: @escaping SessionOpener = { destination in
            switch destination {
            case .session(let session):
                try await AgentDesktopLauncherService.shared.openExistingConversation(session, allowApplicationFallback: true)
            case .application:
                try await AgentDesktopLauncherService.shared.openConversation(destination, waitForReadReceipt: false)
            }
        },
        chooser: @escaping CandidateChooser = { query, candidates, rename, link in
            await AgentActivityPickerPanelController.shared.choose(
                query: query, candidates: candidates, onRename: rename, onLink: link
            )
        },
        resultSink: @escaping ResultSink = {
            NotificationCenter.default.post(name: .agentActivityRoutingFinished, object: $0)
        },
        matcher: AgentFuzzyMatcher = AgentFuzzyMatcher(),
        configuration: Configuration = Configuration(),
        contentSearchProvider: ContentSearchProvider? = nil,
        queryConfiguration: AgentSearchQuery.Configuration? = nil,
        now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current
    ) {
        precondition(configuration.maximumCandidates > 0 && configuration.maximumSuggestedCandidates > 0)
        precondition(configuration.maximumRecentSuggestions >= 0)
        self.accessCheck = accessCheck
        self.accessRequester = accessRequester
        self.store = store
        self.catalogProvider = catalogProvider
        self.opener = opener
        self.chooser = chooser
        self.resultSink = resultSink
        self.matcher = matcher
        self.configuration = configuration
        self.contentSearchProvider = contentSearchProvider
        self.queryConfiguration = Result {
            let value = try queryConfiguration ?? AgentSearchQuery.Configuration.bundled()
            try value.validate()
            return value
        }
        self.now = now
        self.calendar = calendar
    }

    /// Searches activities or resolves a frozen pending choice without blocking recording.
    ///
    /// Args:
    ///   text: Activity name or explicit selection/continuation command.
    ///   launch: Whether to request desktop navigation.
    ///
    /// Returns:
    ///   Immediate action result; a panel's eventual choice is reported to resultSink.
    func handle(_ text: String, launch: Bool = true) async -> AgentRouterResult {
        generation += 1
        let owner = generation
        guard !Task.isCancelled else { return AgentRouterResult(outcome: .cancelled) }
        let intent = AgentActivityQuery.parse(text).intent
        if intent != .cancel, !hasSessionAccess {
            clearPendingSelection()
            lastSearch = nil
            await accessRequester()
            return AgentRouterResult(outcome: .sessionAccessRequired)
        }
        if case .ordinal(let number) = intent {
            if let pending = pendingSelection {
                guard pending.candidates.indices.contains(number - 1) else {
                    return AgentRouterResult(outcome: .noPendingSelection)
                }
                let selected = pending.candidates[number - 1]
                guard selected.canOpen else {
                    return AgentRouterResult(outcome: .unsupported, activityTitle: selected.activityTitle,
                                             application: selected.application)
                }
                clearPendingSelection()
                return await open(selected, launch: launch && pending.launch, owner: owner, queryAlias: pending.queryAlias)
            }
            return AgentRouterResult(outcome: .noPendingSelection)
        }
        clearPendingSelection()
        if intent == .cancel {
            lastSearch = nil
            return AgentRouterResult(outcome: .cancelled)
        }
        do {
            let catalog = try await catalogProvider()
            guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
            let canSearchArchive: Bool
            if case .search = intent { canSearchArchive = contentSearchProvider != nil }
            else { canSearchArchive = false }
            guard !catalog.sessions.isEmpty || canSearchArchive else {
                return AgentRouterResult(
                    outcome: catalog.unavailableApplications.contains(.codex) ? .catalogUnavailable : .noSessions,
                    unavailableApplications: catalog.unavailableApplications
                )
            }
            let snapshot = try await store.reconcile(sessions: catalog.sessions)
            guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
            let candidates = candidates(snapshot: snapshot, sessions: catalog.sessions)
            switch intent {
            case .browse:
                lastSearch = nil
                return presentSelection(query: "", candidates: candidates, launch: launch)
            case .continueLast:
                lastSearch = nil
                guard let candidate = candidates.first(where: {
                    $0.activityID == snapshot.lastActivityID && $0.session.id == snapshot.lastSessionKey
                }) else { return AgentRouterResult(outcome: .noPreviousActivity) }
                return await open(candidate, launch: launch, owner: owner)
            case .search(let query, let continuing):
                guard !query.isEmpty else { return AgentRouterResult(outcome: .noMatch) }
                let search = try resolveSearch(query)
                let scoped = candidates.filter {
                    $0.session.isChatGPTConversation
                        ? search.agent == nil || search.agent == "chatgpt"
                        : matchesSource($0.application, agent: search.agent)
                }
                let unavailable = catalog.unavailableApplications.filter { application in
                    matchesSource(application, agent: search.agent)
                        && !(search.agent == nil && catalog.absentApplications.contains(application))
                        && !catalog.sessions.contains { $0.application == application && !$0.isChatGPTConversation }
                }
                let traceID = UUID().uuidString
                let started = ContinuousClock.now
                logSearch(traceID, search: search, catalog: catalog)
                let rememberQuery = search.agent == nil && search.messageInterval == nil && !search.isRefinement
                if search.text.isEmpty, search.messageInterval == nil {
                    if !unavailable.isEmpty {
                        return AgentRouterResult(outcome: .catalogUnavailable, unavailableApplications: unavailable)
                    }
                    let limit = search.agent == "chatgpt" ? configuration.maximumCandidates : configuration.maximumSuggestedCandidates
                    return presentSelection(query: query, candidates: Array(scoped.prefix(limit)),
                                            launch: launch, rememberQuery: false)
                }
                // Work has account-scoped titles but no local message index. Never send a
                // Work-only query to AgentsView or infer a message date from a title update.
                let titles = workTitleMatches(search, in: scoped)
                if search.agent == "chatgpt" {
                    guard search.messageInterval == nil else { return AgentRouterResult(outcome: .historyTimeUnavailable) }
                    guard !titles.isEmpty else { return AgentRouterResult(outcome: .noMatch) }
                    return presentSelection(query: query, candidates: titles, launch: launch, rememberQuery: false)
                }
                if let contentSearchProvider {
                    let remembered = rememberQuery
                        ? rememberedCandidates(query: search.text, candidates: scoped, snapshot: snapshot) : []
                    if remembered.count == 1, let candidate = remembered.first,
                       titles.allSatisfy({ $0.session.id == candidate.session.id }) {
                        return await open(candidate, launch: launch, owner: owner)
                    }
                    if !remembered.isEmpty {
                        let known = Set(remembered.map(\.session.id))
                        return presentSelection(query: query, candidates: remembered + titles.filter { !known.contains($0.session.id) },
                                                launch: launch)
                    }
                    do {
                        let hits = try await contentSearchProvider(search)
                        guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
                        if let hits {
                            let eligible = hits.filter { hit in
                                guard AgentsViewSearchService.matchesSource(hit.agent, requested: search.agent) else { return false }
                                guard let interval = search.messageInterval else { return true }
                                guard let timestamp = hit.timestamp else { return false }
                                return timestamp >= interval.start && timestamp < interval.end
                            }
                            let matched = historyCandidates(hits: eligible, candidates: scoped, sessions: catalog.sessions)
                            let unmapped = eligible.filter { AgentsViewSearchService.nativeSession(for: $0, in: catalog.sessions) == nil }.count
                            DebugFileLogger.log("agent search trace=\(traceID) hits_codex=\(hits.filter { $0.agent == "codex" }.count) hits_claude=\(hits.filter { $0.agent == "claude" }.count) hits_workbuddy=\(hits.filter { $0.agent == "workbuddy" }.count) hits_antigravity=\(hits.filter { $0.agent == "antigravity" }.count) eligible=\(eligible.count) unmapped=\(unmapped) shown_chatgpt=\(titles.count) shown_codex=\(matched.filter { $0.application == .codex }.count) shown_claude=\(matched.filter { $0.application == .claudeCode }.count) shown_workbuddy=\(matched.filter { $0.application == .workBuddy }.count) shown_antigravity=\(matched.filter { $0.application == .antigravity }.count) elapsed=\(started.duration(to: .now))")
                            let results = titles + matched
                            guard !results.isEmpty else {
                                return AgentRouterResult(outcome: eligible.isEmpty ? .noMatch : .historyMappingUnavailable)
                            }
                            // Fusion ranks are not confidence: every content match requires a choice.
                            return presentSelection(query: query, candidates: results, launch: launch, rememberQuery: rememberQuery)
                        }
                    } catch is CancellationError {
                        return AgentRouterResult(outcome: .cancelled)
                    } catch is AgentSessionPrivacyError {
                        return AgentRouterResult(outcome: owns(owner) ? .sessionAccessRequired : .cancelled)
                    } catch {
                        guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
                        if !titles.isEmpty {
                            return presentSelection(query: query, candidates: titles, launch: launch, rememberQuery: rememberQuery)
                        }
                        switch error as? AgentsViewSearchError {
                        case .indexUpdating: return AgentRouterResult(outcome: .historyIndexUpdating)
                        case .messageTimeFilterUnavailable: return AgentRouterResult(outcome: .historyTimeUnavailable)
                        default: return AgentRouterResult(outcome: .historySearchUnavailable)
                        }
                    }
                }
                if !titles.isEmpty {
                    return presentSelection(query: query, candidates: titles, launch: launch, rememberQuery: rememberQuery)
                }
                if !unavailable.isEmpty {
                    return AgentRouterResult(outcome: .catalogUnavailable, unavailableApplications: unavailable)
                }
                // Session activity time cannot stand in for an eligible conversation message.
                guard search.messageInterval == nil else { return AgentRouterResult(outcome: .historyTimeUnavailable) }
                let metadata = scoped.filter { !$0.session.isChatGPTConversation }
                let ranked = rank(query: search.text, candidates: metadata, snapshot: snapshot)
                guard let best = ranked.first else {
                    return AgentRouterResult(outcome: .noMatch, unavailableApplications: catalog.unavailableApplications)
                }
                if best.score < matcher.threshold {
                    let suggestions = suggestedCandidates(ranked: ranked, recent: metadata)
                    return presentSelection(query: query, candidates: suggestions, launch: launch, rememberQuery: rememberQuery)
                }
                let secondActivity = ranked.first { $0.activityID != best.activityID }
                let ambiguous = secondActivity.map { best.score - $0.score < matcher.ambiguityMargin } ?? false
                let members = ranked.filter { $0.activityID == best.activityID }
                if !ambiguous {
                    if members.count == 1 { return await open(best, launch: launch, owner: owner) }
                    if continuing, let preferred = snapshot.activities.first(where: { $0.id == best.activityID })?.preferredSessionKey,
                       let selected = members.first(where: { $0.session.id == preferred }) {
                        return await open(selected, launch: launch, owner: owner)
                    }
                }
                let relevant = ranked.filter { $0.score >= matcher.threshold }
                return presentSelection(query: query, candidates: relevant, launch: launch, rememberQuery: rememberQuery)
            case .ordinal, .cancel:
                return AgentRouterResult(outcome: .cancelled)
            }
        } catch {
            return AgentRouterResult(outcome: owns(owner) ? .catalogUnavailable : .cancelled)
        }
    }

    /// Resolves short metadata corrections against the most recent topic in memory.
    ///
    /// Args:
    ///   text: Current utterance without its navigation prefix.
    ///
    /// Returns:
    ///   Independent topic, owning provider and half-open conversation-date constraints.
    ///
    /// Raises:
    ///   AgentSearchQueryError: Parsing settings or relative calendar arithmetic are invalid.
    private func resolveSearch(_ text: String) throws -> AgentSearchQuery {
        let settings = try queryConfiguration.get()
        let date = now()
        let parsed = try AgentSearchQuery.parse(text, now: date, calendar: calendar, configuration: settings)
        var resolved = parsed
        if parsed.isRefinement, let previous = lastSearch,
           date.timeIntervalSince(previous.date) >= 0,
           date.timeIntervalSince(previous.date) <= settings.contextLifetimeSeconds {
            resolved = AgentSearchQuery(
                text: previous.query.text, agent: parsed.agent ?? previous.query.agent,
                messageInterval: parsed.messageInterval ?? previous.query.messageInterval,
                timezoneIdentifier: parsed.timezoneIdentifier, isRefinement: true
            )
        }
        lastSearch = (resolved, date)
        return resolved
    }

    /// Keep title matches separate from transcript evidence. Ties retain the catalog's recency order.
    private func workTitleMatches(_ search: AgentSearchQuery, in candidates: [AgentActivityCandidate]) -> [AgentActivityCandidate] {
        guard search.messageInterval == nil else { return [] }
        let needle = matcher.normalize(search.text).filter { !$0.isWhitespace }
        guard !needle.isEmpty else { return [] }
        let matches = candidates.compactMap { candidate -> AgentActivityCandidate? in
            guard candidate.session.isChatGPTConversation else { return nil }
            let title = matcher.normalize(candidate.session.title).filter { !$0.isWhitespace }
            guard title.contains(needle) else { return nil }
            return AgentActivityCandidate(activityID: candidate.activityID, activityTitle: candidate.activityTitle,
                session: candidate.session, score: matcher.score(query: needle, candidate: title))
        }.sorted { $0.score > $1.score }
        let limit = search.agent == "chatgpt" ? configuration.maximumCandidates : configuration.maximumSuggestedCandidates
        return Array(matches.prefix(limit))
    }

    /// Compares native application identity with an optional archive provider constraint.
    ///
    /// Args:
    ///   application: Catalog application identity.
    ///   agent: Explicit archive provider or nil for all four indexed providers.
    ///
    /// Returns:
    ///   Whether the application belongs to the requested source.
    private func matchesSource(_ application: AgentDesktopApplication, agent: String?) -> Bool {
        switch application {
        case .codex: return agent == nil || agent == "codex"
        case .claudeCode: return agent == nil || agent == "claude"
        case .workBuddy: return agent == nil || agent == "workbuddy"
        case .antigravity: return agent == nil || agent == "antigravity"
        }
    }

    /// Records search-stage counts and constraints without transcripts, titles or paths.
    ///
    /// Args:
    ///   traceID: Random identifier joining stages of this lookup.
    ///   search: Parsed constraints; its topic is deliberately omitted.
    ///   catalog: Native source availability and counts.
    private func logSearch(_ traceID: String, search: AgentSearchQuery, catalog: AgentSessionCatalogSnapshot) {
        let interval = search.messageInterval.map {
            "\(ISO8601DateFormatter().string(from: $0.start))/\(ISO8601DateFormatter().string(from: $0.end))"
        } ?? "none"
        DebugFileLogger.log("agent search trace=\(traceID) source=\(search.agent ?? "all") message_interval=\(interval) timezone=\(search.timezoneIdentifier) refinement=\(search.isRefinement) catalog_codex=\(catalog.sessions.filter { $0.application == .codex && !$0.isChatGPTConversation }.count) catalog_chatgpt=\(catalog.sessions.filter { $0.isChatGPTConversation }.count) catalog_claude=\(catalog.sessions.filter { $0.application == .claudeCode }.count) catalog_workbuddy=\(catalog.sessions.filter { $0.application == .workBuddy }.count) catalog_antigravity=\(catalog.sessions.filter { $0.application == .antigravity }.count) unavailable_count=\(catalog.unavailableApplications.count) absent_count=\(catalog.absentApplications.count)")
    }

    /// Reuses only exact names the user has explicitly assigned or confirmed by choosing.
    ///
    /// Args:
    ///   query: Parsed spoken activity request.
    ///   candidates: Current native conversations and stable activity associations.
    ///   snapshot: User-provided names and confirmed previous lookup phrases.
    ///
    /// Returns:
    ///   Known targets; multiple targets still require selection. Native titles are not used.
    private func rememberedCandidates(
        query: String, candidates: [AgentActivityCandidate], snapshot: AgentActivitySnapshot
    ) -> [AgentActivityCandidate] {
        let normalized = query.lowercased().filter { !$0.isWhitespace }
        let identities = Set(snapshot.activities.filter { activity in
            ([activity.customTitle].compactMap { $0 } + activity.aliases).contains {
                $0.lowercased().filter { !$0.isWhitespace } == normalized
            }
        }.map(\.id))
        return candidates.filter { identities.contains($0.activityID) }.map {
            AgentActivityCandidate(activityID: $0.activityID, activityTitle: $0.activityTitle,
                                   session: $0.session, score: 1)
        }
    }

    /// Opens the activity browser with the same catalog and selection rules as voice.
    ///
    /// Returns:
    ///   Immediate browser status.
    func browse() async -> AgentRouterResult { await handle("查看事情") }

    /// Cancels the owned chooser while retaining short-lived follow-up context.
    /// Explicit spoken cancellation also clears context in handle(_:launch:).
    func cancelPendingSelection() {
        generation += 1
        clearPendingSelection()
    }

    /// Drops remembered queries and pending work when local session access is withdrawn.
    func sessionAccessDidChange() {
        guard !hasSessionAccess else { return }
        generation += 1
        lastSearch = nil
        clearPendingSelection()
    }

    /// Clears owned UI, navigation and edit tasks after the caller sets its generation.
    private func clearPendingSelection() {
        pendingSelection = nil
        chooserTask?.cancel()
        chooserTask = nil
        openingTask?.cancel()
        openingTask = nil
        openingOwner = nil
        editTask?.cancel()
        editTask = nil
        editTaskID = nil
    }

    /// Warms activity associations using metadata; failures preserve the existing index.
    func reconcileIndexes() async {
        do {
            try accessCheck()
            let catalog = try await catalogProvider()
            try accessCheck()
            guard !Task.isCancelled, !catalog.sessions.isEmpty else { return }
            _ = try await store.reconcile(sessions: catalog.sessions)
        } catch is AgentSessionPrivacyError {
            return
        } catch {
            DebugFileLogger.log("agent activity metadata reconcile unavailable; existing index preserved")
        }
    }

    /// Joins stable associations to current native titles without directory labels.
    ///
    /// Args:
    ///   snapshot: Persistent identities and user names.
    ///   sessions: Current provider metadata.
    ///
    /// Returns:
    ///   Recent-first, individually identifiable session candidates.
    private func candidates(snapshot: AgentActivitySnapshot, sessions: [AgentSessionDescriptor]) -> [AgentActivityCandidate] {
        let lookup = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return snapshot.activities.flatMap { activity -> [AgentActivityCandidate] in
            let members = activity.sessionKeys.compactMap { lookup[$0] }.sorted { $0.updatedAt > $1.updatedAt }
            let title = activity.customTitle ?? members.first?.title ?? ""
            return members.map { AgentActivityCandidate(activityID: activity.id, activityTitle: title, session: $0, score: 0) }
        }.sorted {
            if $0.session.updatedAt != $1.session.updatedAt { return $0.session.updatedAt > $1.session.updatedAt }
            return $0.session.id < $1.session.id
        }
    }

    /// Preserves ranked archive evidence even when a native navigation target cannot be resolved.
    ///
    /// Args:
    ///   hits: Ranked historical message matches; their scores are not probabilities.
    ///   candidates: Existing stable activity associations.
    ///   sessions: Native identities used to verify provider and engine mappings.
    ///
    /// Returns:
    ///   Distinct conversations with transient evidence, including results without a native session mapping.
    private func historyCandidates(
        hits: [AgentsViewSearchHit], candidates: [AgentActivityCandidate], sessions: [AgentSessionDescriptor]
    ) -> [AgentActivityCandidate] {
        let lookup = Dictionary(candidates.map { ($0.session.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        var result: [AgentActivityCandidate] = []
        for hit in hits {
            if let session = AgentsViewSearchService.nativeSession(for: hit, in: sessions),
               let candidate = lookup[session.id] {
                guard seen.insert(session.id).inserted else { continue }
                result.append(AgentActivityCandidate(
                    activityID: candidate.activityID, activityTitle: candidate.activityTitle,
                    session: session, score: 0,
                    evidence: AgentActivityEvidence(snippet: hit.snippet, timestamp: hit.timestamp, ordinal: hit.ordinal)
                ))
            } else if let app = AgentsViewSearchService.archiveApplication(for: hit.agent) {
                let identity = "archive:\(hit.agent):\(hit.sessionID)"
                guard seen.insert(identity).inserted else { continue }
                let archive = AgentSessionDescriptor(sessionID: identity, application: app, title: "", workspacePath: nil,
                    updatedAt: hit.timestamp?.timeIntervalSince1970 ?? 0, matchTexts: [], openCapability: .unsupported)
                result.append(AgentActivityCandidate(activityID: UUID(), activityTitle: "", session: archive, score: 0,
                    evidence: AgentActivityEvidence(snippet: hit.snippet, timestamp: hit.timestamp,
                                                    ordinal: hit.ordinal, archiveSource: hit.agent,
                                                    archiveSession: AgentsViewSearchService.archiveSession(for: hit))))
            }
            if result.count >= configuration.maximumSuggestedCandidates { break }
        }
        return result
    }

    /// Scores distinct activities while retaining every explicitly associated session.
    ///
    /// Args:
    ///   query: Spoken activity name.
    ///   candidates: Current session candidates.
    ///   snapshot: User-supplied aliases.
    ///
    /// Returns:
    ///   Score-ordered candidates; workspace paths are never scored.
    private func rank(query: String, candidates: [AgentActivityCandidate], snapshot: AgentActivitySnapshot) -> [AgentActivityCandidate] {
        var scores: [UUID: Double] = [:]
        for candidate in candidates {
            let activity = snapshot.activities.first { $0.id == candidate.activityID }
            let texts = [candidate.activityTitle, candidate.session.title]
                + candidate.session.matchTexts + (activity?.aliases ?? [])
            let score = texts.map { matcher.score(query: query, candidate: $0) }.max() ?? 0
            scores[candidate.activityID] = max(scores[candidate.activityID] ?? 0, score)
        }
        return candidates.map {
            AgentActivityCandidate(activityID: $0.activityID, activityTitle: $0.activityTitle, session: $0.session, score: scores[$0.activityID] ?? 0)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.session.updatedAt != $1.session.updatedAt { return $0.session.updatedAt > $1.session.updatedAt }
            return $0.session.id < $1.session.id
        }
    }

    /// Offers textual leads and recent conversations when a spoken name has not been learned.
    ///
    /// Args:
    ///   ranked: All candidates ordered by textual similarity.
    ///   recent: All candidates ordered by recent activity.
    ///
    /// Returns:
    ///   Bounded, unique suggestions requiring explicit selection. Zero-score recent
    ///   sessions stay eligible because a new activity name can differ from its native title.
    private func suggestedCandidates(
        ranked: [AgentActivityCandidate], recent: [AgentActivityCandidate]
    ) -> [AgentActivityCandidate] {
        let limit = configuration.maximumSuggestedCandidates
        guard let best = ranked.first, best.score > 0 else { return Array(recent.prefix(limit)) }
        let recentSlots = min(configuration.maximumRecentSuggestions, limit)
        let scores = Dictionary(ranked.map { ($0.session.id, $0.score) }, uniquingKeysWith: { first, _ in first })
        let recentWithScores = recent.prefix(recentSlots).map {
            AgentActivityCandidate(activityID: $0.activityID, activityTitle: $0.activityTitle,
                                   session: $0.session, score: scores[$0.session.id] ?? 0)
        }
        var seen: Set<String> = []
        return Array((Array(ranked.prefix(limit - recentSlots)) + recentWithScores + ranked)
            .filter { seen.insert($0.session.id).inserted }.prefix(limit))
    }

    /// Presents frozen candidates in a background task, leaving voice input available.
    ///
    /// Args:
    ///   query: Search text shown by the picker.
    ///   candidates: Ranked, stable candidates including unsupported providers.
    ///   launch: Whether a selection may open a desktop conversation.
    ///   rememberQuery: Whether the phrase can safely become a permanent confirmed alias.
    ///
    /// Returns:
    ///   Selection-required status.
    private func presentSelection(query: String, candidates: [AgentActivityCandidate], launch: Bool,
                                  rememberQuery: Bool = true) -> AgentRouterResult {
        guard !candidates.isEmpty else { return AgentRouterResult(outcome: .noSessions) }
        let requestID = UUID()
        var activityOrder: [UUID] = []
        var groups: [UUID: [AgentActivityCandidate]] = [:]
        for candidate in candidates {
            if groups[candidate.activityID] == nil { activityOrder.append(candidate.activityID) }
            groups[candidate.activityID, default: []].append(candidate)
        }
        // Freeze the same group order that the panel renders, so spoken ordinals match visible rows.
        let shown = Array(activityOrder.flatMap { groups[$0] ?? [] }.prefix(configuration.maximumCandidates))
        pendingSelection = PendingSelection(id: requestID, query: query, queryAlias: rememberQuery ? query : nil,
                                            candidates: shown, launch: launch)
        let chooser = chooser
        chooserTask = Task { [weak self] in
            guard let router = self else { return }
            let selected = await chooser(query, shown, { activityID, name in
                try await router.rename(activityID: activityID, name: name, requestID: requestID)
            }, { key, activityID in
                try await router.link(sessionKey: key, activityID: activityID, requestID: requestID)
            })
            guard !Task.isCancelled else { return }
            await router.finishSelection(requestID: requestID, selected: selected)
        }
        return AgentRouterResult(outcome: .selectionRequired)
    }

    /// Persists an edit only for the active picker and updates its frozen labels.
    ///
    /// Args:
    ///   activityID: Activity selected for naming.
    ///   name: User-entered title.
    ///   requestID: Picker ownership token.
    ///
    /// Throws:
    ///   Stale picker or store validation/persistence error.
    private func rename(activityID: UUID, name: String, requestID: UUID) async throws {
        guard let pending = pendingSelection, pending.id == requestID,
              pending.candidates.contains(where: { $0.activityID == activityID && !$0.isArchiveOnly }) else {
            throw AgentActivityStoreError.unknownActivity
        }
        let store = store
        try await performEdit(requestID: requestID) { try await store.rename(activityID: activityID, title: name) }
        guard pendingSelection?.id == requestID else { throw AgentActivityStoreError.unknownActivity }
        pendingSelection?.candidates = pendingSelection?.candidates.map {
            AgentActivityCandidate(activityID: $0.activityID, activityTitle: $0.activityID == activityID ? name.trimmingCharacters(in: .whitespacesAndNewlines) : $0.activityTitle, session: $0.session, score: $0.score, evidence: $0.evidence)
        } ?? []
    }

    /// Moves an association without changing numbered candidate order or session identity.
    ///
    /// Args:
    ///   sessionKey: Selected provider-qualified identity.
    ///   activityID: Explicit destination activity.
    ///   requestID: Active picker token.
    ///
    /// Throws:
    ///   A stale picker, association, or persistence error.
    private func link(sessionKey: String, activityID: UUID, requestID: UUID) async throws {
        guard let pending = pendingSelection, pending.id == requestID,
              let target = pending.candidates.first(where: { $0.activityID == activityID && !$0.isArchiveOnly }),
              pending.candidates.contains(where: { $0.session.id == sessionKey && !$0.isArchiveOnly }) else {
            throw AgentActivityStoreError.unknownActivity
        }
        let store = store
        try await performEdit(requestID: requestID) { try await store.link(sessionKey: sessionKey, to: activityID) }
        guard pendingSelection?.id == requestID else { throw AgentActivityStoreError.unknownActivity }
        pendingSelection?.candidates = pendingSelection?.candidates.map {
            AgentActivityCandidate(activityID: $0.session.id == sessionKey ? activityID : $0.activityID,
                                   activityTitle: $0.session.id == sessionKey ? target.activityTitle : $0.activityTitle,
                                   session: $0.session, score: $0.score, evidence: $0.evidence)
        } ?? []
    }

    /// Resolves a panel callback only if it still owns the displayed request.
    ///
    /// Args:
    ///   requestID: Original picker token.
    ///   selected: Current UI choice, or nil for cancellation.
    private func finishSelection(requestID: UUID, selected: AgentActivityCandidate?) async {
        guard let pending = pendingSelection, pending.id == requestID else { return }
        let candidate = selected.flatMap { selected in
            pending.candidates.first { $0.session.id == selected.session.id }
        }
        pendingSelection = nil
        generation += 1
        let owner = generation
        let result = if let candidate {
            await open(candidate, launch: pending.launch, owner: owner, queryAlias: pending.queryAlias)
        } else { AgentRouterResult(outcome: .cancelled) }
        guard owns(owner) else { return }
        chooserTask = nil
        resultSink(result)
    }

    /// Revalidates the selected activity before dispatching an exact session or application-only route.
    ///
    /// Args:
    ///   candidate: Frozen user choice or unambiguous title match.
    ///   launch: Whether to dispatch navigation.
    ///   owner: Request generation that must remain current.
    ///   queryAlias: Optional search phrase confirmed by an explicit picker choice.
    ///
    /// Returns:
    ///   Accepted request status, or a concrete routing failure.
    private func open(_ candidate: AgentActivityCandidate, launch: Bool, owner: Int, queryAlias: String? = nil) async -> AgentRouterResult {
        guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
        guard candidate.canOpen else {
            return .init(outcome: .unsupported, activityTitle: candidate.activityTitle, application: candidate.application)
        }
        do {
            let destination: AgentConversationDestination
            if candidate.isArchiveOnly {
                destination = candidate.destination
            } else {
                let catalog = try await catalogProvider()
                guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
                let snapshot = try await store.readSnapshot()
                guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
                guard snapshot.activities.contains(where: {
                    $0.id == candidate.activityID && $0.sessionKeys.contains(candidate.session.id)
                }) else { return AgentRouterResult(outcome: .noMatch) }
                if let session = catalog.sessions.first(where: { $0.id == candidate.session.id }) {
                    destination = .session(session)
                } else if candidate.evidence != nil {
                    destination = .application(candidate.application)
                } else {
                    return AgentRouterResult(outcome: .noMatch)
                }
            }
            guard launch else {
                return AgentRouterResult(outcome: .matchedPreview, activityTitle: candidate.activityTitle,
                                         application: candidate.application, isChatGPTWork: candidate.session.isChatGPTConversation)
            }
            let opener = opener
            let store = store
            let task = Task<AgentRouterResult.Outcome, Error> {
                try self.accessCheck()
                try Task.checkCancellation()
                let result = try await opener(destination)
                guard self.owns(owner) else { throw CancellationError() }
                guard result == .conversation else { return .openedProviderOnly }
                guard !candidate.isArchiveOnly, case .session(let session) = destination else { return .requestedOpen }
                do {
                    try await store.markOpened(activityID: candidate.activityID, sessionKey: session.id, queryAlias: queryAlias)
                    return .requestedOpen
                } catch is CancellationError { throw CancellationError() }
                catch { return .openedWithoutContinuation }
            }
            openingTask = task
            openingOwner = owner
            defer {
                if openingOwner == owner {
                    openingTask = nil
                    openingOwner = nil
                }
            }
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard owns(owner) else { return AgentRouterResult(outcome: .cancelled) }
            return AgentRouterResult(outcome: outcome, activityTitle: candidate.activityTitle,
                                     application: candidate.application, isChatGPTWork: candidate.session.isChatGPTConversation)
        } catch is CancellationError {
            return AgentRouterResult(outcome: .cancelled)
        } catch {
            return AgentRouterResult(outcome: owns(owner) ? .failed : .cancelled, activityTitle: candidate.activityTitle, application: candidate.application)
        }
    }

    /// Checks cancellation and request ownership after an asynchronous boundary.
    ///
    /// Args:
    ///   owner: Generation captured before work began.
    ///
    /// Returns:
    ///   Whether this request may still dispatch navigation or publish feedback.
    private func owns(_ owner: Int) -> Bool {
        generation == owner && !Task.isCancelled && hasSessionAccess
    }

    /// Checks the injected permission without turning background work into a settings prompt.
    private var hasSessionAccess: Bool {
        do { try accessCheck(); return true }
        catch { return false }
    }

    /// Owns a pending persistence task so replacement can cancel it before store entry.
    ///
    /// Args:
    ///   requestID: Active picker token.
    ///   operation: Serialized rename or association write.
    ///
    /// Throws:
    ///   Cancellation, stale picker, or store validation/persistence failure.
    private func performEdit(requestID: UUID, operation: @escaping @Sendable () async throws -> Void) async throws {
        try accessCheck()
        guard pendingSelection?.id == requestID else { throw AgentActivityStoreError.unknownActivity }
        editTask?.cancel()
        let taskID = UUID()
        let task = Task {
            try self.accessCheck()
            try Task.checkCancellation()
            try await operation()
            try self.accessCheck()
        }
        editTask = task
        editTaskID = taskID
        defer {
            if editTaskID == taskID {
                editTask = nil
                editTaskID = nil
            }
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try accessCheck()
        guard pendingSelection?.id == requestID else { throw AgentActivityStoreError.unknownActivity }
    }
}
