import Foundation

/// Content-free, optional P1 activity extension to the existing version-one HID state.
struct CompanionActivity: Equatable, Sendable {
    enum Lifecycle: UInt8, CaseIterable, Sendable {
        case neutral = 0, preparing, listening, processing, recovering, success, failure, warning

        /// Classifies actual delivery evidence without treating every done surface as success.
        /// Args:
        ///   outcome: Verified or explicitly uncertain text/action delivery outcome.
        ///   llmFailed: Whether processing fell back to the original transcript.
        /// Returns: The terminal companion state, or neutral for cancellation.
        static func delivery(_ outcome: InjectionOutcome, llmFailed: Bool) -> Self {
            if outcome == .discarded { return .neutral }
            if case .actionFailed = outcome { return .failure }
            if outcome == .notInserted { return .failure }
            if outcome == .pasteAttemptedClipboardRetained { return .warning }
            if llmFailed || outcome.requiresAttention { return .warning }
            return .success
        }
    }

    enum Agent: UInt8, CaseIterable, Sendable {
        case none = 0, running, waiting, input, approval, completed, interrupted, failed, idle, unknown

        /// Aggregates actionable requests before background work, without copying conversation text.
        /// Args: items: Current bounded inbox rows.
        /// Returns: One current Agent state, independent of the recording lifecycle.
        static func resolve(_ items: [AgentInboxItem]) -> Self {
            if items.contains(where: { $0.pendingRequests.contains { $0.kind == .approval } }) { return .approval }
            if items.contains(where: { $0.pendingRequests.contains { $0.kind == .input } }) { return .input }
            let priority: [(AgentInboxStatus, Self)] = [
                (.failed, .failed), (.running, .running), (.waiting, .waiting), (.completed, .completed),
                (.interrupted, .interrupted), (.unknown, .unknown), (.idle, .idle),
            ]
            for (status, state) in priority where items.contains(where: {
                $0.status == status && (status != .completed || $0.needsAttention)
            }) { return state }
            return .none
        }
    }

    enum Event: UInt8, CaseIterable, Sendable {
        case none = 0, begin, listening, processing, recovery, success, failure, warning
        case agentRunning, agentWaiting, input, approval, agentCompleted, agentInterrupted, agentFailed
        case agentIdle, agentUnknown, agentChanged

        /// Converts an observed runtime transition, keeping idle separate from completion.
        /// Args: status: Accepted native runtime status.
        /// Returns: Its content-free one-shot event.
        static func agent(_ status: AgentInboxStatus) -> Self {
            switch status {
            case .running: return .agentRunning
            case .waiting: return .agentWaiting
            case .idle: return .agentIdle
            case .completed: return .agentCompleted
            case .interrupted: return .agentInterrupted
            case .failed: return .agentFailed
            case .unknown: return .agentUnknown
            }
        }
    }

    let lifecycle: Lifecycle
    let agent: Agent
    let event: Event
    let eventSequence: UInt32
    let hostEpoch: UInt32

    /// Removes only the one-shot receipt for heartbeats, placement refreshes and reconnect baselines.
    var withoutEvent: Self {
        Self(lifecycle: lifecycle, agent: agent, event: .none, eventSequence: 0, hostEpoch: hostEpoch)
    }

    /// Keeps Agent attention accessible even while actual recording owns the primary glyph.
    /// Args: language: Current product language.
    /// Returns: The current Agent description, or an empty string for no active Agent state.
    func agentLabel(language: AppLanguage) -> String {
        let agentOnly = Self(lifecycle: .neutral, agent: agent, event: .none, eventSequence: 0, hostEpoch: hostEpoch)
        return CompanionSignal.resolve(activity: agentOnly, presentation: .standby)?.label(language: language) ?? ""
    }

    /// Reattaches one queued occurrence to the latest lifecycle and Agent state.
    /// Args: occurrence: Previously accepted event; no transcript or request body is included.
    /// Returns: Current state carrying that exact occurrence identity.
    func carrying(_ occurrence: Self) -> Self {
        Self(lifecycle: lifecycle, agent: agent, event: occurrence.event,
             eventSequence: occurrence.eventSequence, hostEpoch: occurrence.hostEpoch)
    }
}

/// Accepted inbox semantics; event multiplicity preserves different request and completion IDs.
struct CompanionAgentChange: Sendable {
    let state: CompanionActivity.Agent
    let events: [CompanionActivity.Event]
}

/// Gives every real occurrence a process-qualified sequence, separately from steady snapshots.
struct CompanionActivityReducer {
    private static let processEpoch = UInt32.random(in: 1...UInt32.max)
    private let epoch: UInt32
    private var sequence: UInt32 = 0
    private(set) var snapshot: CompanionActivity

    /// Creates an eventless process baseline; a deterministic epoch supports isolated tests.
    /// Args: epoch: Nonzero source identity, defaulting to this process's random identity.
    init(epoch: UInt32? = nil) {
        self.epoch = max(1, epoch ?? Self.processEpoch)
        snapshot = CompanionActivity(lifecycle: .neutral, agent: .none, event: .none,
                                     eventSequence: 0, hostEpoch: self.epoch)
    }

    /// Publishes a phase transition or a distinct same-kind terminal result exactly once.
    /// Args:
    ///   lifecycle: Current actual utterance/result state.
    ///   newOccurrence: True only at an explicit terminal result source, never on UI refresh.
    /// Returns: A new snapshot, or nil when nothing semantic happened.
    mutating func updateLifecycle(_ lifecycle: CompanionActivity.Lifecycle, newOccurrence: Bool = false) -> CompanionActivity? {
        guard lifecycle != snapshot.lifecycle || newOccurrence else { return nil }
        snapshot = CompanionActivity(lifecycle: lifecycle, agent: snapshot.agent, event: .none,
                                     eventSequence: 0, hostEpoch: epoch)
        let events: [CompanionActivity.Event] = [.none, .begin, .listening, .processing, .recovery, .success, .failure, .warning]
        return occurrence(events[Int(lifecycle.rawValue)])
    }

    /// Emits each accepted request/result independently while retaining the actual capture phase.
    /// Args: change: Aggregated Agent state plus already deduplicated native occurrences.
    /// Returns: Event snapshots, or one eventless snapshot for a changed baseline.
    mutating func updateAgent(_ change: CompanionAgentChange) -> [CompanionActivity] {
        let changed = snapshot.agent != change.state
        snapshot = CompanionActivity(lifecycle: snapshot.lifecycle, agent: change.state, event: .none,
                                     eventSequence: 0, hostEpoch: epoch)
        if change.events.isEmpty { return changed ? [snapshot] : [] }
        return change.events.map { occurrence($0) }
    }

    /// Allocates a nonzero event sequence without giving a neutral refresh an identity.
    /// Args: event: Accepted semantic occurrence.
    /// Returns: The latest state carrying only this occurrence.
    private mutating func occurrence(_ event: CompanionActivity.Event) -> CompanionActivity {
        guard event != .none else { return snapshot }
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        return CompanionActivity(lifecycle: snapshot.lifecycle, agent: snapshot.agent,
                                 event: event, eventSequence: sequence, hostEpoch: epoch)
    }
}

/// Compact extra glyphs share the same puppy; capture and input faults keep their existing priority.
enum CompanionSignal: CaseIterable, Sendable {
    case recovering, success, failure, warning, running, waiting, input, approval, completed, interrupted, agentFailure, idle, unknown

    /// Resolves visible feedback without replacing a real recording waveform or camera fault.
    /// Args:
    ///   activity: Latest shared state, optionally carrying a recent one-shot reaction.
    ///   presentation: Existing voice/gaze expression.
    /// Returns: An extra semantic glyph, or nil to preserve the original expression.
    static func resolve(activity: CompanionActivity?, presentation: LookToSpeakIndicatorPresentation) -> Self? {
        guard let activity, presentation != .hidden else { return nil }
        if activity.lifecycle == .recovering { return .recovering }
        if [.preparing, .listening, .thinking].contains(presentation)
            || [.preparing, .listening, .processing].contains(activity.lifecycle) { return nil }
        switch activity.lifecycle {
        case .success: return .success
        case .failure: return .failure
        case .warning: return .warning
        default: break
        }
        if case .notice = presentation { return nil }
        switch activity.event {
        case .success: return .success
        case .failure: return .failure
        case .warning: return .warning
        case .agentRunning: return .running
        case .agentWaiting: return .waiting
        case .input: return .input
        case .approval: return .approval
        case .agentCompleted: return .completed
        case .agentInterrupted: return .interrupted
        case .agentFailed: return .agentFailure
        case .agentIdle: return .idle
        case .agentUnknown: return .unknown
        default: break
        }
        switch activity.agent {
        case .none: return nil
        case .running: return .running
        case .waiting: return .waiting
        case .input: return .input
        case .approval: return .approval
        case .completed: return .completed
        case .interrupted: return .interrupted
        case .failed: return .agentFailure
        case .idle: return .idle
        case .unknown: return .unknown
        }
    }

    /// Labels every extra signal in the currently selected language.
    /// Args: language: Live product language.
    /// Returns: A short, evidence-qualified accessible description.
    func label(language: AppLanguage) -> String {
        let value: (String, String)
        switch self {
        case .recovering: value = ("正在恢复处理", "Recovering processing")
        case .success: value = ("本次操作已完成", "Operation completed")
        case .failure: value = ("操作失败，请查看详情", "Operation failed; check details")
        case .warning: value = ("结果需要注意，请查看详情", "Result needs attention; check details")
        case .running: value = ("Agent 正在工作", "Agent working")
        case .waiting: value = ("Agent 正在等待", "Agent waiting")
        case .input: value = ("Agent 等待你的输入", "Agent needs your input")
        case .approval: value = ("Agent 等待你的批准", "Agent needs your approval")
        case .completed: value = ("Agent 任务已完成", "Agent task completed")
        case .interrupted: value = ("Agent 任务已中断", "Agent task interrupted")
        case .agentFailure: value = ("Agent 任务失败，请查看详情", "Agent task failed; check details")
        case .idle: value = ("Agent 空闲", "Agent idle")
        case .unknown: value = ("Agent 状态暂不可知", "Agent status unavailable")
        }
        return language == .zh ? value.0 : value.1
    }
}
