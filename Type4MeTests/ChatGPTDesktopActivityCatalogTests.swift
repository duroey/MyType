import Foundation
import SQLite3
import XCTest
@testable import Type4Me

final class ChatGPTDesktopActivityCatalogTests: XCTestCase {
    private var directory: URL!
    private var db: OpaquePointer!
    private var file: URL { directory.appendingPathComponent("codex.db") }
    private var catalog: ChatGPTDesktopActivityCatalog { .init(database: file, profile: "/fixture") }
    private let launch = "11111111-1111-4111-8111-111111111111"
    private let one = "22222222-2222-4222-8222-222222222222"
    private let two = "33333333-3333-4333-8333-333333333333"
    private let three = "44444444-4444-4444-8444-444444444444"
    private let host = "chatgpt:a:user-x"
    private let other = "chatgpt:b:user-y"
    // Desktop owner digests for ["user-x","a"] and ["user-y","b"].
    private let owner = "fc4b048d8fc396ba332fd310470583165f5551b18dc791ea252160c4b5521c82"
    private let otherOwner = "f925f3d406384100286ca712a28e66f61f064a8bfbb1d1d7495885bc48058a20"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        try sql("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE active_chat_turns(profile TEXT, account_id TEXT, user_id TEXT, thread_id TEXT, launch_id TEXT);
            CREATE TABLE local_thread_catalog_hosts(host_id TEXT PRIMARY KEY, host_kind TEXT);
            CREATE TABLE local_thread_catalog(host_id TEXT, thread_id TEXT, display_title TEXT COLLATE NOCASE, source_kind TEXT,
                missing_candidate INTEGER DEFAULT 0, thread_source TEXT, chatgpt_async_status INTEGER,
                observation_sequence INTEGER, PRIMARY KEY(host_id,thread_id));
            INSERT INTO local_thread_catalog_hosts VALUES ('\(host)','chatgpt'),('\(other)','chatgpt'),('local','local');
            """)
    }

    override func tearDownWithError() throws {
        if let db { sqlite3_close(db) }
        try FileManager.default.removeItem(at: directory)
    }

    /// Executes fixture setup only on the test's private writer.
    private func sql(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "ChatGPTFixture", code: Int(sqlite3_errcode(db)))
        }
    }

    func testWorkHistoryOnlyReadsConfirmedUserTitlesForTheCurrentAccount() throws {
        let state = directory.appendingPathComponent("renderer.sqlite")
        let reader = ChatGPTDesktopActivityCatalog(database: file, profile: "/fixture", rendererDatabase: state)
        XCTAssertTrue(try reader.workHistory().isEmpty)
        try sql("""
            ATTACH DATABASE '\(state.path)' AS renderer;
            CREATE TABLE renderer.settings(scope TEXT, key TEXT, value TEXT, PRIMARY KEY(scope,key));
            INSERT INTO renderer.settings VALUES ('global','electron-renderer-content-owner','"\(owner)"');
            ALTER TABLE local_thread_catalog ADD COLUMN conversation_origin TEXT;
            ALTER TABLE local_thread_catalog ADD COLUMN pending_observed_title INTEGER DEFAULT 0;
            ALTER TABLE local_thread_catalog ADD COLUMN source_updated_at REAL;
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Same title','chatgpt',0,'user',NULL,1,'tpp',0,42.5),
                ('\(host)','\(two)','Same title','chatgpt',0,NULL,NULL,2,'tpp',0,50),
                ('\(host)','\(three)','Normal chat','chatgpt',0,NULL,NULL,3,NULL,0,99),
                ('\(other)','\(three)','Other account','chatgpt',0,NULL,NULL,4,'tpp',0,100),
                ('\(host)','\(launch)','\(launch)','chatgpt',0,NULL,NULL,5,'tpp',0,111),
                ('\(host)','malformed','Invalid ID','chatgpt',0,NULL,NULL,6,'tpp',0,112);
            """)
        let history = try reader.workHistory()
        XCTAssertEqual(history.map(\.id), ["chatgpt:" + two, "chatgpt:" + one])
        XCTAssertEqual(history.map(\.updatedAt), [50, 42.5])
        XCTAssertTrue(history.allSatisfy { $0.title == "Same title" && $0.transcriptPath == nil && $0.canOpenExistingConversation })
        try sql("""
            UPDATE local_thread_catalog SET missing_candidate=1 WHERE thread_id='\(one)';
            UPDATE local_thread_catalog SET pending_observed_title=1 WHERE thread_id='\(two)';
            UPDATE local_thread_catalog SET conversation_origin='tpp',thread_source='subagent'
              WHERE thread_id='\(three)' AND host_id='\(host)';
            """)
        XCTAssertTrue(try reader.workHistory().isEmpty)
        try sql("UPDATE renderer.settings SET value='\"\(otherOwner)\"'")
        XCTAssertEqual(try reader.workHistory().map(\.title), ["Other account"])
        try sql("UPDATE renderer.settings SET value='null'")
        XCTAssertTrue(try reader.workHistory().isEmpty)
    }

    func testWorkBindingsReadOnlyTheCurrentRendererAndOnlyRequestedLocalIDs() throws {
        let state = directory.appendingPathComponent("renderer.sqlite")
        let reader = ChatGPTDesktopActivityCatalog(database: file, profile: "/fixture", rendererDatabase: state)
        let local = "local-chatgpt:" + launch
        XCTAssertNil(try reader.renderer(localIDs: [local]))
        try sql("""
            ATTACH DATABASE '\(state.path)' AS renderer;
            CREATE TABLE renderer.settings(scope TEXT, key TEXT, value TEXT, PRIMARY KEY(scope,key));
            INSERT INTO renderer.settings VALUES
                ('global','electron-renderer-content-owner','"\(owner)"'),
                ('electron-owner-atoms:\(owner)','client-thread-bindings-v1',
                 '{"\(local)":"\(one)","local-chatgpt:\(two)":"\(three)","client-new-thread:\(three)":"\(two)"}'),
                ('electron-owner-atoms:\(otherOwner)','client-thread-bindings-v1','{"\(local)":"\(two)"}');
            DETACH DATABASE renderer;
            """)
        let before = try Data(contentsOf: state)
        let render = try XCTUnwrap(reader.renderer(localIDs: [local, "client-new-thread:" + three]))
        XCTAssertEqual(render.owner, owner)
        XCTAssertEqual(render.bindings, [local: one])
        XCTAssertEqual(try reader.renderer(localIDs: [])?.bindings, [:])
        XCTAssertEqual(try Data(contentsOf: state), before)
        try sql("""
            ATTACH DATABASE '\(state.path)' AS renderer;
            UPDATE renderer.settings SET value='"\(otherOwner)"' WHERE scope='global';
            DETACH DATABASE renderer;
            """)
        XCTAssertEqual(try reader.renderer(localIDs: [local])?.bindings, [local: two])
        let link = directory.appendingPathComponent("linked.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: state)
        let unsafe = ChatGPTDesktopActivityCatalog(database: file, profile: "/fixture", rendererDatabase: link)
        XCTAssertThrowsError(try unsafe.renderer(localIDs: [local]))
    }

    func testRendererFindsRunningChatWithoutLocalCodexTurnAndRejectsConflicts() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Same title','chatgpt',0,NULL,3,1),
                ('\(other)','\(two)','Same title','chatgpt',0,NULL,3,2),
                ('\(host)','\(three)','Old','chatgpt',0,NULL,NULL,3)
            """)
        let reader = catalog
        func active(_ digest: String, _ boot: String? = nil) throws -> Set<String> {
            let snap = try reader.snapshot(launchID: boot, eventIDs: [], trackedIDs: [], previousHost: host,
                                           rendererOwner: digest)
            return Set(snap.rows.keys)
        }
        XCTAssertEqual(try active(owner, launch), [one])
        XCTAssertEqual(try active(otherOwner, launch), [two])
        XCTAssertTrue(try active(owner).isEmpty)
        XCTAssertTrue(try active("signed-out", launch).isEmpty)
        // The row stays live even after the last diagnostic event and remembered host have expired.
        var activity = ChatGPTInboxActivity(evidenceLifetime: 300)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func tick(_ now: Date) throws -> [AgentInboxUpdate] {
            let snap = try reader.snapshot(launchID: launch, eventIDs: activity.eventIDs, trackedIDs: activity.trackedIDs,
                                           previousHost: activity.previousHost(at: now), rendererOwner: owner)
            return activity.reconcile(snap, now: now)
        }
        XCTAssertEqual(try tick(start).map(\.status), [.running])
        XCTAssertNil(activity.previousHost(at: start.addingTimeInterval(301)))
        XCTAssertTrue(try tick(start.addingTimeInterval(301)).isEmpty)
        XCTAssertEqual(activity.trackedIDs, [one])
        try sql("UPDATE local_thread_catalog SET chatgpt_async_status=NULL WHERE host_id='\(host)'")
        XCTAssertEqual(try tick(start.addingTimeInterval(302)).map(\.status), [.idle])
        try sql("UPDATE local_thread_catalog SET chatgpt_async_status=3 WHERE thread_id='\(one)'")
        try sql("INSERT INTO active_chat_turns VALUES ('/fixture','b','user-y','local-work','\(launch)')")
        XCTAssertTrue(try active(owner, launch).isEmpty)
    }

    func testBoundTurnAppearsBeforeCatalogThenGetsItsOwnTitleAndWithdraws() throws {
        let reader = catalog
        var activity = ChatGPTInboxActivity(evidenceLifetime: 30)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func poll(_ offset: Double) throws -> [AgentInboxUpdate] {
            let now = start.addingTimeInterval(offset)
            activity.observe([], now: now)
            let snap = try reader.snapshot(launchID: launch, eventIDs: activity.eventIDs, trackedIDs: activity.trackedIDs,
                previousHost: activity.previousHost(at: now), rendererOwner: owner, workIDs: activity.pendingCatalogIDs(owner: owner))
            return activity.reconcile(snap, now: now)
        }
        XCTAssertTrue(try poll(0).isEmpty)
        activity.observe([.init(conversationID: one, timestamp: start, activity: .running, work: .binding(owner: owner))], now: start)
        XCTAssertTrue(activity.pendingCatalogIDs(owner: otherOwner).isEmpty)
        let initial = try XCTUnwrap(poll(1).first)
        XCTAssertEqual(initial.session.id, "chatgpt:" + one)
        XCTAssertEqual(initial.session.title, "")
        XCTAssertEqual(initial.status, .running)
        XCTAssertEqual(initial.session.chatGPTConversationURL?.lastPathComponent, one)
        XCTAssertTrue(try poll(2).isEmpty)
        try sql("INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Ready','chatgpt',0,NULL,3,10)")
        let named = try XCTUnwrap(poll(3).first)
        XCTAssertEqual(named.session.id, initial.session.id)
        XCTAssertEqual(named.session.title, "Ready")
        XCTAssertEqual(named.session.updatedAt, initial.session.updatedAt)
        let end = start.addingTimeInterval(4)
        activity.observe([.init(conversationID: one, timestamp: end, activity: .idle, work: .binding(owner: owner))], now: end)
        XCTAssertEqual(try poll(4).map(\.status), [.idle])
        XCTAssertTrue(try poll(40).isEmpty)
    }

    func testFollowUpWorkWaitsForVisibleRowAndSurvivesLongSilentTurn() throws {
        let reader = catalog
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var activity = ChatGPTInboxActivity()
        func poll(_ t: Double) throws -> [AgentInboxUpdate] {
            let now = start.addingTimeInterval(t)
            activity.observe([], now: now)
            XCTAssertTrue(activity.pendingCatalogIDs(owner: owner).isEmpty)
            let data = try reader.snapshot(launchID: launch, eventIDs: activity.eventIDs, trackedIDs: activity.trackedIDs,
                previousHost: activity.previousHost(at: now), rendererOwner: owner, workIDs: activity.pendingCatalogIDs(owner: owner))
            return activity.reconcile(data, now: now)
        }
        activity.observe([.init(conversationID: one, timestamp: start, activity: .running, work: .catalog)], now: start)
        XCTAssertTrue(try poll(0).isEmpty)
        try sql("INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Follow-up','chatgpt',0,NULL,NULL,1)")
        let run = try XCTUnwrap(poll(2).first)
        XCTAssertEqual(run.status, .running)
        XCTAssertEqual(run.session.chatGPTConversationURL?.lastPathComponent, one)
        XCTAssertEqual(run.session.title, "Follow-up")
        XCTAssertTrue(try poll(1_600).isEmpty)
        XCTAssertEqual(activity.trackedIDs, [one])
        let end = start.addingTimeInterval(1_601)
        activity.observe([.init(conversationID: one, timestamp: end, activity: .idle, work: .catalog)], now: end)
        XCTAssertEqual(try poll(1_601).map(\.status), [.idle])
        XCTAssertTrue(try poll(1_602).isEmpty)
    }

    func testBootstrapKeepsOnlyUnfinishedCatalogedWorkAndExpiresLostEnds() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = now.addingTimeInterval(-1_200)
        var activity = ChatGPTInboxActivity()
        activity.observe([
            .init(conversationID: one, timestamp: start, activity: .running, work: .binding(owner: owner)),
            .init(conversationID: two, timestamp: start, activity: .running, work: .catalog),
            .init(conversationID: three, timestamp: start, activity: .running),
            .init(conversationID: two, timestamp: start.addingTimeInterval(10), activity: .idle)
        ], now: now)
        XCTAssertTrue(activity.pendingCatalogIDs(owner: owner).isEmpty)
        XCTAssertEqual(activity.eventIDs, [one])
        try sql("INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Long turn','chatgpt',0,NULL,NULL,1)")
        let snap = try catalog.snapshot(launchID: launch, eventIDs: activity.eventIDs, trackedIDs: [], previousHost: nil,
                                        rendererOwner: owner)
        XCTAssertEqual(activity.reconcile(snap, now: now).map(\.status), [.running])
        let expired = start.addingTimeInterval(ChatGPTInboxActivity.workRouteLifetime + 1)
        XCTAssertEqual(activity.reconcile(snap, now: expired).map(\.status), [.idle])
        XCTAssertTrue(activity.reconcile(snap, now: expired).isEmpty)
    }

    func testBoundPlaceholderCannotOverrideFilteredOrOtherAccountRows() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Removed','chatgpt',1,NULL,3,1),
                ('\(other)','\(two)','Private','chatgpt',0,NULL,3,2),
                ('\(host)','\(three)','Child','chatgpt',0,'subagent',3,3)
            """)
        let snapshot = try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil,
                                            rendererOwner: owner, workIDs: [one, two, three])
        XCTAssertTrue(snapshot.rows.isEmpty)
    }

    /// Scopes activity to the exact launch and profile, returning requested end states without inferring a completion.
    func testLaunchScopesActiveRowsAndReadsCommittedWALChangesWithoutWrites() throws {
        try sql("""
            INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','local-work','\(launch)'),
                ('/fixture','b','user-y','old','old-launch'),('/elsewhere','b','user-y','other','\(launch)');
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Ongoing','chatgpt',0,NULL,3,11),
                ('\(host)','\(two)','Observed','chatgpt',0,NULL,NULL,12),
                ('\(host)','\(three)','Unknown history','chatgpt',0,NULL,NULL,1),
                ('\(other)','\(one)','Other account','chatgpt',0,NULL,5,20),
                ('local','\(three)','Local','chatgpt',0,NULL,1,9);
            """)
        let reader = catalog
        let before = try reader.snapshot(launchID: launch, eventIDs: [], trackedIDs: [two], previousHost: nil)
        XCTAssertEqual(before.host, host)
        XCTAssertEqual(Set(before.rows.keys), [one, two])
        XCTAssertEqual(before.rows[one]?.title, "Ongoing")
        XCTAssertEqual(before.rows[one]?.revision, 11)
        XCTAssertNil(before.rows[two]?.asyncStatus)
        try sql("UPDATE local_thread_catalog SET chatgpt_async_status=4, observation_sequence=13 WHERE host_id='\(host)' AND thread_id='\(one)'")
        let wal = URL(fileURLWithPath: file.path + "-wal")
        let files = try [Data(contentsOf: file), Data(contentsOf: wal)]
        let after = try reader.snapshot(launchID: launch, eventIDs: [], trackedIDs: [one], previousHost: host)
        XCTAssertEqual(after.rows[one]?.asyncStatus, 4)
        XCTAssertEqual(after.rows[one]?.revision, 13)
        XCTAssertEqual(try [Data(contentsOf: file), Data(contentsOf: wal)], files)
    }

    /// Historical accounts can coexist. Only an unambiguous observation or an already verified scope authorizes titles.
    func testEventsRecoverUniqueScopeAndAmbiguousEvidenceClearsIt() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Only A','chatgpt',0,NULL,NULL,2),
                ('\(host)','\(two)','A','chatgpt',0,NULL,6,3),
                ('\(other)','\(two)','B','chatgpt',0,NULL,7,7),
                ('\(other)','\(three)','Only B','chatgpt',0,NULL,1,8);
            """)
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [one], previousHost: nil).host)
        let first = try catalog.snapshot(launchID: launch, eventIDs: [one], trackedIDs: [], previousHost: nil)
        XCTAssertEqual(first.host, host)
        XCTAssertEqual(Set(first.rows.keys), [one, two])
        let remembered = try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [one], previousHost: host)
        XCTAssertEqual(remembered.host, host)
        XCTAssertEqual(Set(remembered.rows.keys), [one])
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: [two], trackedIDs: [], previousHost: nil).host)
        XCTAssertEqual(try catalog.snapshot(launchID: launch, eventIDs: [three], trackedIDs: [], previousHost: host).host, other)
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: [one, three], trackedIDs: [], previousHost: host).host)
        try sql("INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','local','\(launch)')")
        let scopedShared = try catalog.snapshot(launchID: launch, eventIDs: [two], trackedIDs: [], previousHost: nil)
        XCTAssertEqual(scopedShared.host, host)
        XCTAssertEqual(scopedShared.rows[two]?.title, "A")
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: [three], trackedIDs: [], previousHost: nil).host)
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: [one, three], trackedIDs: [], previousHost: nil).host)
    }

    /// A fresh visible conversation can prove the host when the desktop's diagnostic launch ID is unavailable.
    func testFreshEventWithoutLogLaunchRecoversTheExactVisibleConversation() throws {
        try sql("""
            DROP TABLE active_chat_turns;
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Visible Chat','chatgpt',0,NULL,NULL,2),
                ('\(other)','\(two)','Another account','chatgpt',0,NULL,6,3);
            """)
        let reader = catalog
        XCTAssertNil(try reader.snapshot(launchID: nil, eventIDs: [], trackedIDs: [], previousHost: nil).host)
        let snapshot = try reader.snapshot(launchID: nil, eventIDs: [one], trackedIDs: [], previousHost: nil)
        XCTAssertEqual(snapshot.host, host)
        XCTAssertEqual(snapshot.rows[one]?.title, "Visible Chat")
        XCTAssertEqual(Set(snapshot.rows.keys), [one])
        XCTAssertThrowsError(try reader.snapshot(launchID: "bad", eventIDs: [one], trackedIDs: [], previousHost: nil))
    }

    /// Ignores archived, child, automated, malformed and non-ChatGPT activity even when an exact ID is requested.
    func testIrrelevantRowsCannotEstablishAccountOrBecomeActivity() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Hidden','chatgpt',1,NULL,1,1),
                ('\(host)','\(two)','Child','chatgpt',0,'subagent',1,2),
                ('\(host)','\(three)','Automation','chatgpt',0,'automation',1,3),
                ('\(host)','bad-id','Invalid','chatgpt',0,NULL,1,4),
                ('\(other)','\(three)','Other source','cli',0,NULL,1,5);
            """)
        let ids = [one, two, three]
        XCTAssertNil(try catalog.snapshot(launchID: launch, eventIDs: ids, trackedIDs: [], previousHost: nil).host)
        try sql("INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','local','\(launch)')")
        XCTAssertTrue(try catalog.snapshot(launchID: launch, eventIDs: ids, trackedIDs: Set(ids), previousHost: nil).rows.isEmpty)
        try sql("DROP TABLE local_thread_catalog")
        XCTAssertThrowsError(try catalog.snapshot(launchID: launch, eventIDs: ids, trackedIDs: [], previousHost: nil))
    }

    /// Requests exact visible titles from the fixture profile without publishing their contents.
    private func sidebarSnapshot(_ titles: [String], launchID: String? = nil, events: [String] = [],
                                 previous: String? = nil) throws -> ChatGPTDesktopActivityCatalog.Snapshot {
        try catalog.snapshot(launchID: launchID, eventIDs: events, trackedIDs: [], previousHost: previous, sidebarTitles: titles)
    }

    /// Adds a confirmed local work title and its independent profile, launch, and account evidence.
    private func establishSidebarAccount() throws {
        try sql("""
            INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','\(launch)','\(launch)');
            INSERT INTO local_thread_catalog VALUES ('local','\(launch)','Local work','vscode',0,NULL,NULL,1);
            ALTER TABLE local_thread_catalog ADD COLUMN pending_observed_title INTEGER NOT NULL DEFAULT 0;
            """)
    }

    /// A visible title can identify a cataloged ordinary chat even while its cached async status is NULL.
    func testSidebarExactTitleResolvesInactiveChatAndFollowsOnlyTheCurrentName() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Paper draft','chatgpt',0,NULL,NULL,11),
                ('\(other)','\(two)','paper draft','chatgpt',0,NULL,NULL,22),
                ('\(host)','\(three)','\(three)','chatgpt',0,NULL,NULL,1);
            """)
        try establishSidebarAccount()
        let first = try sidebarSnapshot(["Paper draft", "paper draft", "PAPER DRAFT", "Paper", " Paper draft", "", three], launchID: launch)
        XCTAssertEqual(first.resolvedSidebarTitles, ["Paper draft": one])
        XCTAssertEqual(Set(first.rows.keys), [one])
        XCTAssertEqual(first.rows[one]?.title, "Paper draft")
        XCTAssertNil(first.rows[one]?.asyncStatus)
        try sql("UPDATE local_thread_catalog SET display_title='New name' WHERE host_id='\(host)' AND thread_id='\(one)'")
        let renamed = try sidebarSnapshot(["Paper draft", "New name"], launchID: launch)
        XCTAssertEqual(renamed.resolvedSidebarTitles, ["New name": one])
        try sql("UPDATE local_thread_catalog SET pending_observed_title=1 WHERE host_id='\(host)' AND thread_id='\(one)'")
        XCTAssertTrue(try sidebarSnapshot(["New name"], launchID: launch).resolvedSidebarTitles.isEmpty)
    }

    /// Every catalog namespace participates in ambiguity checks before current-host and visibility filters.
    func testSidebarDuplicateLocalArchivedAndSameAccountTitlesAreRejected() throws {
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Same local','chatgpt',0,NULL,NULL,1),
                ('local','\(three)','Same local','cli',0,NULL,NULL,1),
                ('\(host)','\(two)','Same archived','chatgpt',0,NULL,NULL,1),
                ('\(other)','\(one)','Same archived','chatgpt',1,NULL,NULL,1),
                ('\(host)','\(three)','Same account','chatgpt',0,NULL,NULL,1),
                ('\(host)','\(launch)','Same account','chatgpt',0,'subagent',NULL,1),
                ('\(other)','\(two)','Only other','chatgpt',0,NULL,NULL,1);
            """)
        try establishSidebarAccount()
        let result = try sidebarSnapshot(["Same local", "Same archived", "Same account", "Only other", "Unknown"], launchID: launch)
        XCTAssertTrue(result.resolvedSidebarTitles.isEmpty)
        XCTAssertTrue(result.rows.isEmpty)
    }

    /// A different launch, remembered account or UUID-only host proof cannot authorize a title-only association.
    func testSidebarNeedsCurrentLaunchAndConfirmedLocalWorkTitles() throws {
        try sql("INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Paper','chatgpt',0,NULL,NULL,1)")
        try establishSidebarAccount()
        XCTAssertTrue(try sidebarSnapshot(["Paper"], events: [one], previous: host).resolvedSidebarTitles.isEmpty)
        XCTAssertTrue(try sidebarSnapshot(["Paper"], launchID: two, previous: host).resolvedSidebarTitles.isEmpty)
        try sql("INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','\(two)','\(launch)')")
        XCTAssertTrue(try sidebarSnapshot(["Paper"], launchID: launch).resolvedSidebarTitles.isEmpty)
        try sql("INSERT INTO local_thread_catalog VALUES ('local','\(two)','Draft title','cli',0,NULL,NULL,1,1)")
        XCTAssertTrue(try sidebarSnapshot(["Paper"], launchID: launch).resolvedSidebarTitles.isEmpty)
        try sql("UPDATE local_thread_catalog SET pending_observed_title=0 WHERE host_id='local' AND thread_id='\(two)'")
        XCTAssertEqual(try sidebarSnapshot(["Paper"], launchID: launch).resolvedSidebarTitles, ["Paper": one])
    }

    func testProjectChatCanRestartFromItsSidebarAfterItsIdleEventWasApplied() throws {
        let title = "整理审稿意见"
        try sql("""
            ALTER TABLE local_thread_catalog ADD COLUMN pending_observed_title INTEGER NOT NULL DEFAULT 0;
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','\(title)','chatgpt',0,NULL,NULL,1,0),
                ('\(other)','\(two)','Other workspace','chatgpt',0,NULL,3,2,0);
            """)

        let reader = catalog
        let initial = Date(timeIntervalSince1970: 1_800_000_000)
        var activity = ChatGPTInboxActivity(evidenceLifetime: 20)
        activity.observe([.init(conversationID: one, timestamp: initial, activity: .idle)], now: initial)
        let idle = try reader.snapshot(launchID: launch, eventIDs: activity.eventIDs, trackedIDs: [], previousHost: nil)
        XCTAssertTrue(activity.reconcile(idle, now: initial).isEmpty)
        XCTAssertTrue(activity.eventIDs.isEmpty)
        try sql("INSERT INTO local_thread_catalog VALUES ('\(host)','\(three)','Cached activity','chatgpt',0,NULL,3,3,0)")

        func poll(_ offset: TimeInterval, _ status: ChatGPTDesktopActivityLog.Activity,
                  node: Int64 = 8) throws -> [AgentInboxUpdate] {
            let now = initial.addingTimeInterval(offset)
            activity.observe([], now: now)
            let sample = ChatGPTDesktopSidebarActivity.TitleObservation(
                title: title, row: .init(window: 1, node: node), timestamp: now, activity: status)
            let snapshot = try reader.snapshot(launchID: launch, eventIDs: activity.eventIDs,
                trackedIDs: activity.trackedIDs, previousHost: activity.previousHost(at: now),
                sidebarTitles: [title, "Other workspace"], sidebarEvidenceIDs: activity.sidebarEvidenceIDs(for: [sample], now: now))
            XCTAssertEqual(Set(snapshot.rows.keys), [one])
            return activity.reconcile(snapshot, sidebarTitles: [sample], now: now)
        }

        let running = try poll(12, .running)
        XCTAssertEqual(running.map(\.status), [.running])
        XCTAssertEqual(running.first?.session.sessionID, one)
        XCTAssertTrue(try poll(24, .running).isEmpty)
        XCTAssertTrue(try poll(25, .idle, node: 9).isEmpty)
        XCTAssertEqual(try poll(26, .idle).map(\.status), [.idle])
    }

    func testExactSidebarEvidenceCannotBindAnAmbiguousIDOrUnrelatedTitle() throws {
        try sql("""
            ALTER TABLE local_thread_catalog ADD COLUMN pending_observed_title INTEGER NOT NULL DEFAULT 0;
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','Paper','chatgpt',0,NULL,NULL,1,0),
                ('\(other)','\(one)','Reused ID','chatgpt',0,NULL,NULL,2,0),
                ('\(host)','\(two)','Unrelated','chatgpt',0,NULL,NULL,3,0);
            """)
        let snapshot = try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil,
                                            sidebarTitles: ["Paper", "Unrelated"], sidebarEvidenceIDs: [one])
        XCTAssertNil(snapshot.host)
        XCTAssertTrue(snapshot.rows.isEmpty)
    }

    /// A closed-cache request and a Swift lookup cannot alias two visually equal titles with different UTF-8 bytes.
    func testSidebarPreservesExactTitleBytesAcrossClosedCacheAndSamePoll() throws {
        let composed = "Caf\u{e9}"
        let decomposed = "Cafe\u{301}"
        try sql("""
            INSERT INTO local_thread_catalog VALUES
                ('\(host)','\(one)','\(composed)','chatgpt',0,NULL,NULL,1),
                ('\(other)','\(two)','\(decomposed)','chatgpt',0,NULL,NULL,2);
            """)
        try establishSidebarAccount()
        try closeFixtureWAL()
        let reader = catalog
        func lookup(_ titles: [String]) throws -> [String: String] {
            try reader.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil,
                                sidebarTitles: titles).resolvedSidebarTitles
        }
        XCTAssertEqual(try lookup([composed]), [composed: one])
        XCTAssertTrue(try lookup([decomposed]).isEmpty)
        XCTAssertTrue(try lookup([composed, decomposed]).isEmpty)
    }

    /// An older catalog without title confirmation metadata still supplies independently evidenced IDs and async state.
    func testSidebarWithoutTitleConfirmationSchemaKeepsIndependentActivity() throws {
        try sql("""
            INSERT INTO active_chat_turns VALUES ('/fixture','a','user-x','\(launch)','\(launch)');
            INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Indexed','chatgpt',0,NULL,3,1);
            """)
        let snapshot = try sidebarSnapshot(["Indexed"], launchID: launch)
        XCTAssertTrue(snapshot.resolvedSidebarTitles.isEmpty)
        XCTAssertEqual(snapshot.rows[one]?.asyncStatus, 3)
    }

    /// Fails closed when the catalog path or its transaction sidecar is a symbolic link.
    func testSymlinkedDatabaseAndSidecarAreRejected() throws {
        let link = directory.appendingPathComponent("linked.db")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let unsafe = ChatGPTDesktopActivityCatalog(database: link, profile: "/fixture")
        XCTAssertThrowsError(try unsafe.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil))
        let journal = URL(fileURLWithPath: file.path + "-journal")
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: file)
        XCTAssertThrowsError(try catalog.snapshot(launchID: launch, eventIDs: [], trackedIDs: [], previousHost: nil))
    }

    /// Checkpoints and closes this test's writer, including persistent sidecars kept by Apple's SQLite.
    private func closeFixtureWAL() throws {
        try sql("PRAGMA wal_checkpoint(TRUNCATE)")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        db = nil
        for suffix in ["-wal", "-shm"] {
            let url = URL(fileURLWithPath: file.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    /// A closed WAL catalog can be queried on its pinned file descriptor without creating a temporary copy or sidecars.
    func testClosedWALUsesOnlyThePinnedSourceOrItsUnchangedResult() throws {
        final class NoCopyFileManager: FileManager {
            override func createDirectory(
                at url: URL, withIntermediateDirectories createIntermediates: Bool,
                attributes: [FileAttributeKey: Any]? = nil
            ) throws {
                XCTFail("The activity reader attempted to create a temporary snapshot directory")
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        try sql("""
            INSERT INTO local_thread_catalog VALUES ('\(host)','\(one)','Closed catalog','chatgpt',0,NULL,3,9)
            """)
        try closeFixtureWAL()
        let reader = CodexMetadataSessionCatalog(metadataDirectory: directory, fileManager: NoCopyFileManager())
        let before = try Data(contentsOf: file)
        let first = try reader.readActivitySnapshot(at: file, cachedClosed: nil) { database -> String in
            String(cString: sqlite3_db_filename(database, "main"))
        }
        XCTAssertTrue(first.value.hasPrefix("/dev/fd/"))
        guard let fingerprint = first.closedSource else { return XCTFail("Closed metadata must be reusable") }
        let cached = try reader.readActivitySnapshot(at: file, cachedClosed: (first.value, fingerprint)) { _ in
            XCTFail("An unchanged closed catalog was queried again")
            return "unexpected"
        }
        XCTAssertEqual(cached.value, first.value)
        let snapshot = try catalog.snapshot(launchID: nil, eventIDs: [one], trackedIDs: [], previousHost: nil)
        XCTAssertEqual(snapshot.rows[one]?.title, "Closed catalog")
        XCTAssertEqual(snapshot.rows[one]?.asyncStatus, 3)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["codex.db"])
    }

    /// Discards offline metadata if the desktop opens a new WAL while the pinned snapshot is being read.
    func testClosedSnapshotIsRejectedWhenWALAppearsDuringProjection() throws {
        try closeFixtureWAL()
        let reader = CodexMetadataSessionCatalog(metadataDirectory: directory)
        XCTAssertThrowsError(try reader.readActivitySnapshot(at: file, cachedClosed: nil) { _ -> Bool in
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            try sql("INSERT INTO local_thread_catalog_hosts VALUES ('changed', 'local')")
            return true
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-wal"))
    }
}
