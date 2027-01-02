import Combine
import Foundation

/// Content-free source health kept separately from native messages and read receipts.
enum AgentInboxSourceIssue: Equatable, Sendable {
    case incompatibleFormat
}

/// A process-local inbox; it never restores history, schedules, or executes agent tasks.
@MainActor
final class AgentInboxStore: ObservableObject {
    private enum OrderingGroup: Int { case attention, active, history }

    static let shared: AgentInboxStore = {
        do {
            return AgentInboxStore(configuration: try .bundled())
        } catch {
            NSLog("[AgentInbox] Notification configuration is invalid; monitoring is unavailable.")
            let store = AgentInboxStore()
            store.configurationError = true
            return store
        }
    }()

    @Published private(set) var items: [AgentInboxItem] = []
    @Published private(set) var configurationError = false
    @Published private(set) var sourceIssues: [AgentDesktopApplication: AgentInboxSourceIssue] = [:]
    var onCompletion: ((AgentInboxItem) -> Void)?
    var onRequest: ((AgentInboxItem) -> Void)?
    var onFailure: ((AgentInboxItem) -> Void)?
    /// Synchronous, content-free occurrences; streamed text and polling do not produce events.
    let companionChanges = PassthroughSubject<CompanionAgentChange, Never>()

    private let configuration: AgentNotificationConfiguration
    private var receipts: [String] = []
    private var dismissed: [String: AgentInboxItem] = [:]
    private var lastObserved: [String: Date] = [:]
    private var completionAlerts: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private let questionNoticeDuration: Duration
    private var announcedQuestions: [String: [String]] = [:]
    private var questionTimers: [String: Task<Void, Never>] = [:]

    /// Creates an empty, memory-only inbox for this application lifetime.
    ///
    /// Args:
    ///   configuration: Bounds for visible messages and in-memory completion receipts.
    ///   questionNoticeDuration: How long to highlight an optional Codex question.
    init(configuration: AgentNotificationConfiguration = .init(), questionNoticeDuration: Duration = .seconds(10)) {
        self.configuration = configuration
        self.questionNoticeDuration = questionNoticeDuration
    }

    /// Updates one source's health without creating messages or changing read state.
    ///
    /// Args:
    ///   issue: Verified compatibility issue, or nil after that source recovers.
    ///   application: Original desktop application whose observer reported the result.
    func setSourceIssue(_ issue: AgentInboxSourceIssue?, for application: AgentDesktopApplication) {
        guard sourceIssues[application] != issue else { return }
        sourceIssues[application] = issue
    }

    /// Resets process-local source health when monitoring starts or stops.
    func clearSourceIssues() {
        guard !sourceIssues.isEmpty else { return }
        sourceIssues.removeAll()
    }

    /// Merges native activity, removes inactive rows and alerts for newly verified successful completions.
    ///
    /// Args:
    ///   update: Identity-checked state from one original desktop application.
    func apply(_ update: AgentInboxUpdate) {
        guard lastObserved[update.session.id].map({ update.observedAt >= $0 }) ?? true else { return }
        let priorCompanionState = CompanionActivity.Agent.resolve(items)
        var companionEvents: [CompanionActivity.Event] = []
        defer {
            let state = CompanionActivity.Agent.resolve(items)
            if state != priorCompanionState || !companionEvents.isEmpty {
                companionChanges.send(.init(state: state, events: companionEvents))
            }
        }
        let previous = items.first { $0.id == update.session.id }
        let hidden = dismissed[update.session.id]
        let old = previous ?? hidden
        if let observedTurn = update.codexTurn, old?.previewTurn?.follows(observedTurn) == true { return }
        if hidden != nil, update.status == .unknown {
            lastObserved[update.session.id] = update.observedAt
            return
        }
        let pending = visibleRequests(for: update, previous: old)
        if update.status == .idle || update.status == .interrupted, pending.isEmpty {
            // A completion is a notification, not the agent's availability. Keep it unread
            // across idle heartbeats; an explicit interruption ends the current work.
            if update.status == .idle, previous?.status == .completed, previous?.isUnread == true,
               previous?.pendingRequests.isEmpty == true,
               update.nativeHasUnreadTurn != false {
                lastObserved[update.session.id] = update.observedAt
                return
            }
            cancelCompletionAlert(update.session.id)
            if let previous {
                if previous.status != update.status { companionEvents.append(.agent(update.status)) }
                var inactive = previous
                inactive.status = update.status
                inactive.pendingRequests = []
                inactive.isUnread = false
                dismissed[inactive.id] = inactive
                items.removeAll { $0.id == inactive.id }
            }
            lastObserved[update.session.id] = update.observedAt
            trimBookkeeping()
            return
        }
        // Losing the connection cannot turn a known unread result into a roster status.
        if update.status == .unknown, previous?.status == .completed,
           previous?.isUnread == true, previous?.pendingRequests.isEmpty == true, pending.isEmpty {
            lastObserved[update.session.id] = update.observedAt
            return
        }
        let status: AgentInboxStatus = update.status == .idle ? .waiting : update.status
        if status != .completed || !pending.isEmpty { cancelCompletionAlert(update.session.id) }
        let priorTurn = old?.previewTurn
        var turn = update.codexTurn ?? priorTurn
        if turn?.id == priorTurn?.id, turn?.startedAt == nil { turn = priorTurn ?? turn }
        let preservePreview = turn?.id == priorTurn?.id && update.preview.isEmpty
        let preview = preservePreview ? old?.preview ?? "" : update.preview
        let continuesPreview = old.map { !$0.preview.isEmpty && preview.hasPrefix($0.preview) } ?? false
        let priorMessageID = turn?.id == priorTurn?.id ? old?.previewMessageID : nil
        let messageID = preservePreview ? priorMessageID : (update.previewMessageID ?? (continuesPreview ? priorMessageID : nil))
        var next = bounded(AgentInboxItem(session: update.session, status: status,
                                         pendingRequests: pending, preview: preview, previewMessageID: messageID,
                                         updatedAt: update.observedAt, isUnread: old?.isUnread ?? false,
                                         previewTurn: turn))
        let receipt = update.completionID.map { update.session.id + "|" + $0 }
        // A turn ending with a question still needs the user; only finished work pops the queue.
        let newReceipt = update.status == .completed && receipt.map { !receipts.contains($0) } == true
        let newCompletion = newReceipt && next.pendingRequests.isEmpty
        next.codexCompletion = codexCompletion(for: update, previous: old, newReceipt: newReceipt)
        if newReceipt, let receipt {
            receipts.append(receipt)
            receipts = Array(receipts.suffix(configuration.maximumCompletionReceipts))
        }
        let semanticChange = old.map { !sameContent($0, next) } ?? true
        // Removing or reordering existing requests must not alert for an already seen question.
        let previousRequestIDs = Set((old?.pendingRequests ?? []).map { $0.kind.rawValue + ":" + $0.id })
        let newRequests = next.pendingRequests.filter { request in
            guard !previousRequestIDs.contains(request.kind.rawValue + ":" + request.id) else { return false }
            if request.kind == .input, !CodexAsyncInput.isQuestion(request),
               old?.session.application == .codex, old?.previewTurn?.id == next.previewTurn?.id {
                // The runtime flag and its subsequent detailed card describe the same pending input.
                let previousInputs = old?.pendingRequests.filter { $0.kind == .input && !CodexAsyncInput.isQuestion($0) } ?? []
                if previousInputs.contains(where: { $0.id.hasPrefix(CodexAsyncInput.waitingFlagPrefix) })
                    || (request.id.hasPrefix(CodexAsyncInput.waitingFlagPrefix) && !previousInputs.isEmpty) { return false }
            }
            return true
        }
        let newRequest = !newRequests.isEmpty
        if old?.hasOnlyOptionalQuestions == true, pending.isEmpty { next.isUnread = false }
        next.isUnread = update.nativeHasUnreadTurn != false && (next.isUnread || newCompletion || newRequest)
        // Streaming text and reconnects must not promote an already outstanding question.
        if let old, !newCompletion, !newRequest,
           !hasMeaningfulStateChange(from: old, to: next) { next.updatedAt = old.updatedAt }

        // A result hidden before its owner's read receipt stays hidden even if its preview changed.
        if hidden != nil, !newCompletion, update.nativeHasUnreadTurn == false,
           next.status == .completed, next.pendingRequests.isEmpty, let turnID = next.codexCompletion?.turnID,
           (update.completionID ?? update.codexTurn?.id) == turnID {
            next.codexCompletion?.acknowledged = true
            dismissed[next.id] = next
            lastObserved[next.id] = update.observedAt
            return
        }
        if hidden != nil, !semanticChange, !newCompletion {
            lastObserved[update.session.id] = update.observedAt
            return
        }
        // Quiet terminal baselines are history, not new inbox messages.
        if previous == nil, !newCompletion, pending.isEmpty,
           [.idle, .completed, .interrupted, .failed, .unknown].contains(update.status) { return }
        if previous == next, !newCompletion, update.nativeHasUnreadTurn != false {
            lastObserved[next.id] = update.observedAt
            return
        }
        dismissed.removeValue(forKey: next.id)
        lastObserved[next.id] = update.observedAt
        items.removeAll { $0.id == next.id }
        items.append(next)
        sortItems()
        items = Array(items.prefix(configuration.maximumInboxItems))
        trimBookkeeping()
        // A newly discovered row establishes current state, never a burst of historical actions.
        // Native receipt/request identities above distinguish two real events of the same kind.
        if let old {
            companionEvents = newRequests.map { $0.kind == .approval ? .approval : .input }
            if newCompletion { companionEvents.append(.agentCompleted) }
            if companionEvents.isEmpty, old.status != next.status {
                companionEvents.append(.agent(next.status))
            } else if companionEvents.isEmpty,
                      previousRequestIDs != Set(next.pendingRequests.map { $0.kind.rawValue + ":" + $0.id }) {
                companionEvents.append(.agentChanged)
            }
        }
        // Native read state consumes only this observed result, never an unanswered request.
        let previouslyAcknowledged = next.status == .completed && next.codexCompletion?.acknowledged == true
        if next.canAcknowledge, update.nativeHasUnreadTurn == false || previouslyAcknowledged {
            dismiss(next.id, asRead: true)
            return
        }
        if newRequest { onRequest?(next) }
        else if newCompletion { scheduleCompletionAlert(next) }
        else if let old, old.status != .failed, next.status == .failed,
                items.contains(where: { $0.id == next.id }) { onFailure?(next) }
    }

    /// Skipping a Codex async question can be local to the desktop UI. Give each
    /// question one bounded notice, leaving the native answer state untouched.
    private func visibleRequests(for update: AgentInboxUpdate, previous: AgentInboxItem?) -> [AgentInboxRequest] {
        guard let requests = update.pendingRequests else { return previous?.pendingRequests ?? [] }
        guard update.session.application == .codex else { return requests }
        let id = update.session.id
        let questions = requests.filter(CodexAsyncInput.isQuestion).map(\.id)
        guard !questions.isEmpty else {
            questionTimers.removeValue(forKey: id)?.cancel()
            return requests
        }
        let known = announcedQuestions[id] ?? []
        let fresh = Set(questions).subtracting(known)
        let visible: Set<String>
        if fresh.isEmpty {
            // Heartbeats, partial answers and history replays never extend a notice.
            visible = Set(previous?.pendingRequests.map(\.id) ?? [])
        } else {
            // A later prompt takes the place of earlier optional prompts in this row.
            visible = fresh
            let current = Set(questions)
            announcedQuestions[id] = Array((known.filter { !current.contains($0) } + questions)
                .suffix(configuration.maximumPendingRequests * 2))
            questionTimers[id]?.cancel()
            let deadline = ContinuousClock.now + questionNoticeDuration
            questionTimers[id] = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                self?.quietQuestions(in: id, matching: fresh)
            }
        }
        return requests.filter { !CodexAsyncInput.isQuestion($0) || visible.contains($0.id) }
    }

    /// Drop just the local reminder. A new question, approval, failure or result
    /// may have arrived during navigation or while the timer was sleeping.
    func quietQuestions(in id: String, matching ids: Set<String>) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.session.application == .codex }) else { return }
        var item = items[index]
        item.pendingRequests.removeAll { CodexAsyncInput.isQuestion($0) && ids.contains($0.id) }
        guard item.pendingRequests != items[index].pendingRequests else { return }
        if !item.pendingRequests.contains(where: CodexAsyncInput.isQuestion) {
            questionTimers.removeValue(forKey: id)?.cancel()
        }
        if item.pendingRequests.isEmpty, item.status != .completed, item.status != .failed { item.isUnread = false }
        items[index] = item
        sortItems()
        companionChanges.send(.init(state: CompanionActivity.Agent.resolve(items), events: []))
    }

    /// Consumes only a completed Claude result corroborated after its latest state update.
    ///
    /// Args:
    ///   observation: Fresh exact native/engine identities from the stable external observer.
    ///   now: Current receipt time, injectable for deterministic staleness tests.
    func applyViewedSession(_ observation: ClaudeSessionViewingObservation, now: Date = Date()) {
        let id = AgentDesktopApplication.claudeCode.rawValue + ":" + observation.sessionID
        let age = now.timeIntervalSince(observation.observedAt)
        guard age >= 0, age <= configuration.viewingEvidenceMaxAgeSeconds,
              let item = items.first(where: { $0.id == id }), item.status == .completed,
              item.pendingRequests.isEmpty,
              item.session.engineSessionID?.lowercased() == observation.engineSessionID.lowercased(),
              let latest = lastObserved[id], observation.observedAt >= latest else { return }
        dismiss(id, asRead: true)
    }

    /// Maps each eligible native Codex session ID to the exact turn that produced its unread result.
    var unreadCodexCompletionTurns: [String: String] {
        Dictionary(uniqueKeysWithValues: items.compactMap { item in
            guard let turnID = item.unreadCodexCompletionTurnID else { return nil }
            return (item.session.sessionID, turnID)
        })
    }

    /// Consumes a native read receipt only while the same notification is still eligible.
    ///
    /// Args:
    ///   turns: Native session IDs paired with the turn that each reader actually viewed.
    func acknowledgeCodexReadReceipts(_ turns: [String: String]) {
        guard !turns.isEmpty else { return }
        for item in items {
            guard let turnID = item.unreadCodexCompletionTurnID, turns[item.session.sessionID] == turnID else { continue }
            acknowledgeOpened(item)
        }
    }

    /// Cancels pending presentation when monitoring stops, without deleting any message.
    func cancelCompletionAlerts() {
        for alert in completionAlerts.values { alert.task.cancel() }
        completionAlerts.removeAll()
    }

    /// Allows native read evidence to arrive before presenting a newly completed result.
    ///
    /// Args:
    ///   item: Newly completed snapshot, already deduplicated by native turn identity.
    private func scheduleCompletionAlert(_ item: AgentInboxItem) {
        cancelCompletionAlert(item.id)
        guard configuration.completionAlertDelaySeconds > 0 else { onCompletion?(item); return }
        let token = UUID()
        let delay = configuration.completionAlertDelaySeconds
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard let self, self.completionAlerts[item.id]?.token == token else { return }
            self.completionAlerts.removeValue(forKey: item.id)
            guard let current = self.items.first(where: { $0.id == item.id }),
                  current.status == .completed, current.pendingRequests.isEmpty, current.isUnread else { return }
            self.onCompletion?(current)
        }
        completionAlerts[item.id] = (token, task)
    }

    /// Invalidates one delayed popup so old work cannot interrupt a later interaction.
    ///
    /// Args:
    ///   id: Application-qualified session identity.
    private func cancelCompletionAlert(_ id: String) {
        completionAlerts.removeValue(forKey: id)?.task.cancel()
    }

    /// Marks local attention as read without claiming the native question was answered.
    ///
    /// Args:
    ///   id: Application-qualified native session identity.
    func markRead(_ id: String) {
        cancelCompletionAlert(id)
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].isUnread else { return }
        items[index].isUnread = false
        sortItems()
        companionChanges.send(.init(state: CompanionActivity.Agent.resolve(items), events: []))
    }

    /// Consumes the opened notification without clearing newer work or unresolved requests.
    ///
    /// Args:
    ///   selected: Exact row snapshot whose native conversation was successfully opened.
    func acknowledgeOpened(_ selected: AgentInboxItem) {
        if selected.hasOnlyOptionalQuestions {
            quietQuestions(in: selected.id, matching: Set(selected.pendingRequests.map(\.id)))
            return
        }
        guard items.first(where: { $0.id == selected.id }) == selected else { return }
        if selected.canAcknowledge || (selected.status == .idle && selected.pendingRequests.isEmpty) {
            dismiss(selected.id, asRead: true)
        } else {
            markRead(selected.id)
        }
    }

    /// Drop only an exact CLI turn that arrived via desktop IPC before its launcher was known.
    /// Its requests must not be inherited by the next interactive turn of this conversation.
    func discardDelegatedCodexTurns(_ turns: [String: CodexInboxTurn]) {
        for (id, turn) in turns {
            if dismissed[id]?.previewTurn?.id == turn.id { dismissed[id] = nil }
            guard let index = items.firstIndex(where: { $0.id == id && $0.previewTurn?.id == turn.id }) else { continue }
            cancelCompletionAlert(id)
            items.remove(at: index)
            lastObserved[id] = nil
            companionChanges.send(.init(state: CompanionActivity.Agent.resolve(items), events: []))
        }
    }

    /// Hides one local row; fresh native activity can bring it back.
    ///
    /// Args:
    ///   id: Application-qualified native session identity.
    ///   asRead: Whether a verified receipt or explicit acknowledgement consumed this notification.
    func dismiss(_ id: String, asRead: Bool = false) {
        cancelCompletionAlert(id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var hidden = items.remove(at: index)
        if hidden.session.application == .codex {
            if hidden.hasOnlyOptionalQuestions { hidden.isUnread = false }
            hidden.pendingRequests.removeAll(where: CodexAsyncInput.isQuestion)
        }
        if asRead {
            hidden.isUnread = false
            if hidden.status == .completed { hidden.codexCompletion?.acknowledged = true }
        }
        dismissed[id] = hidden
        trimBookkeeping()
        companionChanges.send(.init(state: CompanionActivity.Agent.resolve(items), events: []))
    }

    /// Tracks a verified completion through native state changes for that turn.
    ///
    /// Args:
    ///   update: Native or rollout observation, with its own turn identity when available.
    ///   previous: Last visible or dismissed row for this session.
    ///   newReceipt: Whether this successful completion was just observed for the first time.
    /// Returns:
    ///   The completion and its read state when the incoming turn corroborates the binding.
    private func codexCompletion(for update: AgentInboxUpdate, previous: AgentInboxItem?,
                                 newReceipt: Bool) -> AgentInboxItem.CodexCompletion? {
        guard update.session.application == .codex else { return nil }
        if let completionID = update.completionID, let turn = update.codexTurn, turn.id != completionID { return nil }
        if newReceipt, let id = update.completionID, AgentSessionMetadataValidation.isValidIdentifier(id) {
            return .init(turnID: id)
        }
        guard let completion = previous?.codexCompletion else { return nil }
        if let id = update.completionID ?? update.codexTurn?.id {
            return id == completion.turnID ? completion : nil
        }
        // A quiet heartbeat may keep a completed result. Re-entering that state needs fresh
        // turn evidence because the visible preview can survive a switch to a new turn.
        if update.status == .completed, previous?.status != .completed { return nil }
        return completion
    }

    /// Bounds retained visible data while keeping the exact navigation identity.
    ///
    /// Args:
    ///   item: Proposed inbox row.
    ///
    /// Returns:
    ///   A compact row without search text copies or transcript locations.
    private func bounded(_ item: AgentInboxItem) -> AgentInboxItem {
        var value = item
        let session = item.session
        value.session = AgentSessionDescriptor(sessionID: session.sessionID, application: session.application,
            title: String(session.title.prefix(configuration.maximumPreviewCharacters)), workspacePath: nil,
            updatedAt: session.updatedAt, matchTexts: [], openCapability: session.openCapability,
            engineSessionID: session.engineSessionID)
        value.preview = String(value.preview.prefix(configuration.maximumPreviewCharacters))
        if let id = value.previewMessageID, id.isEmpty || id.count > AgentSessionMetadataValidation.maximumIdentifierCharacters {
            value.previewMessageID = nil
        }
        var seen = Set<String>()
        value.pendingRequests = value.pendingRequests.filter { seen.insert($0.id).inserted }
            .prefix(configuration.maximumPendingRequests).map {
                AgentInboxRequest(id: $0.id, kind: $0.kind,
                                  text: String($0.text.prefix(configuration.maximumPreviewCharacters)))
            }
        return value
    }

    /// Compares user-visible content without turning heartbeat timestamps into new messages.
    ///
    /// Args:
    ///   lhs: Previously displayed item.
    ///   rhs: New native observation.
    ///
    /// Returns:
    ///   Whether the message and task state remain unchanged.
    private func sameContent(_ lhs: AgentInboxItem, _ rhs: AgentInboxItem) -> Bool {
        lhs.session.title == rhs.session.title && lhs.status == rhs.status
            && lhs.pendingRequests == rhs.pendingRequests && lhs.preview == rhs.preview
            && lhs.previewMessageID == rhs.previewMessageID && lhs.previewTurn?.id == rhs.previewTurn?.id
    }

    /// Recognizes state changes without treating streamed content as a fresh request.
    ///
    /// Args:
    ///   previous: Previously retained state.
    ///   current: New observation whose new request and completion IDs were already checked.
    ///
    /// Returns:
    ///   Whether the existing row should receive a new ordering timestamp.
    private func hasMeaningfulStateChange(from previous: AgentInboxItem, to current: AgentInboxItem) -> Bool {
        // An unanswered request retains its original place even if the owner keeps working,
        // disconnects, changes its preview, or removes another request from the same row.
        if !previous.pendingRequests.isEmpty, !current.pendingRequests.isEmpty { return false }
        if previous.pendingRequests.isEmpty != current.pendingRequests.isEmpty { return true }
        if previous.needsAttention, current.needsAttention {
            // Idle/disconnected observations do not announce new work. Revalidating an
            // existing completion after either baseline retains that completion's time.
            if current.status == .unknown || current.status == .idle { return false }
            if current.status == .completed,
               previous.status == .unknown || previous.status == .idle { return false }
        }
        return previous.status != current.status
    }

    /// Places actionable updates above active work while keeping equal timestamps stable.
    private func sortItems() {
        items.sort { lhs, rhs in
            let leftGroup = orderingGroup(for: lhs)
            let rightGroup = orderingGroup(for: rhs)
            if leftGroup != rightGroup { return leftGroup.rawValue < rightGroup.rawValue }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }

    /// Classifies attention, background work, and already-seen history for presentation.
    ///
    /// Args:
    ///   item: Current row with independent request and unread state.
    ///
    /// Returns:
    ///   Attention first, then active work, then other retained history.
    private func orderingGroup(for item: AgentInboxItem) -> OrderingGroup {
        if item.needsAttention { return .attention }
        return item.status == .running || item.status == .waiting ? .active : .history
    }

    /// Bounds tombstones and observation clocks together with the visible queue.
    private func trimBookkeeping() {
        dismissed = Dictionary(dismissed.values.sorted { $0.updatedAt > $1.updatedAt }
            .prefix(configuration.maximumInboxItems).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let retained = Set(items.map(\.id)).union(dismissed.keys)
        lastObserved = lastObserved.filter { retained.contains($0.key) }
        announcedQuestions = announcedQuestions.filter { retained.contains($0.key) }
        let visible = Set(items.map(\.id))
        for id in Array(questionTimers.keys) where !visible.contains(id) {
            questionTimers.removeValue(forKey: id)?.cancel()
        }
        for id in Array(completionAlerts.keys) where !visible.contains(id) { cancelCompletionAlert(id) }
    }

}
