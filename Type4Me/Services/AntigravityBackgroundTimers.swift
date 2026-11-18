import Foundation

/// Positive or incomplete evidence about a conversation's live one-shot timer.
enum AntigravityTimerStatus: Equatable, Sendable {
    case active, unresolved
}

/// Identifies one native background schedule without retaining its description or prompt.
struct AntigravityLiveSchedule: Hashable, Sendable {
    let sessionID: String
    let taskID: String
    let stepIndex: UInt32

    /// Finds live schedule steps in eligible local conversations.
    ///
    /// Args:
    ///   data: Bounded response from the native background task list.
    ///   summaries: Current native conversation identities and sources.
    /// Returns:
    ///   Deduplicated tasks eligible for one-shot timer verification.
    static func candidates(in data: Data, summaries: [String: AntigravityNativeSummary]) throws -> [Self] {
        struct Response: Decodable {
            struct Entry: Decodable {
                struct Task: Decodable {
                    let taskId: String?
                    let toolName: String?
                    let stepIndex: UInt32?
                    let isDaemon: Bool?
                }
                let conversationId: String?
                let task: Task?
            }
            let tasks: [Entry]?
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        let candidates: [Self] = (response.tasks ?? []).compactMap { entry in
            guard let id = entry.conversationId, UUID(uuidString: id) != nil, let summary = summaries[id],
                  summary.isTopLevelLocal, summary.trajectoryMetadata?.sourceMetadata?.sidecar == nil,
                  let task = entry.task, task.toolName == "schedule", task.isDaemon != true,
                  let taskID = task.taskId, !taskID.isEmpty, let stepIndex = task.stepIndex else { return nil }
            return Self(sessionID: id, taskID: taskID, stepIndex: stepIndex)
        }
        return Set(candidates).sorted {
            ($0.sessionID, $0.stepIndex, $0.taskID) < ($1.sessionID, $1.stepIndex, $1.taskID)
        }
    }

    /// Classifies the native step matched to this exact live task.
    ///
    /// Args:
    ///   data: Bounded native step suffix starting at the task's step index.
    /// Returns:
    ///   True for a one-shot timer, false for a recurring schedule, or nil without evidence.
    func isSingleTimer(in data: Data) throws -> Bool? {
        struct Response: Decodable {
            struct Step: Decodable {
                struct Details: Decodable {
                    let id: String?
                    let isDaemon: Bool?
                }
                struct Generic: Decodable {
                    struct Arguments: Decodable {
                        let duration: String?
                        let cron: String?

                        enum CodingKeys: String, CodingKey {
                            case duration = "DurationSeconds"
                            case cron = "CronExpression"
                        }
                    }
                    let args: Arguments?
                }
                let type: String?
                let taskDetails: Details?
                let generic: Generic?
            }
            let step: Step?

            /// Decodes only the indexed step from the returned suffix.
            ///
            /// Args:
            ///   decoder: Native step envelope decoder.
            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                guard values.contains(.steps) else { step = nil; return }
                var steps = try values.nestedUnkeyedContainer(forKey: .steps)
                step = steps.isAtEnd ? nil : try steps.decode(Step.self)
            }

            private enum CodingKeys: String, CodingKey { case steps }
        }
        guard let step = try JSONDecoder().decode(Response.self, from: data).step,
              step.type == "CORTEX_STEP_TYPE_GENERIC", let details = step.taskDetails,
              details.id == taskID, let args = step.generic?.args else { return nil }
        if details.isDaemon == true || args.cron?.isEmpty == false { return false }
        guard let duration = args.duration, let seconds = Double(duration),
              seconds.isFinite, seconds > 0 else { return nil }
        return true
    }
}

/// Reuses the classification only while the exact task is listed by the same native runtime.
struct AntigravityBackgroundTimerObserver {
    private var classifications: [AntigravityLiveSchedule: Bool] = [:]
    private var nextRead = 0

    /// Samples live tasks and classifies a bounded batch of new schedule steps.
    ///
    /// Args:
    ///   endpoint: Verified native desktop runtime.
    ///   summaries: Current local conversation snapshot.
    ///   configuration: Existing request and per-poll transcript refresh bounds.
    ///   accessCheck: Shared inbox consent gate.
    /// Returns:
    ///   Verified or unresolved timers keyed by their exact conversation IDs.
    mutating func observe(endpoint: AntigravityLocalRuntime.Endpoint,
                          summaries: [String: AntigravityNativeSummary],
                          configuration: AgentNotificationConfiguration,
                          accessCheck: @Sendable () -> Bool) async throws -> [String: AntigravityTimerStatus] {
        let data = try await AntigravityLocalRuntime.backgroundTasks(endpoint: endpoint, configuration: configuration)
        guard accessCheck() else { throw AgentSessionPrivacyError.accessRequired }
        let candidates = try AntigravityLiveSchedule.candidates(in: data, summaries: summaries)
        let live = Set(candidates)
        classifications = classifications.filter { live.contains($0.key) }
        let unknown = candidates.filter {
            classifications[$0] == nil && Int($0.stepIndex) < (summaries[$0.sessionID]?.stepCount ?? 0)
        }
        let count = min(unknown.count, configuration.maximumAntigravityTranscriptReads)
        for _ in 0..<count {
            let schedule = unknown[nextRead % unknown.count]
            nextRead = (nextRead + 1) % unknown.count
            try Task.checkCancellation()
            guard accessCheck() else { throw AgentSessionPrivacyError.accessRequired }
            do {
                let step = try await AntigravityLocalRuntime.timerStep(endpoint: endpoint, configuration: configuration,
                                                                      sessionID: schedule.sessionID, stepIndex: schedule.stepIndex)
                guard accessCheck() else { throw AgentSessionPrivacyError.accessRequired }
                classifications[schedule] = try schedule.isSingleTimer(in: step)
            } catch {
                try Task.checkCancellation()
                guard accessCheck() else { throw AgentSessionPrivacyError.accessRequired }
                // A partial read leaves an unresolved task. The next poll retries within its budget.
                break
            }
        }

        var observations: [String: AntigravityTimerStatus] = [:]
        for task in candidates {
            if classifications[task] == true {
                observations[task.sessionID] = .active
            } else if classifications[task] == nil, observations[task.sessionID] == nil {
                observations[task.sessionID] = .unresolved
            }
        }
        return observations
    }
}
