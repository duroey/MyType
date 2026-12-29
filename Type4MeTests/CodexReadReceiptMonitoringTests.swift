import Foundation
import os
import SQLite3
import XCTest
@testable import Type4Me

@MainActor
final class CodexReadReceiptMonitoringTests: XCTestCase {
    /// A completed row is reconciled after another reader acknowledges it, even with no active writer or desktop owner.
    func testWALCommitAcknowledgesCompletionWithoutPollingForActivity() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let thread = UUID().uuidString.lowercased()
        let turn = UUID().uuidString.lowercased()
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &connection), SQLITE_OK)
        let writer = try XCTUnwrap(connection)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE thread_read_receipts(thread_id TEXT PRIMARY KEY, first_unread_turn TEXT,
                                              revision TEXT NOT NULL, last_published_turn TEXT);
            INSERT INTO thread_read_receipts VALUES ('\(thread)', '\(turn)', 'before', '\(turn)');
            """, nil, nil, nil), SQLITE_OK)

        var configuration = AgentNotificationConfiguration()
        configuration.codexReadReconcileIntervalSeconds = 0.02
        let store = AgentInboxStore(configuration: configuration)
        let session = AgentSessionDescriptor(sessionID: thread, application: .codex, title: "Fixture",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
        store.apply(.init(session: session, status: .completed, completionID: turn,
                          codexTurn: .init(id: turn, startedAt: Date())))
        let acknowledged = expectation(description: "Other client's read reaches this queue")
        let bootstrapped = expectation(description: "Watcher subscribed before the first read")
        var observations = 0
        let monitor = Task {
            await CodexRolloutActivity(home: home, configuration: configuration).run(isAllowed: { true }, pendingReads: {
                store.unreadCodexCompletionTurns
            }) { snapshot in
                XCTAssertTrue(snapshot.running.isEmpty)
                XCTAssertTrue(snapshot.terminalUpdates.isEmpty)
                observations += 1
                if observations == 1 { bootstrapped.fulfill() }
                return store.unreadCodexCompletionTurns
            } acknowledgeReads: { receipts in
                store.acknowledgeCodexReadReceipts(receipts)
                acknowledged.fulfill()
            }
        }
        await fulfillment(of: [bootstrapped], timeout: 2)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(observations, 1, "No activity snapshots while idle")
        XCTAssertEqual(store.items.first?.isUnread, true)
        XCTAssertEqual(sqlite3_exec(writer, "UPDATE thread_read_receipts SET first_unread_turn=NULL, revision='after'",
                                    nil, nil, nil), SQLITE_OK)
        await fulfillment(of: [acknowledged], timeout: 3)
        XCTAssertEqual(observations, 1, "Reading a receipt does not rebuild the activity snapshot")
        monitor.cancel()
        await monitor.value
        XCTAssertTrue(store.items.isEmpty)

        // The receipt is now positive. A consent change while fetching targets must prevent its delivery.
        let consent = OSAllocatedUnfairLock(initialState: true)
        await CodexRolloutActivity(home: home, configuration: configuration).run(isAllowed: { consent.withLock { $0 } }) { _ in
            consent.withLock { $0 = false }
            return [thread: turn]
        } acknowledgeReads: { _ in
            XCTFail("A previous authorization cannot consume a receipt after consent is withdrawn")
        }
    }
}
