import Foundation
import os

/// A single consumer drains file notifications and lock checks. Keep one wake-up queued
/// while a SQLite read is in flight without discarding changes to other sessions.
final class CodexRolloutEvents: Sendable {
    struct Batch {
        var files = CodexInboxFileWatcher.Change()
        var checkRunning = false
        var completion = false
    }

    private let pending = OSAllocatedUnfairLock(initialState: Batch())
    private let channel = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    var wakeups: AsyncStream<Void> { channel.stream }

    func changed(_ change: CodexInboxFileWatcher.Change) {
        pending.withLock { $0.files.formUnion(change) }
        channel.continuation.yield()
    }

    func completionArrived() {
        pending.withLock { $0.completion = true }
        channel.continuation.yield()
    }

    func take() -> Batch {
        pending.withLock { value in
            defer { value = Batch() }
            return value
        }
    }

    /// Unlocking a file need not generate a file event. The worker owns this timer only
    /// while there are live turns and never uses it to discover sessions or read receipts.
    func runningTimer(interval: TimeInterval) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            pending.withLock { $0.checkRunning = true }
            channel.continuation.yield()
        }
        timer.resume()
        return timer
    }
}
