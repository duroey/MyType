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
        var questions: [AgentInboxRequest] = []
        var answered: [String] = []
    }

    struct Snapshot: Sendable {
        var running: [String: Running] = [:]
        var settled: Set<String> = []
        var terminalUpdates: [AgentInboxUpdate] = []
        var stoppedWriters: [String: CodexInboxTurn] = [:]
        var delegated: [String: CodexInboxTurn] = [:]
    }

    private enum Turn: Equatable {
        case running(CodexInboxTurn, VisiblePreview?, QuestionState)
        case delegated(CodexInboxTurn)
        case ended(Outcome)
    }

    private struct QuestionState: Equatable {
        struct Draft: Equatable {
            let call: String
            let requests: [AgentInboxRequest]
        }
        var drafts: [Draft] = []
        var pending: [AgentInboxRequest] = []
        var answered: [String] = []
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
            let role: String?
            let name: String?
            let call_id: String?
            let arguments: String?
            let output: String?
            let id: String?
            let phase: String?
            let turn_id: String?
            let content: [Content]?
        }

        let type: String
        let timestamp: String?
        let payload: Payload
    }

    private struct QuestionArguments: Decodable {
        struct Question: Decodable { let title: String }
        let questions: [Question]
    }
    private struct DeliveryReceipt: Decodable { let accepted: Bool }

    private static let questionMarker = Data("request_user_input_async".utf8)
    private static let answerMarker = Data("<send_user_message_question_reply>".utf8)
    private static let outputMarker = Data("function_call_output".utf8)
    private static let lifecycleMarkers = ["task_started", "task_complete", "turn_aborted"].map { Data($0.utf8) }
    private static let visibleMessageMarkers = ["response_item", "assistant", "output_text"].map { Data($0.utf8) }
    private let home: URL
    private let configuration: AgentNotificationConfiguration
    private let monitoringStartedAt: Date
    private let isAgentExec: @Sendable (CodexExecLauncher.Invocation) -> Bool
    private var sessions: [AgentSessionDescriptor] = []
    private var cursors: [String: Cursor] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
         configuration: AgentNotificationConfiguration = .init(), monitoringStartedAt: Date = Date(),
         isAgentExec: (@Sendable (CodexExecLauncher.Invocation) -> Bool)? = nil) {
        self.home = home
        self.configuration = configuration
        self.monitoringStartedAt = monitoringStartedAt
        self.isAgentExec = isAgentExec ?? { CodexExecLauncher.isAgentLaunched($0, configuration: configuration) }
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
        let writers = scanWriters()
        if !writers.active.isEmpty, let refreshed = try? loadSessions() { sessions = refreshed }

        var result = Snapshot()
        var retained: Set<String> = []
        for session in sessions where session.application == .codex && !Task.isCancelled {
            guard let id = UUID(uuidString: session.sessionID) else { continue }
            let writer = writers.active[id]
            let writerStartedAt = writer?.startedAt
            guard writerStartedAt != nil || cursors[session.id] != nil else { continue }
            let previous = cursors[session.id]?.turn
            let turn = readTurn(for: session, writer: writer)
            switch turn {
            case .running(let identity, let preview, let questions):
                if let writerStartedAt, let startedAt = identity.startedAt, startedAt >= writerStartedAt {
                    result.running[session.id] = .init(session: session, turn: identity, preview: preview,
                                                       questions: questions.pending, answered: questions.answered)
                } else if case .running(let prior, _, _) = previous, prior == identity,
                          writerStartedAt != nil || writers.confirmedAbsent(id) {
                    // A paused client can release its lock without appending turn_aborted.
                    // A later writer opening the old transcript does not resume that turn.
                    result.stoppedWriters[session.id] = identity
                }
            case .delegated(let identity):
                result.delegated[session.id] = identity
                result.settled.insert(session.id)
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
        if writers.active.isEmpty { sessions.removeAll() }
        return result
    }

    private struct Writer {
        let lock: CodexExecLauncher.FileID
        let startedAt: Date
    }

    private struct WriterScan {
        var active: [UUID: Writer] = [:]
        var inactive: Set<UUID> = []
        var unreadable: Set<UUID> = []
        var complete = false

        func confirmedAbsent(_ id: UUID) -> Bool {
            active[id] == nil && !unreadable.contains(id) && (complete || inactive.contains(id))
        }
    }

    private func scanWriters() -> WriterScan {
        let directory = home.appendingPathComponent("thread-writer-locks", isDirectory: true)
        var scan = WriterScan()
        var failed = false
        guard FileManager.default.isReadableFile(atPath: directory.path),
              let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
                errorHandler: { _, _ in failed = true; return true }) else { return scan }
        for (index, entry) in entries.enumerated() {
            guard index < configuration.maximumRegistryEntries else { return scan }
            guard let file = entry as? URL, file.pathExtension == "lock",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            switch writerState(file) {
            case .active(let writer): scan.active[id] = writer
            case .inactive: scan.inactive.insert(id)
            case .unavailable: scan.unreadable.insert(id)
            }
        }
        scan.complete = !failed
        return scan
    }

    private enum WriterState { case active(Writer), inactive, unavailable }

    /// Query the kernel without taking a lock. Failed reads are not evidence of a pause.
    private func writerState(_ url: URL) -> WriterState {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? .inactive : .unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isOwnedFile(info) else { return .unavailable }
        var conflict = flock()
        conflict.l_type = Int16(F_WRLCK)
        conflict.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &conflict) == 0 else { return .unavailable }
        if conflict.l_type == Int16(F_UNLCK) { return .inactive }
        guard conflict.l_type == Int16(F_WRLCK) else { return .unavailable }
        let birth = info.st_birthtimespec
        let start = Date(timeIntervalSince1970: Double(birth.tv_sec) + Double(birth.tv_nsec / 1_000_000) / 1_000)
        return .active(.init(lock: .init(info), startedAt: start))
    }

    private func isOwnedFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    private mutating func readTurn(for session: AgentSessionDescriptor, writer: Writer?) -> Turn? {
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
                  record.type == "session_meta", record.payload.id == session.sessionID else {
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
                        apply(record, to: &cursor.turn) { turnID, startedAt in
                            guard let writer, startedAt >= writer.startedAt,
                                  Self.isExecStart(line, turnID: turnID) else { return false }
                            return isAgentExec(.init(lock: writer.lock, transcript: .init(info), startedAt: startedAt))
                        }
                    } else if case .running(_, _, let questions) = cursor.turn,
                              Self.visibleMessageMarkers.allSatisfy({ line.range(of: $0) != nil })
                                || line.range(of: Self.questionMarker) != nil
                                || line.range(of: Self.answerMarker) != nil
                                || (!questions.drafts.isEmpty && line.range(of: Self.outputMarker) != nil),
                              let record = try? decoder.decode(ResponseRecord.self, from: line) {
                        applyResponse(record, to: &cursor.turn)
                    }
                }
            }
            cursor.offset = offset + off_t(end + 1 - data.startIndex)
        }
        cursors[session.id] = cursor
        return cursor.turn
    }

    /// Reads only the visible message or the typed question event for the current verified turn.
    private func applyResponse(_ record: ResponseRecord, to turn: inout Turn?) {
        let payload = record.payload
        guard record.type == "response_item", case .running(let identity, let previous, var questions) = turn,
              payload.turn_id == nil || payload.turn_id == identity.id else { return }
        let limit = configuration.maximumPendingRequests
        switch payload.type {
        case "function_call":
            guard payload.name == "request_user_input_async", let call = payload.call_id,
                  AgentSessionMetadataValidation.isValidIdentifier(call), let raw = payload.arguments,
                  raw.utf8.count <= configuration.maximumTranscriptTailBytes,
                  let args = try? JSONDecoder().decode(QuestionArguments.self, from: Data(raw.utf8)) else { return }
            let requests = args.questions.prefix(limit).enumerated().compactMap { index, question -> AgentInboxRequest? in
                guard !question.title.isEmpty else { return nil }
                return .init(id: CodexAsyncInput.requestID(sourceID: call, index: index), kind: .input,
                             text: String(question.title.prefix(configuration.maximumPreviewCharacters)))
            }
            guard !requests.isEmpty else { return }
            questions.drafts.removeAll { $0.call == call }
            questions.drafts.append(.init(call: call, requests: requests))
            if questions.drafts.count > limit { questions.drafts.removeFirst() }
        case "function_call_output":
            guard let call = payload.call_id, let index = questions.drafts.firstIndex(where: { $0.call == call }) else { return }
            let draft = questions.drafts.remove(at: index)
            if let raw = payload.output, raw.utf8.count <= configuration.maximumTranscriptTailBytes,
               (try? JSONDecoder().decode(DeliveryReceipt.self, from: Data(raw.utf8)))?.accepted == true {
                let known = Set(questions.pending.map(\.id) + questions.answered)
                questions.pending += draft.requests.filter { !known.contains($0.id) }
                questions.pending = Array(questions.pending.suffix(limit))
            }
        case "message":
            guard let content = payload.content else { return }
            if payload.role == "user", content.count == 1, content[0].type == "input_text", let raw = content[0].text {
                let answered = CodexAsyncInput.answeredIdentities(in: raw, maximumBytes: configuration.maximumTranscriptTailBytes)
                    .compactMap(CodexAsyncInput.requestID(for:))
                guard !answered.isEmpty else { return }
                let ids = Set(answered)
                questions.answered.removeAll { ids.contains($0) }
                questions.answered += answered
                questions.answered = Array(questions.answered.suffix(configuration.maximumCompletionReceipts))
                questions.pending.removeAll { ids.contains($0.id) }
            } else {
                guard payload.role == "assistant", payload.phase == "commentary" || payload.phase == "final_answer" else { return }
                let observedAt = Self.eventDate(record.timestamp, fallback: nil) ?? Date()
                guard observedAt >= (previous?.observedAt ?? identity.startedAt ?? .distantPast) else { return }
                let text = content.compactMap { $0.type == "output_text" ? $0.text : nil }.joined(separator: "\n")
                guard !text.isEmpty else { return }
                let preview = String(text.prefix(configuration.maximumPreviewCharacters))
                turn = .running(identity, .init(text: preview, observedAt: observedAt, messageID: payload.id), questions)
                return
            }
        default: return
        }
        turn = .running(identity, previous, questions)
    }

    /// Attribution is optional. An unfamiliar shape must not break the turn lifecycle.
    private static func isExecStart(_ line: Data, turnID: String) -> Bool {
        guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = record["payload"] as? [String: Any],
              let attribution = payload["turn_attribution"] as? [String: Any],
              attribution["turn_trigger"] as? String == "exec" else { return false }
        return attribution["turn_id"] == nil || attribution["turn_id"] as? String == turnID
    }

    /// Decide once per start. The same thread may be resumed later by a person.
    private func apply(_ record: Record, to turn: inout Turn?, isDelegated: (String, Date) -> Bool) {
        let payload = record.payload
        switch payload.type {
        case "task_started":
            guard let id = payload.turn_id, AgentSessionMetadataValidation.isValidIdentifier(id),
                  let start = Self.eventDate(record.timestamp, fallback: payload.started_at) else { return }
            if case .running(let identity, _, _) = turn, identity.id == id { return }
            if case .delegated(let identity) = turn, identity.id == id { return }
            let identity = CodexInboxTurn(id: id, startedAt: start)
            turn = isDelegated(id, start) ? .delegated(identity) : .running(identity, nil, .init())
        case "task_complete", "turn_aborted":
            // The writer can already have exited by the time its final bytes are read.
            if case .delegated = turn { return }
            let id = payload.turn_id.flatMap { AgentSessionMetadataValidation.isValidIdentifier($0) ? $0 : nil }
            var identity = id.map { CodexInboxTurn(id: $0, startedAt: nil) }
            var lastPreview: String?
            if case .running(let running, let preview, _) = turn {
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
    private var ownerRequests: [String: [AgentInboxRequest]] = [:]
    private var delegated: [String: CodexInboxTurn] = [:]

    /// A desktop snapshot of the same CLI turn can race the local writer scan.
    /// Never infer ownership of another turn (or a request without a turn ID).
    func isDelegated(_ update: AgentInboxUpdate) -> Bool {
        guard let turn = delegated[update.session.id] else { return false }
        return update.codexTurn?.id == turn.id
    }

    /// Keeps the running preview on disconnect and protects a confirmed newer turn from an older native snapshot.
    mutating func receiveNative(_ update: AgentInboxUpdate) -> AgentInboxUpdate {
        let id = update.session.id
        var result = projectNative(update)
        if let requests = result.pendingRequests { ownerRequests[id] = requests.isEmpty ? nil : requests }
        if let active = running[id], result.status == .running || result.status == .waiting,
           result.codexTurn == nil || result.codexTurn?.id == active.turn.id,
           !active.questions.isEmpty || !active.answered.isEmpty {
            result.pendingRequests = requests(for: active)
        } else if running[id] == nil, update.status == .unknown {
            ownerRequests.removeValue(forKey: id)
        }
        return result
    }

    private mutating func projectNative(_ update: AgentInboxUpdate) -> AgentInboxUpdate {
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
        delegated = snapshot.delegated
        for (id, turn) in delegated where native[id]?.update.codexTurn?.id == turn.id {
            native[id] = nil
            ownerRequests[id] = nil
        }
        for (id, active) in snapshot.running {
            if let previous = running[id], previous.turn.id != active.turn.id {
                let ended = Set(previous.questions.map(\.id) + previous.answered)
                ownerRequests[id]?.removeAll { ended.contains($0.id) }
            }
        }
        let changed = snapshot.running.values.compactMap { active -> AgentInboxUpdate? in
            let id = active.session.id
            let previous = running[id]
            guard previous?.turn != active.turn || previous?.preview != active.preview
                    || previous?.questions != active.questions || previous?.answered != active.answered else { return nil }
            let hasQuestions = !active.questions.isEmpty || !active.answered.isEmpty || previous?.questions.isEmpty == false
            let observation = native[id]
            var status: AgentInboxStatus = .running
            if let update = observation?.update, update.status != .unknown {
                if let identity = update.codexTurn {
                    if identity.id == active.turn.id {
                        guard update.status == .running || update.status == .waiting else { return nil }
                    } else if !active.turn.follows(identity) {
                        return nil
                    }
                } else if !hasQuestions || (update.status != .running && update.status != .waiting) {
                    return nil
                }
                status = activeStatus(update.status)
            }
            return runningUpdate(active, native: observation, status: status,
                                 pendingRequests: hasQuestions ? requests(for: active) : nil)
        }
        var terminal = snapshot.terminalUpdates.filter { !nativeOwns($0.session.id, turn: $0.codexTurn) }
        let terminalIDs = Set(terminal.map(\.session.id))
        var stopped: [AgentInboxUpdate] = []
        for previous in running.values where snapshot.running[previous.session.id] == nil {
            let id = previous.session.id
            let retiring = Set(previous.questions.map(\.id) + previous.answered)
            let remaining = (ownerRequests[id] ?? []).filter { !retiring.contains($0.id) }
            if !retiring.isEmpty { ownerRequests[id] = remaining.isEmpty ? nil : remaining }
            if terminalIDs.contains(id) {
                if !retiring.isEmpty, let i = terminal.firstIndex(where: { $0.session.id == id }) {
                    terminal[i].pendingRequests = remaining
                }
            } else if !nativeOwns(id, turn: previous.turn) {
                let status: AgentInboxStatus
                if snapshot.settled.contains(id) { status = .idle }
                else if snapshot.stoppedWriters[id] == previous.turn { status = .interrupted }
                else { status = .unknown }
                stopped.append(.init(session: previous.session, status: status,
                                     pendingRequests: retiring.isEmpty ? nil : remaining, codexTurn: previous.turn))
            } else if !retiring.isEmpty, let owner = native[id]?.update {
                stopped.append(.init(session: owner.session, status: owner.status, pendingRequests: remaining,
                                     codexTurn: owner.codexTurn))
            }
        }
        running = snapshot.running
        native = native.filter { $0.value.update.status != .unknown || running[$0.key] != nil }
        ownerRequests = ownerRequests.filter { native[$0.key] != nil || running[$0.key] != nil }
        return changed + terminal + stopped
    }

    /// A native snapshot can omit an asynchronous tool card, or include the very same card.
    /// Merge by stable question ID and honor an explicit answer from the verified conversation.
    private func requests(for active: CodexRolloutActivity.Running) -> [AgentInboxRequest] {
        var seen = Set(active.answered)
        let requests = ((ownerRequests[active.session.id] ?? []) + active.questions).filter { seen.insert($0.id).inserted }
        if requests.contains(where: { $0.kind == .input && !$0.id.hasPrefix(CodexAsyncInput.waitingFlagPrefix) }) {
            return requests.filter { !$0.id.hasPrefix(CodexAsyncInput.waitingFlagPrefix) }
        }
        return requests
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
