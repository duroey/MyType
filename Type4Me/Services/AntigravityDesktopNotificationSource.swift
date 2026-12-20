import Darwin
import Foundation

/// Selected fields of the native summary protocol; unknown fields are never persisted.
struct AntigravityNativeSummary: Decodable, Sendable {
    struct Annotations: Decodable, Sendable {
        let title: String?
        let lastUserViewTime: String?
        let markedAsUnread: Bool?
        let sideQuestionCascadeIds: [String]?
        let sideQuestionTitles: [String: String]?
    }
    struct Workspace: Decodable, Sendable { let workspaceFolderAbsoluteUri: String? }
    struct Metadata: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            struct Sidecar: Decodable, Sendable { let sidecarId: String? }
            let sidecar: Sidecar?
        }
        let parentConversationId: String?
        let sourceMetadata: Source?
    }
    struct Questions: Decodable, Sendable {
        struct Question: Decodable, Sendable { let question: String? }
        let questions: [Question]?
    }
    struct Permission: Decodable, Sendable { let actionDescription: String?; let reason: String? }
    struct Elicitation: Decodable, Sendable { let message: String? }
    struct Interaction: Decodable, Sendable {
        let askQuestion: Questions?
        let permission: Permission?
        let elicitation: Elicitation?
    }
    struct NotifyUser: Decodable, Sendable { let notificationContent: String? }
    struct WaitingStep: Decodable, Sendable {
        struct Step: Decodable, Sendable {
            let type: String?
            let status: String?
            let requestedInteraction: Interaction?
            let askQuestion: Questions?
            let notifyUser: NotifyUser?
        }
        let stepIndex: Int?
        let step: Step?
    }
    let summary: String?
    let trajectoryId: String?
    let trajectoryType: String?
    let stepCount: Int?
    let lastModifiedTime: String?
    let lastUserInputTime: String?
    let lastUserInputStepIndex: Int?
    let status: String?
    let waitingSteps: [WaitingStep]?
    let workspaces: [Workspace]?
    let annotations: Annotations?
    let trajectoryMetadata: Metadata?
    let notFullyIdle: Bool?
    let killed: Bool?
    let interrupted: Bool?
    let cloud: Bool?
    let latestExecutorTerminationReason: String?

    var isTopLevelLocal: Bool { cloud != true && (trajectoryMetadata?.parentConversationId ?? "").isEmpty }
    var latestStepIndex: Int? { stepCount.flatMap { $0 > 0 ? $0 - 1 : nil } }

    var isWorking: Bool {
        notFullyIdle == true || ["CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY",
                                "CASCADE_RUN_STATUS_CANCELING"].contains(status ?? "")
    }
    var turnID: String? {
        guard let index = lastUserInputStepIndex, index >= 0,
              let time = lastUserInputTime, AntigravityInboxProjection.date(time) != nil else { return nil }
        return "\(index):\(time)"
    }
}

/// A completed user-visible assistant message, excluding all tool and thinking payloads.
struct AntigravityTranscriptTail {
    let stepIndex: Int
    let date: Date
    let text: String

    /// Compares creation times at the whole-second precision retained by native JSONL logs.
    ///
    /// Args:
    ///   turnStartedAt: Precise input time from the native summary protocol.
    /// Returns:
    ///   True when the log timestamp is not earlier at its recorded precision. Callers must
    ///   independently match the native user and final step indices before trusting the reply.
    func wasCreated(atOrAfter turnStartedAt: Date) -> Bool {
        date.timeIntervalSince1970.rounded(.down) >= turnStartedAt.timeIntervalSince1970.rounded(.down)
    }

    /// Selects only complete JSONL records containing finished visible replies.
    ///
    /// Args:
    ///   data: Bounded transcript tail beginning at a complete record boundary.
    ///   maximumCharacters: Maximum retained visible reply length.
    /// Returns:
    ///   The latest valid assistant reply, or nil for missing or incomplete evidence.
    static func parse(_ data: Data, maximumCharacters: Int) -> Self? {
        var result: Self?
        let records = data.split(separator: 10, omittingEmptySubsequences: false)
        // The final component may still be being written; an empty last component is harmless.
        for record in records.dropLast() where !record.isEmpty {
            guard let value = try? JSONSerialization.jsonObject(with: Data(record)) as? [String: Any],
                  value["source"] as? String == "MODEL", value["status"] as? String == "DONE",
                  ["PLANNER_RESPONSE", "NOTIFY_USER"].contains(value["type"] as? String ?? ""),
                  let index = value["step_index"] as? Int, index >= 0,
                  let timestamp = value["created_at"] as? String,
                  let date = AntigravityInboxProjection.date(timestamp),
                  let text = value["content"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (value["tool_calls"] as? [Any] ?? []).isEmpty else { continue }
            if result.map({ index > $0.stepIndex }) ?? true {
                result = Self(stepIndex: index, date: date, text: String(text.prefix(maximumCharacters)))
            }
        }
        return result
    }

    /// Reads one fixed native transcript path without following symlinks or retaining the full log.
    ///
    /// Args:
    ///   sessionID: Valid native UUID; never a user-provided filesystem path.
    ///   home: User home containing Antigravity's desktop data.
    ///   configuration: File and preview bounds.
    /// Returns:
    ///   Visible reply evidence, or nil when the native log is absent or unverifiable.
    static func read(sessionID: String, home: URL, configuration: AgentNotificationConfiguration) -> Self? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let components = [".gemini", "antigravity", "brain", sessionID, ".system_generated", "logs"]
        var directory = home
        for component in components {
            directory.appendPathComponent(component, isDirectory: true)
            guard AgentHandoffDeliveryService.isOwnedItem(directory, kind: S_IFDIR, privatePermissions: false) else { return nil }
        }
        let url = directory.appendingPathComponent("transcript.jsonl")
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_size >= 0 else { return nil }
        let count = min(Int64(configuration.maximumTranscriptTailBytes), info.st_size)
        let offset = info.st_size - count
        var data = Data(count: Int(count))
        let readCount = data.withUnsafeMutableBytes { buffer in
            pread(descriptor, buffer.baseAddress, buffer.count, offset)
        }
        guard readCount >= 0 else { return nil }
        data = data.prefix(readCount)
        if offset > 0 {
            guard let boundary = data.firstIndex(of: 10) else { return nil }
            data = data.suffix(from: data.index(after: boundary))
        }
        return parse(data, maximumCharacters: configuration.maximumPreviewCharacters)
    }
}

/// Projects native snapshots while keeping history, task outcome, and unread state independent.
struct AntigravityInboxProjection {
    private struct BackgroundWork {
        let replyFloor: Int
        let expectsWakeUp: Bool

        /// Once a command disappears, keep the turn eligible for a later reply without
        /// keeping an unchanged row visible or polling its transcript indefinitely.
        func canRetireSilently(at latestStep: Int?) -> Bool {
            guard let latestStep else { return false }
            return !expectsWakeUp && latestStep <= replyFloor
        }
    }

    private struct Entry {
        var session: AgentSessionDescriptor
        var turnID: String?
        var activeTurn: String?
        var completedID: String?
        var backgroundWork: BackgroundWork?
        var status: AgentInboxStatus
    }
    private let configuration: AgentNotificationConfiguration
    private let startedAt: Date
    private var runtimeIdentity: String?
    private var entries: [String: Entry] = [:]

    /// Creates a bounded projection without loading or restoring historical notifications.
    ///
    /// Args:
    ///   configuration: Queue, request and preview bounds.
    ///   startedAt: Source startup time used to identify newly created conversations.
    init(configuration: AgentNotificationConfiguration, startedAt: Date = Date()) {
        self.configuration = configuration
        self.startedAt = startedAt
    }

    /// Decodes the native response envelope rather than treating a missing map as an empty catalog.
    ///
    /// Args:
    ///   data: Size-checked response from the authenticated local read endpoint.
    /// Returns:
    ///   Native conversation summaries keyed by exact native conversation ID.
    /// Raises:
    ///   DecodingError: The endpoint no longer provides the expected protocol shape.
    static func decodeSummaries(_ data: Data) throws -> [String: AntigravityNativeSummary] {
        struct Response: Decodable, Sendable { let trajectorySummaries: [String: AntigravityNativeSummary] }
        return try JSONDecoder().decode(Response.self, from: data).trajectorySummaries
    }

    /// Parses native UTC timestamps with or without fractional seconds.
    ///
    /// Args:
    ///   text: A native timestamp, bounded before parsing.
    /// Returns:
    ///   A valid date, or nil for absent or malformed timestamps.
    static func date(_ text: String?) -> Date? {
        guard let text, text.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    /// Identifies logs worth refreshing without scanning every historical conversation.
    ///
    /// Args:
    ///   sessionID: Exact native conversation ID.
    ///   summary: Current native snapshot.
    /// Returns:
    ///   True when active work or a newly observed turn needs visible reply evidence.
    func needsTail(sessionID: String, summary: AntigravityNativeSummary) -> Bool {
        if summary.isWorking { return true }
        guard let entry = entries[sessionID] else {
            return Self.date(summary.lastUserInputTime).map { $0 >= startedAt } == true
        }
        if entry.turnID != summary.turnID { return true }
        return entry.activeTurn != nil && entry.backgroundWork?.canRetireSilently(at: summary.latestStepIndex) != true
    }

    /// Merges one consistent native snapshot and emits completion only for a correlated successful turn.
    ///
    /// Args:
    ///   summaries: Bounded, top-level desktop conversations.
    ///   tails: User-visible reply evidence read from exact native paths.
    ///   background: Live task evidence by conversation, or nil when the task list is unavailable.
    ///   viewedConversationID: Exact conversation visible in the verified foreground window.
    ///   runtimeIdentity: Verified PID and kernel start identity; changes discard old active cycles.
    ///   observedAt: Receipt time used by the shared queue to reject late updates.
    /// Returns:
    ///   State updates containing no tool, thinking, or credential payloads.
    mutating func apply(summaries: [String: AntigravityNativeSummary], tails: [String: AntigravityTranscriptTail],
                        background: [String: AntigravityBackgroundStatus]? = [:],
                        viewedConversationID: String? = nil,
                        runtimeIdentity: String, observedAt: Date = Date()) -> [AgentInboxUpdate] {
        var updates: [AgentInboxUpdate] = []
        let restarting = self.runtimeIdentity != nil && self.runtimeIdentity != runtimeIdentity
        if self.runtimeIdentity != runtimeIdentity {
            for key in entries.keys.sorted() {
                if let previous = entries[key] {
                    updates.append(AgentInboxUpdate(session: previous.session, status: .unknown, observedAt: observedAt))
                }
            }
            entries.removeAll()
            self.runtimeIdentity = runtimeIdentity
        }
        let selected = Self.select(summaries, maximum: configuration.maximumSessions, background: background)
        let present = Set(selected.map(\.key))
        for key in entries.keys.sorted() where !present.contains(key) {
            if let previous = entries.removeValue(forKey: key) {
                updates.append(AgentInboxUpdate(session: previous.session, status: .unknown, observedAt: observedAt))
            }
        }
        for (id, native) in selected {
            let title = String((native.annotations?.title ?? native.summary ?? "").prefix(configuration.maximumPreviewCharacters))
            let workspace = native.workspaces?.compactMap(\.workspaceFolderAbsoluteUri).first
                .flatMap { URL(string: $0) }.flatMap { $0.isFileURL ? $0.path : nil }
            let session = AgentSessionDescriptor(sessionID: id, application: .antigravity, title: title,
                workspacePath: workspace, updatedAt: Self.date(native.lastModifiedTime)?.timeIntervalSince1970 ?? 0,
                matchTexts: title.isEmpty ? [] : [title], openCapability: .antigravityLocalNavigation)
            var entry = entries[id] ?? Entry(session: session, turnID: native.turnID, status: .idle)
            let hasBackgroundWork = background?[id]?.isRunning == true
            let latestStep = native.latestStepIndex
            let newConversation = !restarting && entries[id] == nil
                && Self.date(native.lastUserInputTime).map { $0 >= startedAt } == true
            if entry.turnID != native.turnID {
                entry.completedID = nil
                entry.backgroundWork = nil
            }
            if native.turnID != entry.turnID || native.isWorking || hasBackgroundWork || newConversation {
                entry.activeTurn = native.turnID
            }
            if hasBackgroundWork, let latestStep {
                // A timer can disappear before its wake-up starts. Once the session advances
                // with only commands left, the old timer no longer requires another reply.
                let previous = entry.backgroundWork
                let waiting = previous.map { $0.expectsWakeUp && latestStep <= $0.replyFloor } ?? false
                entry.backgroundWork = BackgroundWork(
                    replyFloor: max(previous?.replyFloor ?? latestStep, latestStep),
                    expectsWakeUp: background?[id] == .activeTimer || waiting)
            }
            let backgroundUncertain = background?[id] == .unresolvedTimer || (background == nil && entry.backgroundWork != nil)
            entry.session = session
            entry.turnID = native.turnID
            let requests = requests(native, sessionID: id)
            var status: AgentInboxStatus
            var completion: String?
            let reason = native.latestExecutorTerminationReason ?? ""
            if !requests.isEmpty { status = .waiting }
            else if native.killed == true || native.interrupted == true
                || (native.status == "CASCADE_RUN_STATUS_IDLE" && reason == "EXECUTOR_TERMINATION_REASON_USER_CANCELED") {
                status = .interrupted
                entry.activeTurn = nil
                entry.backgroundWork = nil
            } else if native.isWorking || hasBackgroundWork { status = .running }
            else if native.status == "CASCADE_RUN_STATUS_IDLE" {
                let failures = ["ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED"]
                if failures.contains(where: { reason == "EXECUTOR_TERMINATION_REASON_" + $0 }) {
                    status = .failed
                    entry.activeTurn = nil
                    entry.backgroundWork = nil
                } else {
                    status = .idle
                    let silentExit = !backgroundUncertain && entry.backgroundWork?.canRetireSilently(at: latestStep) == true
                    let success = ["NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"]
                        .contains { reason == "EXECUTOR_TERMINATION_REASON_" + $0 }
                    if success, entry.activeTurn != nil, !silentExit { status = .unknown }
                    if success, !backgroundUncertain, let turn = entry.activeTurn, turn == native.turnID,
                       let userIndex = native.lastUserInputStepIndex,
                       let userDate = Self.date(native.lastUserInputTime), let tail = tails[id],
                       tail.stepIndex > max(userIndex, entry.backgroundWork?.replyFloor ?? userIndex),
                       tail.stepIndex == latestStep,
                       tail.wasCreated(atOrAfter: userDate),
                       let modified = Self.date(native.lastModifiedTime), tail.date <= modified,
                       !tail.text.isEmpty {
                        let receipt = "\(turn):\(tail.stepIndex)"
                        if receipt != entry.completedID { completion = receipt; entry.completedID = receipt }
                        entry.activeTurn = nil
                        entry.backgroundWork = nil
                        status = .completed
                    }
                }
            } else { status = .unknown }
            entry.status = status
            entries[id] = entry
            let tail = tails[id]
            // The foreground probe targets a completion already in the queue. A completion
            // discovered in this same poll must receive its own viewing evidence.
            let viewedRetainedCompletion = id == viewedConversationID && status == .idle
            updates.append(AgentInboxUpdate(session: session, status: status,
                pendingRequests: status == .unknown && native.status != "CASCADE_RUN_STATUS_IDLE" ? nil : requests,
                preview: tail?.text ?? "", previewMessageID: tail.map { String($0.stepIndex) }, completionID: completion,
                nativeHasUnreadTurn: Self.nativeReadState(native, awaitingBackgroundResult: hasBackgroundWork
                    || backgroundUncertain || entry.backgroundWork != nil,
                    viewedInForeground: viewedRetainedCompletion),
                observedAt: observedAt))
        }
        return updates
    }

    /// Determines whether a quiescent summary needs separate foreground viewing evidence.
    ///
    /// Args:
    ///   native: Current signed runtime summary for a retained completion.
    /// Returns:
    ///   True when the native summary supplies no read decision.
    static func needsForegroundRead(_ native: AntigravityNativeSummary) -> Bool {
        native.status == "CASCADE_RUN_STATUS_IDLE" && !native.isWorking
            && nativeReadState(native, awaitingBackgroundResult: false) == nil
    }

    /// Derives an exact conversation's read receipt independently of its cached reply transcript.
    ///
    /// Args:
    ///   native: Fresh native summary containing the current turn and viewing annotations.
    ///   awaitingBackgroundResult: Whether a newer reply is still required after background work.
    ///   viewedInForeground: Whether the exact completed conversation was verified on screen.
    /// Returns:
    ///   Explicit unread, verified viewing after the latest quiescent update, or nil without evidence.
    private static func nativeReadState(_ native: AntigravityNativeSummary, awaitingBackgroundResult: Bool,
                                        viewedInForeground: Bool = false) -> Bool? {
        if native.annotations?.markedAsUnread == true { return true }
        guard !awaitingBackgroundResult, native.status == "CASCADE_RUN_STATUS_IDLE", !native.isWorking, native.turnID != nil,
              let inputAt = Self.date(native.lastUserInputTime),
              let modifiedAt = Self.date(native.lastModifiedTime), modifiedAt >= inputAt else { return nil }
        if viewedInForeground { return false }
        return Self.date(native.annotations?.lastUserViewTime).map { $0 >= modifiedAt } == true ? false : nil
    }

    /// Emits loss of observation once, preserving successful notifications and pending requests in the store.
    ///
    /// Returns:
    ///   Unknown states only for conversations that were previously observed.
    mutating func disconnected() -> [AgentInboxUpdate] {
        entries.keys.sorted().compactMap { id in
            guard var entry = entries[id], entry.status != .unknown else { return nil }
            entry.status = .unknown
            entries[id] = entry
            return AgentInboxUpdate(session: entry.session, status: .unknown)
        }
    }

    /// Prioritizes active top-level work while bounding retained conversations.
    ///
    /// Args:
    ///   summaries: Native summary map.
    ///   maximum: Maximum retained conversation count.
    ///   background: Live tasks to prioritize together with foreground work.
    /// Returns:
    ///   Native UUIDs and summaries, with cloud and child trajectories excluded.
    static func select(_ summaries: [String: AntigravityNativeSummary], maximum: Int,
                       background: [String: AntigravityBackgroundStatus]? = nil)
        -> [(key: String, value: AntigravityNativeSummary)] {
        summaries.filter {
            UUID(uuidString: $0.key) != nil && $0.value.isTopLevelLocal
        }.sorted {
            let left = $0.value.isWorking || !($0.value.waitingSteps ?? []).isEmpty || background?[$0.key]?.isRunning == true
            let right = $1.value.isWorking || !($1.value.waitingSteps ?? []).isEmpty || background?[$1.key]?.isRunning == true
            if left != right { return left }
            let a = $0.value.lastModifiedTime ?? "", b = $1.value.lastModifiedTime ?? ""
            return a == b ? $0.key < $1.key : a > b
        }.prefix(maximum).map { (key: $0.key, value: $0.value) }
    }

    /// Projects authoritative unresolved steps without executing or approving their requested actions.
    ///
    /// Args:
    ///   native: Current conversation summary.
    ///   sessionID: Exact conversation identity used to namespace native step indices.
    /// Returns:
    ///   Bounded user questions and approvals using only native visible descriptions.
    private func requests(_ native: AntigravityNativeSummary, sessionID: String) -> [AgentInboxRequest] {
        var seen = Set<Int>()
        return (native.waitingSteps ?? []).prefix(configuration.maximumPendingRequests).compactMap { pending in
            guard let index = pending.stepIndex, index >= 0, let step = pending.step,
                  step.status == "CORTEX_STEP_STATUS_WAITING", seen.insert(index).inserted else { return nil }
            let interaction = step.requestedInteraction
            let questions = interaction?.askQuestion ?? step.askQuestion
            let input = questions != nil || interaction?.elicitation != nil || step.notifyUser != nil
            let question = questions?.questions?.compactMap(\.question).joined(separator: "\n")
            let text = question ?? interaction?.elicitation?.message ?? step.notifyUser?.notificationContent
                ?? interaction?.permission?.actionDescription ?? interaction?.permission?.reason ?? ""
            return AgentInboxRequest(id: "\(sessionID):\(index)", kind: input ? .input : .approval,
                                     text: String(text.prefix(configuration.maximumPreviewCharacters)))
        }
    }
}

/// Owns only passive native reads and never starts an agent or installs synchronous execution hooks.
final class AntigravityDesktopNotificationSource: @unchecked Sendable {
    private let configuration: AgentNotificationConfiguration
    private let home: URL
    private let accessCheck: @Sendable () -> Bool
    private let runtimeChanged: @MainActor @Sendable (AntigravityLocalRuntime.Endpoint?, TimeInterval) -> Void
    private let completionCandidates: @MainActor @Sendable () -> Set<String>

    /// Creates an observer governed by the same conversation permission as the other sources.
    ///
    /// Args:
    ///   configuration: Polling, network and transcript bounds.
    ///   home: User home, replaceable for isolated filesystem fixtures.
    ///   accessCheck: Permission gate checked before and after every asynchronous read.
    ///   runtimeChanged: Shares the live runtime and its discovery deadline with inbox navigation.
    ///   completionCandidates: Current Antigravity completions that may need a viewing receipt.
    init(configuration: AgentNotificationConfiguration = .init(), home: URL = FileManager.default.homeDirectoryForCurrentUser,
         accessCheck: @escaping @Sendable () -> Bool = { AgentSessionPrivacy.isAllowed },
         runtimeChanged: @escaping @MainActor @Sendable (AntigravityLocalRuntime.Endpoint?, TimeInterval) -> Void = { _, _ in },
         completionCandidates: @escaping @MainActor @Sendable () -> Set<String> = { [] }) {
        self.configuration = configuration
        self.home = home
        self.accessCheck = accessCheck
        self.runtimeChanged = runtimeChanged
        self.completionCandidates = completionCandidates
    }

    /// Reconciles native snapshots until cancellation or permission withdrawal.
    ///
    /// Args:
    ///   emit: Receives verified updates on the existing queue's lifecycle generation.
    func run(emit: @escaping @Sendable (AgentInboxUpdate) async -> Void) async {
        var projection = AntigravityInboxProjection(configuration: configuration)
        var taskObserver = AntigravityBackgroundTaskObserver()
        var endpoint: AntigravityLocalRuntime.Endpoint?
        var nextDiscovery: TimeInterval = 0
        var tails: [String: AntigravityTranscriptTail] = [:]
        var tailCursor = 0
        var previousIdentity: String?
        var lastFailureCategory: String?
        while !Task.isCancelled, accessCheck() {
            do {
                let now = ProcessInfo.processInfo.systemUptime
                if endpoint == nil || now >= nextDiscovery || endpoint?.isCurrent() != true {
                    endpoint = try AntigravityLocalRuntime.discover(configuration: configuration, home: home)
                    nextDiscovery = now + configuration.discoveryIntervalSeconds
                    await runtimeChanged(endpoint, nextDiscovery)
                }
                guard !Task.isCancelled, accessCheck() else { break }
                if let endpoint {
                    let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
                    guard !Task.isCancelled, accessCheck() else { break }
                    let summaries = try AntigravityInboxProjection.decodeSummaries(data)
                    if previousIdentity != endpoint.identity {
                        tails.removeAll()
                        previousIdentity = endpoint.identity
                        tailCursor = 0
                        taskObserver = AntigravityBackgroundTaskObserver()
                    }
                    // Older native versions may only support summaries. Keep foreground updates
                    // and preserve the reply boundary of previously observed background work.
                    let background = try? await taskObserver.observe(endpoint: endpoint, summaries: summaries,
                                                                     configuration: configuration, accessCheck: accessCheck)
                    guard !Task.isCancelled, accessCheck() else { break }
                    let selected = AntigravityInboxProjection.select(summaries, maximum: configuration.maximumSessions,
                                                                      background: background)
                    let present = Set(selected.map(\.key))
                    tails = tails.filter { present.contains($0.key) }
                    let needed = selected.filter {
                        background?[$0.key]?.isRunning == true || projection.needsTail(sessionID: $0.key, summary: $0.value)
                    }
                    if !needed.isEmpty {
                        let count = min(needed.count, configuration.maximumAntigravityTranscriptReads)
                        for offset in 0..<count {
                            guard !Task.isCancelled, accessCheck() else { return }
                            let id = needed[(tailCursor + offset) % needed.count].key
                            if let tail = AntigravityTranscriptTail.read(sessionID: id, home: home, configuration: configuration) { tails[id] = tail }
                        }
                        tailCursor = (tailCursor + count) % needed.count
                    }
                    let completedIDs = await completionCandidates()
                    guard !Task.isCancelled, accessCheck() else { break }
                    let candidates = Set(selected.lazy.filter {
                        completedIDs.contains($0.key) && background?[$0.key]?.isRunning != true
                            && AntigravityInboxProjection.needsForegroundRead($0.value)
                    }.map(\.key))
                    let viewedID = await AntigravityAccessibilityNavigator.viewedConversationID(
                        candidates: candidates, summaries: summaries, endpoint: endpoint,
                        configuration: configuration, home: home
                    )
                    guard !Task.isCancelled, accessCheck() else { break }
                    guard endpoint.isCurrent() else { throw AntigravityRuntimeError.untrustedRuntime }
                    lastFailureCategory = nil
                    for update in projection.apply(summaries: summaries, tails: tails, background: background,
                                                   viewedConversationID: viewedID,
                                                   runtimeIdentity: endpoint.identity) {
                        guard !Task.isCancelled, accessCheck() else { return }
                        await emit(update)
                    }
                } else {
                    for update in projection.disconnected() {
                        guard !Task.isCancelled, accessCheck() else { return }
                        await emit(update)
                    }
                }
            } catch {
                guard !Task.isCancelled, accessCheck() else { break }
                endpoint = nil
                await runtimeChanged(nil, 0)
                // Endpoint addresses, bearer material and conversation contents never enter logs.
                let category = String(describing: type(of: error))
                if lastFailureCategory != category {
                    NSLog("[AgentInbox] Antigravity native observation unavailable (%@).", category)
                    lastFailureCategory = category
                }
                for update in projection.disconnected() {
                    guard !Task.isCancelled, accessCheck() else { return }
                    await emit(update)
                }
            }
            do { try await Task.sleep(for: .seconds(configuration.antigravityReconcileIntervalSeconds)) }
            catch { break }
        }
    }
}
