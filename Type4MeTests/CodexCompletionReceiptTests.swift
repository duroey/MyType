import Foundation
import SQLite3
import XCTest
@testable import Type4Me

final class CodexCompletionReceiptTests: XCTestCase {
    private final class CountingFileManager: FileManager, @unchecked Sendable {
        private(set) var snapshots = 0

        /// Counts the actual private snapshot directories created by the receipt reader.
        override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                      attributes: [FileAttributeKey: Any]? = nil) throws {
            if url.lastPathComponent.hasPrefix("mytype-codex-metadata-") { snapshots += 1 }
            try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
        }
    }

    private var directory: URL!
    private let schema = """
        CREATE TABLE thread_read_receipts(
            thread_id TEXT PRIMARY KEY NOT NULL, first_unread_turn TEXT, revision TEXT, last_published_turn TEXT
        );
        """

    /// Creates an isolated Codex home for synthetic receipt metadata.
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    /// Removes only this test's fixture.
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    /// Requires a positive, well-formed receipt for this exact session and published turn.
    func testOnlyExplicitReadsOfRequestedPublishedTurnMatch() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try execute(schema + """
            INSERT INTO thread_read_receipts VALUES
                ('read', NULL, 'revision.v1/opaque 值 ' || char(0) || replace(hex(zeroblob(512)), '0', 'r'), 'same-turn'),
                ('old', NULL, 'valid', 'before'),
                ('unread', 'earlier-turn', 'valid', 'same-turn'),
                ('manual', '', 'valid', 'same-turn'),
                ('no-publication', NULL, 'valid', NULL),
                ('unrequested', NULL, 'valid', 'same-turn'),
                ('empty-revision', NULL, '', 'same-turn'),
                ('missing-revision', NULL, NULL, 'same-turn'),
                ('binary-revision', NULL, X'6231', 'same-turn'),
                ('nul-turn', NULL, 'valid', 'same-turn' || char(0) || 'suffix');
            """, in: db)
        let ids = ["read", "old", "unread", "manual", "no-publication", "absent", "empty-revision",
                   "missing-revision", "binary-revision", "nul-turn"]
        let targets = Dictionary(uniqueKeysWithValues: ids.map { ($0, "same-turn") })
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), ["read": "same-turn"])
        XCTAssertEqual(try catalog.readCompletionReceipts(for: ["read": "Same-turn"]), [:])
    }

    /// Observes committed changes in WAL without checkpointing it or modifying the source database.
    func testCommittedWALChangesAreObservedAndReadOnly() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + schema + """
            INSERT INTO thread_read_receipts VALUES ('session', 'turn', 'v1', 'turn');
            PRAGMA wal_checkpoint(TRUNCATE);
            """, in: db)
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory)
        let targets = ["session": "turn"]
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
        try execute("UPDATE thread_read_receipts SET first_unread_turn=NULL, revision='v2';", in: db)
        let main = directory.appendingPathComponent("state_5.sqlite")
        let wal = directory.appendingPathComponent("state_5.sqlite-wal")
        let before = try [Data(contentsOf: main), Data(contentsOf: wal)]
        XCTAssertFalse(before[1].isEmpty)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), targets)
        XCTAssertEqual(try [Data(contentsOf: main), Data(contentsOf: wal)], before)
        try execute("UPDATE thread_read_receipts SET first_unread_turn='', revision='v3';", in: db)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
    }

    /// A checkpointed database remains readable after the native client closes its last connection.
    func testClosedWALDatabaseDoesNotAcquireNewSidecars() throws {
        let db = try openDatabase()
        do {
            defer { sqlite3_close(db) }
            try execute("PRAGMA journal_mode=WAL;" + schema + """
                INSERT INTO thread_read_receipts VALUES ('session', NULL, 'v1', 'turn');
                PRAGMA wal_checkpoint(TRUNCATE);
                """, in: db)
        }
        let main = directory.appendingPathComponent("state_5.sqlite")
        try removeCheckpointedSidecars()
        let before = try Data(contentsOf: main)
        let target = ["session": "turn"]
        XCTAssertEqual(try CodexMetadataSessionCatalog(metadataDirectory: directory).readCompletionReceipts(for: target), target)
        XCTAssertEqual(try Data(contentsOf: main), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["state_5.sqlite"])
    }

    /// A stable closed file is copied once per target set, including an empty result; live receipts stay fresh.
    func testRepeatedClosedPollsReuseOnlyTheSameFileAndTargets() throws {
        do {
            let db = try openDatabase()
            defer { sqlite3_close(db) }
            try execute("PRAGMA journal_mode=WAL;" + schema + """
                INSERT INTO thread_read_receipts VALUES ('a', 'ta', 'v1', 'ta'), ('b', NULL, 'v2', 'tb');
                PRAGMA wal_checkpoint(TRUNCATE);
                """, in: db)
        }
        try removeCheckpointedSidecars()
        let files = CountingFileManager()
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory, fileManager: files)
        let a = ["a": "ta"], b = ["b": "tb"]
        XCTAssertEqual(try catalog.readCompletionReceipts(for: a), [:])
        XCTAssertEqual(try catalog.readCompletionReceipts(for: a), [:])
        XCTAssertEqual(files.snapshots, 1)

        do {
            let db = try openDatabase()
            defer { sqlite3_close(db) }
            try execute("""
                UPDATE thread_read_receipts SET first_unread_turn=NULL, revision='v3' WHERE thread_id='a';
                PRAGMA wal_checkpoint(TRUNCATE);
                """, in: db)
        }
        try removeCheckpointedSidecars()
        XCTAssertEqual(try catalog.readCompletionReceipts(for: a), a)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: a), a)
        XCTAssertEqual(files.snapshots, 2)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: b), b)
        XCTAssertEqual(files.snapshots, 3)

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try execute("PRAGMA wal_autocheckpoint=0; UPDATE thread_read_receipts SET first_unread_turn='', revision='v4' WHERE thread_id='b';", in: db)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: b), [:])
        try execute("UPDATE thread_read_receipts SET first_unread_turn=NULL, revision='v5' WHERE thread_id='b';", in: db)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: b), b)
        XCTAssertEqual(files.snapshots, 3)
    }

    /// Missing databases, old schemas and a replacement schema cannot acknowledge the older database's turn.
    func testMissingOrIncompatibleNewestDatabaseLeavesCompletionsAlone() throws {
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory)
        let targets = ["session": "turn"]
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
        let older = try openDatabase(version: 5)
        defer { sqlite3_close(older) }
        try execute(schema + "INSERT INTO thread_read_receipts VALUES ('session', NULL, 'v1', 'turn');", in: older)
        let newest = try openDatabase(version: 12)
        defer { sqlite3_close(newest) }
        try execute("CREATE TABLE threads(id TEXT);", in: newest)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
        try execute("CREATE TABLE thread_read_receipts(thread_id TEXT PRIMARY KEY, first_unread_turn TEXT, revision TEXT);", in: newest)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
        try execute("""
            DROP TABLE thread_read_receipts;
            CREATE TABLE thread_read_receipts(thread_id TEXT, first_unread_turn TEXT, revision TEXT, last_published_turn TEXT);
            INSERT INTO thread_read_receipts VALUES ('session', NULL, 'v1', 'turn');
            """, in: newest)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: targets), [:])
    }

    /// A writer lock produces an unavailable result without falling back to a stale read.
    func testLockedDatabaseCannotAcknowledgeUntilItBecomesReadable() throws {
        var configuration = CodexMetadataSessionCatalog.Configuration()
        configuration.databaseBusyTimeoutMilliseconds = 0
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory, configuration: configuration)
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try execute(schema + "INSERT INTO thread_read_receipts VALUES ('session', NULL, 'v1', 'turn'); BEGIN EXCLUSIVE;", in: db)
        XCTAssertThrowsError(try catalog.readCompletionReceipts(for: ["session": "turn"]))
        try execute("ROLLBACK;", in: db)
        XCTAssertEqual(try catalog.readCompletionReceipts(for: ["session": "turn"]), ["session": "turn"])
    }

    /// Cancellation is visible to the poller even if there is no native receipt database yet.
    func testCancelledLookupPropagatesCancellation() async throws {
        let catalog = CodexMetadataSessionCatalog(metadataDirectory: directory)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try catalog.readCompletionReceipts(for: ["session": "turn"])
        }
        do {
            _ = try await task.value
            XCTFail("Expected a cancelled lookup")
        } catch is CancellationError {}
    }

    /// Opens a synthetic writer that stays alive for WAL and lock tests.
    ///
    /// Args:
    ///   version: Numeric state database version within this fixture.
    /// Returns:
    ///   SQLite connection owned by the caller.
    private func openDatabase(version: Int = 5) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open(directory.appendingPathComponent("state_\(version).sqlite").path, &db)
        guard rc == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw NSError(domain: "CodexReceiptFixture", code: Int(rc))
        }
        return db
    }

    /// Reproduces a closed native database after its last writer has checkpointed and exited.
    private func removeCheckpointedSidecars() throws {
        for suffix in ["-wal", "-shm"] {
            let sidecar = directory.appendingPathComponent("state_5.sqlite" + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
        }
    }

    /// Applies synthetic SQL to this test's writer.
    ///
    /// Args:
    ///   sql: Fixture schema or mutation.
    ///   db: Owned synthetic database.
    private func execute(_ sql: String, in db: OpaquePointer) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw NSError(domain: "CodexReceiptFixture", code: Int(rc)) }
    }
}
