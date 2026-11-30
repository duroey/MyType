import Darwin
import Foundation

/// Identity shared by the Codex owner's snapshots and the local event log.
struct CodexInboxTurn: Codable, Equatable, Sendable {
    let id: String
    let startedAt: Date?

    /// Compares distinct turns using a known start time, never a snapshot's arrival time.
    func follows(_ earlier: Self) -> Bool {
        guard id != earlier.id, let startedAt else { return false }
        return earlier.startedAt.map { startedAt > $0 } ?? false
    }
}

/// Reads local Codex turn boundaries and visible assistant messages.
struct CodexRolloutActivity {
    struct VisiblePreview: Equatable, Sendable {
        let text: String
        let observedAt: Date
        var messageID: String? = nil
    }

    struct Running: Equatable, Sendable {
        let session: AgentSessionDescriptor
        let turn: CodexInboxTurn
        let preview: VisiblePreview?
    }

    struct Snapshot: Sendable {
        var running: [String: Running] = [:]
        var settled: Set<String> = []
        var terminalUpdates: [AgentInboxUpdate] = []
    }

    private enum Turn: Equatable {
        case running(CodexInboxTurn, VisiblePreview?)
        case ended(Outcome)
    }

    private struct Outcome: Equatable {
        let turn: CodexInboxTurn?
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

    /// Decodes response items separately so new content fields cannot break lifecycle records.
    private struct ResponseRecord: Decodable {
        struct Payload: Decodable {
            struct Content: Decodable {
                let type: String
                let text: String?
            }
            let type: String
            let role: String
            let id: String?
            let phase: String?
            let turn_id: String?
            let content: [Content]
        }

        let type: String
        let timestamp: String?
        let payload: Payload
    }

    private static let desktopOriginators: Set<String> = ["Codex Desktop", "codex_work_desktop"]
    private static let lifecycleMarkers = ["task_started", "task_complete", "turn_aborted"].map { Data($0.utf8) }
    private static let visibleMessageMarkers = ["response_item", "assistant", "output_text"].map { Data($0.utf8) }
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

    /// Polls local turn activity and reconciles the exact unread completions retained by the inbox.
    ///
    /// Args:
    ///   isAllowed: Whether the user currently allows access to agent sessions.
    ///   applySnapshot: Applies activity and returns the session and turn IDs of pending completion notices.
    ///   acknowledgeReads: Consumes matching, committed read receipts in the current inbox.
    func run(isAllowed: @escaping @Sendable () -> Bool = { AgentSessionPrivacy.isAllowed },
             applySnapshot: @escaping @MainActor @Sendable (Snapshot) -> [String: String],
             acknowledgeReads: @escaping @MainActor @Sendable ([String: String]) -> Void) async {
        let worker = Task.detached(priority: .utility) {
            var activity = self
            let catalog = CodexMetadataSessionCatalog(metadataDirectory: home, configuration: .init(excludesSubagents: true))
            var reportedReadFailure = false
            while !Task.isCancelled && isAllowed() {
                let snapshot = activity.snapshot(loadSessions: catalog.loadSessions)
                guard !Task.isCancelled, isAllowed() else { return }
                let pending = await applySnapshot(snapshot)
                guard !Task.isCancelled, isAllowed() else { return }
                do {
                    let read = try catalog.readCompletionReceipts(for: pending)
                    if !read.isEmpty, !Task.isCancelled, isAllowed() { await acknowledgeReads(read) }
                    reportedReadFailure = false
                } catch is CancellationError {
                    return
                } catch {
                    if !reportedReadFailure {
                        DebugFileLogger.log("[AgentInbox] source=codex stage=readReceipts database=unavailable")
                        reportedReadFailure = true
                    }
                }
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
            case .running(let identity, let preview):
                if let writerStartedAt, let startedAt = identity.startedAt, startedAt >= writerStartedAt {
                    result.running[session.id] = .init(session: session, turn: identity, preview: preview)
                }
            case .ended(let outcome):
                result.settled.insert(session.id)
                if turn != previous, let endedAt = outcome.endedAt, endedAt >= monitoringStartedAt,
                   writerStartedAt.map({ endedAt >= $0 }) ?? true {
                    let completionID = outcome.status == .completed ? outcome.turn?.id : nil
                    if outcome.status != .completed || completionID != nil {
                        result.terminalUpdates.append(.init(session: session, status: outcome.status,
                                                            preview: outcome.preview, completionID: completionID,
                                                            codexTurn: outcome.turn))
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
                    if Self.lifecycleMarkers.contains(where: { line.range(of: $0) != nil }),
                       let record = try? decoder.decode(Record.self, from: line), record.type == "event_msg" {
                        apply(record, to: &cursor.turn)
                    } else if Self.visibleMessageMarkers.allSatisfy({ line.range(of: $0) != nil }),
                              let record = try? decoder.decode(ResponseRecord.self, from: line) {
                        applyVisibleMessage(record, to: &cursor.turn)
                    }
                }
            }
            cursor.offset = offset + off_t(end + 1 - data.startIndex)
        }
        cursors[session.id] = cursor
        return cursor.turn
    }

    /// Captures only user-visible assistant messages attributed to the active turn.
    private func applyVisibleMessage(_ record: ResponseRecord, to turn: inout Turn?) {
        let payload = record.payload
        guard record.type == "response_item", payload.type == "message", payload.role == "assistant",
              payload.phase == "commentary" || payload.phase == "final_answer",
              case .running(let identity, let previous) = turn,
              payload.turn_id == nil || payload.turn_id == identity.id else { return }
        let observedAt = Self.eventDate(record.timestamp, fallback: nil) ?? Date()
        guard observedAt >= (previous?.observedAt ?? identity.startedAt ?? .distantPast) else { return }
        let text = payload.content.compactMap { $0.type == "output_text" ? $0.text : nil }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        let preview = String(text.prefix(configuration.maximumPreviewCharacters))
        turn = .running(identity, .init(text: preview, observedAt: observedAt, messageID: payload.id))
    }

    /// Advances the verified lifecycle without replaying an earlier turn's terminal event.
    private func apply(_ record: Record, to turn: inout Turn?) {
        let payload = record.payload
        switch payload.type {
        case "task_started":
            guard let id = payload.turn_id, AgentSessionMetadataValidation.isValidIdentifier(id),
                  let start = Self.eventDate(record.timestamp, fallback: payload.started_at) else { return }
            if case .running(let identity, _) = turn, identity.id == id { return }
            turn = .running(.init(id: id, startedAt: start), nil)
        case "task_complete", "turn_aborted":
            let id = payload.turn_id.flatMap { AgentSessionMetadataValidation.isValidIdentifier($0) ? $0 : nil }
            var identity = id.map { CodexInboxTurn(id: $0, startedAt: nil) }
            var lastPreview: String?
            if case .running(let running, let preview) = turn {
                if let endedID = payload.turn_id, running.id != endedID { return }
                if id != nil { identity = running }
                lastPreview = preview?.text
            }
            let status: AgentInboxStatus
            if payload.type == "turn_aborted" { status = .interrupted }
            else { status = payload.error == nil ? .completed : .failed }
            let endedAt = Self.eventDate(record.timestamp, fallback: payload.completed_at)
            let finalText = payload.last_agent_message.flatMap { $0.isEmpty ? nil : $0 } ?? lastPreview ?? ""
            let preview = String(finalText.prefix(configuration.maximumPreviewCharacters))
            turn = .ended(.init(turn: identity, status: status, endedAt: endedAt, preview: preview))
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

/// Keeps native request and read state while merging visible messages for the current Codex turn.
struct CodexInboxActivity {
    private struct NativeObservation {
        let update: AgentInboxUpdate
        let preview: CodexRolloutActivity.VisiblePreview?
    }

    private var native: [String: NativeObservation] = [:]
    private var running: [String: CodexRolloutActivity.Running] = [:]

    /// Keeps the running preview on disconnect and protects a confirmed newer turn from an older native snapshot.
    mutating func receiveNative(_ update: AgentInboxUpdate) -> AgentInboxUpdate {
        let id = update.session.id
        let former = native[id]
        let active = running[id]
        if update.status == .unknown {
            if let active {
                // Keep the last confirmed text for this active turn across repeated disconnects.
                native[id] = former.flatMap { observation in
                    guard observation.update.codexTurn?.id == active.turn.id,
                          let preview = observation.preview else { return nil }
                    let disconnected = AgentInboxUpdate(session: update.session, status: .unknown, codexTurn: active.turn)
                    return .init(update: disconnected, preview: preview)
                }
                return runningUpdate(active, native: former, status: .running,
                                     pendingRequests: update.pendingRequests, observedAt: update.observedAt)
            }
            native.removeValue(forKey: id)
            return update
        }

        let previous = former?.update.codexTurn?.id == update.codexTurn?.id ? former?.preview : nil
        let sameMessage = update.previewMessageID == nil || update.previewMessageID == previous?.messageID
        let current = update.preview.isEmpty || (sameMessage && update.preview == previous?.text)
            ? previous : CodexRolloutActivity.VisiblePreview(text: update.preview, observedAt: update.observedAt,
                                                             messageID: update.previewMessageID)
        let observation = NativeObservation(update: update, preview: current)
        native[id] = observation
        guard let active, let identity = update.codexTurn else { return update }
        if active.turn.follows(identity) {
            return runningUpdate(active, native: observation, status: activeStatus(update.status), pendingRequests: update.pendingRequests,
                                 observedAt: update.observedAt)
        }
        if identity.id == active.turn.id, update.status == .running || update.status == .waiting {
            var result = update
            let preview = preferredPreview(active, native: observation)
            result.preview = preview?.text ?? ""
            result.previewMessageID = preview?.messageID
            return result
        }
        return update
    }

    /// Publishes a changed local preview even while a native observer tracks the same live turn.
    mutating func receiveRollouts(_ snapshot: CodexRolloutActivity.Snapshot) -> [AgentInboxUpdate] {
        let changed = snapshot.running.values.compactMap { active -> AgentInboxUpdate? in
            let id = active.session.id
            let previous = running[id]
            guard previous?.turn != active.turn || previous?.preview != active.preview else { return nil }
            let observation = native[id]
            var status: AgentInboxStatus = .running
            if let update = observation?.update, update.status != .unknown {
                guard let identity = update.codexTurn else { return nil }
                if identity.id == active.turn.id {
                    guard update.status == .running || update.status == .waiting else { return nil }
                } else if !active.turn.follows(identity) {
                    return nil
                }
                status = activeStatus(update.status)
            }
            return runningUpdate(active, native: observation, status: status)
        }
        let terminal = snapshot.terminalUpdates.filter { !nativeOwns($0.session.id, turn: $0.codexTurn) }
        let terminalIDs = Set(terminal.map(\.session.id))
        let stopped = running.values.filter {
            let id = $0.session.id
            return snapshot.running[id] == nil && !nativeOwns(id, turn: $0.turn) && !terminalIDs.contains(id)
        }
        running = snapshot.running
        native = native.filter { $0.value.update.status != .unknown || running[$0.key] != nil }
        return changed + terminal + stopped.map {
            AgentInboxUpdate(session: $0.session, status: snapshot.settled.contains($0.session.id) ? .idle : .unknown)
        }
    }

    /// Defers lifecycle to the owner unless the rollout has positively identified a newer turn.
    private func nativeOwns(_ sessionID: String, turn: CodexInboxTurn?) -> Bool {
        guard let update = native[sessionID]?.update, update.status != .unknown else { return false }
        guard let identity = update.codexTurn, let turn else { return true }
        return !turn.follows(identity)
    }

    /// Preserves verified native waiting state during a local progress update.
    private func activeStatus(_ nativeStatus: AgentInboxStatus) -> AgentInboxStatus {
        nativeStatus == .waiting ? .waiting : .running
    }

    /// Emits the active turn and bounded preview without replaying previous-turn completion or read evidence.
    private func runningUpdate(_ active: CodexRolloutActivity.Running, native: NativeObservation?, status: AgentInboxStatus,
                               pendingRequests: [AgentInboxRequest]? = nil, observedAt: Date = Date()) -> AgentInboxUpdate {
        let preview = preferredPreview(active, native: native)
        return .init(session: active.session, status: status, pendingRequests: pendingRequests, preview: preview?.text ?? "",
                     previewMessageID: preview?.messageID, observedAt: observedAt, codexTurn: active.turn)
    }

    /// Uses the latest observed visible change for this exact turn.
    private func preferredPreview(_ active: CodexRolloutActivity.Running, native: NativeObservation?) -> CodexRolloutActivity.VisiblePreview? {
        if let native, native.update.codexTurn?.id == active.turn.id, let preview = native.preview,
           active.preview.map({ preview.observedAt > $0.observedAt }) ?? true {
            return preview
        }
        return active.preview
    }
}
