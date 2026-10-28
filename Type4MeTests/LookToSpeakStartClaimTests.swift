import XCTest
@testable import Type4Me

/// Covers automatic admission independently of recognition-session scheduling.
final class LookToSpeakStartClaimTests: XCTestCase {
    /// Keeps an admitted recording alive when the user turns before audio handoff.
    func testClaimBeforeDelayedAttentionCancellationKeepsRecording() {
        let receipt = FocusAutomaticStartClaim()
        receipt.claim()

        XCTAssertFalse(receipt.cancelUnlessClaimed())
        XCTAssertTrue(receipt.isClaimed)
        XCTAssertFalse(receipt.isCancelled)
    }

    /// Prevents a late claim notification from reviving a revoked pending utterance.
    func testCancellationBeforeClaimCannotRevivePendingRecording() {
        let receipt = FocusAutomaticStartClaim()
        XCTAssertTrue(receipt.cancelUnlessClaimed())
        receipt.claim()

        XCTAssertTrue(receipt.isCancelled)
        XCTAssertFalse(receipt.isClaimed)
    }

    /// Keeps callbacks from a retired request independent of the next utterance.
    func testOldClaimCannotAuthorizeANewRequest() {
        let retired = FocusAutomaticStartClaim()
        XCTAssertTrue(retired.cancelUnlessClaimed())
        let next = FocusAutomaticStartClaim()
        retired.claim()

        XCTAssertFalse(next.isClaimed)
        XCTAssertTrue(next.cancelUnlessClaimed())
    }

    /// Verifies one winner when admission and pending cancellation run concurrently.
    func testConcurrentClaimAndCancellationHaveOneConsistentWinner() {
        let receipt = FocusAutomaticStartClaim()
        let finished = expectation(description: "Both ownership decisions returned")
        finished.expectedFulfillmentCount = 2
        DispatchQueue.global().async {
            receipt.claim()
            finished.fulfill()
        }
        DispatchQueue.global().async {
            _ = receipt.cancelUnlessClaimed()
            finished.fulfill()
        }
        wait(for: [finished], timeout: 1)

        XCTAssertNotEqual(receipt.isClaimed, receipt.isCancelled)
        XCTAssertEqual(receipt.cancelUnlessClaimed(), receipt.isCancelled)
    }
}
