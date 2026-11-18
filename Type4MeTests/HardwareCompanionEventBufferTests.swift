import XCTest
@testable import Type4Me

final class HardwareCompanionEventBufferTests: XCTestCase {
    /// Coalescing live state must not discard distinct same-kind short occurrences.
    func testFastBurstRetainsEveryDistinctEventAndRetriesSameIdentity() {
        var buffer = HardwareCompanionEventBuffer()
        for index in 1...100 { buffer.append(event(UInt32(index)), now: 10) }
        let first = buffer.pending(after: 0, now: 10, limit: 100)
        XCTAssertEqual(first.map(\.activity.eventSequence), (1...100).map(UInt32.init))
        XCTAssertEqual(buffer.pending(after: 0, now: 10).first?.activity.eventSequence, 1)
        buffer.acknowledge(through: 1)
        XCTAssertEqual(buffer.pending(after: 1, now: 10).first?.activity.eventSequence, 2)
    }

    /// Reconnect baselines and repeated heartbeats cannot replay historical actions.
    func testReconnectStartsAtCurrentCursorAndDuplicateSnapshotIsIgnored() {
        var buffer = HardwareCompanionEventBuffer()
        buffer.append(event(1), now: 10)
        buffer.append(event(1), now: 10.1)
        XCTAssertEqual(buffer.pending(after: 0, now: 10.1).count, 1)
        let reconnectCursor = buffer.newestOrdinal
        XCTAssertTrue(buffer.pending(after: reconnectCursor, now: 10.2).isEmpty)
        buffer.append(event(2), now: 10.3)
        XCTAssertEqual(buffer.pending(after: reconnectCursor, now: 10.3).map(\.activity.eventSequence), [2])
    }

    /// A stalled interface has bounded memory and never replays an expired notification.
    func testExplicitOverflowAndExpiryBounds() {
        var buffer = HardwareCompanionEventBuffer(capacity: 2, lifetime: 1)
        XCTAssertFalse(buffer.append(event(1), now: 10))
        XCTAssertFalse(buffer.append(event(2), now: 10))
        XCTAssertTrue(buffer.append(event(3), now: 10))
        XCTAssertEqual(buffer.pending(after: 0, now: 10).map(\.activity.eventSequence), [2, 3])
        XCTAssertTrue(buffer.pending(after: 0, now: 12).isEmpty)
    }

    /// Supplies distinct anonymous event receipts without any user content.
    /// Args: sequence: Synthetic identity used only by this isolated unit test.
    /// Returns: One completed-agent occurrence.
    private func event(_ sequence: UInt32) -> CompanionActivity {
        .init(lifecycle: .listening, agent: .running, event: .agentCompleted,
              eventSequence: sequence, hostEpoch: 42)
    }
}
