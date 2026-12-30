import CoreServices
import Darwin
import XCTest
@testable import Type4Me

final class CodexInboxFileWatcherTests: XCTestCase {
    private typealias Change = CodexInboxFileWatcher.Change

    private func temporaryHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testRoutesAndCombinesOnlyRelevantMutationsEvenAfterDeletion() throws {
        let root = try temporaryHome()
        let watcher = CodexInboxFileWatcher(home: root) { _ in }
        let id = UUID()
        let first = root.path + "/sessions/2026/12/30/a.jsonl"
        let second = root.path + "/sessions/b.jsonl"
        var batch = Change()
        for path in [first, second, first, root.path + "/thread-writer-locks/\(id).lock",
                     root.path + "/session_index.jsonl", root.path + "/state_12.sqlite-wal"] {
            batch.formUnion(watcher.change(for: path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)))
        }
        XCTAssertEqual(batch, Change(transcripts: [first, second], writers: [id], titles: true, database: true))

        let modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        for suffix in ["", "-wal", "-journal"] {
            XCTAssertEqual(watcher.change(for: root.path + "/state_9.sqlite" + suffix, flags: modified),
                           Change(database: true))
        }
        for path in ["/state_9.sqlite-shm", "/state_.sqlite", "/state_9b.sqlite", "/state_1.sqlite-wal.tmp",
                     "/log/state_9.sqlite", "/log/session_index.jsonl", "/logs_1.sqlite-wal",
                     "/thread-writer-locks/x.lock", "/sessions/abc.jsonl.tmp", "/archived_sessions/a.jsonl",
                     "-other/sessions/a.jsonl"] {
            XCTAssertEqual(watcher.change(for: root.path + path, flags: modified), Change(), path)
        }
        XCTAssertEqual(watcher.change(for: first, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod)), Change())
        XCTAssertEqual(watcher.change(for: first, flags: modified | FSEventStreamEventFlags(kFSEventStreamEventFlagOwnEvent)), Change())
    }

    func testDroppedEventsAndDirectoryMovesRequestReconciliation() throws {
        let root = try temporaryHome()
        let watcher = CodexInboxFileWatcher(home: root) { _ in }
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagRootChanged,
                     kFSEventStreamEventFlagEventIdsWrapped] {
            XCTAssertEqual(watcher.change(for: root.path, flags: FSEventStreamEventFlags(flag)), Change(rescan: true))
        }
        let move = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        XCTAssertTrue(watcher.change(for: root.path + "/sessions/2026", flags: move).rescan)
        XCTAssertTrue(watcher.change(for: root.path + "/thread-writer-locks", flags: move).rescan)
        XCTAssertEqual(watcher.change(for: root.path + "/log", flags: move), Change())
    }

    func testMissingHomeIsNeverCreatedByWatcherAndBecomesObservable() throws {
        let root = try temporaryHome().appendingPathComponent("missing/home", isDirectory: true)
        let ready = expectation(description: "home appeared")
        let watcher = CodexInboxFileWatcher(home: root) { change in
            if change.rescan { ready.fulfill() }
        }
        defer { watcher.stop() }
        XCTAssertTrue(watcher.start())
        XCTAssertTrue(watcher.start())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        wait(for: [ready], timeout: 4)
    }

    func testExternalWriterDiscoversNewFilesWithoutPreexistingDescriptors() throws {
        let root = try temporaryHome()
        for name in ["sessions", "thread-writer-locks"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let id = UUID()
        let path = root.path + "/sessions/new.jsonl"
        let observed = expectation(description: "new transcript, lock, index and WAL")
        // Callbacks are serialized by the watcher and a single write burst can span multiple batches.
        final class Recorder: @unchecked Sendable { var batch = Change() }
        let recorder = Recorder()
        let expected = Change(transcripts: [path], writers: [id], titles: true, database: true, registry: true)
        let watcher = CodexInboxFileWatcher(home: root) { change in
            guard recorder.batch != expected else { return }
            recorder.batch.formUnion(change)
            if recorder.batch == expected { observed.fulfill() }
        }
        defer { watcher.stop() }
        XCTAssertTrue(watcher.start())
        // FSEvents ignores the observer's own process, just as it does for SQLite reads in the app.
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        writer.arguments = [path, root.path + "/thread-writer-locks/\(id).lock",
                            root.path + "/session_index.jsonl", root.path + "/state_2.sqlite-wal"]
        try writer.run()
        writer.waitUntilExit()
        XCTAssertEqual(writer.terminationStatus, 0)
        wait(for: [observed], timeout: 5)
    }

    /// The writer holds the lock file open. The directory vnode must discover it even
    /// when self-generated FSEvents are filtered, without waiting for a close.
    func testOpenRegistrationIsDiscoveredAndLaterRemoved() throws {
        let root = try temporaryHome()
        let registry = root.appendingPathComponent("thread-writer-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let lock = registry.appendingPathComponent(UUID().uuidString + ".lock")
        let signal = DispatchSemaphore(value: 0)
        let watcher = CodexInboxFileWatcher(home: root) { change in
            if change.registry { signal.signal() }
        }
        defer { watcher.stop() }
        XCTAssertTrue(watcher.start())
        let fd = Darwin.open(lock.path, O_CREAT | O_RDWR | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }
        XCTAssertEqual(signal.wait(timeout: .now() + 3), .success)
        try FileManager.default.removeItem(at: lock)
        XCTAssertEqual(signal.wait(timeout: .now() + 3), .success)
    }

    func testOpenTranscriptAppendsReplacementAndCancellation() throws {
        let root = try temporaryHome()
        let log = root.appendingPathComponent("sessions/active.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let signal = DispatchSemaphore(value: 0)
        let watcher = CodexInboxFileWatcher(home: root) { change in
            if change.transcripts.contains(log.path) { signal.signal() }
        }
        defer { watcher.stop() }
        XCTAssertTrue(watcher.start())
        watcher.watchTranscripts([log.path])
        for _ in 0..<2 {
            try handle.write(contentsOf: Data("entry\n".utf8))
            XCTAssertEqual(signal.wait(timeout: .now() + 3), .success)
        }
        try Data("replacement\n".utf8).write(to: log, options: .atomic)
        XCTAssertEqual(signal.wait(timeout: .now() + 3), .success)
        let next = try FileHandle(forWritingTo: log)
        defer { try? next.close() }
        try next.seekToEnd()
        try next.write(contentsOf: Data("append\n".utf8))
        XCTAssertEqual(signal.wait(timeout: .now() + 3), .success)
        try next.write(contentsOf: Data("cancel\n".utf8))
        watcher.stop()
        watcher.stop()
        XCTAssertEqual(signal.wait(timeout: .now() + .milliseconds(450)), .timedOut)
    }
}
