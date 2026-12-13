import Darwin
import Foundation
import SQLite3

enum AgentSessionOpenCapability: String, Codable, Sendable {
    case codexDeepLink
    case chatGPTConversation
    case claudeNativeDeepLink
    case antigravityLocalNavigation
    case workBuddyNativeNavigation
    case unsupported
}

struct AgentSessionDescriptor: Codable, Equatable, Identifiable, Sendable {
    let sessionID: String
    let application: AgentDesktopApplication
    let title: String
    let workspacePath: String?
    let updatedAt: TimeInterval
    let matchTexts: [String]
    let openCapability: AgentSessionOpenCapability
    let engineSessionID: String?
    let transcriptPath: String?

    /// Creates a native conversation descriptor with an optional transcript identity.
    ///
    /// Args:
    ///   sessionID: Stable native Desktop conversation identifier.
    ///   application: Desktop application that owns the conversation.
    ///   title: Native user-facing title, kept verbatim; empty when no title is available.
    ///   workspacePath: Optional native workspace metadata, never a matching key.
    ///   updatedAt: Native activity timestamp in seconds.
    ///   matchTexts: Existing metadata labels used for explicit title matching.
    ///   openCapability: Verified navigation capability of the owning application.
    ///   engineSessionID: Optional CLI transcript UUID linked by native metadata.
    ///   transcriptPath: Optional exact transcript location recorded by the owning agent.
    init(
        sessionID: String, application: AgentDesktopApplication, title: String,
        workspacePath: String?, updatedAt: TimeInterval, matchTexts: [String],
        openCapability: AgentSessionOpenCapability, engineSessionID: String? = nil,
        transcriptPath: String? = nil
    ) {
        self.sessionID = sessionID
        self.application = application
        // The ChatGPT catalog uses its own UUID when the conversation has no title yet.
        self.title = application == .codex && openCapability == .chatGPTConversation && title == sessionID ? "" : title
        self.workspacePath = workspacePath
        self.updatedAt = updatedAt
        self.matchTexts = matchTexts
        self.openCapability = openCapability
        self.engineSessionID = engineSessionID
        self.transcriptPath = transcriptPath
    }

    var isChatGPTConversation: Bool { application == .codex && openCapability == .chatGPTConversation }

    /// Distinguishes ChatGPT history from Codex sessions shown in the same desktop application.
    var id: String {
        isChatGPTConversation ? "chatgpt:" + sessionID.lowercased() : application.rawValue + ":" + sessionID
    }

    var sourceDisplayName: String { isChatGPTConversation ? "ChatGPT" : application.displayName }

    /// ChatGPT conversation URL assembled from its exact, hyphenated server UUID.
    var chatGPTConversationURL: URL? {
        guard isChatGPTConversation, let uuid = UUID(uuidString: sessionID),
              uuid.uuidString.lowercased() == sessionID.lowercased() else { return nil }
        return URL(string: "https://chatgpt.com/c/" + uuid.uuidString.lowercased())
    }

    /// Renders an unnamed conversation without persisting or matching a translated placeholder.
    ///
    /// Args:
    ///   title: Native or user-assigned title; an empty string means unnamed.
    ///   language: Current interface language, observed by the presenting view.
    ///
    /// Returns:
    ///   The original title or a localized display-only label.
    static func displayTitle(_ title: String, language: AppLanguage) -> String {
        title.isEmpty ? (language == .zh ? "未命名会话" : "Untitled conversation") : title
    }

    // Navigation is supported by the matching app; acceptance is not a GUI location receipt.
    var canOpenExistingConversation: Bool {
        switch (application, openCapability) {
        case (.codex, .chatGPTConversation): return chatGPTConversationURL != nil
        case (.codex, .codexDeepLink), (.claudeCode, .claudeNativeDeepLink),
             (.antigravity, .antigravityLocalNavigation), (.workBuddy, .workBuddyNativeNavigation): return true
        default: return false
        }
    }
}

struct AgentSessionCatalogSnapshot: Equatable, Sendable {
    let sessions: [AgentSessionDescriptor]
    let unavailableApplications: [AgentDesktopApplication]
    let absentApplications: [AgentDesktopApplication]

    /// Distinguishes an unused provider from a catalog that exists but could not be read.
    ///
    /// Args:
    ///   sessions: Native conversations available for exact identity mapping.
    ///   unavailableApplications: Providers without a readable catalog or supported opening route.
    ///   absentApplications: Providers with no local native metadata yet.
    init(sessions: [AgentSessionDescriptor], unavailableApplications: [AgentDesktopApplication],
         absentApplications: [AgentDesktopApplication] = []) {
        self.sessions = sessions
        self.unavailableApplications = unavailableApplications
        self.absentApplications = absentApplications
    }
}

enum AgentSessionCatalogError: Error, Equatable {
    case metadataUnavailable
    case incompatibleSchema
    case databaseReadFailed
    case metadataReadFailed
}

final class AgentSessionCatalog: @unchecked Sendable {
    typealias SessionLoader = @Sendable () throws -> [AgentSessionDescriptor]
    static let shared = AgentSessionCatalog()

    private let accessCheck: @Sendable () throws -> Void
    private let codexLoader: SessionLoader
    private let workHistoryLoader: SessionLoader
    private let claudeLoader: SessionLoader
    private let workBuddyLoader: SessionLoader
    private let antigravityLoader: SessionLoader

    /// Creates independent metadata providers without starting a desktop agent.
    ///
    /// Args:
    ///   accessCheck: Current session permission, checked before and after each metadata provider.
    ///   codexLoader: Optional metadata reader for isolated fixtures.
    ///   claudeLoader: Optional native Desktop metadata reader for isolated fixtures.
    ///   workBuddyLoader: Optional current-account WorkBuddy metadata reader for isolated fixtures.
    ///   antigravityLoader: Optional owned native-log candidate reader for isolated fixtures.
    ///   workHistoryLoader: Account-scoped Work title reader used only for activity navigation.
    init(accessCheck: @escaping @Sendable () throws -> Void = { try AgentSessionPrivacy.requireAccess() },
         codexLoader: SessionLoader? = nil, claudeLoader: SessionLoader? = nil,
         workBuddyLoader: SessionLoader? = nil, antigravityLoader: SessionLoader? = nil,
         workHistoryLoader: @escaping SessionLoader = { try ChatGPTDesktopActivityCatalog.desktop().workHistory() }) {
        self.accessCheck = accessCheck
        self.codexLoader = codexLoader ?? { try CodexMetadataSessionCatalog().loadSessions() }
        self.workHistoryLoader = workHistoryLoader
        self.claudeLoader = claudeLoader ?? { try ClaudeCodeSessionCatalog().loadSessions() }
        self.workBuddyLoader = workBuddyLoader ?? {
            try WorkBuddySessionCatalog(configuration: AgentNotificationConfiguration.bundled()).loadSessions()
        }
        self.antigravityLoader = antigravityLoader ?? { try AntigravitySessionCatalog().loadSessions() }
    }

    /// Collects native conversations independently of whether they have a display title.
    /// Work titles are navigation-only. Handoff and new-task catalogs must not treat them as Codex transcripts.
    ///
    /// Returns:
    ///   Metadata candidates and applications lacking a reliable existing-chat opening route.
    ///
    /// Raises:
    ///   AgentSessionPrivacyError: Local session access is absent or was withdrawn during discovery.
    ///   CancellationError: The containing routing task was cancelled.
    func loadSessions(includingChatGPTWork: Bool = false) throws -> AgentSessionCatalogSnapshot {
        try accessCheck()
        try Task.checkCancellation()
        var sessions: [AgentSessionDescriptor] = []
        var unavailable: [AgentDesktopApplication] = []
        var absent: [AgentDesktopApplication] = []
        do {
            sessions += try codexLoader().filter { $0.application == .codex }
        } catch is CancellationError {
            throw CancellationError()
        } catch AgentSessionCatalogError.metadataUnavailable {
            unavailable.append(.codex)
            absent.append(.codex)
        } catch {
            unavailable.append(.codex)
            DebugFileLogger.log("agent catalog provider=codex available=false error_code=\((error as NSError).code)")
        }
        try accessCheck()
        try Task.checkCancellation()
        do {
            let nativeSessions = try claudeLoader().filter { $0.application == .claudeCode }
            sessions += nativeSessions
            if nativeSessions.contains(where: { !$0.canOpenExistingConversation }) {
                unavailable.append(.claudeCode)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch AgentSessionCatalogError.metadataUnavailable {
            unavailable.append(.claudeCode)
            absent.append(.claudeCode)
        } catch {
            // Native metadata is optional; a failed provider must not hide Codex candidates.
            unavailable.append(.claudeCode)
            DebugFileLogger.log("agent catalog provider=claude available=false error_code=\((error as NSError).code)")
        }
        try accessCheck()
        try Task.checkCancellation()
        do {
            let nativeSessions = try workBuddyLoader().filter { $0.application == .workBuddy }
            sessions += nativeSessions
            if nativeSessions.contains(where: { !$0.canOpenExistingConversation }) {
                unavailable.append(.workBuddy)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch AgentSessionCatalogError.metadataUnavailable {
            unavailable.append(.workBuddy)
            absent.append(.workBuddy)
        } catch WorkBuddyLocalStateError.accountUnavailable {
            unavailable.append(.workBuddy)
            absent.append(.workBuddy)
        } catch {
            unavailable.append(.workBuddy)
            DebugFileLogger.log("agent catalog provider=workbuddy available=false error_code=\((error as NSError).code)")
        }
        try accessCheck()
        try Task.checkCancellation()
        do {
            sessions += try antigravityLoader().filter { $0.application == .antigravity }
        } catch is CancellationError { throw CancellationError() }
        catch AgentSessionCatalogError.metadataUnavailable {
            unavailable.append(.antigravity)
            absent.append(.antigravity)
        } catch {
            unavailable.append(.antigravity)
            DebugFileLogger.log("agent catalog provider=antigravity available=false error_code=\((error as NSError).code)")
        }
        try accessCheck()
        try Task.checkCancellation()
        if includingChatGPTWork {
            do {
                sessions += try workHistoryLoader().filter { $0.isChatGPTConversation && $0.canOpenExistingConversation }
            } catch is CancellationError { throw CancellationError() }
            catch let error as AgentSessionPrivacyError { throw error }
            catch AgentSessionCatalogError.metadataUnavailable { /* Optional desktop catalog. */ }
            catch {
                DebugFileLogger.log("agent catalog provider=chatgpt available=false error_code=\((error as NSError).code)")
            }
            try accessCheck()
            try Task.checkCancellation()
        }
        var unique: [String: AgentSessionDescriptor] = [:]
        for session in sessions {
            if let previous = unique[session.id], previous.updatedAt >= session.updatedAt { continue }
            unique[session.id] = session
        }
        return AgentSessionCatalogSnapshot(
            sessions: unique.values.sorted {
                $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
            },
            unavailableApplications: unavailable, absentApplications: absent
        )
    }
}

struct AgentSessionMetadataValidation {
    static let maximumIdentifierCharacters = 256
    static let maximumClaudeNativeIdentifierSuffixCharacters = 64
    static let maximumWorkspaceCharacters = 4096

    /// Validates identifiers used as one public navigation path component.
    ///
    /// Args:
    ///   value: Identifier from a metadata source.
    ///
    /// Returns:
    ///   Whether the non-empty identifier contains only ASCII letters, digits, dashes or underscores.
    static func isValidIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.count <= maximumIdentifierCharacters && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// Validates an exact native Code identity accepted by Claude's continue entry point.
    ///
    /// Args:
    ///   value: Native metadata session identifier, never a CLI resume identifier.
    ///
    /// Returns:
    ///   Whether the identifier has the native prefix and a bounded ASCII suffix.
    static func isValidClaudeNativeIdentifier(_ value: String) -> Bool {
        let prefix = "local_"
        guard value.hasPrefix(prefix) else { return false }
        let suffix = value.dropFirst(prefix.count)
        return !suffix.isEmpty && suffix.utf8.count <= maximumClaudeNativeIdentifierSuffixCharacters
            && suffix.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
    }

    /// Keeps genuine non-empty titles rather than manufacturing names from messages or paths.
    ///
    /// Args:
    ///   value: Optional user-facing title.
    ///   maximumCharacters: Maximum accepted title length.
    ///
    /// Returns:
    ///   Trimmed title, or nil for missing, oversized or invalid metadata.
    static func title(_ value: String?, maximumCharacters: Int) -> String? {
        guard let value, value.count <= maximumCharacters, !value.contains("\0") else { return nil }
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    /// Accepts absolute local workspace metadata without requiring the old folder to still exist.
    ///
    /// Args:
    ///   value: Optional absolute directory recorded by the agent.
    ///
    /// Returns:
    ///   Standardized local path, or nil for malformed metadata.
    static func workspace(_ value: String?) -> String? {
        guard let value, value.hasPrefix("/"), value.count <= maximumWorkspaceCharacters,
              !value.contains("\0") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL.path
    }
}

final class CodexMetadataSessionCatalog: @unchecked Sendable {
    struct Configuration: Sendable {
        var maximumSessions = 2000
        var maximumDatabaseRows = 2000
        var maximumDirectoryEntries = 1000
        var maximumIndexBytes = 2 * 1024 * 1024
        var maximumIndexLineBytes = 16 * 1024
        var maximumIndexRecords = 10000
        var maximumTitleCharacters = 512
        var databaseBusyTimeoutMilliseconds: Int32 = 150
        var databaseQueryTimeout: TimeInterval = 1
        var maximumDatabaseSnapshotBytes = 64 * 1024 * 1024
        var millisecondsPerSecond: Double = 1000
        var excludesSubagents = false
    }

    private struct TitleRecord: Decodable {
        let id: String
        let thread_name: String?
        let updated_at: String
    }

    private struct IndexedTitle {
        let title: String?
        let updatedAt: TimeInterval
    }

    private struct SQLiteReadFailure: Error {
        let code: Int32
        let stage: String

        /// Captures a SQLite failure without retaining database or conversation contents.
        ///
        /// Args:
        ///   database: Connection reporting the error, if one was allocated.
        ///   stage: Static diagnostic label for the failed operation.
        init(_ database: OpaquePointer?, stage: String) {
            code = sqlite3_extended_errcode(database)
            self.stage = stage
        }
    }

    private enum SnapshotError: Error {
        case unavailable
    }

    private enum MetadataTable: String {
        case threads
        case receipts = "thread_read_receipts"
    }

    private struct ClosedReceiptProjection {
        let url: URL
        let fingerprint: stat
        let targets: [String: String]
        let read: [String: String]
    }

    private final class QueryDeadline {
        let expiresAt: TimeInterval

        /// Records a monotonic SQLite query deadline for its C progress callback.
        ///
        /// Args:
        ///   timeout: Maximum metadata query duration in seconds.
        init(timeout: TimeInterval) {
            expiresAt = ProcessInfo.processInfo.systemUptime + timeout
        }
    }

    private static let queryProgressInterval: Int32 = 1000

    private let metadataDirectory: URL
    private let configuration: Configuration
    private let fileManager: FileManager
    private let receiptLock = NSLock()
    private var closedReceiptProjection: ClosedReceiptProjection?

    /// Creates a read-only adapter for Codex's local metadata files.
    ///
    /// Args:
    ///   metadataDirectory: Codex home containing state databases and its title index.
    ///   configuration: Query, memory and file enumeration bounds.
    ///   fileManager: Filesystem interface used for metadata discovery.
    init(
        metadataDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
        configuration: Configuration = Configuration(),
        fileManager: FileManager = .default
    ) {
        precondition(configuration.maximumSessions > 0 && configuration.maximumDatabaseRows > 0)
        precondition(configuration.maximumDirectoryEntries > 0 && configuration.maximumIndexBytes > 0)
        precondition(configuration.maximumIndexLineBytes > 0 && configuration.maximumIndexRecords > 0)
        precondition(configuration.maximumTitleCharacters > 0 && configuration.databaseQueryTimeout > 0)
        precondition(configuration.databaseBusyTimeoutMilliseconds >= 0 && configuration.millisecondsPerSecond > 0)
        precondition(configuration.maximumDatabaseSnapshotBytes > 0 && configuration.maximumDatabaseSnapshotBytes < Int.max)
        precondition(configuration.millisecondsPerSecond.isFinite && configuration.databaseQueryTimeout.isFinite)
        self.metadataDirectory = metadataDirectory
        self.configuration = configuration
        self.fileManager = fileManager
    }

    /// Reads names and identifiers without inspecting rollout messages or creating an app server.
    ///
    /// Returns:
    ///   Recent Codex conversations eligible for a public navigation request, including unnamed ones.
    ///
    /// Raises:
    ///   AgentSessionCatalogError: The metadata source is missing, unreadable or incompatible.
    ///   CancellationError: Routing was cancelled while reading metadata.
    func loadSessions() throws -> [AgentSessionDescriptor] {
        try Task.checkCancellation()
        let titlesURL = metadataDirectory.appendingPathComponent("session_index.jsonl")
        let hasTitleIndex = fileManager.fileExists(atPath: titlesURL.path)
        var titles: [String: IndexedTitle] = [:]
        var titleIndexFailed = false
        if hasTitleIndex {
            do {
                titles = try readTitleIndex(at: titlesURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                titleIndexFailed = true
            }
        }
        if let databaseURL = try newestDatabaseURL() {
            do {
                return try withAvailableDatabase(at: databaseURL) { database in
                    try readSessions(in: database, indexedTitles: titles)
                }.value
            } catch let failure as SQLiteReadFailure {
                try Task.checkCancellation()
                DebugFileLogger.log("agent catalog provider=codex sqlite_code=\(failure.code) stage=\(failure.stage)")
                throw AgentSessionCatalogError.databaseReadFailed
            }
        }
        guard hasTitleIndex else { throw AgentSessionCatalogError.metadataUnavailable }
        // The title index can also contain subagents and has no source field.
        guard !configuration.excludesSubagents else { return [] }
        guard !titleIndexFailed else { throw AgentSessionCatalogError.metadataReadFailed }
        return Array(titles.map { id, record in
            AgentSessionDescriptor(
                sessionID: id, application: .codex, title: record.title ?? "", workspacePath: nil,
                updatedAt: record.updatedAt, matchTexts: record.title.map { [$0] } ?? [],
                openCapability: .codexDeepLink
            )
        }.sorted {
            $0.updatedAt == $1.updatedAt ? $0.sessionID < $1.sessionID : $0.updatedAt > $1.updatedAt
        }.prefix(configuration.maximumSessions))
    }

    /// Reads positive native acknowledgements for the completed turns currently in the inbox.
    ///
    /// Args:
    ///   turns: Local Codex thread IDs mapped to the exact completion the inbox still displays.
    ///
    /// Returns:
    ///   Matching thread and turn IDs. Missing or older receipt schemas provide no acknowledgements.
    ///
    /// Raises:
    ///   Error: The metadata could not be read safely or the caller cancelled the poll.
    func readCompletionReceipts(for turns: [String: String]) throws -> [String: String] {
        receiptLock.lock()
        defer { receiptLock.unlock() }
        let previous = closedReceiptProjection
        closedReceiptProjection = nil
        try Task.checkCancellation()
        guard !turns.isEmpty, turns.count <= configuration.maximumDatabaseRows else { return [:] }
        let targets = turns.filter {
            AgentSessionMetadataValidation.isValidIdentifier($0.key) && AgentSessionMetadataValidation.isValidIdentifier($0.value)
        }
        guard !targets.isEmpty, let url = try newestDatabaseURL(requiresCompleteEnumeration: true) else { return [:] }
        if let previous, previous.url == url, previous.targets == targets,
           matchesClosedReceiptSource(url, fingerprint: previous.fingerprint) {
            closedReceiptProjection = previous
            return previous.read
        }
        do {
            let projection = try withAvailableDatabase(at: url) { database in
                try readCompletionReceipts(in: database, targets: targets)
            }
            if let fingerprint = projection.closedSource {
                closedReceiptProjection = .init(url: url, fingerprint: fingerprint, targets: targets, read: projection.value)
            }
            return projection.value
        } catch is SQLiteReadFailure {
            try Task.checkCancellation()
            throw AgentSessionCatalogError.databaseReadFailed
        }
    }

    /// Finds the newest versioned database using bounded, shallow enumeration.
    ///
    /// Args:
    ///   requiresCompleteEnumeration: Fails closed if an unexamined entry could be a newer database.
    ///
    /// Returns:
    ///   Latest existing state database, or nil when no database is present.
    ///
    /// Raises:
    ///   AgentSessionCatalogError: Metadata directory cannot be enumerated.
    private func newestDatabaseURL(requiresCompleteEnumeration: Bool = false) throws -> URL? {
        guard fileManager.fileExists(atPath: metadataDirectory.path) else { return nil }
        guard let enumerator = fileManager.enumerator(
            at: metadataDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else { throw AgentSessionCatalogError.metadataReadFailed }
        var latest: (version: Int, url: URL)?
        for (offset, item) in enumerator.enumerated() {
            try Task.checkCancellation()
            guard offset < configuration.maximumDirectoryEntries else {
                if requiresCompleteEnumeration { throw AgentSessionCatalogError.metadataReadFailed }
                break
            }
            guard let url = item as? URL, url.pathExtension == "sqlite" else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("state_"), let version = Int(name.dropFirst("state_".count)), version >= 0,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            if latest == nil || version > latest!.version { latest = (version, url) }
        }
        return latest?.url
    }

    /// Reads a bounded tail of the title-only index, retaining the newest rename per identifier.
    ///
    /// Args:
    ///   url: Title index JSONL file; never a rollout transcript.
    ///
    /// Returns:
    ///   Valid title metadata, including newer empty names that invalidate an older title.
    ///
    /// Raises:
    ///   Error: The bounded index could not be read.
    private func readTitleIndex(at url: URL) throws -> [String: IndexedTitle] {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AgentSessionCatalogError.metadataReadFailed
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let offset = size > UInt64(configuration.maximumIndexBytes) ? size - UInt64(configuration.maximumIndexBytes) : 0
        try handle.seek(toOffset: offset)
        var data = try handle.read(upToCount: configuration.maximumIndexBytes) ?? Data()
        if offset > 0 {
            guard let firstNewline = data.firstIndex(of: 10) else { return [:] }
            data = Data(data[data.index(after: firstNewline)...])
        }
        let preciseDate = ISO8601DateFormatter()
        preciseDate.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = ISO8601DateFormatter()
        var titles: [String: IndexedTitle] = [:]
        for line in data.split(separator: 10).suffix(configuration.maximumIndexRecords) {
            try Task.checkCancellation()
            guard line.count <= configuration.maximumIndexLineBytes,
                  let record = try? JSONDecoder().decode(TitleRecord.self, from: Data(line)),
                  AgentSessionMetadataValidation.isValidIdentifier(record.id),
                  let timestamp = (preciseDate.date(from: record.updated_at) ?? date.date(from: record.updated_at))?.timeIntervalSince1970,
                  timestamp.isFinite, timestamp > 0 else { continue }
            if let old = titles[record.id], old.updatedAt > timestamp { continue }
            titles[record.id] = IndexedTitle(
                title: AgentSessionMetadataValidation.title(record.thread_name, maximumCharacters: configuration.maximumTitleCharacters),
                updatedAt: timestamp
            )
        }
        return titles
    }

    /// Uses the live WAL when available, or a verified private snapshot of a closed database.
    ///
    /// Args:
    ///   url: Latest state database, which this adapter never opens for writing.
    ///   query: Metadata projection to perform on the read-only connection.
    ///
    /// Returns:
    ///   The requested metadata, with the original file fingerprint only for a verified offline snapshot.
    ///
    /// Raises:
    ///   Error: Neither bounded read is safe, the schema is incompatible, or routing was cancelled.
    private func withAvailableDatabase<Result>(
        at url: URL, _ query: (OpaquePointer) throws -> Result
    ) throws -> (value: Result, closedSource: stat?) {
        do {
            return (try withReadOnlyDatabase(at: url, query), nil)
        } catch let failure as SQLiteReadFailure where (failure.code & 0xff) == SQLITE_CANTOPEN {
            DebugFileLogger.log("agent catalog provider=codex sqlite_code=\(failure.code) stage=\(failure.stage) checking_closed_database=true")
            do {
                return try withClosedDatabase(at: url, query)
            } catch SnapshotError.unavailable {
                // The owning app may have reopened during the copy. Retry its normal WAL-aware
                // connection once; never declare a changing source immutable.
                try Task.checkCancellation()
                return (try withReadOnlyDatabase(at: url, query), nil)
            }
        }
    }

    /// Copies a bounded, unchanged database only when no transaction sidecars exist.
    ///
    /// Args:
    ///   url: Original database whose bytes and sidecars remain untouched.
    ///   query: Metadata projection to perform on the verified copy.
    ///
    /// Returns:
    ///   Metadata from the temporary immutable copy, and the fingerprint of the source it represents.
    ///
    /// Raises:
    ///   SnapshotError: The source is changing, too large, inaccessible, or has sidecars.
    ///   Error: The snapshot query failed or routing was cancelled.
    private func withClosedDatabase<Result>(
        at url: URL, _ query: (OpaquePointer) throws -> Result
    ) throws -> (value: Result, closedSource: stat) {
        try Task.checkCancellation()
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SnapshotError.unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size > 0, before.st_size <= configuration.maximumDatabaseSnapshotBytes,
              sourceMatches(url, fingerprint: before), transactionSidecarsAreAbsent(at: url) else {
            throw SnapshotError.unavailable
        }
        let data: Data
        do {
            data = try handle.read(upToCount: configuration.maximumDatabaseSnapshotBytes + 1) ?? Data()
        } catch {
            throw SnapshotError.unavailable
        }
        try Task.checkCancellation()
        var after = stat()
        guard data.count == before.st_size, fstat(descriptor, &after) == 0,
              sameFile(before, after), sourceMatches(url, fingerprint: before),
              transactionSidecarsAreAbsent(at: url) else { throw SnapshotError.unavailable }

        let directory = fileManager.temporaryDirectory.appendingPathComponent("mytype-codex-metadata-\(UUID().uuidString)")
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw SnapshotError.unavailable
        }
        defer {
            do { try fileManager.removeItem(at: directory) }
            catch { DebugFileLogger.log("agent catalog provider=codex snapshot_cleanup_failed=true") }
        }
        let snapshotURL = directory.appendingPathComponent("metadata.sqlite")
        do {
            try data.write(to: snapshotURL, options: .withoutOverwriting)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
        } catch {
            throw SnapshotError.unavailable
        }
        // immutable is safe only for this private copy. Using it on the live source would
        // silently omit transactions committed to WAL by a running Codex app.
        let result = try withReadOnlyDatabase(at: snapshotURL, immutableSnapshot: true, query)
        guard sourceMatches(url, fingerprint: before), transactionSidecarsAreAbsent(at: url) else {
            throw SnapshotError.unavailable
        }
        DebugFileLogger.log("agent catalog provider=codex closed_database_snapshot=true")
        return (result, before)
    }

    /// Checks that a previously copied database is still accessible, stable and free of live transactions.
    ///
    /// Args:
    ///   url: Current metadata database path.
    ///   fingerprint: Original file identity, size and modification/change times at the verified copy.
    /// Returns:
    ///   Whether the previous exact projection can be reused without copying any database pages.
    private func matchesClosedReceiptSource(_ url: URL, fingerprint: stat) -> Bool {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var current = stat()
        return fstat(descriptor, &current) == 0 && sameFile(fingerprint, current)
            && sourceMatches(url, fingerprint: fingerprint) && transactionSidecarsAreAbsent(at: url)
    }

    /// Checks sidecar absence without treating inaccessible files or dangling links as absent.
    ///
    /// Args:
    ///   url: Source database.
    ///
    /// Returns:
    ///   True only when both WAL and rollback journal paths report ENOENT.
    private func transactionSidecarsAreAbsent(at url: URL) -> Bool {
        ["-wal", "-journal"].allSatisfy { suffix in
            var metadata = stat()
            return lstat(url.path + suffix, &metadata) == -1 && errno == ENOENT
        }
    }

    /// Verifies the path still names the same regular file inspected through its open descriptor.
    ///
    /// Args:
    ///   url: Original source path.
    ///   fingerprint: Descriptor metadata captured before copying.
    ///
    /// Returns:
    ///   True when identity, size and nanosecond timestamps are unchanged.
    private func sourceMatches(_ url: URL, fingerprint: stat) -> Bool {
        var current = stat()
        return lstat(url.path, &current) == 0 && (current.st_mode & S_IFMT) == S_IFREG && sameFile(fingerprint, current)
    }

    /// Compares file identity and metadata that change on replacement, writes or truncation.
    ///
    /// Args:
    ///   lhs: Metadata before reading.
    ///   rhs: Metadata after reading.
    ///
    /// Returns:
    ///   True if the snapshots describe an unchanged file.
    private func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    /// Opens a bounded read-only connection shared by catalog and receipt queries.
    ///
    /// Args:
    ///   url: Latest known state database.
    ///   immutableSnapshot: Enables SQLite's immutable view for a verified offline source.
    ///   noFollow: Rejects filesystem symlinks when opening a regular database path.
    ///   query: Metadata projection executed before the connection closes.
    ///
    /// Returns:
    ///   The requested metadata.
    ///
    /// Raises:
    ///   AgentSessionCatalogError: SQLite cannot safely read the expected metadata schema.
    ///   CancellationError: The routing task was cancelled.
    private func withReadOnlyDatabase<Result>(
        at url: URL, immutableSnapshot: Bool = false, noFollow: Bool = false, _ query: (OpaquePointer) throws -> Result
    ) throws -> Result {
        var database: OpaquePointer?
        let location = immutableSnapshot ? url.absoluteString + "?mode=ro&immutable=1" : url.path
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | (immutableSnapshot ? SQLITE_OPEN_URI : 0)
            | (noFollow ? SQLITE_OPEN_NOFOLLOW : 0)
        guard sqlite3_open_v2(location, &database, flags, nil) == SQLITE_OK,
              let database else {
            let failure = SQLiteReadFailure(database, stage: "open")
            if let database { sqlite3_close(database) }
            throw failure
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, configuration.databaseBusyTimeoutMilliseconds)
        let deadline = QueryDeadline(timeout: configuration.databaseQueryTimeout)
        sqlite3_progress_handler(database, Self.queryProgressInterval, { pointer in
            guard let pointer else { return 1 }
            let deadline = Unmanaged<QueryDeadline>.fromOpaque(pointer).takeUnretainedValue()
            return Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline.expiresAt ? 1 : 0
        }, Unmanaged.passUnretained(deadline).toOpaque())
        defer {
            sqlite3_progress_handler(database, 0, nil, nil)
            withExtendedLifetime(deadline) {}
        }
        return try query(database)
    }

    /// Projects native identities, display titles, workspaces and timestamps for session navigation.
    ///
    /// Args:
    ///   database: Bounded read-only connection.
    ///   indexedTitles: Independent UI names, used according to the persisted history contract.
    /// Returns:
    ///   Non-archived conversations, including unnamed ones.
    /// Raises:
    ///   Error: The schema or query failed, or the caller cancelled.
    private func readSessions(in database: OpaquePointer, indexedTitles: [String: IndexedTitle]) throws -> [AgentSessionDescriptor] {
        let columns = try databaseColumns(database)
        guard Set(["id", "cwd", "updated_at", "archived"]).isSubset(of: columns) else {
            throw AgentSessionCatalogError.incompatibleSchema
        }
        let timestampExpression = columns.contains("updated_at_ms")
            ? "COALESCE(updated_at_ms, updated_at * \(configuration.millisecondsPerSecond))" : "updated_at"
        let nameExpression = columns.contains("name") ? "substr(name, 1, \(configuration.maximumTitleCharacters + 1))" : "NULL"
        // The official history-mode migration defaults older rows to legacy. Only legacy titles
        // are display metadata; paginated titles remain derived search metadata.
        let legacyCondition = columns.contains("history_mode") ? "history_mode = 'legacy'" : "1"
        let legacyTitleExpression = columns.contains("title")
            ? "CASE WHEN \(legacyCondition) THEN substr(title, 1, \(configuration.maximumTitleCharacters + 1)) ELSE NULL END"
            : "NULL"
        let transcriptExpression = columns.contains("rollout_path")
            ? "substr(rollout_path, 1, \(AgentSessionMetadataValidation.maximumWorkspaceCharacters + 1))" : "NULL"
        let sql = """
            SELECT substr(id, 1, \(AgentSessionMetadataValidation.maximumIdentifierCharacters + 1)),
                   \(nameExpression), substr(cwd, 1, \(AgentSessionMetadataValidation.maximumWorkspaceCharacters + 1)),
                   \(timestampExpression), \(legacyTitleExpression),
                   CASE WHEN \(legacyCondition) THEN 1 ELSE 0 END, \(transcriptExpression)
            FROM threads WHERE archived = 0 AND \(inboxOriginPredicate(columns: columns))
            ORDER BY \(timestampExpression) DESC, id DESC LIMIT ?;
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteReadFailure(database, stage: "query_prepare")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(clamping: configuration.maximumDatabaseRows))
        var sessions: [AgentSessionDescriptor] = []
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw SQLiteReadFailure(database, stage: "query_step") }
            guard let id = textColumn(statement, index: 0), AgentSessionMetadataValidation.isValidIdentifier(id) else { continue }
            let databaseName = AgentSessionMetadataValidation.title(textColumn(statement, index: 1), maximumCharacters: configuration.maximumTitleCharacters)
            let indexedTitle = indexedTitles[id]?.title
            let preferredTitle: String?
            if sqlite3_column_int(statement, 5) == 1 {
                let legacyTitle = AgentSessionMetadataValidation.title(textColumn(statement, index: 4), maximumCharacters: configuration.maximumTitleCharacters)
                preferredTitle = legacyTitle ?? indexedTitle ?? databaseName
            } else {
                preferredTitle = databaseName ?? indexedTitle
            }
            let rawTime = sqlite3_column_double(statement, 3)
            let timestamp = columns.contains("updated_at_ms") ? rawTime / configuration.millisecondsPerSecond : rawTime
            guard timestamp.isFinite, timestamp > 0 else { continue }
            sessions.append(AgentSessionDescriptor(
                sessionID: id, application: .codex, title: preferredTitle ?? "",
                workspacePath: AgentSessionMetadataValidation.workspace(textColumn(statement, index: 2)),
                updatedAt: timestamp, matchTexts: preferredTitle.map { [$0] } ?? [], openCapability: .codexDeepLink,
                transcriptPath: AgentSessionMetadataValidation.workspace(textColumn(statement, index: 6))
            ))
            if sessions.count >= configuration.maximumSessions { break }
        }
        return sessions
    }

    /// Checks one indexed native receipt per candidate without reading conversation or turn content.
    ///
    /// Args:
    ///   database: Read-only connection to the owning Codex state database.
    ///   targets: Exact thread and published turn identities still eligible for acknowledgement.
    /// Returns:
    ///   Only explicit read receipts whose latest publication is the requested turn.
    /// Raises:
    ///   Error: SQLite could not finish the lookup or the caller cancelled.
    private func readCompletionReceipts(in database: OpaquePointer, targets: [String: String]) throws -> [String: String] {
        let columns = try databaseColumns(database, for: .receipts)
        guard Set(["thread_id", "first_unread_turn", "last_published_turn", "revision"]).isSubset(of: columns) else { return [:] }
        // Keep the primary key's collation for its index seek, then require the exact thread and turn bytes.
        let sql = """
            SELECT 1 FROM thread_read_receipts
            WHERE thread_id = ?1 AND thread_id = ?1 COLLATE BINARY AND typeof(thread_id) = 'text'
              AND first_unread_turn IS NULL AND last_published_turn = ?2 COLLATE BINARY
              AND typeof(last_published_turn) = 'text' AND typeof(revision) = 'text'
              AND revision <> '' COLLATE BINARY;
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteReadFailure(database, stage: "receipt_prepare")
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var read: [String: String] = [:]
        for (threadID, turnID) in targets {
            try Task.checkCancellation()
            guard sqlite3_reset(statement) == SQLITE_OK,
                  sqlite3_bind_text(statement, 1, threadID, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 2, turnID, -1, transient) == SQLITE_OK else {
                throw SQLiteReadFailure(database, stage: "receipt_bind")
            }
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { continue }
            guard result == SQLITE_ROW else { throw SQLiteReadFailure(database, stage: "receipt_step") }
            read[threadID] = turnID
        }
        try Task.checkCancellation()
        return read
    }

    /// Filters inbox candidates by the source metadata supported by the current database.
    ///
    /// Args:
    ///   columns: Available columns of the threads table.
    ///
    /// Returns:
    ///   SQLite predicate evaluated before applying the candidate limit.
    private func inboxOriginPredicate(columns: Set<String>) -> String {
        guard configuration.excludesSubagents else { return "1" }
        let hasThreadSource = columns.contains("thread_source")
        let hasLegacySource = columns.contains("source")
        guard hasThreadSource || hasLegacySource else { return "0" }

        let threadSource = hasThreadSource ? "thread_source IS NOT 'subagent'" : "1"
        let legacySource = hasLegacySource ? """
            CASE WHEN json_valid(source)
                 THEN COALESCE(json_type(source, '$.subagent') NOT IN ('object', 'text'), 1)
                 ELSE 1 END
            """ : "1"
        return "\(threadSource) AND \(legacySource)"
    }

    /// Introspects column names so an upstream metadata migration cannot silently change meaning.
    ///
    /// Args:
    ///   database: Read-only SQLite connection.
    ///   table: Known schema to inspect.
    ///
    /// Returns:
    ///   Available columns, or an empty set if receipts lack a unique thread lookup.
    ///
    /// Raises:
    ///   AgentSessionCatalogError: SQLite schema introspection failed.
    private func databaseColumns(_ database: OpaquePointer, for table: MetadataTable = .threads) throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table.rawValue));", -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteReadFailure(database, stage: "schema_prepare")
        }
        defer { sqlite3_finalize(statement) }
        var columns: Set<String> = []
        var primaryKey: Set<String> = []
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw SQLiteReadFailure(database, stage: "schema_step") }
            if let column = textColumn(statement, index: 1) {
                columns.insert(column)
                if sqlite3_column_int(statement, 5) > 0 { primaryKey.insert(column) }
            }
        }
        if table == .receipts, primaryKey != ["thread_id"] { return [] }
        return columns
    }

    /// Decodes one optional text column without accessing any other database fields.
    ///
    /// Args:
    ///   statement: Current SQLite row.
    ///   index: Projected text column index.
    ///
    /// Returns:
    ///   UTF-8 text, or nil for SQL NULL.
    private func textColumn(_ statement: OpaquePointer?, index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }
}

extension CodexMetadataSessionCatalog {
    private struct ActivityFile: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct ActivitySidecars: Equatable {
        let wal: ActivityFile?
        let sharedMemory: ActivityFile?
        let journal: ActivityFile?
        var isClosed: Bool { wal == nil && sharedMemory == nil && journal == nil }
    }

    /// Reads account membership and activity rows from the same SQLite transaction.
    ///
    /// Args:
    ///   url: The desktop's metadata database.
    ///   cachedClosed: A result for these same query inputs from a verified, unchanged closed database.
    ///   query: The bounded projection to run on one read-only connection.
    /// Returns:
    ///   Projected metadata and an optional fingerprint for offline reuse.
    func readActivitySnapshot<Result>(
        at url: URL, cachedClosed: (value: Result, closedSource: stat)?,
        _ query: (OpaquePointer) throws -> Result
    ) throws -> (value: Result, closedSource: stat?) {
        try Task.checkCancellation()
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw AgentSessionCatalogError.metadataUnavailable }
        defer { Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid() else { throw AgentSessionCatalogError.databaseReadFailed }
        let sidecars = try activitySidecars(at: url)
        let header = sidecars.isClosed ? try activityHeader(descriptor) : nil
        let result: Result
        if sidecars.isClosed, let cachedClosed, sameFile(before, cachedClosed.closedSource) {
            result = cachedClosed.value
        } else {
            let source: URL
            if sidecars.isClosed {
                // /dev/fd is Darwin's kernel-owned alias for the pinned inode. The original path used O_NOFOLLOW.
                source = URL(fileURLWithPath: "/dev/fd/\(descriptor)")
            } else {
                // Use the kernel path so SQLite can reject symlinks even under macOS's standard /var alias.
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw AgentSessionCatalogError.databaseReadFailed }
                source = URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
            }
            result = try withReadOnlyDatabase(at: source, immutableSnapshot: sidecars.isClosed, noFollow: !sidecars.isClosed) { database in
                guard sqlite3_exec(database, "PRAGMA temp_store=MEMORY; BEGIN", nil, nil, nil) == SQLITE_OK else {
                    throw SQLiteReadFailure(database, stage: "activity_begin")
                }
                defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
                return try query(database)
            }
        }
        var current = stat()
        guard try activitySidecars(at: url) == sidecars, lstat(url.path, &current) == 0, current.st_dev == before.st_dev,
              current.st_ino == before.st_ino, current.st_uid == getuid(), current.st_mode & S_IFMT == S_IFREG else {
            throw AgentSessionCatalogError.databaseReadFailed
        }
        if let header {
            var pinned = stat()
            guard fstat(descriptor, &pinned) == 0, sameFile(before, pinned), sameFile(before, current),
                  try activityHeader(descriptor) == header, try activitySidecars(at: url).isClosed else {
                throw AgentSessionCatalogError.databaseReadFailed
            }
        }
        return (result, sidecars.isClosed ? before : nil)
    }

    /// Refuses symlinks, incomplete WAL pairs and journal-mode transitions; the next poll can retry.
    private func activitySidecars(at url: URL) throws -> ActivitySidecars {
        func file(_ suffix: String) throws -> ActivityFile? {
            var info = stat()
            guard lstat(url.path + suffix, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw AgentSessionCatalogError.databaseReadFailed
            }
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else {
                throw AgentSessionCatalogError.databaseReadFailed
            }
            return ActivityFile(device: info.st_dev, inode: info.st_ino)
        }
        let result = try ActivitySidecars(wal: file("-wal"), sharedMemory: file("-shm"), journal: file("-journal"))
        guard (result.wal == nil) == (result.sharedMemory == nil), result.wal == nil || result.journal == nil else {
            throw AgentSessionCatalogError.databaseReadFailed
        }
        return result
    }

    /// Reads SQLite's 100-byte database header to detect commits or journal-mode changes during an offline projection.
    private func activityHeader(_ descriptor: Int32) throws -> Data {
        var header = Data(count: 100)
        let count = header.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count == header.count, header.starts(with: Data("SQLite format 3\0".utf8)) else {
            throw AgentSessionCatalogError.databaseReadFailed
        }
        return header
    }
}
