import Foundation
import XCTest
@testable import Type4Me

final class CodexSidebarReadReceiptTests: XCTestCase {
    private let first = UUID().uuidString.lowercased()
    private let second = UUID().uuidString.lowercased()

    private func snapshot(_ ids: [String], account: String = "account", host: String = "local:mac",
                          inode: UInt64 = 1, version: Int = 1) throws -> CodexSidebarReadReceipts.Snapshot? {
        let json = try JSONSerialization.data(withJSONObject: [
            "version": version, "unreadByIdentity": [account: [host: ids]]
        ])
        return .init(data: json, device: 1, inode: inode)
    }

    func testRequiresRemovalOfTheSameUnreadCompletionFromTheSameList() throws {
        var tracker = CodexSidebarReadReceipts()
        let both = [first: "turn-a", second: "turn-b"]
        let empty = try snapshot([])
        XCTAssertTrue(tracker.consume(empty, pending: both).isEmpty)
        XCTAssertTrue(tracker.consume(try snapshot([first, second]), pending: both).isEmpty)
        XCTAssertEqual(tracker.consume(try snapshot([second]), pending: both), [first: "turn-a"])
        XCTAssertTrue(tracker.consume(try snapshot([second]), pending: both).isEmpty)
        XCTAssertTrue(tracker.consume(empty, pending: [second: "next-turn"]).isEmpty)
        XCTAssertTrue(tracker.consume(try snapshot([first]), pending: both).isEmpty)
        tracker.retain([second: "turn-b"])
        XCTAssertTrue(tracker.consume(empty, pending: both).isEmpty)
    }

    func testLogoutHostChangeReplacementOrMissingDataDoNotAcknowledge() throws {
        var tracker = CodexSidebarReadReceipts()
        let pending = [first: "turn"]
        let positive = try snapshot([first])
        let missing = try snapshot([])
        for invalid in [try snapshot([], account: "another"), try snapshot([], host: "local:other"),
                        try snapshot([], host: "durable:remote"), try snapshot([], inode: 2),
                        try snapshot([], version: 2), try snapshot(["broken"]), nil] {
            XCTAssertTrue(tracker.consume(positive, pending: pending).isEmpty)
            XCTAssertTrue(tracker.consume(invalid, pending: pending).isEmpty)
            XCTAssertTrue(tracker.consume(missing, pending: pending).isEmpty)
        }
    }

    /// A sidebar click can change only the desktop settings journal. No owner,
    /// state_N receipt, running turn or transcript write is needed.
    @MainActor
    func testSidebarOnlyReadEventDismissesOneResultWithoutActivityPolling() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        // Supply a valid, empty catalog so metadata recovery cannot wake the activity reader.
        try Data().write(to: root.appendingPathComponent("session_index.jsonl"))
        func write(_ ids: [String], create: Bool = false) throws {
            let json = try JSONSerialization.data(withJSONObject: [
                "version": 1, "unreadByIdentity": ["account": ["local:mac": ids]]
            ])
            let hex = json.map { String(format: "%02x", $0) }.joined()
            let sql = (create ? "CREATE TABLE settings(scope TEXT, key TEXT, value TEXT, PRIMARY KEY(scope,key));" : "")
                + "REPLACE INTO settings VALUES('global','electron-thread-read-state-v1',CAST(X'\(hex)' AS TEXT));"
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            child.arguments = [root.appendingPathComponent(".codex-global-state.sqlite").path, sql]
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
        }
        try write([first, second], create: true)
        let store = AgentInboxStore()
        for id in [first, second] {
            let session = AgentSessionDescriptor(sessionID: id, application: .codex, title: "Example", workspacePath: nil,
                                                 updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
            store.apply(.init(session: session, status: .completed, completionID: "turn-\(id)"))
        }
        let ready = expectation(description: "Initial sidebar membership observed")
        let read = expectation(description: "One exact completion acknowledged")
        var snapshots = 0
        let monitor = Task {
            await CodexRolloutActivity(home: root).run(isAllowed: { true }, pendingReads: {
                store.unreadCodexCompletionTurns
            }) { _ in
                snapshots += 1
                if snapshots == 1 { ready.fulfill() }
                return store.unreadCodexCompletionTurns
            } acknowledgeReads: { receipts in
                store.acknowledgeCodexReadReceipts(receipts)
                read.fulfill()
            }
        }
        defer { monitor.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        try await Task.sleep(for: .milliseconds(350))
        try write([second])
        await fulfillment(of: [read], timeout: 3)
        monitor.cancel()
        await monitor.value
        XCTAssertEqual(store.unreadCodexCompletionTurns, [second: "turn-\(second)"])
        XCTAssertEqual(snapshots, 1)
    }
}
