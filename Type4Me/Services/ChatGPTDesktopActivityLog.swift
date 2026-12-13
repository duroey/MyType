import Darwin
import Foundation

/// Numeric activity flags shared by the desktop sidebar catalog and native async-status events.
enum ChatGPTAsyncActivity {
    static let runningCodes = [1, 3, 5, 6, 7]
    static let unread = 4
    static let sqlRunningCodes = runningCodes.map(String.init).joined(separator: ",")

    /// Tests only numeric phases classified as running by the desktop.
    static func isRunning(_ value: Int?) -> Bool {
        value.map(runningCodes.contains) ?? false
    }
}

/// Observes explicit ChatGPT conversation states published by the desktop renderer.
struct ChatGPTDesktopActivityLog {
    enum Activity: Equatable, Sendable { case running, idle, failed }

    enum WorkOrigin: Equatable, Sendable {
        case binding(owner: String)
        case catalog
    }

    struct Observation: Equatable, Sendable {
        let conversationID: String
        let timestamp: Date
        let activity: Activity
        var work: WorkOrigin?
    }

    private struct WorkRoute {
        let id: String
        let timestamp: Date
        let activity: Activity

        var isTemporary: Bool { id.hasPrefix("local-chatgpt:") }
    }

    struct Configuration: Sendable {
        var maximumDirectoryEntries = 512
        var maximumFiles = 12
        var maximumBytesPerFile = 256 * 1_024
        var maximumBytesPerPoll = 1_024 * 1_024
        var maximumLineBytes = 8 * 1_024
        var maximumObservationAge: TimeInterval = 5 * 60
        var maximumBindingWait: TimeInterval = 5 * 60
        var maximumClockSkew: TimeInterval = 2
        var maximumWorkRoutes = 512
    }

    private struct FileID: Hashable { let device: dev_t; let inode: ino_t }

    private struct File {
        let day: FileHandle
        let name: String
        let id: FileID
        let size: Int
        let modified: timespec
        let launch: String
        let started: Date
        let part: Int
        let isMainThread: Bool
    }

    private struct Cursor {
        let size: Int
        let modified: timespec
        let offset: Int
        let discardPartial: Bool

        func unchanged(_ file: File) -> Bool {
            size == file.size && modified.tv_sec == file.modified.tv_sec && modified.tv_nsec == file.modified.tv_nsec
        }
    }

    private static let header = Data(" info [electron-message-handler] chatgpt_".utf8)
    private static let prepared = Data(" info [browser-session-registry] IAB_LIFECYCLE prepared local Work session route ".utf8)
    private static let canceled = Data(" info [browser-session-registry] IAB_LIFECYCLE canceled local Work session route ".utf8)
    private let logRoot: URL
    private let monitoringStartedAt: Date
    private let configuration: Configuration
    private let desktopPID: Int32?
    private let desktopLaunchDate: Date?
    private let checksLiveProcess: Bool
    private var cursors: [FileID: Cursor] = [:]
    private var pendingWork: [WorkRoute] = []
    private(set) var launchID: String?

    var pendingWorkIDs: Set<String> { Set(pendingWork.filter(\.isTemporary).map(\.id)) }

    /// A first turn needs the current renderer's temporary ID binding. Follow-up turns already
    /// carry the conversation ID, but only a visible row in this account may supply their metadata.
    mutating func resolveWork(_ renderer: ChatGPTDesktopActivityCatalog.Renderer) -> [Observation] {
        guard renderer.owner != "signed-out" else {
            discardWorkRoutes()
            return []
        }
        var events: [Observation] = []
        pendingWork.removeAll { route in
            let id: String
            let origin: WorkOrigin
            if route.isTemporary {
                guard let bound = renderer.bindings[route.id] else { return false }
                id = bound
                origin = .binding(owner: renderer.owner)
            } else {
                id = route.id
                origin = .catalog
            }
            events.append(.init(conversationID: id, timestamp: route.timestamp,
                                activity: route.activity, work: origin))
            return true
        }
        return events
    }

    mutating func discardWorkRoutes() { pendingWork.removeAll() }

    /// Creates a passive reader for recent, owned desktop diagnostics.
    ///
    /// Args:
    ///   logRoot: Desktop logger's root containing UTC year, month and day directories.
    ///   monitoringStartedAt: Start of this permission-scoped observation session.
    ///   desktopPID: Verified desktop main-process PID. Production binds to this process lifetime.
    ///   desktopLaunchDate: Explicit process start time for an isolated fixture.
    ///   configuration: Bounds for directory enumeration, log reads and freshness.
    init(logRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/com.openai.codex", isDirectory: true),
         monitoringStartedAt: Date = Date(), desktopPID: Int32? = nil, desktopLaunchDate: Date? = nil,
         configuration: Configuration = .init()) {
        self.logRoot = logRoot
        self.monitoringStartedAt = monitoringStartedAt
        self.desktopPID = desktopPID
        self.desktopLaunchDate = desktopLaunchDate ?? desktopPID.flatMap(Self.processStart)
        self.checksLiveProcess = desktopPID != nil && desktopLaunchDate == nil
        self.configuration = configuration
    }

    /// Reads complete new records and returns them in observation order, including across rotation.
    ///
    /// Args:
    ///   now: Wall-clock time used only to bound the age of the record's own timestamp.
    /// Returns:
    ///   Explicit state reports for UUID-identified conversations.
    /// Throws:
    ///   CancellationError: The owning monitor was cancelled during a read.
    mutating func poll(now: Date = Date()) throws -> [Observation] {
        try Task.checkCancellation()
        if let pid = desktopPID, desktopLaunchDate == nil || (checksLiveProcess && Self.processStart(pid) != desktopLaunchDate) {
            launchID = nil
            cursors.removeAll()
            discardWorkRoutes()
            return []
        }
        var files = try candidates(now: now)
        if desktopPID != nil {
            if launchID == nil {
                let boots = Set(files.filter(\.isMainThread).map(\.launch))
                guard boots.count == 1 else { return [] }
                launchID = boots.first
            }
            files.removeAll { $0.launch != launchID }
        }
        // Spend each poll on the newest modified files first, then process their events chronologically.
        files.sort {
            if $0.modified.tv_sec != $1.modified.tv_sec { return $0.modified.tv_sec > $1.modified.tv_sec }
            if $0.modified.tv_nsec != $1.modified.tv_nsec { return $0.modified.tv_nsec > $1.modified.tv_nsec }
            return $0.name < $1.name
        }
        let selected = files.prefix(max(0, configuration.maximumFiles))
        let ids = Set(selected.map(\.id))
        cursors = cursors.filter { ids.contains($0.key) }
        let changed = selected.filter { cursors[$0.id]?.unchanged($0) != true && $0.size > 0 }.sorted {
            if $0.started != $1.started { return $0.started < $1.started }
            if $0.part != $1.part { return $0.part < $1.part }
            return $0.name < $1.name
        }
        var remaining = configuration.maximumBytesPerPoll
        var reports: [Observation] = []
        var routes: [WorkRoute] = []
        let oldest = max(monitoringStartedAt, now).addingTimeInterval(-configuration.maximumObservationAge)
        let newest = now.addingTimeInterval(configuration.maximumClockSkew)
        for (index, file) in changed.enumerated() {
            try Task.checkCancellation()
            let budget = min(configuration.maximumBytesPerFile, remaining / (changed.count - index))
            guard budget > 0 else { break }
            remaining -= try read(file, budget: budget, oldest: oldest, newest: newest, into: &reports, routes: &routes)
        }
        // A longer bootstrap window for paired events must not extend the wait for a missing binding.
        let pendingCutoff = max(oldest, now.addingTimeInterval(-configuration.maximumBindingWait))
        pendingWork.removeAll { $0.timestamp < pendingCutoff }
        pendingWork.append(contentsOf: routes)
        if pendingWork.count > configuration.maximumWorkRoutes {
            pendingWork = Array(pendingWork.sorted { $0.timestamp < $1.timestamp }.suffix(configuration.maximumWorkRoutes))
        }
        return reports.enumerated().sorted {
            $0.element.timestamp == $1.element.timestamp ? $0.offset < $1.offset : $0.element.timestamp < $1.element.timestamp
        }.map(\.element)
    }

    /// Lists controlled filename shapes through owned, symlink-resistant UTC directory descriptors.
    private func candidates(now: Date) throws -> [File] {
        guard let root = Self.directory(logRoot.path, parent: AT_FDCWD) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var days = [now, calendar.date(byAdding: .day, value: -1, to: now) ?? now]
        if let desktopLaunchDate { days.append(desktopLaunchDate) }
        var files: [File] = []
        for day in Set(days.map { calendar.startOfDay(for: $0) }) {
            try Task.checkCancellation()
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            guard let year = Self.directory(String(format: "%04d", parts.year!), parent: root.fileDescriptor),
                  let month = Self.directory(String(format: "%02d", parts.month!), parent: year.fileDescriptor),
                  let directory = Self.directory(String(format: "%02d", parts.day!), parent: month.fileDescriptor)
            else { continue }
            let duplicate = dup(directory.fileDescriptor)
            guard duplicate >= 0 else { continue }
            guard let entries = fdopendir(duplicate) else { close(duplicate); continue }
            defer { closedir(entries) }
            for _ in 0..<max(0, configuration.maximumDirectoryEntries) {
                guard let entry = readdir(entries) else { break }
                try Task.checkCancellation()
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                guard let file = candidate(name: name, directory: directory, day: day) else { continue }
                files.append(file)
            }
        }
        return files
    }

    /// Accepts only a real desktop log filename for the requested lifetime and a privately owned regular file.
    private func candidate(name: String, directory: FileHandle, day: Date) -> File? {
        let prefix = "codex-desktop-"
        guard name.hasPrefix(prefix), name.hasSuffix(".log") else { return nil }
        let stem = name.dropFirst(prefix.count).dropLast(4)
        guard let end = stem.index(stem.startIndex, offsetBy: 36, limitedBy: stem.endIndex),
              end < stem.endIndex, stem[end] == "-", let uuid = UUID(uuidString: String(stem[..<end])) else { return nil }
        let fields = stem[stem.index(after: end)...].split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 5, let pid = Int32(fields[0]), pid > 0, desktopPID == nil || desktopPID == pid,
              fields[1].first == "t", let thread = UInt(fields[1].dropFirst()),
              fields[2].first == "i", UInt(fields[2].dropFirst()) != nil,
              fields[3].count == 6, let hour = Int(fields[3].prefix(2)), (0..<24).contains(hour),
              let minute = Int(fields[3].dropFirst(2).prefix(2)), (0..<60).contains(minute),
              let second = Int(fields[3].suffix(2)), (0..<60).contains(second),
              let part = Int(fields[4]), part >= 0 else { return nil }
        let started = day.addingTimeInterval(TimeInterval(hour * 3600 + minute * 60 + second))
        if let birth = desktopLaunchDate, started.timeIntervalSince1970 < floor(birth.timeIntervalSince1970) { return nil }
        var st = stat()
        guard fstatat(directory.fileDescriptor, name, &st, AT_SYMLINK_NOFOLLOW) == 0, Self.isOwnedRegular(st) else { return nil }
        return File(day: directory, name: name, id: .init(device: st.st_dev, inode: st.st_ino), size: Int(st.st_size),
                    modified: st.st_mtimespec, launch: uuid.uuidString.lowercased(), started: started,
                    part: part, isMainThread: thread == 0)
    }

    /// Advances a size-bounded cursor without retaining log content between polls.
    private mutating func read(_ file: File, budget: Int, oldest: Date, newest: Date,
                               into reports: inout [Observation], routes: inout [WorkRoute]) throws -> Int {
        let fd = openat(file.day.fileDescriptor, file.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return 0 }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, Self.isOwnedRegular(st), st.st_dev == file.id.device, st.st_ino == file.id.inode,
              st.st_size >= file.size else { return 0 }
        let old = cursors[file.id].flatMap { $0.size < file.size ? $0 : nil }
        let from = max(old?.offset ?? 0, file.size - budget)
        let skip = from > (old?.offset ?? 0) || old?.discardPartial == true
        guard (try? handle.seek(toOffset: UInt64(from))) != nil,
              let bytes = try? handle.read(upToCount: file.size - from), !bytes.isEmpty else { return 0 }
        var start = bytes.startIndex
        var partial = skip
        while let newline = bytes[start...].firstIndex(of: 10) {
            try Task.checkCancellation()
            if !partial, newline - start <= configuration.maximumLineBytes {
                let line = bytes[start..<newline]
                if let observation = Self.parse(line), observation.timestamp >= oldest, observation.timestamp <= newest {
                    reports.append(observation)
                } else if file.isMainThread, let route = Self.workRoute(line),
                          route.timestamp >= oldest, route.timestamp <= newest {
                    routes.append(route)
                }
            }
            partial = false
            start = newline + 1
        }
        if bytes.endIndex - start > configuration.maximumLineBytes { partial = true }
        let next = from + (partial ? bytes.endIndex : start)
        cursors[file.id] = Cursor(size: from + bytes.count, modified: file.modified, offset: next, discardPartial: partial)
        return bytes.count
    }

    /// Opening a tab also captures a browser route. Only the Work-specific pair marks turn boundaries.
    private static func workRoute(_ line: Data.SubSequence) -> WorkRoute? {
        guard let space = line.firstIndex(of: 32) else { return nil }
        let message = line[space...]
        let phase: Activity
        let fields: Data.SubSequence
        if message.starts(with: prepared) {
            phase = .running
            fields = message.dropFirst(prepared.count)
        } else if message.starts(with: canceled) {
            phase = .idle
            fields = message.dropFirst(canceled.count)
        } else { return nil }
        let tokens = String(decoding: fields, as: UTF8.self).split(separator: " ")
        let prefix = "conversationId="
        let local = "local-chatgpt:"
        func positiveID(_ token: Substring, _ name: String) -> Bool {
            token.hasPrefix(name) && (UInt(token.dropFirst(name.count)) ?? 0) > 0
        }
        guard tokens.count == 3, tokens[0].hasPrefix(prefix) else { return nil }
        let raw = tokens[0].dropFirst(prefix.count)
        let namespace = raw.hasPrefix(local) ? local : ""
        let uuid = raw.dropFirst(namespace.count)
        guard uuid.utf8.count == 36, let id = UUID(uuidString: String(uuid)),
              positiveID(tokens[1], "ownerWebContentsId="), positiveID(tokens[2], "windowId="),
              let time = timestamp(line[..<space]) else { return nil }
        return WorkRoute(id: namespace + id.uuidString.lowercased(), timestamp: time, activity: phase)
    }

    private static func timestamp(_ bytes: Data.SubSequence) -> Date? {
        let stamp = String(decoding: bytes, as: UTF8.self)
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
            ?? (try? Date.ISO8601FormatStyle().parse(stamp))
    }

    /// Decodes only the conversation identifier and state fields from known renderer events.
    private static func parse(_ line: Data.SubSequence) -> Observation? {
        guard let space = line.firstIndex(of: 32), line[space...].starts(with: header) else { return nil }
        let tokens = line[space...].split(separator: 32)
        guard tokens.count >= 4 else { return nil }
        let event = String(decoding: tokens[2], as: UTF8.self)
        switch event {
        case "chatgpt_conversation_refetch_completed", "chatgpt_conversation_refetch_started",
             "chatgpt_conversation_async_status_updated", "chatgpt_completion_transport_recovery_completed": break
        default: return nil
        }
        let keys = ["conversationId", "statusAfter", "statusBefore", "asyncStatus", "currentNodeApplied"]
        var fields: [String: String] = [:]
        for token in tokens.dropFirst(3) {
            guard let separator = token.firstIndex(of: 61), separator - token.startIndex <= 18 else { continue }
            let key = String(decoding: token[..<separator], as: UTF8.self)
            guard keys.contains(key) else { continue }
            let value = token[(separator + 1)...]
            guard value.count <= 36, fields[key] == nil else { return nil }
            fields[key] = String(decoding: value, as: UTF8.self)
        }
        guard let rawID = fields["conversationId"], rawID.count == 36, let id = UUID(uuidString: rawID) else { return nil }
        let activity: Activity
        switch event {
        case "chatgpt_conversation_refetch_completed", "chatgpt_conversation_refetch_started":
            let settled = event == "chatgpt_conversation_refetch_completed"
            switch fields[settled ? "statusAfter" : "statusBefore"] {
            case "active-async-turn", "active-tpp-turn", "streaming": activity = .running
            case "idle" where settled && fields["currentNodeApplied"] != "false": activity = .idle
            case "error" where settled && fields["currentNodeApplied"] != "false": activity = .failed
            default: return nil
            }
        default:
            guard let value = fields["asyncStatus"], let flag = Int(value),
                  String(flag) == value, ChatGPTAsyncActivity.isRunning(flag) else { return nil }
            activity = .running
        }
        guard let time = timestamp(line[..<space]) else { return nil }
        return Observation(conversationID: id.uuidString.lowercased(), timestamp: time, activity: activity)
    }

    /// Opens an owned directory without following a replacement symlink.
    private static func directory(_ name: String, parent: Int32) -> FileHandle? {
        let fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid() else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func isOwnedRegular(_ st: stat) -> Bool {
        st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid() && st.st_size >= 0
    }

    /// Reads the kernel's process start time so a reused PID cannot revive a previous desktop launch.
    private static func processStart(_ pid: Int32) -> Date? {
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: information))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(information.pbi_start_tvsec) + Double(information.pbi_start_tvusec) / 1_000_000)
    }
}
