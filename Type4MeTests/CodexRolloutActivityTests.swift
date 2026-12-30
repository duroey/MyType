import Darwin
import Foundation
import XCTest
@testable import Type4Me

final class CodexRolloutActivityTests: XCTestCase {
    private let sessionID = "11111111-1111-4111-8111-111111111111"

    func testRegisteredTranscriptRemainsSubscribedBetweenTurnsWithoutPollingItsLock() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let id = try XCTUnwrap(UUID(uuidString: sessionID))
        var activity = CodexRolloutActivity(home: fixture.home)
        var subscriptions: Set<String> = []
        var loads = 0
        func observe(_ changes: CodexInboxFileWatcher.Change) -> CodexRolloutActivity.Snapshot {
            activity.snapshot(changes: changes, subscribe: { subscriptions = $0 }) {
                loads += 1
                return [fixture.session]
            }
        }
        XCTAssertTrue(observe(.init(rescan: true)).running.isEmpty)
        XCTAssertEqual(subscriptions, [fixture.transcript.path])
        let log = try FileHandle(forWritingTo: fixture.transcript)
        defer { try? log.close() }
        try log.seekToEnd()
        let changed = CodexInboxFileWatcher.Change(transcripts: [fixture.transcript.path])
        for turn in ["first", "next"] {
            try log.write(contentsOf: Data(event("task_started", id: turn).utf8))
            XCTAssertEqual(observe(changed).running[fixture.session.id]?.turn.id, turn)
            try log.write(contentsOf: Data(event("task_complete", id: turn).utf8))
            let done = observe(changed)
            XCTAssertEqual(done.terminalUpdates.first?.completionID, turn)
            XCTAssertTrue(done.running.isEmpty)
            XCTAssertEqual(subscriptions, [fixture.transcript.path])
        }
        try fixture.writer.close()
        XCTAssertTrue(activity.stoppedWriterIDs().isEmpty)
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent("thread-writer-locks/\(id.uuidString).lock"))
        XCTAssertTrue(observe(.init(registry: true)).terminalUpdates.isEmpty)
        XCTAssertTrue(subscriptions.isEmpty)
        XCTAssertEqual(loads, 1)
    }

    func testOnlyChangedTranscriptsAreConsumedAndLockChecksNeverReloadTheCatalog() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let id = try XCTUnwrap(UUID(uuidString: sessionID))
        var activity = CodexRolloutActivity(home: fixture.home)
        try append(event("task_started", id: "first"), to: fixture.transcript)
        var loads = 0
        func catalog() -> [AgentSessionDescriptor] {
            loads += 1
            return [fixture.session]
        }
        XCTAssertEqual(activity.snapshot(loadSessions: catalog).running.count, 1)
        try append(message("visible"), to: fixture.transcript)
        XCTAssertTrue(activity.stoppedWriterIDs().isEmpty)
        let unchanged = activity.snapshot(changes: .init(database: true), loadSessions: catalog)
        XCTAssertNil(unchanged.running[fixture.session.id]?.preview, "WAL activity cannot consume a transcript")
        let preview = activity.snapshot(changes: .init(transcripts: [fixture.transcript.path]), loadSessions: catalog)
        XCTAssertEqual(preview.running[fixture.session.id]?.preview?.text, "visible")
        try fixture.writer.close()
        XCTAssertEqual(activity.stoppedWriterIDs(), [id])
        let paused = activity.snapshot(changes: .init(writers: [id]), loadSessions: catalog)
        XCTAssertEqual(paused.stoppedWriters[fixture.session.id]?.id, "first")
        XCTAssertTrue(activity.stoppedWriterIDs().isEmpty)
        XCTAssertEqual(loads, 1)

        let lock = fixture.home.appendingPathComponent("thread-writer-locks/\(sessionID).lock")
        let reopened = try FileHandle(forWritingTo: lock)
        defer { try? reopened.close() }
        XCTAssertEqual(flock(reopened.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(activity.snapshot(changes: .init(writers: [id]), loadSessions: catalog).running.isEmpty)
        try append(event("task_started", id: "next"), to: fixture.transcript)
        let next = activity.snapshot(changes: .init(transcripts: [fixture.transcript.path]), loadSessions: catalog)
        XCTAssertEqual(next.running[fixture.session.id]?.turn.id, "next")
        XCTAssertEqual(loads, 1)
    }

    func testDelayedCatalogRowSurvivesUnrelatedWALChangesAndFiltersSubagents() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let id = try XCTUnwrap(UUID(uuidString: sessionID))
        let excluded = UUID()
        var activity = CodexRolloutActivity(home: fixture.home)
        try append(event("task_started", id: "pending"), to: fixture.transcript)
        var loads = 0
        func catalog() -> [AgentSessionDescriptor] { loads += 1; return [fixture.session] }
        let first = activity.snapshot(changes: .init(writers: [id, excluded]),
                                      eligibility: { _ in [excluded: false] }, loadSessions: catalog)
        XCTAssertTrue(first.running.isEmpty)
        for _ in 0..<3 {
            _ = activity.snapshot(changes: .init(writers: [excluded], database: true), eligibility: { ids in
                XCTAssertEqual(ids, [id])
                return [:]
            }, loadSessions: catalog)
        }
        XCTAssertEqual(loads, 0)
        let arrived = activity.snapshot(changes: .init(database: true),
                                        eligibility: { _ in [id: true] }, loadSessions: catalog)
        XCTAssertEqual(arrived.running[fixture.session.id]?.turn.id, "pending")
        XCTAssertEqual(loads, 1)
    }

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

    /// Displays only visible messages from the current turn, even before its completion event.
    @MainActor
    func testNewLocalTurnClearsOldPreviewAndRefreshesVisibleProgress() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        var completions: [String] = []
        inbox.onCompletion = { completions.append($0.preview) }

        try append(event("task_started", id: "old"), to: fixture.transcript)
        try append(event("task_complete", id: "old", preview: "Previous reply"), to: fixture.transcript)
        let old = activity.snapshot(loadSessions: { [fixture.session] })
        sources.receiveRollouts(old).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.preview, "Previous reply")

        try append(event("task_started", id: "new"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.preview, "")
        let currentTime = inbox.items.first?.updatedAt

        try append(message("Initial progress"), to: fixture.transcript)
        try append(message("Hidden reasoning", phase: "analysis"), to: fixture.transcript)
        try append(message("Private user text", role: "user"), to: fixture.transcript)
        let progress = activity.snapshot(loadSessions: { [fixture.session] })
        sources.receiveRollouts(progress).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.preview, "Initial progress")
        XCTAssertEqual(inbox.items.first?.updatedAt, currentTime)
        XCTAssertTrue(sources.receiveRollouts(progress).isEmpty)

        let final = try message("Current reply", phase: "final_answer")
        try append(String(final.dropLast()), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.preview, "Initial progress")
        try append("\n", to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.preview, "Current reply")

        try append(event("task_complete", id: "new"), to: fixture.transcript)
        sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(completions, ["Previous reply", "Current reply"])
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

    func testStaleOrUnlockedRolloutsDoNotCreateRunningRows() throws {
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
    }

    @MainActor
    func testPausedWriterWithoutTerminalEventLeavesInboxAndCanResume() throws {
        for removeLock in [false, true] {
            let fixture = try makeFixture(originator: "codex_exec")
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            var activity = CodexRolloutActivity(home: fixture.home)
            var sources = CodexInboxActivity()
            let inbox = immediateInbox()
            inbox.onCompletion = { _ in XCTFail("A pause is not a completion") }
            let lock = fixture.home.appendingPathComponent("thread-writer-locks/\(sessionID).lock")
            func poll() -> [AgentInboxUpdate] {
                sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] }))
            }

            try append(event("task_started", id: "paused"), to: fixture.transcript)
            poll().forEach(inbox.apply)
            XCTAssertEqual(inbox.items.first?.status, .running)
            try fixture.writer.close()
            if removeLock { try FileManager.default.removeItem(at: lock) }
            let stopped = poll()
            XCTAssertEqual(stopped.map(\.status), [.interrupted])
            stopped.forEach(inbox.apply)
            XCTAssertTrue(inbox.items.isEmpty)
            XCTAssertTrue(poll().isEmpty)

            if removeLock { try Data().write(to: lock) }
            let resumed = try FileHandle(forWritingTo: lock)
            defer { try? resumed.close() }
            XCTAssertEqual(flock(resumed.fileDescriptor, LOCK_EX | LOCK_NB), 0)
            try append(event("task_started", id: "resumed"), to: fixture.transcript)
            poll().forEach(inbox.apply)
            XCTAssertEqual(inbox.items.first?.status, .running)
            XCTAssertEqual(inbox.items.first?.previewTurn?.id, "resumed")
        }
    }

    func testMissingRegistryOrUnreadableTranscriptDoesNotProveAPause() throws {
        for path in ["thread-writer-locks", "sessions"] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            var activity = CodexRolloutActivity(home: fixture.home)
            var sources = CodexInboxActivity()
            try append(event("task_started", id: "active"), to: fixture.transcript)
            let started = sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] }))
            XCTAssertEqual(started.map(\.status), [.running])
            try fixture.writer.close()
            try FileManager.default.removeItem(at: fixture.home.appendingPathComponent(path))
            let lost = sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] }))
            XCTAssertEqual(lost.map(\.status), [.unknown])
        }
    }

    func testStoppedWriterDefersToNativeOwnerAndKeepsPendingRequests() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let session = fixture.session
        let turn = CodexInboxTurn(id: "active", startedAt: Date())
        let running = CodexRolloutActivity.Running(session: session, turn: turn, preview: nil)
        let stopped = CodexRolloutActivity.Snapshot(stoppedWriters: [session.id: turn])
        let request = AgentInboxRequest(id: "review", kind: .approval, text: "Approval")
        var sources = CodexInboxActivity()
        _ = sources.receiveNative(.init(session: session, status: .waiting, pendingRequests: [request], codexTurn: turn))
        _ = sources.receiveRollouts(.init(running: [session.id: running]))
        XCTAssertTrue(sources.receiveRollouts(stopped).isEmpty)
        _ = sources.receiveRollouts(.init(running: [session.id: running]))
        _ = sources.receiveNative(.init(session: session, status: .unknown))
        let interrupted = try XCTUnwrap(sources.receiveRollouts(stopped).first)
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertNil(interrupted.pendingRequests, "Keep independent requests until their owner resolves them")
    }

    func testLiveCodexRolloutsDoNotDependOnClientOriginator() throws {
        for originator in ["orca_desktop", "codex_cli_rs", "another_codex_client"] {
            let fixture = try makeFixture(originator: originator)
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            let turnID = "active-" + originator
            var activity = CodexRolloutActivity(home: fixture.home)
            try append(event("task_started", id: turnID), to: fixture.transcript)

            let snapshot = activity.snapshot(loadSessions: { [fixture.session] })
            XCTAssertEqual(snapshot.running[fixture.session.id]?.turn.id, turnID, originator)

            try append(event("task_complete", id: turnID), to: fixture.transcript)
            let finished = activity.snapshot(loadSessions: { [fixture.session] })
            XCTAssertTrue(finished.running.isEmpty, originator)
            XCTAssertEqual(finished.terminalUpdates.count, 1, originator)
        }
    }

    @MainActor
    func testAgentExecDoesNotPublishRequestsOrTerminalAlertsAndAllowsTakeover() throws {
        let fixture = try makeFixture(originator: "codex_exec")
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home, isAgentExec: { _ in true })
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        func poll() {
            let snapshot = activity.snapshot { [fixture.session] }
            inbox.discardDelegatedCodexTurns(snapshot.delegated)
            sources.receiveRollouts(snapshot).forEach(inbox.apply)
        }

        try append(event("task_started", id: "external", trigger: "exec"), to: fixture.transcript)
        try append(message("Background progress"), to: fixture.transcript)
        poll()
        XCTAssertTrue(inbox.items.isEmpty)
        let request = #"{"type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","call_id":"card","arguments":"{\"questions\":[{\"title\":\"Input?\"}]}"}}"#
        let receipt = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"card","output":"{\"accepted\":true}"}}"#
        try append(request + "\n" + receipt + "\n", to: fixture.transcript)
        poll()
        XCTAssertTrue(inbox.items.isEmpty)
        try append(event("task_complete", id: "external", preview: "Done"), to: fixture.transcript)
        try fixture.writer.close()
        poll()
        XCTAssertTrue(inbox.items.isEmpty)

        let lock = fixture.home.appendingPathComponent("thread-writer-locks/\(sessionID).lock")
        let resumed = try FileHandle(forWritingTo: lock)
        defer { try? resumed.close() }
        XCTAssertEqual(flock(resumed.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        try append(event("task_started", id: "mine", trigger: "composer"), to: fixture.transcript)
        try append(message("My progress"), to: fixture.transcript)
        poll()
        XCTAssertEqual(inbox.items.first?.preview, "My progress")
        XCTAssertEqual(inbox.items.first?.pendingRequests, [])
        try append(event("task_complete", id: "mine"), to: fixture.transcript)
        poll()
        XCTAssertEqual(inbox.items.first?.unreadCodexCompletionTurnID, "mine")
    }

    func testExecWithoutConfirmedAgentAndNonExecOriginsRemainVisible() throws {
        for trigger in ["exec", "composer", "remote_android", "other", nil] {
            let fixture = try makeFixture(originator: "codex_exec")
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            var activity = CodexRolloutActivity(home: fixture.home, isAgentExec: { _ in
                XCTAssertEqual(trigger, "exec")
                return false
            })
            try append(event("task_started", id: "mine", trigger: trigger), to: fixture.transcript)
            let snapshot = activity.snapshot { [fixture.session] }
            XCTAssertEqual(snapshot.running[fixture.session.id]?.turn.id, "mine")
            XCTAssertTrue(snapshot.delegated.isEmpty)
            try append(event("task_complete", id: "mine"), to: fixture.transcript)
            XCTAssertEqual(activity.snapshot { [fixture.session] }.terminalUpdates.first?.completionID, "mine")
        }
    }

    @MainActor
    func testDelegationMatchesOnlyTheExactTurnInBothSources() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let external = CodexInboxTurn(id: "external", startedAt: Date())
        let manual = CodexInboxTurn(id: "manual", startedAt: Date().addingTimeInterval(1))
        let pending = AgentInboxRequest(id: "card", kind: .input, text: "Input?")
        let early = AgentInboxUpdate(session: fixture.session, status: .waiting, pendingRequests: [pending], codexTurn: external)
        let takeover = AgentInboxUpdate(session: fixture.session, status: .running, codexTurn: manual)
        let hidden = [fixture.session.id: external]
        let inbox = immediateInbox()
        var sources = CodexInboxActivity()
        inbox.apply(sources.receiveNative(early))
        inbox.discardDelegatedCodexTurns(hidden)
        XCTAssertTrue(sources.receiveRollouts(.init(delegated: hidden)).isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertTrue(sources.isDelegated(early))
        XCTAssertFalse(sources.isDelegated(takeover))
        XCTAssertFalse(sources.isDelegated(.init(session: fixture.session, status: .waiting)))
        inbox.apply(sources.receiveNative(takeover))
        inbox.discardDelegatedCodexTurns(hidden)
        XCTAssertEqual(inbox.items.first?.previewTurn, manual)
        XCTAssertEqual(inbox.items.first?.pendingRequests, [])
    }

    func testVerifiedAgentExecutorVersusTerminalOrUnverifiableParent() {
        let config = AgentNotificationConfiguration()
        let engine = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        func classify(_ paths: [String], signed: Bool = true) -> Bool {
            let writer = AgentIndexProcessIdentity(pid: 100, startMilliseconds: 100, executable: "/bin/codex")
            return CodexExecLauncher.hasAgentParent(writer, configuration: config, parent: { process in
                let index = 100 - Int(process.pid)
                guard paths.indices.contains(index) else { return nil }
                return .init(pid: process.pid - 1, startMilliseconds: 50, executable: paths[index])
            }, signedBy: { _, _ in signed })
        }
        XCTAssertTrue(classify([engine]))
        XCTAssertTrue(classify(["/bin/sh", engine]))
        XCTAssertTrue(classify(["/bin/zsh", "/opt/bin/codex-code-mode-host"]))
        XCTAssertTrue(classify(["/opt/bin/claude"]))
        XCTAssertFalse(classify([engine], signed: false))
        XCTAssertFalse(classify(["/bin/zsh", "/usr/bin/login", "/Applications/Terminal.app/Contents/MacOS/Terminal"]))
        XCTAssertFalse(classify(["/bin/sh", "/bin/node", engine]))
        XCTAssertFalse(classify(["/tmp/language_server"]))
        XCTAssertFalse(classify(["/Applications/Antigravity.app/Contents/MacOS/Antigravity"]))
        XCTAssertFalse(classify([]))
    }

    func testRolloutMustMatchTheCatalogSessionID() throws {
        let fixture = try makeFixture(originator: "orca_desktop")
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"22222222-2222-4222-8222-222222222222\"}}\n"
        try Data(header.utf8).write(to: fixture.transcript)
        try append(event("task_started", id: "unrelated"), to: fixture.transcript)
        var activity = CodexRolloutActivity(home: fixture.home)
        XCTAssertTrue(activity.snapshot(loadSessions: { [fixture.session] }).running.isEmpty)
    }

    @MainActor
    func testNativeOwnershipAndRequestsSurviveRolloutFallback() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let session = fixture.session
        let active = CodexRolloutActivity.Running(session: session, turn: .init(id: "current", startedAt: Date()), preview: nil)
        let running = CodexRolloutActivity.Snapshot(running: [session.id: active])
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

    /// Keeps local progress in the same verified native waiting row across repeat snapshots.
    @MainActor
    func testLocalPreviewRefreshPreservesNativeRequestsAndNewerNativeText() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let session = fixture.session
        let turn = CodexInboxTurn(id: "current", startedAt: Date())
        let request = AgentInboxRequest(id: "approval", kind: .approval, text: "Native approval")
        let inbox = AgentInboxStore()
        var sources = CodexInboxActivity()
        inbox.apply(sources.receiveNative(.init(session: session, status: .waiting,
            pendingRequests: [request], preview: "Native first message", codexTurn: turn)))
        let pendingSince = inbox.items.first?.updatedAt

        let active = CodexRolloutActivity.Running(session: session, turn: turn,
            preview: .init(text: "New local progress", observedAt: Date()))
        let snapshot = CodexRolloutActivity.Snapshot(running: [session.id: active])
        sources.receiveRollouts(snapshot).forEach(inbox.apply)
        inbox.apply(sources.receiveNative(.init(session: session, status: .waiting,
            pendingRequests: [request], preview: "Native first message", codexTurn: turn)))
        XCTAssertEqual(inbox.items.first?.preview, "New local progress")
        XCTAssertEqual(inbox.items.first?.updatedAt, pendingSince)
        XCTAssertEqual(inbox.items.first?.pendingRequests, [request])

        inbox.apply(sources.receiveNative(.init(session: session, status: .waiting,
            pendingRequests: [request], preview: "New native message", codexTurn: turn)))
        for _ in 0..<2 { inbox.apply(sources.receiveNative(.init(session: session, status: .unknown))) }
        XCTAssertEqual(inbox.items.first?.preview, "New native message")
        XCTAssertEqual(inbox.items.first?.pendingRequests, [request])
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 1)
    }

    /// A delayed observer of an earlier turn cannot restore its preview or dismiss the current result.
    @MainActor
    func testOlderNativeSnapshotCannotOverwriteNewerRollout() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let session = fixture.session
        let old = CodexInboxTurn(id: "old", startedAt: Date().addingTimeInterval(-60))
        let current = CodexInboxTurn(id: "new", startedAt: Date())
        let inbox = immediateInbox()
        var sources = CodexInboxActivity()
        inbox.apply(sources.receiveNative(.init(session: session, status: .completed,
            preview: "Old text", completionID: old.id, codexTurn: old)))

        let active = CodexRolloutActivity.Running(session: session, turn: current, preview: nil)
        sources.receiveRollouts(.init(running: [session.id: active])).forEach(inbox.apply)
        inbox.apply(sources.receiveNative(.init(session: session, status: .completed,
            preview: "Old text", nativeHasUnreadTurn: false, codexTurn: old)))
        XCTAssertEqual(inbox.items.first?.status, .running)
        XCTAssertEqual(inbox.items.first?.preview, "")

        let result = AgentInboxUpdate(session: session, status: .completed,
            preview: "Current result", completionID: current.id, codexTurn: current)
        sources.receiveRollouts(.init(settled: [session.id], terminalUpdates: [result])).forEach(inbox.apply)
        inbox.apply(sources.receiveNative(.init(session: session, status: .completed,
            preview: "Old text", nativeHasUnreadTurn: false, codexTurn: old)))
        XCTAssertEqual(inbox.items.first?.status, .completed)
        XCTAssertEqual(inbox.items.first?.preview, "Current result")
        XCTAssertEqual(inbox.items.first?.isUnread, true)
    }

    /// Replays a delivered asynchronous question, duplicate native state, partial answers and completion.
    @MainActor
    func testAsyncToolCardTracksEachAnswerWhileCodexContinuesWorking() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        var activity = CodexRolloutActivity(home: fixture.home)
        var sources = CodexInboxActivity()
        let inbox = immediateInbox()
        func poll() {
            sources.receiveRollouts(activity.snapshot(loadSessions: { [fixture.session] })).forEach(inbox.apply)
        }
        func response(_ payload: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload])
            try append(String(decoding: data, as: UTF8.self) + "\n", to: fixture.transcript)
        }
        func ask(_ call: String) throws {
            try response(["type": "function_call", "name": "request_user_input_async", "id": "protocol-item",
                          "call_id": call, "arguments": #"{"questions":[{"title":"First?"},{"title":"Second?"}]}"#])
        }
        func receipt(_ call: String, _ accepted: Bool) throws {
            try response(["type": "function_call_output", "call_id": call, "output": #"{"accepted":\#(accepted)}"#])
        }
        try append(event("task_started", id: "current"), to: fixture.transcript)
        poll()
        try ask("rejected")
        try receipt("rejected", false)
        try ask("call_card")
        poll()
        XCTAssertEqual(inbox.items.first?.pendingRequests.count, 0)
        try receipt("call_card", true)
        try append(message("Progress after asking."), to: fixture.transcript)
        poll()
        let first = AgentInboxRequest(id: "async:call_card:0", kind: .input, text: "First?")
        let second = AgentInboxRequest(id: "async:call_card:1", kind: .input, text: "Second?")
        let approval = AgentInboxRequest(id: "approval", kind: .approval, text: "Approval")
        XCTAssertEqual(inbox.items.first?.pendingRequests, [first, second])
        let turn = try XCTUnwrap(inbox.items.first?.previewTurn)
        inbox.apply(sources.receiveNative(.init(session: fixture.session, status: .running,
            pendingRequests: [approval, first], codexTurn: turn)))
        XCTAssertEqual(inbox.items.first?.pendingRequests, [approval, first, second])
        let answer = #"<send_user_message_question_reply>[{"questionItemId":"[\"request_user_input_async\",\"call_card\",0]","question":"First?","answer":"Yes"}]</send_user_message_question_reply>"#
        try response(["type": "message", "role": "user", "content": [["type": "input_text", "text": answer]]])
        poll()
        XCTAssertEqual(inbox.items.first?.pendingRequests, [approval, second])
        inbox.apply(sources.receiveNative(.init(session: fixture.session, status: .running,
            pendingRequests: [approval, first], codexTurn: turn)))
        XCTAssertEqual(inbox.items.first?.pendingRequests, [approval, second])
        try append(event("task_complete", id: "current"), to: fixture.transcript)
        poll()
        XCTAssertEqual(inbox.items.first?.pendingRequests, [approval])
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
                       preview: String? = nil, failed: Bool = false, trigger: String? = nil) throws -> String {
        var payload: [String: Any] = ["type": type, "turn_id": id]
        payload[type == "task_started" ? "started_at" : "completed_at"] = time
        if let trigger { payload["turn_attribution"] = ["turn_id": id, "turn_trigger": trigger] }
        if let preview { payload["last_agent_message"] = preview }
        if failed { payload["error"] = ["message": "Synthetic error"] }
        let data = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": payload])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Builds the Desktop's recorded response item without any real conversation data.
    private func message(_ text: String, phase: String = "commentary", role: String = "assistant") throws -> String {
        let payload: [String: Any] = ["type": "message", "role": role, "phase": phase,
                                      "content": [["type": "output_text", "text": text]]]
        let data = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private func append(_ line: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }
}
