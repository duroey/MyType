import Foundation

/// A task list can confirm live work even when the foreground executor is idle.
enum AntigravityBackgroundStatus: Equatable, Sendable {
    case runningTask, activeTimer, unresolvedTimer

    var isRunning: Bool { self != .unresolvedTimer }
}

/// Retains only exact owners and schedule identities, never tool arguments or output.
struct AntigravityBackgroundTasks {
    let runningSessions: Set<String>
    let schedules: [AntigravityLiveSchedule]

    init(data: Data, summaries: [String: AntigravityNativeSummary]) throws {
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
        var sessions = Set<String>()
        var schedules = Set<AntigravityLiveSchedule>()
        for entry in response.tasks ?? [] {
            guard let id = entry.conversationId, UUID(uuidString: id) != nil, let summary = summaries[id],
                  summary.isTopLevelLocal, summary.trajectoryMetadata?.sourceMetadata?.sidecar == nil,
                  let task = entry.task, task.isDaemon != true, let tool = task.toolName, !tool.isEmpty,
                  let taskID = task.taskId, !taskID.isEmpty, let stepIndex = task.stepIndex else { continue }
            if tool == "schedule" {
                schedules.insert(.init(sessionID: id, taskID: taskID, stepIndex: stepIndex))
            } else {
                sessions.insert(id)
            }
        }
        self.runningSessions = sessions
        self.schedules = schedules.sorted {
            ($0.sessionID, $0.stepIndex, $0.taskID) < ($1.sessionID, $1.stepIndex, $1.taskID)
        }
    }

    /// A verified wake-up takes precedence over ordinary work. An unverified schedule
    /// cannot hide a running task or independently promote a recurring job.
    func statuses(classifications: [AntigravityLiveSchedule: Bool]) -> [String: AntigravityBackgroundStatus] {
        var result = Dictionary(uniqueKeysWithValues: runningSessions.map { ($0, AntigravityBackgroundStatus.runningTask) })
        for schedule in schedules {
            if classifications[schedule] == true {
                result[schedule.sessionID] = .activeTimer
            } else if classifications[schedule] == nil, result[schedule.sessionID] == nil {
                result[schedule.sessionID] = .unresolvedTimer
            }
        }
        return result
    }
}

/// Identifies one native background schedule without retaining its description or prompt.
struct AntigravityLiveSchedule: Hashable, Sendable {
    let sessionID: String
    let taskID: String
    let stepIndex: UInt32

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
struct AntigravityBackgroundTaskObserver {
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
    ///   Live tasks and timer classifications keyed by their exact conversation IDs.
    mutating func observe(endpoint: AntigravityLocalRuntime.Endpoint,
                          summaries: [String: AntigravityNativeSummary],
                          configuration: AgentNotificationConfiguration,
                          accessCheck: @Sendable () -> Bool) async throws -> [String: AntigravityBackgroundStatus] {
        let data = try await AntigravityLocalRuntime.backgroundTasks(endpoint: endpoint, configuration: configuration)
        guard accessCheck() else { throw AgentSessionPrivacyError.accessRequired }
        let tasks = try AntigravityBackgroundTasks(data: data, summaries: summaries)
        let live = Set(tasks.schedules)
        classifications = classifications.filter { live.contains($0.key) }
        let unknown = tasks.schedules.filter {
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

        return tasks.statuses(classifications: classifications)
    }
}
