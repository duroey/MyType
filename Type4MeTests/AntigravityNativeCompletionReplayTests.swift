import Foundation
import XCTest
@testable import Type4Me

/// Replays real native metadata only when the local read-only probe is explicitly enabled.
final class AntigravityNativeCompletionReplayTests: XCTestCase {
    private struct Sample {
        let identifier: String
        let summary: AntigravityNativeSummary
        let tail: AntigravityTranscriptTail
        let modifiedAt: Date
    }

    /// Requires the actual same-second precision boundary to produce one successful completion receipt.
    ///
    /// The native snapshot and transcript remain in memory. Only a cloned running status is synthetic;
    /// no command, message, navigation, persistent preference or conversation file is changed.
    ///
    /// Raises:
    ///   XCTSkip: The probe is disabled or no complete native sample exercises this precision boundary.
    func testOptedInNativeCompletionReplayPreservesOutcomeAndReadBoundary() async throws {
        let previous = try beginReadProbe()
        defer { UserDefaults.standard.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }

        do {
            let configuration = AgentNotificationConfiguration()
            guard let endpoint = try AntigravityLocalRuntime.discover(configuration: configuration) else {
                throw XCTSkip("No verified running native Antigravity app is available for the read-only replay.")
            }
            let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
            let summaries = try AntigravityInboxProjection.decodeSummaries(data)
            guard let sample = completedPrecisionSample(summaries: summaries, configuration: configuration) else {
                throw XCTSkip("No completed native turn currently has a final transcript reply and fractional same-second input.")
            }
            guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let records = envelope["trajectorySummaries"] as? [String: Any],
                  var runningRecord = records[sample.identifier] as? [String: Any] else {
                XCTFail("The native summary envelope could not be cloned in memory.")
                return
            }
            runningRecord["status"] = "CASCADE_RUN_STATUS_RUNNING"
            let runningData = try JSONSerialization.data(withJSONObject: [
                "trajectorySummaries": [sample.identifier: runningRecord]
            ])
            let running = try AntigravityInboxProjection.decodeSummaries(runningData)
            var projection = AntigravityInboxProjection(configuration: configuration)
            let active = projection.apply(summaries: running, tails: [:], runtimeIdentity: endpoint.identity)
            XCTAssertEqual(active.first?.status, .running)
            XCTAssertTrue(active.allSatisfy { $0.completionID == nil })

            let original = [sample.identifier: sample.summary]
            let tails = [sample.identifier: sample.tail]
            let updates = projection.apply(summaries: original, tails: tails, runtimeIdentity: endpoint.identity)
            guard let completed = updates.first else {
                XCTFail("A complete native turn did not produce a replay update.")
                return
            }
            XCTAssertEqual(completed.status, .completed)
            XCTAssertTrue(completed.completionID?.isEmpty == false)
            XCTAssertEqual(completed.nativeHasUnreadTurn, expectedUnread(sample))

            let repeated = projection.apply(summaries: original, tails: tails, runtimeIdentity: endpoint.identity)
            XCTAssertTrue(repeated.allSatisfy { $0.completionID == nil })
            let restarted = projection.apply(summaries: original, tails: [:],
                runtimeIdentity: endpoint.identity + ":read-replay-restart")
            XCTAssertEqual(restarted.last?.nativeHasUnreadTurn, expectedUnread(sample))
            XCTAssertTrue(restarted.allSatisfy { $0.completionID == nil })
            XCTAssertTrue(endpoint.isCurrent())
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            // Decoder errors may contain a native conversation ID in their coding path.
            XCTFail("The read-only native replay could not obtain or decode a consistent native snapshot.")
        }
    }

    /// Verifies an actual native viewing annotation still synchronizes with an empty reply cache.
    ///
    /// Raises:
    ///   XCTSkip: The probe is disabled or no quiescent native conversation has been viewed since its latest update.
    func testOptedInNativeReadReceiptSurvivesEmptyCacheAndRestart() async throws {
        let previous = try beginReadProbe()
        defer { UserDefaults.standard.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        do {
            let configuration = AgentNotificationConfiguration()
            guard let endpoint = try AntigravityLocalRuntime.discover(configuration: configuration) else {
                throw XCTSkip("No verified running native Antigravity app is available for the read-only probe.")
            }
            let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
            let summaries = try AntigravityInboxProjection.decodeSummaries(data)
            let viewed = AntigravityInboxProjection.select(summaries, maximum: configuration.maximumSessions).first { record in
                let native = record.value
                guard native.status == "CASCADE_RUN_STATUS_IDLE", !native.isWorking, native.turnID != nil,
                      native.annotations?.markedAsUnread != true,
                      let inputAt = AntigravityInboxProjection.date(native.lastUserInputTime),
                      let modifiedAt = AntigravityInboxProjection.date(native.lastModifiedTime), modifiedAt >= inputAt,
                      let viewedAt = AntigravityInboxProjection.date(native.annotations?.lastUserViewTime) else { return false }
                return viewedAt >= modifiedAt
            }
            guard let viewed else {
                throw XCTSkip("No quiescent native conversation currently has a view after its latest update.")
            }
            var projection = AntigravityInboxProjection(configuration: configuration)
            let original = [viewed.key: viewed.value]
            for runtime in [endpoint.identity, endpoint.identity + ":read-replay-restart"] {
                let updates = projection.apply(summaries: original, tails: [:], runtimeIdentity: runtime)
                XCTAssertEqual(updates.last?.nativeHasUnreadTurn, false)
                XCTAssertTrue(updates.allSatisfy { $0.completionID == nil })
            }
            XCTAssertTrue(endpoint.isCurrent())
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            XCTFail("The read-only native probe could not obtain or decode a consistent viewing snapshot.")
        }
    }

    /// Enables read access only in this test process's volatile argument domain.
    ///
    /// Returns:
    ///   The prior volatile domain, which each caller restores on exit.
    /// Raises:
    ///   XCTSkip: The explicit local probe flag is absent.
    private func beginReadProbe() throws -> [String: Any] {
        guard ProcessInfo.processInfo.environment["MYTYPE_ANTIGRAVITY_READ_PROBE"] == "1" else {
            throw XCTSkip("Set MYTYPE_ANTIGRAVITY_READ_PROBE=1 to read native metadata without navigation.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var permitted = previous
        permitted[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        permitted[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(permitted, forName: UserDefaults.argumentDomain)
        return previous
    }

    /// Selects a successful top-level native turn whose final JSONL timestamp loses input fractions.
    ///
    /// Args:
    ///   summaries: Native summaries decoded through the production response parser.
    ///   configuration: Production conversation, transcript and visible-text bounds.
    /// Returns:
    ///   One complete sample that would fail a strict subsecond timestamp comparison, or nil.
    private func completedPrecisionSample(summaries: [String: AntigravityNativeSummary],
                                          configuration: AgentNotificationConfiguration) -> Sample? {
        let successReasons = ["NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"]
        for (identifier, summary) in AntigravityInboxProjection.select(summaries, maximum: configuration.maximumSessions) {
            guard summary.status == "CASCADE_RUN_STATUS_IDLE", !summary.isWorking,
                  summary.killed != true, summary.interrupted != true,
                  successReasons.contains(where: { summary.latestExecutorTerminationReason == "EXECUTOR_TERMINATION_REASON_" + $0 }),
                  !(summary.waitingSteps ?? []).contains(where: { $0.step?.status == "CORTEX_STEP_STATUS_WAITING" }),
                  summary.turnID != nil,
                  let userIndex = summary.lastUserInputStepIndex, userIndex >= 0,
                  let stepCount = summary.stepCount, stepCount > userIndex,
                  let inputAt = AntigravityInboxProjection.date(summary.lastUserInputTime),
                  let modifiedAt = AntigravityInboxProjection.date(summary.lastModifiedTime), modifiedAt >= inputAt,
                  let tail = AntigravityTranscriptTail.read(sessionID: identifier,
                                                            home: FileManager.default.homeDirectoryForCurrentUser,
                                                            configuration: configuration),
                  tail.stepIndex > userIndex, tail.stepIndex == stepCount - 1,
                  !tail.text.isEmpty, tail.date <= modifiedAt,
                  tail.date < inputAt,
                  tail.date.timeIntervalSince1970.rounded(.down) == inputAt.timeIntervalSince1970.rounded(.down) else {
                continue
            }
            return Sample(identifier: identifier, summary: summary, tail: tail, modifiedAt: modifiedAt)
        }
        return nil
    }

    /// Derives read state from native viewing annotations and the high-precision completion boundary.
    ///
    /// Args:
    ///   sample: Complete native turn and its unmodified annotations.
    /// Returns:
    ///   Explicit unread, verified read after completion, or unknown while generation was still underway.
    private func expectedUnread(_ sample: Sample) -> Bool? {
        if sample.summary.annotations?.markedAsUnread == true { return true }
        guard let viewedAt = AntigravityInboxProjection.date(sample.summary.annotations?.lastUserViewTime),
              viewedAt >= sample.modifiedAt else { return nil }
        return false
    }
}
