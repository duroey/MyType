import Darwin
import Foundation
import SQLite3
import XCTest
@testable import Type4Me

/// Exercises owned synthetic stores; the optional native probe keeps all selected metadata in memory.
final class WorkBuddyLocalStateTests: XCTestCase {
    private var home: URL!
    private var configuration = AgentNotificationConfiguration()

    /// Creates a private fixture home rather than modifying the user's WorkBuddy data or preferences.
    ///
    /// Raises:
    ///   Error: The isolated fixture tree cannot be created.
    override func setUpWithError() throws {
        try super.setUpWithError()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("workbuddy-state-" + UUID().uuidString)
        try directory(home)
        try directory(authenticationFile.deletingLastPathComponent())
        try directory(home.appendingPathComponent(".workbuddy", isDirectory: true))
        try writeAccount("fixture-current-user")
    }

    /// Removes only this test's synthetic native state tree.
    ///
    /// Raises:
    ///   Error: Fixture cleanup fails.
    override func tearDownWithError() throws {
        if let home { try FileManager.default.removeItem(at: home) }
        home = nil
        try super.tearDownWithError()
    }

    /// Restricts local sessions to the selected account and preserves native title, activity and unread semantics.
    ///
    /// Raises:
    ///   Error: The synthetic database or bounded read fails.
    func testSessionsUseCurrentAccountAndNativeUnreadWithoutUpdatedAtAsActivity() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try execute(database, """
            INSERT INTO sessions VALUES ('visible', '/fixture/project', 'fixture-current-user', 'generated', 'native title',
                'Working', 1000, 9000, 3000, NULL, 'local', 1);
            INSERT INTO sessions VALUES ('legacy', '/fixture/project', '', 'legacy title', NULL,
                'Completed', 1000, 4000, NULL, NULL, 'local', 0);
            INSERT INTO sessions VALUES ('other-user', '/fixture/project', 'fixture-other-user', 'hidden', NULL,
                'working', 1000, 10000, 10000, NULL, 'local', 1);
            INSERT INTO sessions VALUES ('remote', '/fixture/project', 'fixture-current-user', 'hidden', NULL,
                'working', 1000, 10000, 10000, NULL, 'cloud', 1);
            INSERT INTO sessions VALUES ('deleted', '/fixture/project', 'fixture-current-user', 'hidden', NULL,
                'working', 1000, 10000, 10000, 10001, 'local', 1);
            """)
        let rows = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})
        XCTAssertEqual(rows.map(\.id), ["visible", "legacy"])
        XCTAssertEqual(rows.first?.title, "native title")
        XCTAssertEqual(rows.first?.status, "working")
        XCTAssertEqual(rows.first?.unread, true)
        XCTAssertEqual(rows.first?.updatedAt.timeIntervalSince1970, 9)
        XCTAssertEqual(rows.first?.lastActivityAt.timeIntervalSince1970, 3)
        XCTAssertEqual(rows.last?.lastActivityAt.timeIntervalSince1970, 1)
    }

    /// Reads live WAL updates and native read changes even when updated_at does not change.
    ///
    /// Raises:
    ///   Error: WAL setup or either read fails.
    func testReadOnlyConnectionIncludesWALAndUnreadOnlyUpdates() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try execute(database, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try insertSession(database, id: "wal-session", status: "completed", unread: 1)
        let first = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})
        try execute(database, "UPDATE sessions SET unread=0 WHERE id='wal-session';")
        let second = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})
        XCTAssertEqual(first.first?.unread, true)
        XCTAssertEqual(second.first?.unread, false)
        XCTAssertEqual(first.first?.updatedAt, second.first?.updatedAt)
        XCTAssertEqual(first.first?.lastActivityAt, second.first?.lastActivityAt)
    }

    /// Caps row selection and rejects IDs that could become traversal components.
    ///
    /// Raises:
    ///   Error: The synthetic store cannot be read.
    func testSessionsAreBoundedAndRejectTraversalIDs() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try insertSession(database, id: "a-valid", status: "completed", unread: 0)
        try insertSession(database, id: "../escape", status: "completed", unread: 0)
        try insertSession(database, id: "z-valid", status: "completed", unread: 0)
        configuration.maximumSessions = 1
        let rows = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.id, "z-valid")
    }

    /// Exact navigation still resolves an older visible conversation outside the background row limit.
    func testExactSessionLookupIsIndependentOfSnapshotLimit() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try insertSession(database, id: "a-older", status: "completed", unread: 1)
        try insertSession(database, id: "z-newer", status: "completed", unread: 1)
        configuration.maximumSessions = 1
        let rows = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration,
            sessionID: "a-older", accessCheck: {})
        XCTAssertEqual(rows.map(\.id), ["a-older"])
    }

    /// Finds older native conversations without borrowing the inbox's smaller active-session limit.
    ///
    /// Raises:
    ///   Error: The isolated account, metadata or catalog cannot be read.
    func testCatalogUsesIndependentLimitAndKeepsExactNativeIdentityWithoutRunningApp() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try insertSession(database, id: "a-older", status: "completed", unread: 0)
        try insertSession(database, id: "z-newer", status: "completed", unread: 0)
        try execute(database, """
            UPDATE sessions SET title='Older searchable task', last_activity_at=1000 WHERE id='a-older';
            UPDATE sessions SET title='Latest searchable task', last_activity_at=3000 WHERE id='z-newer';
            INSERT INTO sessions VALUES ('other-account', '/fixture/project', 'fixture-other-user', 'hidden', NULL,
                'completed', 1000, 9000, 9000, NULL, 'local', 0);
            """)
        configuration.maximumSessions = 1
        let catalog = WorkBuddySessionCatalog(home: home, configuration: configuration, accessCheck: {})

        let sessions = try catalog.loadSessions()

        XCTAssertEqual(sessions.map(\.sessionID), ["z-newer", "a-older"])
        XCTAssertEqual(sessions.last?.id, "workbuddy:a-older")
        XCTAssertEqual(sessions.last?.title, "Older searchable task")
        XCTAssertEqual(sessions.last?.matchTexts, ["Older searchable task"])
        XCTAssertEqual(sessions.last?.openCapability, .workBuddyNativeNavigation)
        XCTAssertEqual(sessions.last?.updatedAt, 1)
        XCTAssertNil(sessions.last?.transcriptPath)
    }

    /// Treats a user with no WorkBuddy metadata as an absent provider, without starting the application.
    func testCatalogWithoutNativeDatabaseIsAbsent() {
        let catalog = WorkBuddySessionCatalog(home: home, configuration: configuration, accessCheck: {})
        XCTAssertThrowsError(try catalog.loadSessions()) {
            XCTAssertEqual($0 as? AgentSessionCatalogError, .metadataUnavailable)
        }
    }

    /// Reads checkpointed native WAL metadata after shutdown without recreating source sidecars.
    ///
    /// Raises:
    ///   Error: The isolated closed-WAL fixture or metadata read fails.
    func testClosedWALCatalogReadsWithoutChangingNativeFiles() throws {
        try writeClosedWALDatabase()
        let original = try Data(contentsOf: databaseFile)
        let before = try FileManager.default.contentsOfDirectory(atPath: databaseFile.deletingLastPathComponent().path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseFile.path + "-wal"))

        let sessions = try WorkBuddySessionCatalog(home: home, configuration: configuration, accessCheck: {}).loadSessions()

        XCTAssertEqual(sessions.map(\.sessionID), ["closed-native-chat"])
        XCTAssertEqual(try Data(contentsOf: databaseFile), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: databaseFile.deletingLastPathComponent().path), before)
    }

    /// Refuses an oversized closed database before making a private copy or changing the native source.
    ///
    /// Raises:
    ///   Error: The synthetic database cannot be prepared or inspected.
    func testClosedDatabaseSnapshotHonorsByteLimit() throws {
        try writeClosedWALDatabase()
        let original = try Data(contentsOf: databaseFile)
        configuration.maximumWorkBuddyDatabaseSnapshotBytes = original.count - 1

        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration,
                                                                 accessCheck: {})) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .snapshotChanged)
        }
        XCTAssertEqual(try Data(contentsOf: databaseFile), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseFile.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseFile.path + "-shm"))
    }

    /// Refuses an incomplete native WAL state instead of asking SQLite to recreate its missing sidecar.
    ///
    /// Raises:
    ///   Error: Only the synthetic database or empty transaction sidecar cannot be written.
    func testIncompleteNativeWALDoesNotCreateMissingSharedMemory() throws {
        try writeClosedWALDatabase()
        try Data().write(to: URL(fileURLWithPath: databaseFile.path + "-wal"))

        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration,
                                                                 accessCheck: {})) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .snapshotChanged)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseFile.path + "-shm"))
    }

    /// Fails closed for an incompatible native schema instead of guessing column meaning.
    ///
    /// Raises:
    ///   Error: The synthetic store cannot be prepared.
    func testMissingNativeColumnsAreRejected() throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseFile.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        try execute(try XCTUnwrap(database), "CREATE TABLE sessions (id TEXT, user_id TEXT);")
        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .invalidSchema)
        }
    }

    /// Selects only account.uid and treats logout markers, including dangling links, as logged out.
    ///
    /// Raises:
    ///   Error: The synthetic account envelope cannot be written.
    func testCurrentAccountUsesSelectedUIDAndHonorsLogout() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "account": ["uid": "fixture-selected"], "accounts": [["uid": "fixture-other"]],
            "auth": ["fixture": "ignored"], "allAccounts": [["uid": "fixture-old"]]
        ])
        try data.write(to: authenticationFile)
        XCTAssertEqual(try WorkBuddyLocalState.currentUserID(home: home, configuration: configuration, accessCheck: {}),
                       "fixture-selected")
        try FileManager.default.createSymbolicLink(atPath: authenticationFile.path + ".logged-out",
                                                   withDestinationPath: "/missing-workbuddy-fixture")
        XCTAssertThrowsError(try WorkBuddyLocalState.currentUserID(home: home, configuration: configuration, accessCheck: {})) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .accountUnavailable)
        }
    }

    /// Enforces a privacy check after account decoding as well as before file access.
    ///
    /// Raises:
    ///   Error: The fixture account envelope cannot be read.
    func testAccountReadDoesNotReturnAfterAccessIsRevoked() throws {
        let calls = AccessCounter()
        XCTAssertThrowsError(try WorkBuddyLocalState.currentUserID(home: home, configuration: configuration, accessCheck: {
            calls.count += 1
            if calls.count > 1 { throw FixtureFailure.denied }
        })) {
            XCTAssertTrue($0 is FixtureFailure)
        }
        XCTAssertEqual(calls.count, 2)
    }

    /// Discards a database snapshot if the native selected account changes while the read is in progress.
    ///
    /// Raises:
    ///   Error: The synthetic database or replacement account envelope cannot be prepared.
    func testAccountSwitchDuringDatabaseReadDiscardsSnapshot() throws {
        let database = try makeDatabase()
        defer { sqlite3_close(database) }
        try insertSession(database, id: "current-session", status: "completed", unread: 0)
        let replacement = try JSONSerialization.data(withJSONObject: ["account": ["uid": "fixture-new-user"]])
        let accountFile = authenticationFile
        let calls = AccessCounter()
        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {
            calls.count += 1
            if calls.count == 4 { try replacement.write(to: accountFile) }
        })) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .snapshotChanged)
        }
    }

    /// Rejects A-to-B-to-A switching even when the inner and outer reads each see a stable account.
    ///
    /// Raises:
    ///   Error: The isolated closed database or synthetic account envelopes cannot be written.
    func testClosedSnapshotBindsInnerQueryToOuterAccountAcrossABASwitch() throws {
        try writeClosedWALDatabase()
        let accountFile = authenticationFile
        let original = try Data(contentsOf: accountFile)
        defer { try? original.write(to: accountFile) }
        let replacement = try JSONSerialization.data(withJSONObject: ["account": ["uid": "fixture-other-user"]])
        let calls = AccessCounter()
        let privateCopyReadyCheck = 8
        let outerPublicationCheck = 20

        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration,
            accessCheck: {
                calls.count += 1
                if calls.count == privateCopyReadyCheck { try replacement.write(to: accountFile) }
                if calls.count == outerPublicationCheck { try original.write(to: accountFile) }
            })) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .snapshotChanged)
        }
    }

    /// Rejects a linked account envelope and shared-writable metadata files.
    ///
    /// Raises:
    ///   Error: Synthetic path fixtures cannot be prepared.
    func testOwnedFileRejectsSymlinkFIFOAndSharedWritableModes() throws {
        let safe = home.appendingPathComponent("safe.json")
        try Data("{}".utf8).write(to: safe)
        let link = home.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: safe)
        XCTAssertThrowsError(try WorkBuddyLocalState.readOwnedFile(link, maximumBytes: 1024))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: safe.path)
        XCTAssertThrowsError(try WorkBuddyLocalState.readOwnedFile(safe, maximumBytes: 1024))
        let fifo = home.appendingPathComponent("fixture-pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try WorkBuddyLocalState.readOwnedFile(fifo, maximumBytes: 1024))
    }

    /// Rejects linked native directories and SQLite sidecars before opening the database.
    ///
    /// Raises:
    ///   Error: Synthetic path fixtures cannot be prepared.
    func testDatabaseRejectsLinkedSidecar() throws {
        let database = try makeDatabase()
        sqlite3_close(database)
        let destination = home.appendingPathComponent("foreign-wal")
        try Data().write(to: destination)
        try FileManager.default.createSymbolicLink(atPath: databaseFile.path + "-wal", withDestinationPath: destination.path)
        XCTAssertThrowsError(try WorkBuddyLocalState.readSessions(home: home, configuration: configuration, accessCheck: {})) {
            XCTAssertEqual($0 as? WorkBuddyLocalStateError, .unsafePath)
        }
    }

    /// Reproduces native separator collapse, UTF-8 truncation and the signed-32-bit DJB2 suffix.
    func testProjectSlugMatchesNativeShortAndLongPaths() {
        XCTAssertEqual(WorkBuddyLocalState.projectSlug("/fixture//project:sub\\folder/"), "fixture-project-sub-folder")
        XCTAssertEqual(WorkBuddyLocalState.projectSlug("/" + String(repeating: "a", count: 300)),
                       String(repeating: "a", count: 180) + "-296ax1")
        XCTAssertEqual(WorkBuddyLocalState.projectSlug("/" + String(repeating: "资", count: 100)),
                       String(repeating: "资", count: 60) + "-a5v2v9")
        XCTAssertNil(WorkBuddyLocalState.projectSlug("///"))
    }

    /// Requires the latest actual user turn and preserves only matching visible assistant output text.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testTranscriptCorrelatesLatestRequestAndExcludesReasoningAndToolPayload() throws {
        let data = try lines([
            user("old-request", id: "old-user", timestamp: 1000),
            assistant("old-request", id: "old-final", timestamp: 2000, text: "old visible text"),
            user("current-request", id: "current-user", timestamp: 3000),
            tool("current-request", call: "tool-call"),
            result("current-request", call: "tool-call"),
            assistant("old-request", id: "late-old-final", timestamp: 4000, text: "wrong request"),
            assistant("current-request", id: "current-final", timestamp: 5000, text: "visible reply")
        ])
        let evidence = try XCTUnwrap(WorkBuddyLocalState.parseTranscript(data, configuration: configuration, accessCheck: {}))
        XCTAssertEqual(evidence.requestID, "current-request")
        XCTAssertEqual(evidence.userMessageID, "current-user")
        XCTAssertEqual(evidence.assistantMessageID, "current-final")
        XCTAssertEqual(evidence.text, "visible reply")
        XCTAssertEqual(evidence.assistantStatus, "completed")
        XCTAssertFalse(evidence.hasUnsettledTools)
        XCTAssertTrue(evidence.hasUserTurnBoundary)
        XCTAssertTrue(evidence.pendingRequests.isEmpty)
    }

    /// A completed tool result cannot become final assistant or user-turn evidence.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testToolCompletionCannotCompleteTheConversation() throws {
        let data = try lines([user("request", id: "user", timestamp: 1000), tool("request", call: "call"),
                              result("request", call: "call")])
        let evidence = try XCTUnwrap(WorkBuddyLocalState.parseTranscript(data, configuration: configuration, accessCheck: {}))
        XCTAssertNil(evidence.assistantMessageID)
        XCTAssertNil(evidence.assistantStatus)
        XCTAssertTrue(evidence.text.isEmpty)
        XCTAssertFalse(evidence.hasUnsettledTools)
        let assistantOnly = try lines([assistant("request", id: "final", timestamp: 2000, text: "reply")])
        XCTAssertNil(try WorkBuddyLocalState.parseTranscript(assistantOnly, configuration: configuration, accessCheck: {}))
    }

    /// New tool work invalidates an apparent prior final until a new assistant finishes the same request.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testUnsettledToolsAndLaterReasoningInvalidateEarlierFinal() throws {
        let first = try lines([user("request", id: "user", timestamp: 1000),
                               assistant("request", id: "interim", timestamp: 2000, text: "interim"),
                               tool("request", call: "unresolved")])
        let tools = try XCTUnwrap(WorkBuddyLocalState.parseTranscript(first, configuration: configuration, accessCheck: {}))
        XCTAssertNil(tools.assistantMessageID)
        XCTAssertTrue(tools.hasUnsettledTools)
        let second = try lines([user("request", id: "user", timestamp: 1000),
                                assistant("request", id: "interim", timestamp: 2000, text: "interim"),
                                ["type": "reasoning", "providerData": ["conversationRequestId": "request"],
                                 "content": [["type": "reasoning_text", "text": "private reasoning fixture"]]]])
        let reasoning = try XCTUnwrap(WorkBuddyLocalState.parseTranscript(second, configuration: configuration, accessCheck: {}))
        XCTAssertNil(reasoning.assistantMessageID)
        XCTAssertTrue(reasoning.text.isEmpty)
    }

    /// Drops a partial first record, rejects malformed complete records and marks partial EOF as unsettled.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testTruncatedAndMalformedTailsCannotReuseStaleFinal() throws {
        let valid = try lines([user("request", id: "user", timestamp: 1000),
                               assistant("request", id: "final", timestamp: 2000, text: "reply")])
        let prefixed = Data("truncated prefix\n".utf8) + valid
        XCTAssertNotNil(try WorkBuddyLocalState.parseTranscript(prefixed, configuration: configuration,
                                                                startsAtLineBoundary: false, accessCheck: {}))
        let partial = valid + Data("{\"type\":\"message\"".utf8)
        let evidence = try XCTUnwrap(WorkBuddyLocalState.parseTranscript(partial, configuration: configuration, accessCheck: {}))
        XCTAssertTrue(evidence.hasUnsettledTools)
        XCTAssertNil(try WorkBuddyLocalState.parseTranscript(valid + Data("{malformed}\n".utf8),
                                                             configuration: configuration, accessCheck: {}))
    }

    /// An unrecognized newer user boundary cannot leave the prior completed request active.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testUnknownNewUserBoundaryCannotReturnOldFinal() throws {
        var unknown = user("new-request", id: "new-user", timestamp: 3000)
        unknown["providerData"] = ["conversationRequestId": "new-request"]
        let data = try lines([user("old-request", id: "old-user", timestamp: 1000),
                              assistant("old-request", id: "old-final", timestamp: 2000, text: "old"), unknown])
        XCTAssertNil(try WorkBuddyLocalState.parseTranscript(data, configuration: configuration, accessCheck: {}))
    }

    /// Enforces the native tail byte bound and a visible text character bound.
    ///
    /// Raises:
    ///   Error: JSONL fixture encoding or parsing fails.
    func testTranscriptBoundsBytesAndVisibleCharacters() throws {
        var limited = configuration
        limited.maximumTranscriptTailBytes = 4
        XCTAssertThrowsError(try WorkBuddyLocalState.parseTranscript(Data(repeating: 32, count: 5),
                                                                     configuration: limited, accessCheck: {}))
        limited = configuration
        limited.maximumPreviewCharacters = 3
        let data = try lines([user("request", id: "user", timestamp: 1000),
                              assistant("request", id: "final", timestamp: 2000, text: "甲乙丙丁戊")])
        XCTAssertEqual(try WorkBuddyLocalState.parseTranscript(data, configuration: limited, accessCheck: {})?.text, "甲乙丙")
    }

    /// Reads the actual selected-account search catalog without launching WorkBuddy or exporting metadata.
    ///
    /// Raises:
    ///   XCTSkip: The explicitly enabled probe has no signed-in local account to inspect.
    func testOptedInNativeCatalogReadWithoutLaunchingApp() throws {
        guard ProcessInfo.processInfo.environment["MYTYPE_WORKBUDDY_READ_PROBE"] == "1" else {
            throw XCTSkip("Native read-only probes require explicit opt-in.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        var permitted = previous
        permitted[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        permitted[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(permitted, forName: UserDefaults.argumentDomain)
        do {
            try WorkBuddyLocalState.validateApplication(URL(fileURLWithPath: "/Applications/WorkBuddy.app"),
                                                        configuration: configuration)
            let catalog = try WorkBuddySessionCatalog(configuration: configuration).loadSessions()
            XCTAssertTrue(catalog.count <= configuration.maximumWorkBuddyCatalogSessions)
            XCTAssertTrue(catalog.allSatisfy {
                $0.application == .workBuddy && WorkBuddyNativeSession.isValidID($0.sessionID)
                    && $0.openCapability == .workBuddyNativeNavigation
            })
        } catch WorkBuddyLocalStateError.accountUnavailable {
            throw XCTSkip("No selected signed-in WorkBuddy account is available for the read-only catalog probe.")
        } catch {
            let category = (error as? WorkBuddyLocalStateError).map { String(describing: $0) }
                ?? String(describing: type(of: error))
            XCTFail("The read-only native catalog probe could not obtain verified local metadata (\(category)).")
        }
    }

    /// Reads the exact native project history path and rejects a linked replacement.
    ///
    /// Raises:
    ///   Error: The synthetic history tree cannot be created or read.
    func testTranscriptUsesOwnedNativeProjectMapping() throws {
        let workspace = "/fixture/project"
        let directory = home.appendingPathComponent(".workbuddy/projects/fixture-project", isDirectory: true)
        try self.directory(directory)
        let file = directory.appendingPathComponent("fixture-session.jsonl")
        let data = try lines([user("request", id: "user", timestamp: 1000),
                              assistant("request", id: "final", timestamp: 2000, text: "visible")])
        try data.write(to: file)
        let session = WorkBuddyNativeSession(id: "fixture-session", title: "fixture", status: "completed", unread: false,
            updatedAt: Date(timeIntervalSince1970: 3), lastActivityAt: Date(timeIntervalSince1970: 3), workspacePath: workspace)
        XCTAssertEqual(try WorkBuddyLocalState.readTranscript(session: session, home: home, configuration: configuration,
                                                              accessCheck: {})?.text, "visible")
        try FileManager.default.removeItem(at: file)
        let target = home.appendingPathComponent("outside.jsonl")
        try data.write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try WorkBuddyLocalState.readTranscript(session: session, home: home, configuration: configuration,
                                                                   accessCheck: {}))
    }

    /// Probes only an explicitly opted-in running native app, keeping all account and conversation data in memory.
    ///
    /// Raises:
    ///   XCTSkip: The native read probe is disabled or lacks a usable completed local sample.
    func testOptedInNativeReadOnlyStateProbe() throws {
        guard ProcessInfo.processInfo.environment["MYTYPE_WORKBUDDY_READ_PROBE"] == "1" else {
            throw XCTSkip("Set MYTYPE_WORKBUDDY_READ_PROBE=1 for the native read-only state probe.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        var permitted = previous
        permitted[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        permitted[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(permitted, forName: UserDefaults.argumentDomain)
        do {
            guard let runtime = try WorkBuddyLocalState.discover(configuration: configuration) else {
                throw XCTSkip("No verified running WorkBuddy app is available for this read-only probe.")
            }
            let rows = try WorkBuddyLocalState.sessions(runtime: runtime, configuration: configuration)
            XCTAssertTrue(rows.count <= configuration.maximumSessions)
            XCTAssertTrue(rows.allSatisfy { WorkBuddyNativeSession.isValidID($0.id) })
            let catalog = try WorkBuddySessionCatalog(configuration: configuration).loadSessions()
            XCTAssertTrue(catalog.count <= configuration.maximumWorkBuddyCatalogSessions)
            XCTAssertTrue(catalog.allSatisfy {
                $0.application == .workBuddy && WorkBuddyNativeSession.isValidID($0.sessionID)
                    && $0.openCapability == .workBuddyNativeNavigation
            })
            guard let sample = rows.first(where: { $0.status == "completed" && $0.workspacePath != nil }),
                  let evidence = WorkBuddyLocalState.transcript(session: sample,
                    home: FileManager.default.homeDirectoryForCurrentUser, configuration: configuration) else {
                throw XCTSkip("No completed same-account native conversation has a usable bounded local history.")
            }
            XCTAssertTrue(evidence.hasUserTurnBoundary)
            XCTAssertFalse(evidence.requestID.isEmpty)
            XCTAssertTrue(evidence.assistantMessageID?.isEmpty == false)
            XCTAssertEqual(evidence.assistantStatus, "completed")
            XCTAssertFalse(evidence.hasUnsettledTools)
            XCTAssertTrue(runtime.isCurrent())
        } catch let skip as XCTSkip { throw skip }
        catch { XCTFail("The read-only native probe could not obtain a consistent verified local snapshot.") }
    }

    /// Creates a checkpointed native WAL fixture with no transaction sidecars, as after WorkBuddy exits.
    ///
    /// Raises:
    ///   Error: Only this test's synthetic database or sidecars cannot be prepared.
    private func writeClosedWALDatabase() throws {
        let database = try makeDatabase()
        try execute(database, "PRAGMA journal_mode=WAL;")
        try insertSession(database, id: "closed-native-chat", status: "completed", unread: 0)
        try execute(database, """
            INSERT INTO sessions VALUES ('closed-other-account', '/fixture/project', 'fixture-other-user',
                'Other account fixture', NULL, 'completed', 1000, 2000, 2000, NULL, 'local', 0);
            """)
        try execute(database, "PRAGMA wal_checkpoint(TRUNCATE);")
        XCTAssertEqual(sqlite3_close(database), SQLITE_OK)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: databaseFile.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try FileManager.default.removeItem(at: sidecar)
            }
        }
    }

    private enum FixtureFailure: Error { case denied }
    private final class AccessCounter: @unchecked Sendable { var count = 0 }
    private var authenticationFile: URL {
        home.appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info")
    }
    private var databaseFile: URL { home.appendingPathComponent(".workbuddy/workbuddy.db") }

    /// Creates fixture directories with a current-user-only mode.
    ///
    /// Args:
    ///   url: Directory inside the temporary test home.
    /// Raises:
    ///   Error: The directory cannot be created.
    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    /// Writes only a synthetic selected account identity.
    ///
    /// Args:
    ///   uid: Synthetic account scope for isolated tests.
    /// Raises:
    ///   Error: The fixture envelope cannot be encoded or written.
    private func writeAccount(_ uid: String) throws {
        try JSONSerialization.data(withJSONObject: ["account": ["uid": uid]]).write(to: authenticationFile)
    }

    /// Creates the minimum shipped sessions schema for isolated metadata tests.
    ///
    /// Returns:
    ///   An open writer connection owned and closed by the test.
    /// Raises:
    ///   Error: SQLite fixture creation fails.
    private func makeDatabase() throws -> OpaquePointer {
        var pointer: OpaquePointer?
        guard sqlite3_open(databaseFile.path, &pointer) == SQLITE_OK, let database = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        do {
            try execute(database, """
                CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT NOT NULL, user_id TEXT NOT NULL,
                    title TEXT, custom_title TEXT, status TEXT NOT NULL, created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL, last_activity_at INTEGER, deleted_at INTEGER,
                    transport TEXT NOT NULL, unread INTEGER NOT NULL DEFAULT 0);
                """)
            return database
        } catch { sqlite3_close(database); throw error }
    }

    /// Executes only synthetic fixture SQL, never an installed WorkBuddy database command.
    ///
    /// Args:
    ///   database: Isolated fixture writer.
    ///   sql: Fixed test statement without native user fields.
    /// Raises:
    ///   Error: SQLite rejects the fixture statement.
    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw WorkBuddyLocalStateError.databaseReadFailed }
    }

    /// Adds a fixed same-account local fixture row.
    ///
    /// Args:
    ///   database: Isolated fixture writer.
    ///   id: Synthetic session ID without SQL delimiters.
    ///   status: Synthetic native status without SQL delimiters.
    ///   unread: Synthetic native read flag.
    /// Raises:
    ///   Error: SQLite rejects the fixture row.
    private func insertSession(_ database: OpaquePointer, id: String, status: String, unread: Int) throws {
        try execute(database, """
            INSERT INTO sessions VALUES ('\(id)', '/fixture/project', 'fixture-current-user', 'fixture title', NULL,
                '\(status)', 1000, 3000, 2000, NULL, 'local', \(unread));
            """)
    }

    /// Encodes newline-complete synthetic history records.
    ///
    /// Args:
    ///   records: In-memory test objects containing no native data.
    /// Returns:
    ///   Newline-terminated JSONL fixture bytes.
    /// Raises:
    ///   Error: A fixture record cannot be encoded.
    private func lines(_ records: [[String: Any]]) throws -> Data {
        var data = Data()
        for record in records { data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10) }
        return data
    }

    /// Builds an explicit external user-turn boundary without retaining a user prompt.
    ///
    /// Args:
    ///   request: Synthetic turn identity.
    ///   id: Synthetic user message identity.
    ///   timestamp: Synthetic millisecond timestamp.
    /// Returns:
    ///   A native-shaped user message metadata object.
    private func user(_ request: String, id: String, timestamp: Int) -> [String: Any] {
        ["type": "message", "role": "user", "id": id, "timestamp": timestamp,
         "providerData": ["conversationRequestId": request, "startsNewUserRequest": true],
         "content": [["type": "input_text", "text": "fixture input"]]]
    }

    /// Builds visible assistant text with separate non-visible payload fixtures.
    ///
    /// Args:
    ///   request: Synthetic correlated turn.
    ///   id: Synthetic assistant message identity.
    ///   timestamp: Synthetic millisecond timestamp.
    ///   text: Visible test reply.
    /// Returns:
    ///   A native-shaped completed assistant record.
    private func assistant(_ request: String, id: String, timestamp: Int, text: String) -> [String: Any] {
        ["type": "message", "role": "assistant", "id": id, "timestamp": timestamp, "status": "completed",
         "providerData": ["conversationRequestId": request],
         "rawContent": [["type": "reasoning_text", "text": "excluded raw reasoning fixture"]],
         "content": [["type": "reasoning_text", "text": "excluded thinking fixture"],
                     ["type": "output_text", "text": text]]]
    }

    /// Builds one unresolved synthetic native tool call.
    ///
    /// Args:
    ///   request: Synthetic correlated turn.
    ///   call: Synthetic tool identity.
    /// Returns:
    ///   A native-shaped tool call with a payload that the parser must not retain.
    private func tool(_ request: String, call: String) -> [String: Any] {
        ["type": "function_call", "callId": call, "name": "FixtureTool",
         "arguments": "excluded tool input", "providerData": ["conversationRequestId": request]]
    }

    /// Builds one completed synthetic tool result without a final assistant reply.
    ///
    /// Args:
    ///   request: Synthetic correlated turn.
    ///   call: Synthetic tool identity.
    /// Returns:
    ///   A native-shaped result whose output must never become a visible reply.
    private func result(_ request: String, call: String) -> [String: Any] {
        ["type": "function_call_result", "callId": call, "status": "completed", "output": "excluded tool output",
         "providerData": ["conversationRequestId": request]]
    }
}
