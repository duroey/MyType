import Darwin
import Foundation

/// Reads native log identities offline; only the running app can confirm current local top-level membership.
struct AntigravitySessionCatalog {
    typealias NativeLoader = @Sendable () async throws -> [String: AntigravityNativeSummary]?

    struct Configuration: Sendable {
        var maximumSessions = 2_000
        var maximumDirectoryEntries = 4_096
        var maximumProbeBytes = 131_072
        var probeChunkBytes = 16_384
    }

    private let home: URL
    private let configuration: Configuration
    private let accessCheck: @Sendable () throws -> Void
    private let nativeLoader: NativeLoader

    /// Creates a bounded native reader without launching an application or treating artifacts as dialogue.
    ///
    /// Args:
    ///   home: User home or isolated fixture root.
    ///   configuration: Independent catalog and metadata probe bounds.
    ///   accessCheck: Shared conversation permission checked around every read and await.
    ///   nativeLoader: Optional running-app summary reader; nil results retain offline candidates.
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, configuration: Configuration = .init(),
         accessCheck: @escaping @Sendable () throws -> Void = AntigravityLocalRuntime.requireAccess,
         nativeLoader: NativeLoader? = nil) {
        self.home = home
        self.configuration = configuration
        self.accessCheck = accessCheck
        self.nativeLoader = nativeLoader ?? {
            let settings = try AgentNotificationConfiguration.bundled()
            guard let endpoint = try AntigravityLocalRuntime.discover(configuration: settings, home: home) else { return nil }
            let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: settings)
            return try AntigravityInboxProjection.decodeSummaries(data)
        }
    }

    /// Discovers unnamed offline candidates only when a complete native-format dialogue record exists.
    ///
    /// Returns:
    ///   Exact canonical UUIDs; filenames and user prompts never become native titles or workspaces.
    /// Raises:
    ///   Error: Permission, directory identity or bounded enumeration cannot be verified.
    func loadSessions() throws -> [AgentSessionDescriptor] {
        try accessCheck()
        try Task.checkCancellation()
        guard (1...2_000).contains(configuration.maximumSessions),
              (configuration.maximumSessions...4_096).contains(configuration.maximumDirectoryEntries),
              (1_024...262_144).contains(configuration.maximumProbeBytes),
              (1_024...65_536).contains(configuration.probeChunkBytes) else { throw AgentSessionCatalogError.metadataReadFailed }
        let brain = home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
        guard FileManager.default.fileExists(atPath: brain.path) else { throw AgentSessionCatalogError.metadataUnavailable }
        try AntigravityLocalRuntime.validateDirectoryTree(home: home, directory: brain)
        let names = try AntigravityLocalRuntime.entries(in: brain, maximumEntries: configuration.maximumDirectoryEntries)
        var sessions: [AgentSessionDescriptor] = []
        var counts: [String: Int] = [:]
        for name in names {
            if let id = UUID(uuidString: name)?.uuidString.lowercased() { counts[id, default: 0] += 1 }
        }
        for name in names {
            try accessCheck()
            try Task.checkCancellation()
            guard let id = UUID(uuidString: name)?.uuidString.lowercased(), counts[id] == 1 else { continue }
            let logs = brain.appendingPathComponent(name).appendingPathComponent(".system_generated/logs")
            guard (try? AntigravityLocalRuntime.validateDirectoryTree(home: home, directory: logs)) != nil,
                  let updatedAt = try probe(logs.appendingPathComponent("transcript.jsonl")) else { continue }
            sessions.append(.init(sessionID: id, application: .antigravity, title: "", workspacePath: nil,
                                  updatedAt: updatedAt, matchTexts: [], openCapability: .antigravityLocalNavigation))
        }
        try accessCheck()
        try Task.checkCancellation()
        return Array(sessions.sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
            .prefix(configuration.maximumSessions))
    }

    /// Enriches a production search catalog using a running app, preserving offline candidates when it is closed.
    ///
    /// Args:
    ///   snapshot: Independently collected provider metadata.
    /// Returns:
    ///   Real native titles and confirmed local top-level conversations, or the unchanged offline snapshot.
    /// Raises:
    ///   Error: Access was revoked or the caller was cancelled while reading native metadata.
    func enrich(_ snapshot: AgentSessionCatalogSnapshot) async throws -> AgentSessionCatalogSnapshot {
        try accessCheck()
        try Task.checkCancellation()
        let summaries: [String: AntigravityNativeSummary]?
        do { summaries = try await nativeLoader() }
        catch is CancellationError { throw CancellationError() }
        catch is AgentSessionPrivacyError { throw AgentSessionPrivacyError.accessRequired }
        catch {
            try accessCheck()
            try Task.checkCancellation()
            return .init(sessions: snapshot.sessions.filter { $0.application != .antigravity },
                         unavailableApplications: Array(Set(snapshot.unavailableApplications + [.antigravity])),
                         absentApplications: snapshot.absentApplications.filter { $0 != .antigravity })
        }
        try accessCheck()
        try Task.checkCancellation()
        guard let summaries else { return snapshot }
        var normalizedCounts: [String: Int] = [:]
        for key in summaries.keys {
            if let id = UUID(uuidString: key)?.uuidString.lowercased() { normalizedCounts[id, default: 0] += 1 }
        }
        let native = AntigravityInboxProjection.select(summaries, maximum: configuration.maximumSessions).compactMap { key, value -> AgentSessionDescriptor? in
            guard let id = UUID(uuidString: key)?.uuidString.lowercased(), normalizedCounts[id] == 1 else { return nil }
            let title = AgentSessionMetadataValidation.title(value.annotations?.title ?? value.summary,
                maximumCharacters: AgentNotificationConfiguration().maximumPreviewCharacters) ?? ""
            return .init(sessionID: id, application: .antigravity, title: title, workspacePath: nil,
                         updatedAt: AntigravityInboxProjection.date(value.lastModifiedTime)?.timeIntervalSince1970 ?? 0,
                         matchTexts: title.isEmpty ? [] : [title], openCapability: .antigravityLocalNavigation)
        }
        return .init(sessions: snapshot.sessions.filter { $0.application != .antigravity } + native,
                     unavailableApplications: snapshot.unavailableApplications.filter { $0 != .antigravity },
                     absentApplications: snapshot.absentApplications.filter { $0 != .antigravity })
    }

    /// Probes bounded complete log records while checking the same owned descriptor before returning metadata.
    private func probe(_ file: URL) throws -> TimeInterval? {
        try accessCheck()
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_uid == getuid(), before.st_mode & S_IFMT == S_IFREG,
              before.st_mode & 0o022 == 0, before.st_size > 0 else { return nil }
        var found = false
        let prefixBudget = min(Int64(configuration.maximumProbeBytes / 2), before.st_size)
        var offset: Int64 = 0
        var buffer = Data()
        // Preserve a partial record across bounded chunks instead of assuming a native line fits 8 KiB.
        while offset < prefixBudget, !found {
            try accessCheck()
            let count = min(Int64(configuration.probeChunkBytes), prefixBudget - offset)
            var bytes = Data(count: Int(count))
            let readCount = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, offset) }
            guard readCount > 0 else { return nil }
            buffer.append(bytes.prefix(readCount))
            let records = buffer.split(separator: 10, omittingEmptySubsequences: false)
            found = records.dropLast().contains(where: Self.isNativeDialogueRecord)
            buffer = Data(records.last ?? Data())
            offset += Int64(readCount)
        }
        if !found, before.st_size > prefixBudget {
            try accessCheck()
            let count = min(Int64(configuration.maximumProbeBytes) - offset, before.st_size)
            let tailOffset = max(0, before.st_size - count)
            var bytes = Data(count: Int(count))
            let readCount = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, tailOffset) }
            guard readCount >= 0 else { return nil }
            let records = bytes.prefix(readCount).split(separator: 10, omittingEmptySubsequences: false).dropLast()
            found = (tailOffset > 0 ? records.dropFirst() : records).contains(where: Self.isNativeDialogueRecord)
        }
        var after = stat(), current = stat()
        try accessCheck()
        try Task.checkCancellation()
        guard found, fstat(descriptor, &after) == 0, lstat(file.path, &current) == 0,
              before.st_dev == current.st_dev, before.st_ino == current.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { return nil }
        return TimeInterval(before.st_mtimespec.tv_sec) + TimeInterval(before.st_mtimespec.tv_nsec) / 1_000_000_000
    }

    /// Accepts complete structured native dialogue evidence without retaining its user or assistant content.
    private static func isNativeDialogueRecord(_ record: Data.SubSequence) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: Data(record)) as? [String: Any],
              let index = value["step_index"] as? Int, index >= 0,
              let content = value["content"] as? String, !content.isEmpty else { return false }
        return (value["source"] as? String == "USER_EXPLICIT" && value["type"] as? String == "USER_INPUT")
            || (value["source"] as? String == "MODEL" && value["type"] as? String == "PLANNER_RESPONSE")
    }
}
