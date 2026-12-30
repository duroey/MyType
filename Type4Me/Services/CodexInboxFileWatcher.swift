import CoreServices
import Darwin
import Foundation

/// FSEvents discovers paths. Vnode events also cover appends while Codex keeps a file open.
final class CodexInboxFileWatcher: @unchecked Sendable {
    struct Change: Sendable, Equatable {
        var transcripts: Set<String> = []
        var writers: Set<UUID> = []
        var titles = false
        var database = false
        var desktopReads = false
        var rescan = false
        var registry = false

        mutating func formUnion(_ other: Self) {
            transcripts.formUnion(other.transcripts)
            writers.formUnion(other.writers)
            titles = titles || other.titles
            database = database || other.database
            desktopReads = desktopReads || other.desktopReads
            rescan = rescan || other.rescan
            registry = registry || other.registry
        }
    }

    private let home: URL
    private let onChange: @Sendable (Change) -> Void
    private let queue = DispatchQueue(label: "mytype.codex-inbox-files", qos: .utility)
    private let queueKey = DispatchSpecificKey<Void>()
    private var stream: FSEventStreamRef?
    private var physicalRoot = ""
    private var ancestor: DispatchSourceFileSystemObject?
    private var files: [String: DispatchSourceFileSystemObject] = [:]
    private var transcripts: Set<String> = []
    private var pending = Change()
    private var delivery: DispatchWorkItem?

    init(home: URL, onChange: @escaping @Sendable (Change) -> Void) {
        self.home = home.standardizedFileURL.resolvingSymlinksInPath()
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    private func serialized<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    func start() -> Bool {
        serialized { stream != nil || ancestor != nil || connect() }
    }

    func stop() {
        serialized {
            disconnect()
            delivery?.cancel()
            delivery = nil
            pending = Change()
            transcripts.removeAll()
        }
    }

    /// Codex may keep a file open across many turns. A directory stream alone can miss those
    /// appends. Keep vnode subscriptions for registered writers, even between turns.
    @discardableResult
    func watchTranscripts(_ paths: Set<String>) -> Set<String> {
        serialized {
            guard stream != nil || ancestor != nil else { return [] }
            let wanted = Set(paths.filter { $0.hasPrefix(home.path + "/sessions/") && $0.hasSuffix(".jsonl") })
            for path in transcripts.subtracting(wanted) { files.removeValue(forKey: path)?.cancel() }
            transcripts = wanted
            if stream != nil {
                for path in wanted where files[path] == nil { watchFile(path) }
            }
            return wanted.filter { files[$0] == nil }
        }
    }

    private static let loss = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped |
        kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
    )
    private static let structural = FSEventStreamEventFlags(
        kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
    )
    private static let mutation = structural | FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)

    /// Classify paths even when they no longer exist. Ignore access metadata and SQLite shared memory.
    func change(for path: String, flags: FSEventStreamEventFlags) -> Change {
        if flags & Self.loss != 0 { return Change(rescan: true) }
        guard flags & Self.mutation != 0, flags & FSEventStreamEventFlags(kFSEventStreamEventFlagOwnEvent) == 0,
              path.hasPrefix(home.path + "/") else { return Change() }
        let name = path.dropFirst(home.path.count + 1)
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 {
            let relevant = name == "sessions" || name.hasPrefix("sessions/") || name == "thread-writer-locks"
            return Change(rescan: relevant && flags & Self.structural != 0)
        }
        if name.hasPrefix("sessions/"), name.hasSuffix(".jsonl") { return Change(transcripts: [path]) }
        if name.hasPrefix("thread-writer-locks/"), name.hasSuffix(".lock"),
           let id = UUID(uuidString: String(name.dropFirst("thread-writer-locks/".count).dropLast(5))) {
            return Change(writers: [id])
        }
        if name == "session_index.jsonl" { return Change(titles: true) }
        // The desktop sidebar also persists local unread membership independently of state_N.
        switch name {
        case ".codex-global-state.sqlite", ".codex-global-state.sqlite-journal", ".codex-global-state.sqlite-wal":
            return Change(desktopReads: true)
        default: break
        }
        if name.hasPrefix("state_"), let dot = name.firstIndex(of: ".") {
            let version = name[..<dot].dropFirst(6)
            let ext = name[dot...]
            if !version.isEmpty, version.utf8.allSatisfy({ (48...57).contains($0) }),
               ext == ".sqlite" || ext == ".sqlite-wal" || ext == ".sqlite-journal" {
                return Change(database: true)
            }
        }
        return Change()
    }

    // FSEvents can retain the context beyond stop(). Keep the owner weak and reject old streams.
    private final class Target {
        weak var owner: CodexInboxFileWatcher?
        init(_ owner: CodexInboxFileWatcher) { self.owner = owner }
    }

    private static let callback: FSEventStreamCallback = { stream, context, count, paths, flags, _ in
        guard let context, let owner = Unmanaged<Target>.fromOpaque(context).takeUnretainedValue().owner,
              owner.stream == stream else { return }
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
        for i in 0..<count {
            var path = names[i].map { String(cString: $0) } ?? ""
            // FSEvents uses physical paths. Foundation may refer to the same root via /var.
            if owner.physicalRoot != owner.home.path, path.hasPrefix(owner.physicalRoot + "/") {
                path = owner.home.path + path.dropFirst(owner.physicalRoot.count)
            }
            let change = owner.change(for: path, flags: flags[i])
            if change.titles || change.database || change.desktopReads || !change.transcripts.isEmpty { owner.watchFile(path) }
            owner.enqueue(change)
        }
    }

    private func connect() -> Bool {
        var root = home
        var missing: URL?
        var isDirectory: ObjCBool = false
        while !FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            guard root.path != "/" else { return false }
            missing = root
            root.deleteLastPathComponent()
        }
        if let missing { return waitForDirectory(missing, in: root) }
        guard let physical = realpath(home.path, nil) else { return false }
        physicalRoot = String(cString: physical)
        free(physical)
        let target = Target(self)
        defer { withExtendedLifetime(target) {} }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(target).toOpaque(), retain: { pointer in
            if let pointer = pointer as UnsafeRawPointer? { _ = Unmanaged<Target>.fromOpaque(pointer).retain() }
            return pointer
        }, release: { pointer in
            if let pointer = pointer as UnsafeRawPointer? { Unmanaged<Target>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        let options = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagIgnoreSelf
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, Self.callback, &context, [home.path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15, FSEventStreamCreateFlags(options)) else { return false }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }
        stream = created
        watchFile(registryPath)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [] {
            let path = home.appendingPathComponent(name).path
            let item = change(for: path, flags: Self.mutation)
            if item.titles || item.database || item.desktopReads { watchFile(path) }
        }
        for path in transcripts { watchFile(path) }
        return true
    }

    /// A missing home requires only a non-recursive watch on its nearest existing parent.
    private func waitForDirectory(_ child: URL, in parent: URL) -> Bool {
        let fd = Darwin.open(parent.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        let check: @Sendable (Bool) -> Void = { [weak self, weak source] moved in
            guard let self, let source, self.ancestor === source else { return }
            var directory: ObjCBool = false
            if moved || (FileManager.default.fileExists(atPath: child.path, isDirectory: &directory) && directory.boolValue) {
                self.enqueue(Change(rescan: true))
            }
        }
        source.setRegistrationHandler { check(false) }
        source.setEventHandler { [weak source] in
            guard let source else { return }
            check(!source.data.intersection([.rename, .delete, .revoke]).isEmpty)
        }
        source.setCancelHandler { Darwin.close(fd) }
        ancestor = source
        source.resume()
        return true
    }

    private func disconnect() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        ancestor?.cancel()
        ancestor = nil
        for source in files.values { source.cancel() }
        files.removeAll()
    }

    private var registryPath: String { home.path + "/thread-writer-locks" }

    private func watchFile(_ path: String) {
        // Closing another descriptor for the database can release SQLite's process-wide locks.
        guard !path.hasSuffix(".sqlite"), files[path] == nil, files.count < 128,
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path else { return }
        let registry = path == registryPath
        let fd = Darwin.open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (registry ? O_DIRECTORY : 0))
        guard fd >= 0 else { return }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (registry ? S_IFDIR : S_IFREG),
              info.st_uid == getuid() else {
            Darwin.close(fd)
            return
        }
        if path.hasSuffix(".jsonl"), path != home.path + "/session_index.jsonl" { transcripts.insert(path) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        // The kernel installs the source asynchronously. Detect an append or swap in that gap.
        let initial = info
        source.setRegistrationHandler { [weak self, weak source] in
            guard let self, let source, self.files[path] === source else { return }
            var current = stat()
            if lstat(path, &current) != 0 || current.st_dev != initial.st_dev || current.st_ino != initial.st_ino {
                self.files.removeValue(forKey: path)?.cancel()
                self.watchFile(path)
            } else if current.st_size == initial.st_size && current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec
                        && current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec { return }
            self.enqueue(registry ? Change(registry: true) : self.change(for: path, flags: Self.mutation))
        }
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, self.files[path] === source else { return }
            if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                self.files.removeValue(forKey: path)?.cancel()
                self.watchFile(path)
            }
            self.enqueue(registry ? Change(registry: true) : self.change(for: path, flags: Self.mutation))
        }
        source.setCancelHandler { Darwin.close(fd) }
        files[path] = source
        source.resume()
    }

    /// A fixed window from the first event bounds latency even during uninterrupted token streams.
    private func enqueue(_ change: Change) {
        guard change != Change() else { return }
        pending.formUnion(change)
        guard delivery == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let changes = self.pending
            self.pending = Change()
            self.delivery = nil
            if changes.rescan {
                self.disconnect()
                _ = self.connect()
            }
            self.onChange(changes)
        }
        delivery = work
        queue.asyncAfter(deadline: .now() + .milliseconds(160), execute: work)
    }
}
