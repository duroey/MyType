import AppKit
import XCTest
@testable import Type4Me

final class ChatGPTDesktopActivityTests: XCTestCase {
    private let session = "12345678-1234-4234-9234-123456789abc"
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private typealias Row = ChatGPTDesktopActivityCatalog.Row
    private typealias Snapshot = ChatGPTDesktopActivityCatalog.Snapshot

    /// Replays the observed Work sequence where the desktop reported an active turn with no async flag.
    @MainActor
    func testLocalWorkRunningWithoutAsyncStatusEntersQueueThenIdleRemovesOnlyThatRow() {
        var projection = ChatGPTInboxActivity()
        let store = AgentInboxStore()
        let row = Row(id: session, title: "Fixture Work conversation", asyncStatus: nil, revision: 12)
        let catalog = Snapshot(host: "account-one", rows: [session: row])
        let local = AgentSessionDescriptor(sessionID: session, application: .codex, title: "Local Codex",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
        store.apply(.init(session: local, status: .running))
        projection.observe([.init(conversationID: session, timestamp: clock, activity: .running)], now: clock)
        XCTAssertEqual(projection.eventIDs, [session])
        for update in projection.reconcile(catalog, now: clock) { store.apply(update) }
        XCTAssertEqual(Set(store.items.map(\.id)), ["codex:" + session, "chatgpt:" + session])
        XCTAssertEqual(store.items.first { $0.session.openCapability == .chatGPTConversation }?.session.title, row.title)
        XCTAssertTrue(projection.reconcile(catalog, now: clock).isEmpty)
        let end = clock.addingTimeInterval(5)
        projection.observe([.init(conversationID: session, timestamp: end, activity: .idle)], now: end)
        for update in projection.reconcile(catalog, now: end) { store.apply(update) }
        XCTAssertEqual(store.items.map(\.id), ["codex:" + session])
    }

    /// A terminal desktop event outranks an unchanged running flag; later native activity can start a new turn.
    func testIdleDoesNotResurrectFromStaleCatalogOrOlderLog() {
        var projection = ChatGPTInboxActivity()
        func catalog(_ status: Int?, revision: Int64) -> Snapshot {
            .init(host: "account-one", rows: [session: .init(id: session, title: "Fixture", asyncStatus: status, revision: revision)])
        }
        XCTAssertEqual(projection.reconcile(catalog(3, revision: 1), now: clock).map(\.status), [.running])
        projection.observe([.init(conversationID: session, timestamp: clock, activity: .idle)], now: clock)
        XCTAssertEqual(projection.reconcile(catalog(3, revision: 1), now: clock).map(\.status), [.idle])
        projection.observe([.init(conversationID: session, timestamp: clock.addingTimeInterval(-1), activity: .running)], now: clock)
        XCTAssertTrue(projection.reconcile(catalog(3, revision: 2), now: clock).isEmpty)
        XCTAssertTrue(projection.reconcile(catalog(4, revision: 3), now: clock).isEmpty)
        XCTAssertEqual(projection.reconcile(catalog(1, revision: 4), now: clock).map(\.status), [.running])
        XCTAssertEqual(projection.reconcile(catalog(nil, revision: 5), now: clock).map(\.status), [.idle])
    }

    /// A log arriving before title indexing is retried; lost evidence and account switches withdraw running rows.
    func testDelayedMetadataExpiryAndAccountChange() {
        var projection = ChatGPTInboxActivity(maximumSessions: 4, evidenceLifetime: 20)
        let row = Row(id: session, title: "Fixture", asyncStatus: nil, revision: 1)
        projection.observe([.init(conversationID: session, timestamp: clock, activity: .running)], now: clock)
        XCTAssertTrue(projection.reconcile(.init(host: nil, rows: [:]), now: clock).isEmpty)
        let first = Snapshot(host: "one", rows: [session: row])
        XCTAssertEqual(projection.reconcile(first, now: clock.addingTimeInterval(1)).map(\.status), [.running])
        XCTAssertEqual(projection.reconcile(first, now: clock.addingTimeInterval(21)).map(\.status), [.idle])
        let later = clock.addingTimeInterval(30)
        projection.observe([.init(conversationID: session, timestamp: later, activity: .running)], now: later)
        XCTAssertEqual(projection.reconcile(first, now: later).map(\.status), [.running])
        XCTAssertEqual(projection.reconcile(.init(host: "two", rows: [session: row]), now: later).map(\.status), [.idle])
        XCTAssertTrue(projection.reconcile(.init(host: "two", rows: [session: row]), now: later).isEmpty)
    }

    /// An account switch can coincide with the only running event for a local Work turn.
    func testNewAccountsFirstLiveObservationSurvivesScopeChangeWithoutAnotherHeartbeat() {
        let second = "87654321-1234-4234-9234-123456789abc"
        var projection = ChatGPTInboxActivity()
        projection.observe([.init(conversationID: session, timestamp: clock, activity: .running)], now: clock)
        let first = Row(id: session, title: "First account", asyncStatus: nil, revision: 1)
        _ = projection.reconcile(.init(host: "one", rows: [session: first]), now: clock)
        let switched = clock.addingTimeInterval(1)
        projection.observe([.init(conversationID: second, timestamp: switched, activity: .running)], now: switched)
        XCTAssertEqual(projection.eventIDs, [second])
        let withdraw = projection.reconcile(.init(host: nil, rows: [:]), now: switched)
        XCTAssertEqual(withdraw.map(\.status), [.idle])
        let next = Row(id: second, title: "Second account", asyncStatus: nil, revision: 2)
        let resumed = projection.reconcile(.init(host: "two", rows: [second: next]), now: switched)
        XCTAssertEqual(resumed.map(\.session.sessionID), [second])
        XCTAssertEqual(resumed.map(\.status), [.running])
    }

    /// Hiding a running turn cannot hide a later turn, even when both boundaries arrived in one poll.
    @MainActor
    func testHiddenRunReturnsAfterTwoBoundariesInOnePollOrStoppingTheObserver() {
        let store = AgentInboxStore()
        var projection = ChatGPTInboxActivity()
        let row = Row(id: session, title: "Work", asyncStatus: nil, revision: 1)
        let catalog = Snapshot(host: "account", rows: [session: row])
        func apply(_ events: [ChatGPTDesktopActivityLog.Observation], at time: Date) {
            projection.observe(events, now: time)
            for update in projection.reconcile(catalog, now: time) { store.apply(update) }
        }
        let id = "chatgpt:" + session
        apply([.init(conversationID: session, timestamp: clock, activity: .running)], at: clock)
        store.dismiss(id)
        let end = clock.addingTimeInterval(1), begin = clock.addingTimeInterval(2)
        apply([.init(conversationID: session, timestamp: end, activity: .idle),
               .init(conversationID: session, timestamp: begin, activity: .running)], at: begin)
        XCTAssertEqual(store.items.map(\.id), [id])
        store.dismiss(id)
        store.withdrawChatGPTRuns(at: begin)
        let later = begin.addingTimeInterval(1)
        projection = ChatGPTInboxActivity()
        apply([.init(conversationID: session, timestamp: later, activity: .running)], at: later)
        XCTAssertEqual(store.items.map(\.id), [id])
        XCTAssertTrue(store.unreadCodexCompletionTurns.isEmpty)
    }

    /// A linkless native sidebar row can open and withdraw its own run without a log event or async flag.
    @MainActor
    func testResolvedSidebarWorkingEntersInboxAndIdleRequiresTheSameConversation() {
        let otherID = "87654321-1234-4234-9234-123456789abc"
        let title = "Fixture paper discussion"
        let first = Row(id: session, title: title, asyncStatus: nil, revision: 1)
        let second = Row(id: otherID, title: title, asyncStatus: 3, revision: 2)
        let firstCatalog = Snapshot(host: "one", rows: [session: first], resolvedSidebarTitles: [title: session])
        var projection = ChatGPTInboxActivity()
        let store = AgentInboxStore()
        func apply(_ snapshot: Snapshot, idling: Bool, at time: Date) {
            let sample = ChatGPTDesktopSidebarActivity.TitleObservation(title: title, row: .init(window: 1, node: 6),
                                                                        timestamp: time, activity: idling ? .idle : .running)
            for update in projection.reconcile(snapshot, sidebarTitles: [sample], now: time) { store.apply(update) }
        }
        apply(.init(host: "one", rows: [session: first]), idling: false, at: clock)
        XCTAssertTrue(store.items.isEmpty)
        apply(firstCatalog, idling: false, at: clock.addingTimeInterval(1))
        XCTAssertEqual(store.items.map(\.id), ["chatgpt:" + session])
        apply(firstCatalog, idling: true, at: clock.addingTimeInterval(2))
        XCTAssertTrue(store.items.isEmpty)
        apply(firstCatalog, idling: false, at: clock.addingTimeInterval(3))
        let switched = Snapshot(host: "two", rows: [otherID: second], resolvedSidebarTitles: [title: otherID])
        // A delayed indicator disappearance from the old account must not suppress a different same-name task.
        apply(switched, idling: true, at: clock.addingTimeInterval(4))
        XCTAssertEqual(store.items.map(\.id), ["chatgpt:" + otherID])
        XCTAssertEqual(store.items.first?.status, .running)
        XCTAssertTrue(store.unreadCodexCompletionTurns.isEmpty)
    }

    /// Replays a caller-selected, already-recorded desktop interval against the real catalog and an isolated inbox.
    @MainActor
    func testOptInRecordedChatGPTWorkActivityReachesInbox() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let rawID = environment["MYTYPE_CHATGPT_REPLAY_SESSION"],
              let id = UUID(uuidString: rawID)?.uuidString.lowercased(),
              let rawEnd = environment["MYTYPE_CHATGPT_REPLAY_END"],
              let end = ISO8601DateFormatter().date(from: rawEnd) else {
            throw XCTSkip("Explicit local session and replay interval required")
        }
        let preferences = try XCTUnwrap(UserDefaults(suiteName: "com.mytype.app"))
        guard AgentSessionPrivacy.isAllowed(in: preferences) else { throw XCTSkip("Local session access is disabled") }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first)
        XCTAssertTrue(CodexInboxSocket.trustedDesktop(app.processIdentifier, signingTeam: AgentNotificationConfiguration().codexSigningTeamIdentifier))
        let userHome = FileManager.default.homeDirectoryForCurrentUser
        let profile = userHome.appendingPathComponent("Library/Application Support/Codex")
        var bounds = ChatGPTDesktopActivityLog.Configuration()
        bounds.maximumBytesPerFile = 8 * 1024 * 1024
        bounds.maximumBytesPerPoll = 16 * 1024 * 1024
        var log = ChatGPTDesktopActivityLog(monitoringStartedAt: end, desktopPID: app.processIdentifier, configuration: bounds)
        let events = try log.poll(now: end).filter { $0.conversationID == id }
        let launch = try XCTUnwrap(log.launchID)
        let catalog = ChatGPTDesktopActivityCatalog(database: userHome.appendingPathComponent(".codex/sqlite/codex.db"), profile: profile.path)
        let snapshot = try catalog.snapshot(launchID: launch, eventIDs: [id], trackedIDs: [], previousHost: nil)
        let row = try XCTUnwrap(snapshot.rows[id])
        XCTAssertFalse(row.title.isEmpty)
        if let sidebarTitle = environment["MYTYPE_CHATGPT_REPLAY_SIDEBAR_TITLE"] {
            // Exercise title-only discovery without seeding the account or query with the expected conversation ID.
            let sidebar = try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil,
                                               sidebarTitles: [sidebarTitle])
            XCTAssertTrue(sidebar.resolvedSidebarTitles[sidebarTitle] == id)
            XCTAssertTrue(sidebar.rows[id]?.title == sidebarTitle)
        }
        // The fixture's native async flag was absent in the recorded renderer snapshots.
        let historical = Snapshot(host: snapshot.host, rows: [id: Row(id: id, title: row.title, asyncStatus: nil, revision: row.revision)])
        var projection = ChatGPTInboxActivity()
        let store = AgentInboxStore()
        var entered = false
        var left = false
        for event in events {
            projection.observe([event], now: event.timestamp)
            for update in projection.reconcile(historical, now: event.timestamp) { store.apply(update) }
            if store.items.contains(where: { $0.id == "chatgpt:" + id && $0.status == .running && $0.session.title == row.title }) {
                entered = true
            } else if entered && event.activity == .idle { left = true }
        }
        XCTAssertTrue(entered)
        XCTAssertTrue(left)
        XCTAssertTrue(store.items.isEmpty)
    }
}
