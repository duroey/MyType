import Foundation

/// A bounded occurrence log; device cursors acknowledge successful writes independently.
struct HardwareCompanionEventBuffer {
    struct Entry: Sendable {
        let ordinal: UInt64
        let activity: CompanionActivity
        let createdAt: TimeInterval
    }

    private let capacity: Int
    private let lifetime: TimeInterval
    private var entries: [Entry] = []
    private var lastIdentity: (epoch: UInt32, sequence: UInt32)?
    private(set) var newestOrdinal: UInt64 = 0

    /// Creates bounded storage without opening a device or scheduling timers.
    /// Args:
    ///   capacity: Maximum simultaneous occurrences retained across a short write stall.
    ///   lifetime: Monotonic age after which an action must not be replayed.
    init(capacity: Int = HardwareCompanionConfiguration.maximumPendingEvents,
         lifetime: TimeInterval = HardwareCompanionConfiguration.eventLifetimeSeconds) {
        self.capacity = max(1, capacity)
        self.lifetime = max(0, lifetime)
    }

    /// Retains distinct connected occurrences and ignores repeated snapshots.
    /// Args:
    ///   activity: Optional P1 payload with a real event identity.
    ///   now: Monotonic reception time.
    /// Returns: True only when the bound evicted an old pending event.
    @discardableResult
    mutating func append(_ activity: CompanionActivity?, now: TimeInterval) -> Bool {
        guard let activity, activity.event != .none, activity.eventSequence != 0, activity.hostEpoch != 0,
              now.isFinite,
              lastIdentity?.epoch != activity.hostEpoch || lastIdentity?.sequence != activity.eventSequence else { return false }
        lastIdentity = (activity.hostEpoch, activity.eventSequence)
        entries.removeAll { now - $0.createdAt > lifetime }
        let overflow = entries.count >= capacity
        if overflow { entries.removeFirst(entries.count - capacity + 1) }
        newestOrdinal &+= 1
        entries.append(.init(ordinal: newestOrdinal, activity: activity, createdAt: now))
        return overflow
    }

    /// Selects fresh, unacknowledged occurrences without consuming another device's cursor.
    /// Args:
    ///   cursor: Last successful write, or the baseline captured at attachment.
    ///   now: Monotonic send time.
    ///   limit: Maximum writes in one queue turn.
    /// Returns: Ordered events whose identities remain unchanged on retry.
    func pending(after cursor: UInt64, now: TimeInterval,
                 limit: Int = HardwareCompanionConfiguration.maximumEventsPerDrain) -> [Entry] {
        Array(entries.lazy.filter { $0.ordinal > cursor && now >= $0.createdAt && now - $0.createdAt <= lifetime }
            .prefix(max(0, limit)))
    }

    /// Retires acknowledged receipts after every current device has passed them.
    /// Args: cursor: Minimum delivered ordinal across connected devices.
    mutating func acknowledge(through cursor: UInt64) { entries.removeAll { $0.ordinal <= cursor } }

    /// Drops offline work while keeping duplicate protection and monotonic attachment baselines.
    mutating func discardPending() { entries.removeAll(keepingCapacity: true) }
}
