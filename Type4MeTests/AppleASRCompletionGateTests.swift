import Foundation
import XCTest
import os
@testable import Type4Me

final class AppleASRCompletionGateTests: XCTestCase {
    /// A missing SDK callback cannot keep the endAudio waiter inside an uncancellable group.
    func testMissingCompletionExpiresWithoutSDKCallback() async {
        let gate = AppleASRCompletionGate()
        let expired = expectation(description: "completion deadline returned")
        let waiter = Task {
            let result = await gate.wait(timeout: .milliseconds(30))
            XCTAssertFalse(result)
            expired.fulfill()
        }
        await fulfillment(of: [expired], timeout: 1)
        await waiter.value
    }

    /// Cancelling one caller leaves independent completion waits unresolved until native finish.
    func testCancellationIsBoundedAndDoesNotCompleteAnotherWaiter() async throws {
        let gate = AppleASRCompletionGate()
        let secondFinished = OSAllocatedUnfairLock(initialState: false)
        let first = Task { await gate.wait(timeout: .seconds(30)) }
        let second = Task {
            let result = await gate.wait(timeout: .seconds(30))
            secondFinished.withLock { $0 = true }
            return result
        }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        let cancelled = await first.value
        XCTAssertFalse(cancelled)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(secondFinished.withLock { $0 })
        await gate.finish()
        let completed = await second.value
        XCTAssertTrue(completed)
    }

    /// Successful completion is shared by current and later callers without another timer.
    func testCompletedGateReturnsImmediatelyForLaterWaiters() async {
        let gate = AppleASRCompletionGate()
        await gate.finish()
        let completed = await gate.wait(timeout: .seconds(30))
        XCTAssertTrue(completed)
    }
}
