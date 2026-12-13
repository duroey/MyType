import CryptoKit
import Darwin
import Foundation
import os
import SQLite3

/// Reads only account-scoped ChatGPT titles and status metadata from the running desktop's catalog.
struct ChatGPTDesktopActivityCatalog: Sendable {
    struct Row: Equatable, Sendable {
        let id: String
        let title: String
        let asyncStatus: Int?
        let revision: Int64
    }

    struct Snapshot: Equatable, Sendable {
        let host: String?
        let rows: [String: Row]
        var resolvedSidebarTitles: [String: String] = [:]
    }

    struct Renderer: Equatable, Sendable {
        let owner: String
        let bindings: [String: String]
    }

    private struct Request: Equatable {
        let launchID: String?
        let eventIDs: Set<String>
        let trackedIDs: Set<String>
        let previousHost: String?
        let sidebarTitles: Set<Data>
        let sidebarEvidenceIDs: Set<String>
        let rendererOwner: String?
        let workIDs: Set<String>
    }

    private struct ClosedSnapshot {
        let request: Request
        let snapshot: Snapshot
        let fingerprint: stat
    }

    private struct ClosedRenderer {
        let localIDs: Set<String>
        let renderer: Renderer?
        let fingerprint: stat
    }

    private let database: URL
    private let rendererDatabase: URL?
    private let profile: String
    private let maximumSessions: Int
    private let reader: CodexMetadataSessionCatalog
    private let closedSnapshot = OSAllocatedUnfairLock<ClosedSnapshot?>(initialState: nil)
    private let closedRenderer = OSAllocatedUnfairLock<ClosedRenderer?>(initialState: nil)
    private static let maximumTitle = CodexMetadataSessionCatalog.Configuration().maximumTitleCharacters
    private static let maximumHostBytes = 2 * AgentSessionMetadataValidation.maximumIdentifierCharacters + "chatgpt::".utf8.count
    private static let rowScope = """
        FROM local_thread_catalog AS c
        JOIN local_thread_catalog_hosts AS h ON h.host_id=c.host_id
        WHERE h.host_kind='chatgpt' AND c.source_kind='chatgpt' AND c.missing_candidate=0
          AND (c.thread_source IS NULL OR c.thread_source='user')
        """

    static func desktop(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        maximumSessions: Int = CodexMetadataSessionCatalog.Configuration().maximumSessions) -> Self {
        Self(database: home.appendingPathComponent(".codex/sqlite/codex.db"),
             profile: home.appendingPathComponent("Library/Application Support/Codex").path,
             maximumSessions: maximumSessions,
             rendererDatabase: home.appendingPathComponent(".codex/.codex-global-state.sqlite"))
    }

    /// Configures the read-only, bounded projection for one desktop profile.
    ///
    /// Args:
    ///   database: Exact location of the desktop catalog.
    ///   profile: Desktop profile path recorded by the application's launch.
    ///   maximumSessions: Maximum size of each input identity set and the resulting projection.
    ///   rendererDatabase: Optional owner and thread-binding metadata from the same desktop.
    init(database: URL, profile: String, maximumSessions: Int = 256, rendererDatabase: URL? = nil) {
        self.database = database
        self.rendererDatabase = rendererDatabase
        self.profile = profile
        let configuration = CodexMetadataSessionCatalog.Configuration()
        self.maximumSessions = min(max(maximumSessions, 1), configuration.maximumDatabaseRows)
        reader = CodexMetadataSessionCatalog(metadataDirectory: database.deletingLastPathComponent(), configuration: configuration)
    }

    /// Resolve only the temporary IDs observed in the signed desktop's current launch.
    /// Other profiles and unrelated settings (including drafts and resume tokens) stay out of the projection.
    func renderer(localIDs: Set<String>) throws -> Renderer? {
        guard let url = rendererDatabase else { return nil }
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
        let identity = try databaseIdentity(at: url)
        let prior = closedRenderer.withLock { $0?.localIDs == localIDs ? $0 : nil }
        let result = try reader.readActivitySnapshot(at: url, cachedClosed: prior.map { ($0.renderer, $0.fingerprint) }) {
            try rendererProjection($0, localIDs: localIDs)
        }
        guard try databaseIdentity(at: url) == identity else { throw AgentSessionCatalogError.databaseReadFailed }
        closedRenderer.withLock {
            $0 = result.closedSource.map { ClosedRenderer(localIDs: localIDs, renderer: result.value, fingerprint: $0) }
        }
        return result.value
    }

    private func rendererProjection(_ db: OpaquePointer, localIDs: Set<String>) throws -> Renderer? {
        var owner: String?
        try rows(db, sql: """
            SELECT value FROM settings WHERE scope='global' AND key='electron-renderer-content-owner' LIMIT 2
            """, values: []) { row in
            guard owner == nil else { throw AgentSessionCatalogError.incompatibleSchema }
            guard let encoded = Self.text(row, 0, 66),
                  let digest = try? JSONDecoder().decode(String.self, from: Data(encoded.utf8)),
                  digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { owner = "signed-out"; return }
            owner = digest
        }
        guard let owner else { return nil }
        guard owner != "signed-out", !localIDs.isEmpty else { return Renderer(owner: owner, bindings: [:]) }
        guard localIDs.count <= maximumSessions * 2 else { throw AgentSessionCatalogError.metadataReadFailed }
        var bindings: [String: String] = [:]
        try rows(db, sql: """
            SELECT j.key, j.value FROM settings AS s, json_each(
                CASE WHEN length(CAST(s.value AS BLOB)) <= 1048576 AND json_valid(s.value) THEN s.value ELSE '{}' END
            ) AS j
            WHERE s.scope=?1 AND s.key='client-thread-bindings-v1'
              AND j.key IN (SELECT value FROM json_each(?2)) AND j.type='text'
            LIMIT \(localIDs.count + 1)
            """, values: ["electron-owner-atoms:" + owner, try Self.stringsJSON(localIDs)]) { row in
            guard let key = Self.text(row, 0, "local-chatgpt:".utf8.count + 36), key.hasPrefix("local-chatgpt:"),
                  Self.uuid(String(key.dropFirst("local-chatgpt:".count))) != nil,
                  let raw = Self.text(row, 1, 36), let id = Self.uuid(raw) else { return }
            guard bindings[key] == nil else { throw AgentSessionCatalogError.incompatibleSchema }
            bindings[key] = id
        }
        return Renderer(owner: owner, bindings: bindings)
    }

    /// The desktop keys its renderer by SHA-256 of the JSON pair [user ID, account ID].
    /// Both fields are validated ASCII identifiers, so the encoded pair needs no escaping.
    private func rendererHost(_ db: OpaquePointer, owner: String) throws -> String? {
        var result: String?
        try rows(db, sql: "SELECT host_id FROM local_thread_catalog_hosts WHERE host_kind='chatgpt' LIMIT 64",
                 values: []) { row in
            guard let host = Self.text(row, 0, Self.maximumHostBytes), Self.validHost(host) else { return }
            let parts = host.split(separator: ":")
            let pair = Data("[\"\(parts[2])\",\"\(parts[1])\"]".utf8)
            let digest = SHA256.hash(data: pair).map { String(format: "%02x", $0) }.joined()
            if digest == owner { result = host }
        }
        return result
    }

    /// The desktop stores Work in its own history scope (conversation_origin = 'tpp').
    /// A verified renderer owner is required even if only one account is present on disk.
    func workHistory() throws -> [AgentSessionDescriptor] {
        try Task.checkCancellation()
        guard let owner = try renderer(localIDs: [])?.owner, owner != "signed-out" else { return [] }
        let identity = try databaseIdentity(at: database)
        let result = try reader.readActivitySnapshot(at: database, cachedClosed: nil) { db -> [AgentSessionDescriptor] in
            guard let host = try rendererHost(db, owner: owner) else { return [] }
            var sessions: [AgentSessionDescriptor] = []
            try rows(db, sql: """
                SELECT c.thread_id, c.display_title, c.source_updated_at \(Self.rowScope)
                  AND c.host_id=? AND c.conversation_origin='tpp' AND c.pending_observed_title=0
                  AND typeof(c.thread_id)='text' AND length(CAST(c.thread_id AS BLOB))=36
                  AND typeof(c.display_title)='text' AND length(CAST(c.display_title AS BLOB)) BETWEEN 1 AND \(Self.maximumTitle * 4)
                  AND typeof(c.source_updated_at) IN ('integer','real') AND c.source_updated_at>0
                ORDER BY c.source_updated_at DESC, c.thread_id LIMIT \(maximumSessions)
                """, values: [host]) { row in
                guard let raw = Self.text(row, 0, 36), let id = Self.uuid(raw),
                      let title = AgentSessionMetadataValidation.title(Self.text(row, 1, Self.maximumTitle * 4),
                                                                      maximumCharacters: Self.maximumTitle),
                      Self.validSidebarTitle(title) else { return }
                let updatedAt = sqlite3_column_double(row, 2)
                guard updatedAt.isFinite else { return }
                sessions.append(AgentSessionDescriptor(sessionID: id, application: .codex, title: title,
                    workspacePath: nil, updatedAt: updatedAt, matchTexts: [title], openCapability: .chatGPTConversation))
            }
            return sessions
        }
        guard try databaseIdentity(at: database) == identity,
              try renderer(localIDs: [])?.owner == owner else { return [] }
        return result.value
    }

    /// Selects an account from live evidence, then reads active and specifically requested conversations within it.
    ///
    /// Args:
    ///   launchID: Verified ID of the current desktop launch when its diagnostic log is available.
    ///   eventIDs: Exact conversation IDs from this launch's fresh status events.
    ///   trackedIDs: Previously displayed conversations whose end state needs checking.
    ///   previousHost: An account previously confirmed for this same launch.
    ///   sidebarTitles: Exact product titles on visible rows with an explicit activity indicator.
    ///   sidebarEvidenceIDs: Exact IDs corroborated by this desktop's events or a previously bound visible row.
    ///   rendererOwner: Current desktop owner, including when no local Codex turn is active.
    ///   workIDs: Live Work turns resolved through this owner's explicit temporary-to-server bindings.
    /// Returns:
    ///   A scoped snapshot, or no account or titles when the available evidence conflicts.
    func snapshot(launchID: String?, eventIDs: [String], trackedIDs: Set<String>, previousHost: String?,
                  sidebarTitles: [String] = [], sidebarEvidenceIDs: Set<String> = [],
                  rendererOwner: String? = nil, workIDs: Set<String> = []) throws -> Snapshot {
        try Task.checkCancellation()
        let launch = launchID.flatMap(Self.uuid)
        guard launchID == nil || launch != nil, profile.hasPrefix("/"), !profile.contains("\0"),
              eventIDs.count <= maximumSessions, trackedIDs.count <= maximumSessions,
              sidebarTitles.count <= maximumSessions, sidebarEvidenceIDs.count <= maximumSessions,
              workIDs.count <= maximumSessions else {
            throw AgentSessionCatalogError.metadataReadFailed
        }
        let request = Request(launchID: launch, eventIDs: Set(eventIDs.compactMap(Self.uuid)),
                              trackedIDs: Set(trackedIDs.compactMap(Self.uuid)), previousHost: previousHost,
                              sidebarTitles: Set(sidebarTitles.filter(Self.validSidebarTitle).map { Data($0.utf8) }),
                              sidebarEvidenceIDs: Set(sidebarEvidenceIDs.compactMap(Self.uuid)),
                              rendererOwner: rendererOwner, workIDs: Set(workIDs.compactMap(Self.uuid)))
        let identity = try databaseIdentity(at: database)
        let prior = closedSnapshot.withLock { $0?.request == request ? $0 : nil }
        let result = try reader.readActivitySnapshot(at: database, cachedClosed: prior.map { ($0.snapshot, $0.fingerprint) }) {
            try projection($0, request: request)
        }
        let current = try databaseIdentity(at: database)
        guard current == identity else { throw AgentSessionCatalogError.databaseReadFailed }
        closedSnapshot.withLock { $0 = result.closedSource.map { ClosedSnapshot(request: request, snapshot: result.value, fingerprint: $0) } }
        return result.value
    }

    /// Resolves account evidence without fetching any titles before a single host has been authorized.
    private func projection(_ db: OpaquePointer, request: Request) throws -> Snapshot {
        var launchHosts: Set<String> = []
        if let launchID = request.launchID {
            try rows(db, sql: """
                SELECT DISTINCT account_id, user_id FROM active_chat_turns WHERE profile=? AND launch_id=? LIMIT 2
                """, values: [profile, launchID]) { row in
                guard let account = Self.text(row, 0, AgentSessionMetadataValidation.maximumIdentifierCharacters),
                      let user = Self.text(row, 1, AgentSessionMetadataValidation.maximumIdentifierCharacters),
                      AgentSessionMetadataValidation.isValidIdentifier(account), AgentSessionMetadataValidation.isValidIdentifier(user)
                else { throw AgentSessionCatalogError.incompatibleSchema }
                launchHosts.insert("chatgpt:" + account + ":" + user)
            }
        }
        guard launchHosts.count <= 1 else { return Snapshot(host: nil, rows: [:]) }
        var launchHost = launchHosts.first
        if let owner = request.rendererOwner {
            guard request.launchID != nil, let current = try rendererHost(db, owner: owner),
                  launchHost == nil || launchHost == current else { return Snapshot(host: nil, rows: [:]) }
            launchHost = current
        }
        var eventHosts: Set<String> = []
        var conflictsWithLaunch = false
        if !request.eventIDs.isEmpty {
            try rows(db, sql: """
                SELECT min(c.host_id), max(c.host_id), max(c.host_id=?1) \(Self.rowScope)
                  AND c.thread_id IN (SELECT value FROM json_each(?2))
                GROUP BY c.thread_id LIMIT \(maximumSessions)
                """, values: [launchHost ?? "", try Self.stringsJSON(request.eventIDs)]) { row in
                guard let first = Self.text(row, 0, Self.maximumHostBytes), Self.validHost(first),
                      let last = Self.text(row, 1, Self.maximumHostBytes), Self.validHost(last) else {
                    throw AgentSessionCatalogError.incompatibleSchema
                }
                eventHosts.insert(first)
                eventHosts.insert(last)
                if launchHost != nil && sqlite3_column_int(row, 2) == 0 { conflictsWithLaunch = true }
            }
        }
        guard !conflictsWithLaunch, launchHost != nil || eventHosts.count <= 1 else { return Snapshot(host: nil, rows: [:]) }
        let confirmedHost = launchHost ?? eventHosts.first
        let sidebarMatches = try resolveSidebarTitles(request.sidebarTitles,
            launchID: launchHosts.isEmpty ? nil : request.launchID, host: confirmedHost,
            evidenceIDs: request.sidebarEvidenceIDs, db: db)
        let sidebarHosts = Set(sidebarMatches.values.map { $0.host })
        guard sidebarHosts.count <= 1, let host = confirmedHost ?? sidebarHosts.first ?? request.previousHost,
              Self.validHost(host) else {
            return Snapshot(host: nil, rows: [:])
        }
        var known = false
        try rows(db, sql: "SELECT 1 FROM local_thread_catalog_hosts WHERE host_id=? AND host_kind='chatgpt' LIMIT 1",
                 values: [host]) { _ in known = true }
        guard known else { return Snapshot(host: nil, rows: [:]) }

        let sidebarIDs = sidebarMatches.mapValues { $0.id }
        var matches: [String: Row] = [:]
        // Sidebar evidence covers its exact conversations. Only independent account evidence permits discovery.
        let exactIDs = confirmedHost == nil ? request.trackedIDs : request.eventIDs.union(request.trackedIDs)
        let workIDs = request.rendererOwner == nil ? [] : request.workIDs
        let targets = try Self.stringsJSON(exactIDs.union(sidebarIDs.values).union(workIDs))
        let additionalActiveRows = confirmedHost == nil ? "" : " OR c.chatgpt_async_status IN (\(ChatGPTAsyncActivity.sqlRunningCodes))"
        try rows(db, sql: """
            WITH wanted(id) AS (SELECT value FROM json_each(?1))
            SELECT c.thread_id, substr(c.display_title,1,\(Self.maximumTitle + 1)), c.chatgpt_async_status,
                   c.observation_sequence \(Self.rowScope) AND c.host_id=?2
              AND (c.thread_id IN wanted\(additionalActiveRows))
              AND typeof(c.thread_id)='text' AND length(CAST(c.thread_id AS BLOB))=36
              AND (c.chatgpt_async_status IS NULL OR typeof(c.chatgpt_async_status)='integer')
              AND typeof(c.observation_sequence)='integer' AND c.observation_sequence >= 0
            ORDER BY (c.thread_id IN wanted) DESC, c.observation_sequence DESC, c.thread_id LIMIT \(maximumSessions)
            """, values: [targets, host]) { row in
            guard let raw = Self.text(row, 0, 36), let id = Self.uuid(raw) else { return }
            let value = Self.text(row, 1, Self.maximumTitle * 4)
            let title = AgentSessionMetadataValidation.title(value, maximumCharacters: Self.maximumTitle) ?? ""
            let status = sqlite3_column_type(row, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(row, 2))
            matches[id] = Row(id: id, title: title, asyncStatus: status, revision: sqlite3_column_int64(row, 3))
        }
        // The first Work turn may finish before its catalog row arrives. Never bypass a
        // hidden, malformed, non-user or other-account row by substituting a temporary title.
        let missing = workIDs.subtracting(matches.keys)
        if !missing.isEmpty, matches.count < maximumSessions {
            try rows(db, sql: """
                SELECT value FROM json_each(?1) AS pending WHERE NOT EXISTS (
                    SELECT 1 FROM local_thread_catalog AS c WHERE c.thread_id=pending.value
                ) ORDER BY value LIMIT \(maximumSessions - matches.count)
                """, values: [try Self.stringsJSON(missing)]) { row in
                guard let id = Self.text(row, 0, 36) else { return }
                matches[id] = Row(id: id, title: "", asyncStatus: nil, revision: 0)
            }
        }
        return Snapshot(host: host, rows: matches,
                        resolvedSidebarTitles: sidebarIDs.filter { matches[$0.value]?.title == $0.key })
    }

    /// Matches visible titles to exact native IDs or to the account independently confirmed for this launch.
    ///
    /// Args:
    ///   titles: Bounded visible titles supplied by the signed desktop.
    ///   launchID: Verified launch when the profile has active local work.
    ///   host: Independently confirmed ChatGPT account, when available.
    ///   evidenceIDs: Allowed conversation IDs when a visible title has no independently confirmed account.
    ///   db: Read-only transaction shared with the identity and activity projections.
    private func resolveSidebarTitles(_ titles: Set<Data>, launchID: String?, host: String?,
                                      evidenceIDs: Set<String>, db: OpaquePointer) throws -> [String: (id: String, host: String)] {
        guard !titles.isEmpty, launchID != nil || !evidenceIDs.isEmpty else { return [:] }
        // The public Swift dictionary cannot distinguish canonically equivalent names. Keep only representable exact keys.
        let groups = Dictionary(grouping: titles) { String(decoding: $0, as: UTF8.self) }
        let exactTitles = Set(groups.compactMap { $0.value.count == 1 ? $0.key : nil })
        guard !exactTitles.isEmpty else { return [:] }
        var supportsTitleConfirmation = false
        try rows(db, sql: "SELECT 1 FROM pragma_table_info('local_thread_catalog') WHERE name='pending_observed_title'",
                 values: []) { _ in supportsTitleConfirmation = true }
        guard supportsTitleConfirmation else { return [:] }

        // An unindexed local Codex row could own the spinner. Its title alone cannot prove a ChatGPT match.
        var canMatchByTitle = launchID != nil
        if let launchID {
            try rows(db, sql: """
            SELECT 1 FROM active_chat_turns AS t WHERE t.profile=? AND t.launch_id=? AND NOT EXISTS (
                SELECT 1 FROM local_thread_catalog AS c JOIN local_thread_catalog_hosts AS h ON h.host_id=c.host_id
                WHERE c.thread_id=t.thread_id AND h.host_kind='local' AND c.source_kind<>'chatgpt'
                  AND c.missing_candidate=0 AND c.pending_observed_title=0 AND typeof(c.display_title)='text'
                  AND length(trim(c.display_title))>0 AND c.display_title COLLATE BINARY <> c.thread_id
            ) LIMIT 1
            """, values: [profile, launchID]) { _ in canMatchByTitle = false }
        }
        guard canMatchByTitle || !evidenceIDs.isEmpty else { return [:] }

        var result: [String: (id: String, host: String)] = [:]
        try rows(db, sql: """
            WITH unique_titles(title) AS (
                SELECT display_title COLLATE BINARY FROM local_thread_catalog
                WHERE display_title COLLATE BINARY IN (SELECT value FROM json_each(?1))
                GROUP BY display_title COLLATE BINARY HAVING count(*)=1
            )
            SELECT c.display_title, c.thread_id, c.host_id \(Self.rowScope)
              AND (?2='' OR c.host_id=?2) AND c.pending_observed_title=0
              AND c.display_title COLLATE BINARY IN unique_titles
              AND (?3='1' OR c.thread_id IN (SELECT value FROM json_each(?4)))
              AND (?2<>'' OR NOT EXISTS (
                  SELECT 1 FROM local_thread_catalog AS other
                  JOIN local_thread_catalog_hosts AS other_host ON other.host_id=other_host.host_id
                  WHERE other.thread_id=c.thread_id AND other.host_id<>c.host_id AND other_host.host_kind='chatgpt'
              ))
              AND typeof(c.thread_id)='text' AND length(CAST(c.thread_id AS BLOB))=36
            LIMIT \(maximumSessions)
            """, values: [try Self.stringsJSON(exactTitles), host ?? "", canMatchByTitle ? "1" : "0",
                          try Self.stringsJSON(evidenceIDs)]) { row in
            guard let title = Self.text(row, 0, Self.maximumTitle * 4),
                  let raw = Self.text(row, 1, 36), let id = Self.uuid(raw),
                  let owner = Self.text(row, 2, Self.maximumHostBytes), Self.validHost(owner) else { return }
            result[title] = (id, owner)
        }
        return result
    }

    /// Accepts an exact title without deriving, trimming or substituting a label from a UUID or an empty field.
    private static func validSidebarTitle(_ value: String) -> Bool {
        value.utf8.count <= maximumTitle * 4 && AgentSessionMetadataValidation.title(value, maximumCharacters: maximumTitle) == value
            && uuid(value) == nil && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    /// Verifies the expected owner, regular database, and sidecars before and after SQLite opens the snapshot.
    private func databaseIdentity(at database: URL) throws -> [UInt64] {
        let parent = database.deletingLastPathComponent()
        var identity: [UInt64] = []
        var paths: [(URL, mode_t)] = [(parent, S_IFDIR), (database, S_IFREG)]
        if parent.lastPathComponent == "sqlite" { paths.append((parent.deletingLastPathComponent(), S_IFDIR)) }
        for (path, kind) in paths {
            var info = stat()
            guard lstat(path.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == kind else {
                throw AgentSessionCatalogError.metadataUnavailable
            }
            identity.append(UInt64(bitPattern: Int64(info.st_dev)))
            identity.append(UInt64(info.st_ino))
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(database.path + suffix, &info) != 0 {
                if errno == ENOENT { continue }
                throw AgentSessionCatalogError.databaseReadFailed
            }
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else {
                throw AgentSessionCatalogError.databaseReadFailed
            }
        }
        return identity
    }

    /// Binds text values and streams rows to a bounded metadata projection inside the existing read transaction.
    private func rows(_ db: OpaquePointer, sql: String, values: [String], visit: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AgentSessionCatalogError.databaseReadFailed
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                throw AgentSessionCatalogError.databaseReadFailed
            }
        }
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try visit(statement)
            default: throw AgentSessionCatalogError.databaseReadFailed
            }
        }
    }

    /// Reads a bounded UTF-8 metadata value without treating embedded NUL as a terminator.
    private static func text(_ row: OpaquePointer, _ column: Int32, _ maximumBytes: Int) -> String? {
        guard sqlite3_column_type(row, column) == SQLITE_TEXT else { return nil }
        let count = Int(sqlite3_column_bytes(row, column))
        guard count <= maximumBytes, let bytes = sqlite3_column_text(row, column) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    /// Validates the desktop's account-and-user host namespace without interpreting either opaque component.
    private static func validHost(_ host: String) -> Bool {
        guard host.utf8.count <= maximumHostBytes else { return false }
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == "chatgpt"
            && parts.dropFirst().allSatisfy { AgentSessionMetadataValidation.isValidIdentifier(String($0)) }
    }

    /// Normalizes exact hyphenated UUIDs before indexing events or querying the catalog.
    private static func uuid(_ string: String) -> String? {
        guard string.utf8.count == 36, let id = UUID(uuidString: string), id.uuidString.lowercased() == string.lowercased() else { return nil }
        return id.uuidString.lowercased()
    }

    /// Encodes a bounded group of strings as one SQLite parameter without constructing a dynamic query.
    private static func stringsJSON(_ values: Set<String>) throws -> String {
        String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
    }
}
