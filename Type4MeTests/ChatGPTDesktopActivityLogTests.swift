import Foundation
import XCTest
@testable import Type4Me

final class ChatGPTDesktopActivityLogTests: XCTestCase {
    private let firstID = "f138736e-a819-4834-baae-d7684135e284"
    private let secondID = "4c267936-14e7-4f7f-9a1c-6aa2d3dd5024"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let statusEvent = "chatgpt_conversation_refetch_completed"

    func testLocalWorkWaitsForBindingAndIgnoresOrdinaryBrowserRoutes() throws {
        try withFixture { root, day in
            let file = day.appendingPathComponent(fileName())
            let local = "local-chatgpt:" + firstID
            func route(_ phase: String, _ id: String, _ offset: Double) -> String {
                let stamp = now.addingTimeInterval(offset).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                return "\(stamp) info [browser-session-registry] IAB_LIFECYCLE \(phase) session route conversationId=\(id) ownerWebContentsId=1 windowId=1"
            }
            let prepared = route("prepared local Work", local, -3)
            try write([
                route("captured", "local-chatgpt:" + secondID, -4),
                route("captured", secondID, -4),
                route("prepared local Work", "local-chatgpt:" + secondID, -401),
                route("prepared local Work", "local-chatgpt:" + secondID, -4)
                    .replacingOccurrences(of: "windowId=1", with: "windowId=bad"),
                prepared.replacingOccurrences(of: "[browser-session-registry]", with: "[tool-output]"),
                prepared
            ], to: file)
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            XCTAssertEqual(reader.pendingWorkIDs, [local])
            XCTAssertTrue(reader.resolveWork(.init(owner: "one", bindings: [:])).isEmpty)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            let renderer = ChatGPTDesktopActivityCatalog.Renderer(owner: "one", bindings: [local: secondID])
            let first = reader.resolveWork(renderer)
            XCTAssertEqual(first, [.init(conversationID: secondID, timestamp: now.addingTimeInterval(-3),
                                         activity: .running, work: .binding(owner: "one"))])
            XCTAssertTrue(reader.resolveWork(renderer).isEmpty)
            try append(route("canceled local Work", local, -1) + "\n" + route("prepared local Work", local, 0) + "\n", to: file)
            _ = try reader.poll(now: now)
            XCTAssertEqual(reader.resolveWork(renderer).map(\.activity), [.idle, .running])
            XCTAssertTrue(reader.pendingWorkIDs.isEmpty)
        }
    }

    func testFollowUpWorkUsesItsOwnConversationIDWithoutATemporaryBinding() throws {
        try withFixture { root, day in
            let file = day.appendingPathComponent(fileName())
            let other = day.appendingPathComponent(fileName().replacingOccurrences(of: "-t0-", with: "-t1-"))
            func route(_ phase: String, _ id: String, _ offset: Double) -> String {
                let stamp = now.addingTimeInterval(offset).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                return "\(stamp) info [browser-session-registry] IAB_LIFECYCLE \(phase) local Work session route conversationId=\(id) ownerWebContentsId=1 windowId=1"
            }
            let first = route("prepared", firstID.uppercased(), -2)
            try write([route("prepared", secondID, -3)], to: other)
            try write([
                route("prepared", "other:" + secondID, -4),
                route("prepared", secondID + "x", -3),
                route("prepared", secondID, -3).replacingOccurrences(of: "windowId=1", with: "windowId=0"),
                route("prepared", secondID, -3).replacingOccurrences(of: "ownerWebContentsId=1", with: "ownerWebContentsId=0"),
                route("prepared", secondID, -3).replacingOccurrences(of: "[browser-session-registry]", with: "[tool-output]"),
                first, route("canceled", firstID, -1), route("prepared", firstID, 0)
            ], to: file)
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            XCTAssertTrue(reader.pendingWorkIDs.isEmpty)
            let renderer = ChatGPTDesktopActivityCatalog.Renderer(owner: "one", bindings: [firstID: secondID])
            let events = reader.resolveWork(renderer)
            XCTAssertEqual(events.map(\.activity), [.running, .idle, .running])
            XCTAssertTrue(events.allSatisfy { $0.conversationID == firstID && $0.work == .catalog })
            XCTAssertTrue(reader.resolveWork(renderer).isEmpty)
            try append(first + "\n", to: file)
            _ = try reader.poll(now: now)
            XCTAssertTrue(reader.resolveWork(.init(owner: "signed-out", bindings: [:])).isEmpty)
            XCTAssertTrue(reader.resolveWork(renderer).isEmpty)
        }
    }

    func testExpiredAndDiscardedRoutesCannotStartALaterTurn() throws {
        try withFixture { root, day in
            let file = day.appendingPathComponent(fileName())
            let stamp = now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let record = "\(stamp) info [browser-session-registry] IAB_LIFECYCLE prepared local Work session route conversationId=local-chatgpt:\(firstID) ownerWebContentsId=1 windowId=1"
            try write([record], to: file)
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            _ = try reader.poll(now: now)
            XCTAssertEqual(reader.pendingWorkIDs.count, 1)
            reader.discardWorkRoutes()
            XCTAssertTrue(reader.pendingWorkIDs.isEmpty)
            try append(record + "\n", to: file)
            _ = try reader.poll(now: now)
            XCTAssertEqual(reader.pendingWorkIDs.count, 1)
            _ = try reader.poll(now: now.addingTimeInterval(301))
            XCTAssertTrue(reader.pendingWorkIDs.isEmpty)
        }
    }

    /// Exercises a locally executed Work conversation whose catalog has no numeric async status.
    func testTPPAndStreamingUseTheRendererStatusAndExplicitConversationID() throws {
        try withFixture { root, day in
            let a = day.appendingPathComponent(fileName())
            let b = day.appendingPathComponent(fileName(rotation: 1))
            try write([
                line(-2, statusEvent, "conversationId=\(firstID.uppercased()) asyncStatus=null currentNodeApplied=true statusBefore=idle statusAfter=active-tpp-turn"),
                line(0, statusEvent, "conversationId=\(firstID) currentNodeApplied=true statusBefore=streaming statusAfter=idle")
            ], to: a)
            try write([line(-1, statusEvent, "conversationId=\(secondID) currentNodeApplied=true statusAfter=active-async-turn")], to: b)
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            let values = try reader.poll(now: now)
            XCTAssertEqual(values.map(\.conversationID), [firstID, secondID, firstID])
            XCTAssertEqual(values.map(\.activity), [.running, .running, .idle])
            XCTAssertEqual(values.map(\.timestamp), [-2.0, -1.0, 0.0].map { now.addingTimeInterval($0) })
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
        }
    }

    /// Accepts positive async statuses and skips labels describing transport, reads and unrelated messages.
    func testNumericStatesAndStrictEventEnvelopes() throws {
        try withFixture { root, day in
            let file = day.appendingPathComponent(fileName())
            let asyncEvent = "chatgpt_conversation_async_status_updated"
            var records = [1, 2, 3, 4, 5, 6, 7, 8].enumerated().map { index, value in
                line(Double(index - 10), asyncEvent, "conversationId=\(firstID) asyncStatus=\(value)")
            }
            records.append(contentsOf: [
                line(0, "chatgpt_pubsub_conversation_update_received", "conversationId=\(secondID) statusAfter=streaming"),
                line(0, "chatgpt_conversation_refetch_started", "conversationId=\(secondID) statusBefore=idle"),
                line(0, "unrelated", "\(statusEvent) conversationId=\(secondID) statusAfter=streaming"),
                line(0, statusEvent, "conversationId=bad-id statusAfter=streaming"),
                line(0, statusEvent, "conversationId=\(secondID) conversationId=\(firstID) statusAfter=streaming"),
                line(0, statusEvent, "conversationId=\(secondID) statusAfter=novel"),
                line(0, statusEvent, "conversationId=\(secondID) currentNodeApplied=false statusAfter=idle"),
                line(0, statusEvent, "conversationId=\(firstID) statusAfter=error"),
                line(0, statusEvent, "conversationId=\(secondID) statusAfter=streaming").replacingOccurrences(of: "[electron-message-handler]", with: "[tool-output]")
            ])
            try write(records, to: file)
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            let values = try reader.poll(now: now)
            XCTAssertEqual(values.map(\.activity), [.running, .running, .running, .running, .running, .failed])
            XCTAssertTrue(values.allSatisfy { $0.conversationID == firstID })
        }
    }

    /// Incremental polling leaves uncommitted and oversized lines out, including across rotation.
    func testPartialLinesRotationAndBoundedBootstrap() throws {
        try withFixture { root, day in
            let file = day.appendingPathComponent(fileName())
            var configuration = ChatGPTDesktopActivityLog.Configuration()
            configuration.maximumLineBytes = 300
            configuration.maximumBytesPerFile = 700
            configuration.maximumBytesPerPoll = 1_400
            configuration.maximumObservationAge = 30
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now, configuration: configuration)
            let stale = line(-80, statusEvent, "conversationId=\(firstID) statusAfter=streaming")
            let started = line(0, statusEvent, "conversationId=\(secondID) statusAfter=active-tpp-turn")
            try (String(repeating: "a", count: 800) + "\n" + stale + "\n" + started).write(to: file, atomically: false, encoding: .utf8)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            try append("\n", to: file)
            XCTAssertEqual(try reader.poll(now: now).map(\.conversationID), [secondID])
            let oversized = line(0, statusEvent, "conversationId=\(firstID) statusAfter=streaming fillers=") + String(repeating: "b", count: 520)
            try append(oversized, to: file)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            try append("\n", to: file)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            try FileManager.default.moveItem(at: file, to: day.appendingPathComponent("archived.txt"))
            try write([line(1, statusEvent, "conversationId=\(secondID) statusBefore=active-tpp-turn statusAfter=idle currentNodeApplied=true")], to: file)
            XCTAssertEqual(try reader.poll(now: now.addingTimeInterval(1)).map(\.activity), [.idle])
        }
    }

    /// Context switches, symlinks and partial log lookalikes cannot invent an active conversation.
    func testDirectSymlinksAndUnrelatedFileNamesAreIgnored() throws {
        try withFixture { root, day in
            let other = root.appendingPathComponent("ordinary.log")
            try write([line(0, statusEvent, "conversationId=\(firstID) statusAfter=streaming")], to: other)
            try FileManager.default.createSymbolicLink(at: day.appendingPathComponent(fileName()), withDestinationURL: other)
            try FileManager.default.copyItem(at: other, to: day.appendingPathComponent("notes.log"))
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: now)
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
            try FileManager.default.removeItem(at: day)
            try FileManager.default.createSymbolicLink(at: day, withDestinationURL: root)
            try FileManager.default.copyItem(at: other, to: root.appendingPathComponent(fileName()))
            XCTAssertTrue(try reader.poll(now: now).isEmpty)
        }
    }

    /// Anchors scope to the full PID of the live main process, including when another launch reused it.
    func testLogNamesMustBelongToThisMainProcessAndLaunch() throws {
        try withFixture { root, day in
            let boot = Calendar(identifier: .iso8601).startOfDay(for: now)
            let current = fileName(pid: 781, hour: "120000")
            let reused = fileName(pid: 781, launchID: secondID, hour: "010000")
            let helper = fileName(pid: 1781, launchID: secondID, hour: "170001")
            let timestamp = String(now.ISO8601Format().prefix(10)) + "T10:00:00Z"
            let start = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
            let moment = start.addingTimeInterval(3 * 60 * 60)
            XCTAssertLessThan(boot, moment)
            for (name, id) in [(current, firstID), (reused, secondID), (helper, secondID)] {
                let stamp = moment.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                try write(["\(stamp) info [electron-message-handler] \(statusEvent) conversationId=\(id) statusAfter=streaming"], to: day.appendingPathComponent(name))
            }
            var reader = ChatGPTDesktopActivityLog(logRoot: root, monitoringStartedAt: moment, desktopPID: 781,
                                                   desktopLaunchDate: start)
            XCTAssertEqual(try reader.poll(now: moment).map(\.conversationID), [firstID])
            XCTAssertEqual(reader.launchID, firstID)
        }
    }

    /// Reproduces the desktop's launch UUID, PID, thread, instance, UTC start time and rollover index.
    private func fileName(pid: Int = 381, launchID: String? = nil, hour: String = "000001", rotation: Int = 0) -> String {
        "codex-desktop-\(launchID ?? firstID)-\(pid)-t0-i1-\(hour)-\(rotation).log"
    }

    /// Creates the same UTC directory structure as the desktop logger, in an isolated temporary folder.
    private func withFixture(_ fn: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let date = String(now.ISO8601Format().prefix(10)).replacingOccurrences(of: "-", with: "/")
        let day = root.appendingPathComponent(date)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try fn(root, day)
    }

    /// Renders a content-free desktop log fixture with native timestamp and subsystem framing.
    private func line(_ delta: TimeInterval, _ name: String, _ fields: String) -> String {
        let timestamp = now.addingTimeInterval(delta).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return "\(timestamp) info [electron-message-handler] \(name) \(fields)"
    }

    private func write(_ lines: [String], to url: URL) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
    }

    private func append(_ string: String, to url: URL) throws {
        let f = try FileHandle(forWritingTo: url)
        defer { try? f.close() }
        try f.seekToEnd()
        try f.write(contentsOf: Data(string.utf8))
    }
}
