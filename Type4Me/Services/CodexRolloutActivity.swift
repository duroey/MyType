import Darwin
import Foundation

/// Reads local Codex turn boundaries and successful results when Desktop stops broadcasting thread state.
struct CodexRolloutActivity {
    struct Snapshot: Sendable {
        var running: [String: AgentSessionDescriptor] = [:]
        var settled: Set<String> = []
        var terminalUpdates: [AgentInboxUpdate] = []
    }

    private enum Turn: Equatable {
        case running(id: String, startedAt: Date)
        case ended(Outcome)
    }

    private struct Outcome: Equatable {
        let id: String?
        let status: AgentInboxStatus
        let endedAt: Date?
        let preview: String
    }

    private struct Cursor {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedAt: timespec
        var offset: off_t
        var turn: Turn?

        func matches(_ info: stat) -> Bool {
            device == info.st_dev && inode == info.st_ino
        }

        func unchanged(_ info: stat) -> Bool {
            matches(info) && size == info.st_size && modifiedAt.tv_sec == info.st_mtimespec.tv_sec
                && modifiedAt.tv_nsec == info.st_mtimespec.tv_nsec
        }
    }

    private struct Record: Decodable {
        // The presence of the error is enough; diagnostic payloads stay out of the inbox.
        struct Failure: Decodable {}

        struct Payload: Decodable {
            let type: String?
            let id: String?
            let originator: String?
            let turn_id: String?
            let started_at: TimeInterval?
            let completed_at: TimeInterval?
            let last_agent_message: String?
            let error: Failure?
        }

        let type: String
        let timestamp: String?
        let payload: Payload
    }

    private static let desktopOriginators: Set<String> = ["Codex Desktop", "codex_work_desktop"]
    private static let lifecycleMarkers = ["task_started", "task_complete", "turn_aborted"].map { Data($0.utf8) }
    private let home: URL
    private let configuration: AgentNotificationConfiguration
    private let monitoringStartedAt: Date
    private var sessions: [AgentSessionDescriptor] = []
    private var cursors: [String: Cursor] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
         configuration: AgentNotificationConfiguration = .init(), monitoringStartedAt: Date = Date()) {
        self.home = home
        self.configuration = configuration
        self.monitoringStartedAt = monitoringStartedAt
    }

    /// Polls the same user-authorized metadata as Desktop discovery, without launching or resuming a thread.
    static func run(configuration: AgentNotificationConfiguration,
                    emit: @escaping @Sendable (Snapshot) async -> Void) async {
        let worker = Task.detached(priority: .utility) {
            var activity = Self(configuration: configuration)
            let catalog = CodexMetadataSessionCatalog()
            while !Task.isCancelled && AgentSessionPrivacy.isAllowed {
                let snapshot = activity.snapshot(loadSessions: catalog.loadSessions)
                guard !Task.isCancelled, AgentSessionPrivacy.isAllowed else { return }
                await emit(snapshot)
                do { try await Task.sleep(for: .seconds(configuration.codexReadReconcileIntervalSeconds)) }
                catch { return }
            }
        }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    /// Counts live turns and returns terminal events first seen during this monitoring lifetime.
    mutating func snapshot(loadSessions: () throws -> [AgentSessionDescriptor]) -> Snapshot {
        let writers = activeWriters()
        if !writers.isEmpty, let refreshed = try? loadSessions() { sessions = refreshed }

        var result = Snapshot()
        var retained: Set<String> = []
        for session in sessions where session.application == .codex && !Task.isCancelled {
            guard let id = UUID(uuidString: session.sessionID) else { continue }
            let writerStartedAt = writers[id]
            guard writerStartedAt != nil || cursors[session.id] != nil else { continue }
            let previous = cursors[session.id]?.turn
            let turn = readTurn(for: session)
            switch turn {
            case .running(_, let startedAt):
                if let writerStartedAt, startedAt >= writerStartedAt { result.running[session.id] = session }
            case .ended(let outcome):
                result.settled.insert(session.id)
                if turn != previous, let endedAt = outcome.endedAt, endedAt >= monitoringStartedAt,
                   writerStartedAt.map({ endedAt >= $0 }) ?? true {
                    let completionID = outcome.status == .completed ? outcome.id : nil
                    if outcome.status != .completed || completionID != nil {
                        result.terminalUpdates.append(.init(session: session, status: outcome.status,
                                                            preview: outcome.preview, completionID: completionID))
                    }
                }
            case nil: break
            }
            if writerStartedAt != nil { retained.insert(session.id) }
            if retained.count >= configuration.maximumSessions { break }
        }
        cursors = cursors.filter { retained.contains($0.key) }
        if writers.isEmpty { sessions.removeAll() }
        return result
    }

    private func activeWriters() -> [UUID: Date] {
        let directory = home.appendingPathComponent("thread-writer-locks", isDirectory: true)
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return [:] }
        var active: [UUID: Date] = [:]
        for entry in entries.prefix(configuration.maximumRegistryEntries) {
            guard let file = entry as? URL, file.pathExtension == "lock",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let startedAt = writerStart(file) else { continue }
            active[id] = startedAt
        }
        return active
    }

    /// Query the kernel's advisory lock state without acquiring a lock on Codex's file.
    private func writerStart(_ url: URL) -> Date? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isOwnedFile(info) else { return nil }
        var conflict = flock()
        conflict.l_type = Int16(F_WRLCK)
        conflict.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &conflict) == 0, conflict.l_type == Int16(F_WRLCK) else { return nil }
        let birth = info.st_birthtimespec
        return Date(timeIntervalSince1970: Double(birth.tv_sec) + Double(birth.tv_nsec / 1_000_000) / 1_000)
    }

    private func isOwnedFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    private mutating func readTurn(for session: AgentSessionDescriptor) -> Turn? {
        guard let path = session.transcriptPath else { return nil }
        let root = home.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/"), url.pathExtension == "jsonl" else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, isOwnedFile(info), info.st_size > 0 else { return nil }

        let previous = cursors[session.id].flatMap { $0.matches(info) ? $0 : nil }
        if let previous, previous.unchanged(info) { return previous.turn }
        let decoder = JSONDecoder()
        let isAppending = previous.map { $0.size < info.st_size } ?? false
        if !isAppending {
            guard let header = try? file.read(upToCount: min(configuration.maximumTranscriptTailBytes, 262_144)),
                  let end = header.firstIndex(of: 0x0A),
                  let record = try? decoder.decode(Record.self, from: header[..<end]),
                  record.type == "session_meta", record.payload.id == session.sessionID,
                  let originator = record.payload.originator, Self.desktopOriginators.contains(originator) else {
                cursors.removeValue(forKey: session.id)
                return nil
            }
        }

        // Bootstrap from a bounded suffix, then read only appended bytes for an existing writer.
        let limit = off_t(configuration.maximumTranscriptTailBytes) * 4
        let incremental = previous.flatMap { cursor in
            cursor.size < info.st_size && info.st_size - cursor.offset <= limit ? cursor : nil
        }
        let offset = incremental?.offset ?? max(0, info.st_size - limit)
        guard (try? file.seek(toOffset: UInt64(offset))) != nil,
              let data = try? file.read(upToCount: Int(info.st_size - offset)) else { return nil }
        var cursor = Cursor(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                            modifiedAt: info.st_mtimespec, offset: offset, turn: incremental?.turn)
        if let firstNewline = data.firstIndex(of: 0x0A), let end = data.lastIndex(of: 0x0A) {
            let start = incremental == nil && offset > 0 ? firstNewline + 1 : data.startIndex
            if start < end {
                for line in data[start..<end].split(separator: 0x0A) {
                    guard !Task.isCancelled else { return nil }
                    guard Self.lifecycleMarkers.contains(where: { line.range(of: $0) != nil }),
                          let record = try? decoder.decode(Record.self, from: line), record.type == "event_msg" else { continue }
                    apply(record, to: &cursor.turn)
                }
            }
            cursor.offset = offset + off_t(end + 1 - data.startIndex)
        }
        cursors[session.id] = cursor
        return cursor.turn
    }

    private func apply(_ record: Record, to turn: inout Turn?) {
        let payload = record.payload
        switch payload.type {
        case "task_started":
            guard let id = payload.turn_id, AgentSessionMetadataValidation.isValidIdentifier(id),
                  let start = Self.eventDate(record.timestamp, fallback: payload.started_at) else { return }
            turn = .running(id: id, startedAt: start)
        case "task_complete", "turn_aborted":
            if case .running(let id, _) = turn, let endedID = payload.turn_id, id != endedID { return }
            let status: AgentInboxStatus
            if payload.type == "turn_aborted" { status = .interrupted }
            else { status = payload.error == nil ? .completed : .failed }
            let id = payload.turn_id.flatMap { AgentSessionMetadataValidation.isValidIdentifier($0) ? $0 : nil }
            let endedAt = Self.eventDate(record.timestamp, fallback: payload.completed_at)
            let preview = String((payload.last_agent_message ?? "").prefix(configuration.maximumPreviewCharacters))
            turn = .ended(.init(id: id, status: status, endedAt: endedAt, preview: preview))
        default: break
        }
    }

    private static func eventDate(_ timestamp: String?, fallback: TimeInterval?) -> Date? {
        timestamp.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        } ?? fallback.map { Date(timeIntervalSince1970: $0) }
    }
}

/// Prefers native snapshots and uses rollout evidence only for sessions without a live snapshot.
struct CodexInboxActivity {
    private var nativeSessions: Set<String> = []
    private var running: [String: AgentSessionDescriptor] = [:]

    mutating func receiveNative(_ update: AgentInboxUpdate) -> AgentInboxUpdate {
        let id = update.session.id
        if update.status != .unknown {
            nativeSessions.insert(id)
        } else {
            nativeSessions.remove(id)
            if running[id] != nil {
                return AgentInboxUpdate(session: update.session, status: .running,
                                        pendingRequests: update.pendingRequests, observedAt: update.observedAt)
            }
        }
        return update
    }

    mutating func receiveRollouts(_ snapshot: CodexRolloutActivity.Snapshot) -> [AgentInboxUpdate] {
        let started = snapshot.running.values.filter { running[$0.id] == nil && !nativeSessions.contains($0.id) }
        let terminal = snapshot.terminalUpdates.filter { !nativeSessions.contains($0.session.id) }
        let terminalIDs = Set(terminal.map(\.session.id))
        let stopped = running.values.filter {
            snapshot.running[$0.id] == nil && !nativeSessions.contains($0.id) && !terminalIDs.contains($0.id)
        }
        running = snapshot.running
        return started.map { AgentInboxUpdate(session: $0, status: .running) } + terminal
            + stopped.map { AgentInboxUpdate(session: $0, status: snapshot.settled.contains($0.id) ? .idle : .unknown) }
    }
}
