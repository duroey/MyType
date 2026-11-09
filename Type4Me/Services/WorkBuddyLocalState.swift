import AppKit
import Darwin
import Foundation
import Security
import SQLite3

/// Sanitized failures never include native IDs, account information, paths or conversation bodies.
enum WorkBuddyLocalStateError: Error, LocalizedError, Equatable {
    case unavailable, untrustedRuntime, unsafePath, accountUnavailable, invalidSchema, databaseReadFailed, snapshotChanged

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return L("WorkBuddy 尚未运行。", "WorkBuddy is not running.")
        case .untrustedRuntime:
            return L("无法验证当前 WorkBuddy 应用。", "Could not verify the running WorkBuddy app.")
        case .accountUnavailable:
            return L("无法读取 WorkBuddy 的当前账号范围。", "Could not determine the current WorkBuddy account scope.")
        case .unsafePath, .invalidSchema, .databaseReadFailed, .snapshotChanged:
            return L("暂时无法读取 WorkBuddy 的本地会话状态。", "The local WorkBuddy conversation state is temporarily unavailable.")
        }
    }
}

/// Reads owned, same-account desktop metadata and bounded visible history without starting an agent.
enum WorkBuddyLocalState {
    typealias AccessCheck = @Sendable () throws -> Void

    struct Runtime: Sendable {
        let applicationURL: URL
        let process: AgentIndexProcessIdentity

        var identity: String { "\(process.pid):\(process.startMilliseconds)" }
        var startedAt: Date { Date(timeIntervalSince1970: Double(process.startMilliseconds) / 1_000) }

        /// Requires the same same-user native executable and kernel generation to remain running.
        ///
        /// Returns:
        ///   False after exit, PID reuse or an executable-path change.
        func isCurrent() -> Bool { AgentIndexProcessIdentity.read(pid: process.pid) == process }
    }

    /// Discovers only an already running, signed WorkBuddy desktop application.
    ///
    /// Args:
    ///   configuration: Pinned Tencent signing identity and resource limits.
    ///   home: User home retained for the matching state-reader interface.
    ///   applicationURL: Optional exact installation selected for an explicit open request.
    /// Returns:
    ///   One unambiguous trusted runtime, or nil when WorkBuddy is not running.
    /// Raises:
    ///   Error: Consent or the running application's identity cannot be verified.
    static func discover(configuration: AgentNotificationConfiguration,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         applicationURL: URL? = nil) throws -> Runtime? {
        try requireAccess()
        let identifier = AgentDesktopApplication.workBuddy.bundleIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        guard !running.isEmpty else { return nil }
        var matches: [Runtime] = []
        for application in running where !application.isTerminated {
            try requireAccess()
            guard let bundle = application.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                  applicationURL.map({ $0.resolvingSymlinksInPath().standardizedFileURL == bundle }) ?? true,
                  AgentDesktopLauncherService.isValidApplication(at: bundle, bundleIdentifier: identifier),
                  let executable = Bundle(url: bundle)?.executableURL?.resolvingSymlinksInPath().standardizedFileURL,
                  let process = AgentIndexProcessIdentity.read(pid: application.processIdentifier),
                  process.executable == executable.path,
                  trustedProcess(process, signingTeam: configuration.workBuddySigningTeamIdentifier) else { continue }
            let runtime = Runtime(applicationURL: bundle, process: process)
            if runtime.isCurrent() { matches.append(runtime) }
        }
        guard matches.count <= 1 else { throw WorkBuddyLocalStateError.untrustedRuntime }
        guard let result = matches.first else { throw WorkBuddyLocalStateError.untrustedRuntime }
        try requireAccess()
        return result
    }

    /// Reads one bounded same-account SQLite snapshot for the verified running app.
    ///
    /// Args:
    ///   runtime: Already verified WorkBuddy desktop process.
    ///   configuration: Query deadline, busy timeout and session limits.
    ///   home: User home containing WorkBuddy's native state.
    /// Returns:
    ///   Same-account non-deleted local conversations; cloud rows are excluded.
    /// Raises:
    ///   Error: Access, runtime identity, account scope, schema or snapshot consistency fails.
    static func sessions(runtime: Runtime, configuration: AgentNotificationConfiguration,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> [WorkBuddyNativeSession] {
        try requireAccess()
        guard runtime.isCurrent() else { throw WorkBuddyLocalStateError.untrustedRuntime }
        let result = try readSessions(home: home, configuration: configuration)
        try requireAccess()
        guard runtime.isCurrent() else { throw WorkBuddyLocalStateError.untrustedRuntime }
        return result
    }

    /// Finds one exact native conversation without returning another row as a fallback.
    ///
    /// Args:
    ///   sessionID: Native session identifier selected by the caller.
    ///   runtime: Verified running desktop app.
    ///   configuration: Query and resource bounds.
    ///   home: User home containing the same-account store.
    /// Returns:
    ///   The exact visible native row, or nil when it is absent or belongs to another account.
    /// Raises:
    ///   Error: Native identity, permissions or the state read failed.
    static func session(sessionID: String, runtime: Runtime, configuration: AgentNotificationConfiguration,
                        home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> WorkBuddyNativeSession? {
        guard WorkBuddyNativeSession.isValidID(sessionID) else { return nil }
        try requireAccess()
        guard runtime.isCurrent() else { throw WorkBuddyLocalStateError.untrustedRuntime }
        let result = try readSessions(home: home, configuration: configuration, sessionID: sessionID).first
        try requireAccess()
        guard runtime.isCurrent() else { throw WorkBuddyLocalStateError.untrustedRuntime }
        return result
    }

    /// Reads only the selected account UID from the desktop's shared authentication envelope.
    ///
    /// Args:
    ///   home: User home containing the product-specific shared account envelope.
    ///   configuration: Maximum accepted metadata file size.
    ///   accessCheck: Permission gate, replaceable for isolated fixtures.
    /// Returns:
    ///   The current native account UID, never any credential or alternative account record.
    /// Raises:
    ///   Error: Consent, file ownership, login state or the selected account is unavailable.
    static func currentUserID(home: URL, configuration: AgentNotificationConfiguration,
                              accessCheck: AccessCheck = requireAccess) throws -> String {
        try accessCheck()
        let directory = home.appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/Public/auth", isDirectory: true)
        try validateDirectoryTree(home: home, directory: directory)
        let file = directory.appendingPathComponent("workbuddy-desktop.info")
        guard logoutMarkerIsAbsent(file) else {
            throw WorkBuddyLocalStateError.accountUnavailable
        }
        struct AccountEnvelope: Decodable {
            struct Account: Decodable { let uid: String }
            let account: Account
        }
        let bytes = try readOwnedFile(file, maximumBytes: configuration.maximumRegistryFileBytes)
        guard let envelope = try? JSONDecoder().decode(AccountEnvelope.self, from: bytes) else {
            throw WorkBuddyLocalStateError.accountUnavailable
        }
        let uid = envelope.account.uid
        guard !uid.isEmpty, uid.utf8.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters,
              uid.utf8.allSatisfy({ (33...126).contains($0) }),
              logoutMarkerIsAbsent(file) else {
            throw WorkBuddyLocalStateError.accountUnavailable
        }
        try accessCheck()
        return uid
    }

    /// Validates an installed WorkBuddy bundle before an explicit user-initiated launch.
    ///
    /// Args:
    ///   url: Exact desktop application selected by the navigator.
    ///   configuration: Pinned Tencent publisher identity.
    /// Raises:
    ///   Error: Consent, bundle identity or the installed code signature cannot be verified.
    static func validateApplication(_ url: URL, configuration: AgentNotificationConfiguration) throws {
        try requireAccess()
        guard configuration.workBuddySigningTeamIdentifier == "FN2V63AD2J",
              AgentDesktopLauncherService.isValidApplication(at: url, bundleIdentifier: "com.tencent.workbuddy.mac") else {
            throw WorkBuddyLocalStateError.untrustedRuntime
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"com.tencent.workbuddy.mac\" and certificate leaf[subject.OU] = \"FN2V63AD2J\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            throw WorkBuddyLocalStateError.untrustedRuntime
        }
        try requireAccess()
    }

    /// Reads one transaction from the native database while preserving the selected account scope.
    ///
    /// Args:
    ///   home: Owning home containing the product's database and selected account envelope.
    ///   configuration: Busy, execution, row and text bounds.
    ///   sessionID: Optional exact native ID for navigation, independent of the background snapshot limit.
    ///   maximumSessions: Optional catalog bound independent of the inbox's active-session limit.
    ///   accessCheck: Permission gate, replaceable only by isolated fixtures.
    /// Returns:
    ///   Bounded local conversations belonging to the selected account or the native legacy empty scope.
    /// Raises:
    ///   Error: Account, file identity, SQLite schema, deadline or consent validation fails.
    static func readSessions(home: URL, configuration: AgentNotificationConfiguration, sessionID: String? = nil,
                             maximumSessions: Int? = nil,
                             accessCheck: @escaping AccessCheck = requireAccess) throws -> [WorkBuddyNativeSession] {
        try accessCheck()
        if let sessionID, !WorkBuddyNativeSession.isValidID(sessionID) { return [] }
        let rowLimit = maximumSessions ?? configuration.maximumSessions
        guard rowLimit > 0, rowLimit <= configuration.maximumWorkBuddyCatalogSessions else {
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        let directory = home.appendingPathComponent(".workbuddy", isDirectory: true)
        try validateDirectoryTree(home: home, directory: directory)
        let file = directory.appendingPathComponent("workbuddy.db")
        try validateDatabaseSiblings(file)
        if transactionSidecarsAreAbsent(file) {
            return try withClosedDatabaseSnapshot(file: file, home: home, configuration: configuration,
                accessCheck: accessCheck) { snapshotURI, expectedUID in
                try readSessionsSnapshot(home: home, configuration: configuration, sessionID: sessionID,
                    maximumSessions: maximumSessions, immutableSnapshotURI: snapshotURI,
                    expectedUserID: expectedUID, accessCheck: accessCheck)
            }
        }
        var journal = stat()
        var wal = stat()
        var sharedMemory = stat()
        guard lstat(file.path + "-journal", &journal) != 0, errno == ENOENT,
              lstat(file.path + "-wal", &wal) == 0,
              lstat(file.path + "-shm", &sharedMemory) == 0 else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        return try readSessionsSnapshot(home: home, configuration: configuration, sessionID: sessionID,
            maximumSessions: maximumSessions, immutableSnapshotURI: nil, expectedUserID: nil, accessCheck: accessCheck)
    }

    /// Queries native metadata using live WAL or an independently frozen, owned database copy.
    ///
    /// Args:
    ///   home: Native owner whose current account is rechecked around the transaction.
    ///   configuration: SQLite deadlines and bounded text/row policy.
    ///   sessionID: Optional exact native conversation identity.
    ///   maximumSessions: Optional larger search-catalog row limit.
    ///   immutableSnapshotURI: Internal URI for a verified private copy, never the live source.
    ///   expectedUserID: Exact account used to freeze the private copy, when one exists.
    ///   accessCheck: Permission and cancellation gate.
    /// Returns:
    ///   Native conversations belonging to the same selected account throughout the read.
    /// Raises:
    ///   Error: Metadata, file identity, account scope, schema or permission validation fails.
    private static func readSessionsSnapshot(home: URL, configuration: AgentNotificationConfiguration,
        sessionID: String?, maximumSessions: Int?, immutableSnapshotURI: String?, expectedUserID: String?,
        accessCheck: @escaping AccessCheck) throws -> [WorkBuddyNativeSession] {
        try accessCheck()
        if let sessionID, !WorkBuddyNativeSession.isValidID(sessionID) { return [] }
        let rowLimit = maximumSessions ?? configuration.maximumSessions
        guard rowLimit > 0, rowLimit <= configuration.maximumWorkBuddyCatalogSessions else {
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        let uid = try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)
        guard expectedUserID == nil || expectedUserID == uid else { throw WorkBuddyLocalStateError.snapshotChanged }
        let directory = home.appendingPathComponent(".workbuddy", isDirectory: true)
        try validateDirectoryTree(home: home, directory: directory)
        let file = directory.appendingPathComponent("workbuddy.db")
        let before = try checkedFileInfo(file)
        try validateDatabaseSiblings(file)
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkBuddyLocalStateError.unsafePath }
        defer { close(descriptor) }
        var opened = stat()
        var kernelPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(descriptor, &opened) == 0, isSafeRegularFile(opened),
              opened.st_dev == before.st_dev, opened.st_ino == before.st_ino,
              fcntl(descriptor, F_GETPATH, &kernelPath) == 0 else { throw WorkBuddyLocalStateError.unsafePath }
        // SQLite NOFOLLOW compares its full native path. Use the kernel's canonical spelling
        // for case-folded/APFS paths while retaining the checked descriptor and inode.
        let location = String(cString: kernelPath)
        let physical = try checkedFileInfo(URL(fileURLWithPath: location))
        guard physical.st_dev == opened.st_dev, physical.st_ino == opened.st_ino else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
            | (immutableSnapshotURI == nil ? 0 : SQLITE_OPEN_URI)
        guard sqlite3_open_v2(immutableSnapshotURI ?? location, &pointer, flags, nil) == SQLITE_OK,
              let database = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, configuration.workBuddyDatabaseBusyTimeoutMilliseconds)
        sqlite3_limit(database, SQLITE_LIMIT_LENGTH, Int32(clamping: configuration.maximumRegistryFileBytes))
        let budget = QueryBudget(configuration: configuration, accessCheck: accessCheck)
        sqlite3_progress_handler(database, configuration.workBuddyDatabaseProgressInterval, { context in
            guard let context else { return 1 }
            return Unmanaged<QueryBudget>.fromOpaque(context).takeUnretainedValue().shouldStop() ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
        defer {
            sqlite3_progress_handler(database, 0, nil, nil)
            withExtendedLifetime(budget) {}
        }
        guard sqlite3_exec(database, "BEGIN DEFERRED TRANSACTION", nil, nil, nil) == SQLITE_OK else {
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
        let required: Set<String> = ["id", "cwd", "user_id", "title", "custom_title", "status", "created_at",
                                     "updated_at", "last_activity_at", "deleted_at", "transport", "unread"]
        guard required.isSubset(of: try databaseColumns(database)) else { throw WorkBuddyLocalStateError.invalidSchema }
        let sql = """
            SELECT substr(id, 1, 129),
                   substr(COALESCE(NULLIF(custom_title, ''), title, ''), 1, ?),
                   substr(status, 1, ?), substr(cwd, 1, ?), updated_at,
                   COALESCE(last_activity_at, created_at), unread
              FROM sessions
             WHERE deleted_at IS NULL AND transport = 'local' AND (user_id = ? OR user_id = '')
                   \(sessionID == nil ? "" : "AND id = ?")
             ORDER BY CASE lower(status) WHEN 'working' THEN 0 WHEN 'planning' THEN 0
                        WHEN 'running' THEN 0 WHEN 'pending' THEN 1 ELSE 2 END,
                      COALESCE(last_activity_at, created_at) DESC, id DESC
             LIMIT ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw WorkBuddyLocalStateError.databaseReadFailed
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(clamping: configuration.maximumPreviewCharacters + 1))
        sqlite3_bind_int(statement, 2, Int32(AgentSessionMetadataValidation.maximumIdentifierCharacters + 1))
        sqlite3_bind_int(statement, 3, Int32(AgentSessionMetadataValidation.maximumWorkspaceCharacters + 1))
        _ = uid.withCString { sqlite3_bind_text(statement, 4, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        if let sessionID {
            _ = sessionID.withCString { sqlite3_bind_text(statement, 5, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_bind_int(statement, 6, 1)
        } else { sqlite3_bind_int(statement, 5, Int32(clamping: rowLimit)) }
        var result: [WorkBuddyNativeSession] = []
        while true {
            try accessCheck()
            guard !budget.shouldStop() else { throw WorkBuddyLocalStateError.databaseReadFailed }
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw WorkBuddyLocalStateError.databaseReadFailed }
            guard let id = textColumn(statement, index: 0), WorkBuddyNativeSession.isValidID(id),
                  let status = textColumn(statement, index: 2), !status.isEmpty,
                  status.utf8.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters,
                  let updated = timestamp(sqlite3_column_double(statement, 4)),
                  let activity = timestamp(sqlite3_column_double(statement, 5)) else { continue }
            let cwd = textColumn(statement, index: 3)
            let workspace = AgentSessionMetadataValidation.workspace(cwd)
            let title = String((textColumn(statement, index: 1) ?? "").prefix(configuration.maximumPreviewCharacters))
            let unreadValue = sqlite3_column_int64(statement, 6)
            let unread: Bool? = sqlite3_column_type(statement, 6) == SQLITE_INTEGER && (unreadValue == 0 || unreadValue == 1)
                ? unreadValue == 1 : nil
            result.append(.init(id: id, title: title, status: normalizeStatus(status), unread: unread,
                                updatedAt: updated, lastActivityAt: activity, workspacePath: workspace))
        }
        try accessCheck()
        let after = try checkedFileInfo(file)
        guard before.st_dev == after.st_dev, before.st_ino == after.st_ino else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        try validateDatabaseSiblings(file)
        guard uid == (try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)) else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        try accessCheck()
        return result
    }

    /// Freezes a bounded closed database without creating or deleting native SQLite sidecars.
    ///
    /// Args:
    ///   file: Owned native database with no journal, WAL or shared-memory file.
    ///   home: Native account owner whose selected identity remains unchanged.
    ///   configuration: Maximum snapshot bytes and native account read bounds.
    ///   accessCheck: Permission and cancellation gate before and after every I/O phase.
    ///   body: Query bound to the same selected account and performed only against the private immutable copy.
    /// Returns:
    ///   Query output after verifying that the original database and account stayed unchanged.
    /// Raises:
    ///   Error: The native source changes, exceeds the bound, or cannot be copied and queried safely.
    private static func withClosedDatabaseSnapshot<T>(file: URL, home: URL,
        configuration: AgentNotificationConfiguration, accessCheck: AccessCheck,
        body: (String, String) throws -> T) throws -> T {
        try accessCheck()
        let uid = try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)
        let before = try checkedFileInfo(file)
        guard before.st_size > 0, before.st_size <= configuration.maximumWorkBuddyDatabaseSnapshotBytes,
              transactionSidecarsAreAbsent(file) else { throw WorkBuddyLocalStateError.snapshotChanged }
        let data = try readOwnedFile(file, maximumBytes: Int(before.st_size))
        try accessCheck()
        guard data.count == before.st_size, sameMetadataFile(before, try checkedFileInfo(file)),
              transactionSidecarsAreAbsent(file),
              uid == (try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)) else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("mytype-workbuddy-metadata-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try manager.removeItem(at: directory) }
            catch { DebugFileLogger.log("agent catalog provider=workbuddy snapshot_cleanup_failed=true") }
        }
        let snapshot = directory.appendingPathComponent("metadata.sqlite")
        try data.write(to: snapshot, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.path)
        let descriptor = open(snapshot.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkBuddyLocalStateError.unsafePath }
        defer { close(descriptor) }
        var info = stat()
        var kernelPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(descriptor, &info) == 0, isSafeRegularFile(info),
              fcntl(descriptor, F_GETPATH, &kernelPath) == 0 else { throw WorkBuddyLocalStateError.unsafePath }
        let uri = URL(fileURLWithPath: String(cString: kernelPath)).absoluteString + "?mode=ro&immutable=1"
        try accessCheck()
        let result = try body(uri, uid)
        try accessCheck()
        guard sameMetadataFile(before, try checkedFileInfo(file)), transactionSidecarsAreAbsent(file),
              uid == (try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)) else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        return result
    }

    /// Checks complete native transaction-sidecar absence without following any item or guessing after errors.
    ///
    /// Args:
    ///   database: Native main database.
    /// Returns:
    ///   True only when every sidecar lookup explicitly reports ENOENT.
    private static func transactionSidecarsAreAbsent(_ database: URL) -> Bool {
        for suffix in ["-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(database.path + suffix, &info) == 0 || errno != ENOENT { return false }
        }
        return true
    }

    /// Matches the stable native identity and revision surrounding an immutable private copy.
    ///
    /// Args:
    ///   before: Original owned database metadata.
    ///   after: Current metadata obtained without following a link.
    /// Returns:
    ///   True when no ownership, size, identity or nanosecond timestamp changed.
    private static func sameMetadataFile(_ before: stat, _ after: stat) -> Bool {
        isSafeRegularFile(after) && before.st_dev == after.st_dev && before.st_ino == after.st_ino
            && before.st_size == after.st_size && before.st_uid == after.st_uid && before.st_mode == after.st_mode
            && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
            && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
            && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec
            && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    /// Reads bounded current-turn visible reply evidence, returning nil on an unavailable or changing history.
    ///
    /// Args:
    ///   session: Same-account native row from the current snapshot.
    ///   home: Owning home containing native project histories.
    ///   configuration: Tail and visible text limits.
    /// Returns:
    ///   Correlated user and assistant evidence, without reasoning or tool output payloads.
    static func transcript(session: WorkBuddyNativeSession, home: URL,
                           configuration: AgentNotificationConfiguration) -> WorkBuddyTranscriptEvidence? {
        try? readTranscript(session: session, home: home, configuration: configuration)
    }

    /// Reads a stable newline-complete history tail beneath the native project mapping.
    ///
    /// Args:
    ///   session: Exact native ID and stored workspace used only for directory mapping.
    ///   home: Owning home containing the native history tree.
    ///   configuration: Maximum retained bytes and visible characters.
    ///   accessCheck: Permission gate, replaceable for isolated fixtures.
    /// Returns:
    ///   Current-turn evidence, or nil when the bounded tail does not contain its actual user record.
    /// Raises:
    ///   Error: Account scope, path ownership, cancellation or file consistency fails.
    static func readTranscript(session: WorkBuddyNativeSession, home: URL,
                               configuration: AgentNotificationConfiguration,
                               accessCheck: AccessCheck = requireAccess) throws -> WorkBuddyTranscriptEvidence? {
        try accessCheck()
        guard WorkBuddyNativeSession.isValidID(session.id), let workspace = session.workspacePath,
              workspace.hasPrefix("/"), let slug = projectSlug(workspace) else { return nil }
        let uid = try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)
        let directory = home.appendingPathComponent(".workbuddy/projects", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
        try validateDirectoryTree(home: home, directory: directory)
        let file = directory.appendingPathComponent(session.id + ".jsonl")
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkBuddyLocalStateError.unsafePath }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, isSafeRegularFile(before), before.st_size >= 0 else {
            throw WorkBuddyLocalStateError.unsafePath
        }
        let maximum = configuration.maximumTranscriptTailBytes
        guard maximum > 0 else { return nil }
        let size = min(before.st_size, off_t(maximum))
        let offset = before.st_size - size
        var bytes = [UInt8](repeating: 0, count: Int(size))
        var count = 0
        while count < bytes.count {
            try accessCheck()
            let amount = bytes.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress!.advanced(by: count), $0.count - count, offset + off_t(count))
            }
            if amount < 0, errno == EINTR { continue }
            guard amount > 0 else { throw WorkBuddyLocalStateError.snapshotChanged }
            count += amount
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, isSafeRegularFile(after), before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        let pathInfo = try checkedFileInfo(file)
        guard before.st_dev == pathInfo.st_dev, before.st_ino == pathInfo.st_ino else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        let result = try parseTranscript(Data(bytes), configuration: configuration, startsAtLineBoundary: offset == 0,
                                         accessCheck: accessCheck)
        guard uid == (try currentUserID(home: home, configuration: configuration, accessCheck: accessCheck)) else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        try accessCheck()
        return result
    }

    /// Correlates only newline-complete current-turn records and visible assistant output text.
    ///
    /// Args:
    ///   data: Already bounded native JSONL bytes.
    ///   configuration: Message and preview limits.
    ///   startsAtLineBoundary: False when the first bytes may be a truncated prior record.
    ///   accessCheck: Permission and cancellation gate between records.
    /// Returns:
    ///   A complete user-turn boundary with its latest same-request assistant and unresolved tool IDs.
    /// Raises:
    ///   Error: Consent is revoked or the supplied buffer exceeds its byte bound.
    static func parseTranscript(_ data: Data, configuration: AgentNotificationConfiguration,
                                startsAtLineBoundary: Bool = true,
                                accessCheck: AccessCheck = requireAccess) throws -> WorkBuddyTranscriptEvidence? {
        try accessCheck()
        guard data.count <= configuration.maximumTranscriptTailBytes else { throw WorkBuddyLocalStateError.unsafePath }
        var requestID: String?
        var userID: String?
        var userDate: Date?
        var assistantID: String?
        var assistantDate: Date?
        var assistantStatus: String?
        var visibleText = ""
        var tools: Set<String> = []
        var start = data.startIndex
        if !startsAtLineBoundary {
            guard let newline = data[start...].firstIndex(of: 10) else { return nil }
            start = data.index(after: newline)
        }
        while start < data.endIndex, let newline = data[start...].firstIndex(of: 10) {
            try accessCheck()
            defer { start = data.index(after: newline) }
            guard newline > start else { continue }
            guard let record = try? JSONSerialization.jsonObject(with: data[start..<newline]) as? [String: Any] else {
                return nil
            }
            if record["type"] as? String == "message", record["role"] as? String == "user",
               ((record["providerData"] as? [String: Any])?["conversationRequestId"] as? String) != requestID {
                requestID = nil; userID = nil; userDate = nil
                assistantID = nil; assistantDate = nil; assistantStatus = nil; visibleText = ""; tools.removeAll()
            }
            guard let type = record["type"] as? String,
                  let provider = record["providerData"] as? [String: Any],
                  let nativeRequest = boundedIdentifier(provider["conversationRequestId"] as? String) else { continue }
            if type == "message", record["role"] as? String == "user" {
                // Only an explicit user record establishes a turn boundary; an assistant's request ID cannot.
                guard provider["startsNewUserRequest"] as? Bool == true,
                      let id = boundedIdentifier(record["id"] as? String),
                      let date = timestamp(record["timestamp"]) else { continue }
                requestID = nativeRequest; userID = id; userDate = date
                assistantID = nil; assistantDate = nil; assistantStatus = nil; visibleText = ""; tools.removeAll()
                continue
            }
            guard nativeRequest == requestID else { continue }
            if type == "function_call", let callID = boundedIdentifier(record["callId"] as? String) {
                tools.insert(callID)
                guard tools.count <= configuration.maximumRegistryEntries else { return nil }
                // A later tool call invalidates the prior apparent final message for this request.
                assistantID = nil; assistantDate = nil; assistantStatus = nil; visibleText = ""
            } else if type == "function_call_result", let callID = boundedIdentifier(record["callId"] as? String),
                      let status = record["status"] as? String,
                      ["completed", "failed", "error", "cancelled", "canceled"].contains(status.lowercased()) {
                tools.remove(callID)
            } else if type == "reasoning" {
                assistantID = nil; assistantDate = nil; assistantStatus = nil; visibleText = ""
            } else if type == "message", record["role"] as? String == "assistant",
                      let id = boundedIdentifier(record["id"] as? String),
                      let date = timestamp(record["timestamp"]), let userDate, date >= userDate {
                assistantID = id; assistantDate = date
                let internalMessage = provider["hookEvent"] != nil || provider["modLog"] as? Bool == true
                    || provider["contentFilterNotice"] as? Bool == true
                    || (provider["agent"] as? String)?.lowercased() == "compact"
                assistantStatus = internalMessage ? nil : (record["status"] as? String)?.lowercased()
                visibleText = internalMessage ? "" : outputText(record["content"], maximum: configuration.maximumPreviewCharacters)
            }
        }
        try accessCheck()
        guard let requestID, let userID, let userDate else { return nil }
        return .init(requestID: requestID, userMessageID: userID, userTimestamp: userDate,
                     assistantMessageID: assistantID, assistantTimestamp: assistantDate, text: visibleText,
                     assistantStatus: assistantStatus, pendingRequests: [],
                     hasUnsettledTools: !tools.isEmpty || data[start...].contains(where: { ![9, 10, 13, 32].contains($0) }),
                     hasUserTurnBoundary: true)
    }

    /// Reproduces WorkBuddy's native workspace-to-project-directory mapping.
    ///
    /// Args:
    ///   workspacePath: Native stored workspace string, never used as a read destination.
    /// Returns:
    ///   One bounded directory component using the native UTF-8 truncation and DJB2 suffix contract.
    static func projectSlug(_ workspacePath: String) -> String? {
        var normalized = ""
        var previousSeparator = true
        for scalar in workspacePath.unicodeScalars {
            let separator = scalar == "/" || scalar == "\\" || scalar == ":" || scalar == "-"
            if separator {
                if !previousSeparator { normalized.append("-") }
            } else {
                normalized.unicodeScalars.append(scalar)
            }
            previousSeparator = separator
        }
        if normalized.hasSuffix("-") { normalized.removeLast() }
        guard !normalized.isEmpty, normalized != ".", normalized != ".." else { return nil }
        if normalized.utf8.count <= 255 { return normalized }
        var prefix = ""
        var byteCount = 0
        for scalar in normalized.unicodeScalars {
            let part = String(scalar)
            guard byteCount + part.utf8.count <= 180 else { break }
            prefix.append(part)
            byteCount += part.utf8.count
        }
        var hash: UInt32 = 5_381
        for byte in normalized.utf8 { hash = (hash &* 33) ^ UInt32(byte) }
        return prefix + "-" + String(hash, radix: 36)
    }

    /// Checks every native metadata directory component without following symlinks.
    ///
    /// Args:
    ///   home: Owning user's expected data root.
    ///   directory: Native metadata directory beneath that root.
    /// Raises:
    ///   WorkBuddyLocalStateError: A component escapes home, is linked or is writable by another user.
    static func validateDirectoryTree(home: URL, directory: URL) throws {
        let root = home.standardizedFileURL
        let target = directory.standardizedFileURL
        guard target.path.hasPrefix(root.path + "/"),
              AgentHandoffDeliveryService.isOwnedItem(root, kind: mode_t(S_IFDIR), privatePermissions: false) else {
            throw WorkBuddyLocalStateError.unsafePath
        }
        var current = root
        for component in target.path.dropFirst(root.path.count + 1).split(separator: "/") {
            current.appendPathComponent(String(component), isDirectory: true)
            guard AgentHandoffDeliveryService.isOwnedItem(current, kind: mode_t(S_IFDIR), privatePermissions: false) else {
                throw WorkBuddyLocalStateError.unsafePath
            }
        }
    }

    /// Reads a bounded, same-user regular metadata file without following symlinks or waiting on a pipe.
    ///
    /// Args:
    ///   file: File beneath an independently validated directory tree.
    ///   maximumBytes: Maximum retained file size.
    /// Returns:
    ///   Stable file bytes, never logged or persisted by this reader.
    /// Raises:
    ///   WorkBuddyLocalStateError: Type, ownership, permissions, size or read stability fails.
    static func readOwnedFile(_ file: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes > 0, maximumBytes < Int.max else { throw WorkBuddyLocalStateError.unsafePath }
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkBuddyLocalStateError.unsafePath }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_uid == getuid(), before.st_mode & S_IFMT == S_IFREG,
              before.st_mode & 0o022 == 0, before.st_size >= 0, before.st_size <= maximumBytes else {
            throw WorkBuddyLocalStateError.unsafePath
        }
        var buffer = [UInt8](repeating: 0, count: maximumBytes + 1)
        var count = 0
        while count < buffer.count {
            let amount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!.advanced(by: count), $0.count - count)
            }
            if amount < 0, errno == EINTR { continue }
            guard amount >= 0 else { throw WorkBuddyLocalStateError.unsafePath }
            if amount == 0 { break }
            count += amount
        }
        var after = stat()
        guard count <= maximumBytes, fstat(descriptor, &after) == 0, isSafeRegularFile(after),
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw WorkBuddyLocalStateError.snapshotChanged }
        let pathInfo = try checkedFileInfo(file)
        guard pathInfo.st_dev == before.st_dev, pathInfo.st_ino == before.st_ino else {
            throw WorkBuddyLocalStateError.snapshotChanged
        }
        return Data(buffer.prefix(count))
    }

    /// Holds the monotonic deadline and privacy callback for SQLite's synchronous progress hook.
    private final class QueryBudget {
        let expiresAt: TimeInterval
        let accessCheck: AccessCheck

        /// Captures the caller's bounded native metadata query policy.
        ///
        /// Args:
        ///   configuration: Maximum continuous query duration.
        ///   accessCheck: Permission and cancellation gate invoked by SQLite.
        init(configuration: AgentNotificationConfiguration, accessCheck: @escaping AccessCheck) {
            expiresAt = ProcessInfo.processInfo.systemUptime + configuration.workBuddyDatabaseQueryTimeoutSeconds
            self.accessCheck = accessCheck
        }

        /// Checks cancellation, consent and the monotonic query deadline without throwing across C.
        ///
        /// Returns:
        ///   True when SQLite must interrupt the current read.
        func shouldStop() -> Bool {
            guard ProcessInfo.processInfo.systemUptime < expiresAt else { return true }
            do { try accessCheck(); return false } catch { return true }
        }
    }

    /// Verifies a native regular file through lstat without opening linked or device paths.
    ///
    /// Args:
    ///   file: Native metadata or history file under a separately validated directory.
    /// Returns:
    ///   Same-user non-linked regular file identity.
    /// Raises:
    ///   WorkBuddyLocalStateError: The file is missing, linked, shared-writable or not regular.
    private static func checkedFileInfo(_ file: URL) throws -> stat {
        var info = stat()
        guard lstat(file.path, &info) == 0, isSafeRegularFile(info) else { throw WorkBuddyLocalStateError.unsafePath }
        return info
    }

    /// Treats every logout marker type, including a dangling link, as an unavailable account.
    ///
    /// Args:
    ///   authenticationFile: Exact product-selected native account envelope.
    /// Returns:
    ///   True only when the kernel confirms that no logout marker exists.
    private static func logoutMarkerIsAbsent(_ authenticationFile: URL) -> Bool {
        var info = stat()
        return lstat(authenticationFile.path + ".logged-out", &info) != 0 && errno == ENOENT
    }

    /// Checks the native data-file ownership and POSIX mode policy.
    ///
    /// Args:
    ///   info: Kernel file metadata obtained without following a link.
    /// Returns:
    ///   True for a current-user regular file that other accounts cannot change.
    private static func isSafeRegularFile(_ info: stat) -> Bool {
        info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o022 == 0
    }

    /// Rejects linked or foreign-owned existing SQLite sidecars while retaining live WAL visibility.
    ///
    /// Args:
    ///   database: Validated native main database file.
    /// Raises:
    ///   WorkBuddyLocalStateError: An existing journal, WAL or shared-memory item is unsafe.
    private static func validateDatabaseSiblings(_ database: URL) throws {
        for suffix in ["-wal", "-shm", "-journal"] {
            let file = URL(fileURLWithPath: database.path + suffix)
            var info = stat()
            if lstat(file.path, &info) == 0 {
                guard isSafeRegularFile(info) else { throw WorkBuddyLocalStateError.unsafePath }
            } else if errno != ENOENT { throw WorkBuddyLocalStateError.unsafePath }
        }
    }

    /// Introspects only the native sessions schema, bounded by SQLite's execution deadline.
    ///
    /// Args:
    ///   database: Read-only current-account metadata connection.
    /// Returns:
    ///   Native sessions column names.
    /// Raises:
    ///   WorkBuddyLocalStateError: Schema introspection fails or returns no usable table.
    private static func databaseColumns(_ database: OpaquePointer) throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(sessions)", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw WorkBuddyLocalStateError.databaseReadFailed }
        defer { sqlite3_finalize(statement) }
        var columns: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return columns }
            guard step == SQLITE_ROW else { throw WorkBuddyLocalStateError.databaseReadFailed }
            if let column = textColumn(statement, index: 1) { columns.insert(column) }
        }
    }

    /// Reads exactly one UTF-8 metadata field rather than a whole native row or SQLite error body.
    ///
    /// Args:
    ///   statement: Current metadata row.
    ///   index: Projected text field position.
    /// Returns:
    ///   Valid UTF-8 text, or nil for SQL NULL or invalid byte sequences.
    private static func textColumn(_ statement: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, index) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index))), encoding: .utf8)
    }

    /// Interprets native millisecond timestamps without accepting non-finite or pre-epoch values.
    ///
    /// Args:
    ///   milliseconds: Native database or history timestamp.
    /// Returns:
    ///   A valid date, or nil for an unusable timestamp.
    private static func timestamp(_ milliseconds: Double) -> Date? {
        guard milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    /// Rejects missing timestamps and JSON booleans before decoding a native JSONL date.
    ///
    /// Args:
    ///   value: Timestamp field from one bounded native JSON object.
    /// Returns:
    ///   A native millisecond date, or nil for another JSON type.
    private static func timestamp(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return timestamp(number.doubleValue)
    }

    /// Bounds opaque message, turn and tool identifiers used only for in-memory correlation.
    ///
    /// Args:
    ///   value: Native opaque identity field.
    /// Returns:
    ///   A nonempty bounded printable ASCII identity, or nil.
    private static func boundedIdentifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= AgentSessionMetadataValidation.maximumIdentifierCharacters,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return value
    }

    /// Copies only visible output-text blocks, excluding reasoning and every tool payload field.
    ///
    /// Args:
    ///   content: Native assistant content blocks.
    ///   maximum: Maximum retained visible characters.
    /// Returns:
    ///   A bounded visible reply preview.
    private static func outputText(_ content: Any?, maximum: Int) -> String {
        guard maximum > 0, let blocks = content as? [[String: Any]] else { return "" }
        var result = ""
        for block in blocks where result.count < maximum {
            guard block["type"] as? String == "output_text", let text = block["text"] as? String,
                  !text.contains("\0") else { continue }
            if !result.isEmpty { result.append("\n") }
            result.append(contentsOf: text.prefix(max(0, maximum - result.count)))
        }
        return String(result.prefix(maximum))
    }

    /// Maps native legacy activity aliases while preserving interrupted states as interrupted evidence.
    ///
    /// Args:
    ///   value: Bounded stored native status.
    /// Returns:
    ///   Canonical status where the shipped native mapping is unambiguous, otherwise the lowercased value.
    private static func normalizeStatus(_ value: String) -> String {
        let lower = value.lowercased()
        switch lower {
        case "planning", "preparing", "connecting": return "planning"
        case "working", "running", "tool_start", "tool_end", "handoff", "summarizing", "waiting_team_members",
             "model_requesting", "model_streaming", "model_done", "tool_executing": return "working"
        case "pending", "idle", "await_input", "awaitinput", "waiting_input", "waiting_user_input", "connected": return "pending"
        case "completed", "done": return "completed"
        default: return lower
        }
    }

    /// Rejects reads after permission withdrawal or task cancellation.
    ///
    /// Raises:
    ///   Error: The observer was cancelled or local conversation access was revoked.
    static func requireAccess() throws {
        try Task.checkCancellation()
        try AgentSessionPrivacy.requireAccess()
    }

    /// Checks the installed and live main executable against Tencent's exact app signing identity.
    ///
    /// Args:
    ///   process: Same-user kernel process at the expected desktop executable path.
    ///   signingTeam: Packaged Tencent publisher identity.
    /// Returns:
    ///   True only for valid running and installed Tencent WorkBuddy code.
    private static func trustedProcess(_ process: AgentIndexProcessIdentity, signingTeam: String) -> Bool {
        guard signingTeam == "FN2V63AD2J" else { return false }
        let expression = "anchor apple generic and identifier \"com.tencent.workbuddy.mac\" and certificate leaf[subject.OU] = \"\(signingTeam)\""
        var requirement: SecRequirement?
        var dynamic: SecCode?
        var installed: SecStaticCode?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: process.pid] as CFDictionary, [], &dynamic) == errSecSuccess,
              let dynamic, SecCodeCheckValidity(dynamic, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(dynamic, [], &installed) == errSecSuccess, let installed,
              SecStaticCodeCheckValidity(installed, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            return false
        }
        return AgentIndexProcessIdentity.read(pid: process.pid) == process
    }
}
