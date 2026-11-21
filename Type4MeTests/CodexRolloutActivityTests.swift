import Darwin
import Foundation
import XCTest
@testable import Type4Me

final class CodexRolloutActivityTests: XCTestCase {
    private let sessionID = "11111111-1111-4111-8111-111111111111"

    @MainActor
    func testLocalTurnRestoresRunningAndUnreadCompletionWithoutReplayingHistory() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        var completions: [String] = []
        inbox.onCompletion = { completions.append($0.preview) }

        try append(event("task_complete", id: "historical", time: Date().timeIntervalSince1970 - 60),
                   to: fixture.transcript)
        XCTAssertTrue(sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).isEmpty)

        try append(event("task_started", id: "current"), to: fixture.transcript)
        let started = activity.snapshot(loadSessions: { [fixture.session] })
        sources.receiveRollouts(started).forEach(inbox.apply)
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 1)
        XCTAssertTrue(sources.receiveRollouts(started).isEmpty)

        try append(event("task_complete", id: "previous"), to: fixture.transcript)
        XCTAssertEqual(activity.snapshot(loadSessions: { [fixture.session] }).running.count, 1)

        try append(event("task_complete", id: "current", preview: "Visible answer").dropLast().description,
                   to: fixture.transcript)
        XCTAssertEqual(activity.snapshot(loadSessions: { [fixture.session] }).running.count, 1,
                       "A partial write cannot end a turn")
        try append("\n", to: fixture.transcript)
        try fixture.writer.close()
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(inbox.items.first?.isUnread, true)
        XCTAssertEqual(completions, ["Visible answer"])
        XCTAssertTrue(sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).isEmpty)

        inbox.markRead(fixture.session.id)
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 0)
    }

    @MainActor
    func testShortTurnCompletingBetweenPollsAddsOneQueueEntry() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        var completions = 0
        inbox.onCompletion = { _ in completions += 1 }
        XCTAssertTrue(sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).isEmpty)

        try append(event("task_started", id: "quick"), to: fixture.transcript)
        try append(event("task_complete", id: "quick", preview: "Finished between polls"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(inbox.items.first?.preview, "Finished between polls")
        XCTAssertEqual(completions, 1)
    }

    @MainActor
    func testFailureAndCancellationDoNotProduceCompletionAlerts() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        var completions = 0
        inbox.onCompletion = { _ in completions += 1 }

        try append(event("task_started", id: "failure"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        try append(event("task_complete", id: "failure", failed: true), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .failed)

        try append(event("task_started", id: "cancel"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        try append(event("turn_aborted", id: "cancel"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(completions, 0)
    }

    func testStaleOrNonDesktopRolloutsDoNotCreateRunningRows() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        try append(event("task_started", id: "old", time: Date().timeIntervalSince1970 - 60),
                   to: fixture.transcript)
        XCTAssertTrue(activity.snapshot(loadSessions: { [fixture.session] }).running.isEmpty)
        try append(event("task_started", id: "current"), to: fixture.transcript)
        XCTAssertEqual(activity.snapshot(loadSessions: { [fixture.session] }).running.count, 1)
        try fixture.writer.close()
        XCTAssertTrue(activity.snapshot(loadSessions: { [fixture.session] }).running.isEmpty,
                      "A residual file without a live writer cannot count as active")

        let unrelated = try makeFixture(originator: "codex_cli_rs")
        defer { try? FileManager.default.removeItem(at: unrelated.home) }
        try append(event("task_started", id: "cli"), to: unrelated.transcript)
        activity = CodexRolloutActivity(home: unrelated.home)
        XCTAssertTrue(activity.snapshot(loadSessions: { [unrelated.session] }).running.isEmpty)
    }

    @MainActor
    func testNativeOwnershipAndRequestsSurviveRolloutFallback() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let session = fixture.session
        let running = CodexRolloutActivity.Snapshot(running: [session.id: session])
        var sources = CodexInboxActivity()
        let inbox = AgentInboxStore()
        let request = AgentInboxRequest(id: "native-approval", kind: .approval, text: "Approval")
        inbox.apply(sources.receiveNative(.init(session: session, status: .waiting, pendingRequests: [request])))
        XCTAssertTrue(sources.receiveRollouts(running).isEmpty)
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 1)

        inbox.apply(sources.receiveNative(.init(session: session, status: .unknown)))
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.pendingRequests, [request])
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 1)

        inbox.apply(sources.receiveNative(.init(session: session, status: .idle, pendingRequests: [])))
        XCTAssertTrue(sources.receiveRollouts(running).isEmpty)
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 0)
    }

    @MainActor
    private func immediateInbox() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        return AgentInboxStore(configuration: configuration)
    }

    private func makeFixture(originator: String = "codex_work_desktop") throws ->
        (home: URL, transcript: URL, writer: FileHandle, session: AgentSessionDescriptor) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        let writers = home.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: writers, withIntermediateDirectories: true)
        let writerURL = writers.appendingPathComponent(sessionID + ".lock")
        let transcript = sessions.appendingPathComponent("rollout-\(sessionID).jsonl")
        try Data().write(to: writerURL)
        let writer = try FileHandle(forWritingTo: writerURL)
        guard flock(writer.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EIO) }
        try Data("""
            {"type":"session_meta","payload":{"id":"\(sessionID)","originator":"\(originator)"}}

            """.utf8).write(to: transcript)
        let session = AgentSessionDescriptor(sessionID: sessionID, application: .codex, title: "Fixture",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink,
            transcriptPath: transcript.path)
        return (home, transcript, writer, session)
    }

    private func event(_ type: String, id: String, time: TimeInterval = Date().timeIntervalSince1970,
                       preview: String? = nil, failed: Bool = false) throws -> String {
        var payload: [String: Any] = ["type": type, "turn_id": id]
        payload[type == "task_started" ? "started_at" : "completed_at"] = time
        if let preview { payload["last_agent_message"] = preview }
        if failed { payload["error"] = ["message": "Synthetic error"] }
        let data = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": payload])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private func append(_ line: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }
}
