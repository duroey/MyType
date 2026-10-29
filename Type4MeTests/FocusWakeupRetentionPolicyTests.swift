import Foundation
import XCTest
@testable import Type4Me

final class FocusWakeupRetentionPolicyTests: XCTestCase {
    private let config = FocusWakeupRetentionPolicy<String>.Config(
        maxUnknownPolls: 2,
        maxUnknownDuration: 1.0
    )

    func testSameAppUnknownKeepsFocusWithinGrace() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        XCTAssertEqual(policy.update(.editable("wechat-input", pid: 42), at: start), .arm("wechat-input"))
        XCTAssertEqual(
            policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.2)),
            .keep("wechat-input")
        )
    }

    /// Exhausts the poll budget without letting another unknown re-arm the target.
    func testUnknownClearsFocusAfterGracePolls() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        _ = policy.update(.editable("wechat-input", pid: 42), at: start)
        _ = policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.1))
        _ = policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.2))

        XCTAssertEqual(policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.3)), .clear)
        XCTAssertNil(policy.currentFocus)
        XCTAssertEqual(policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.4)), .none)
        XCTAssertNil(policy.currentFocus)
    }

    /// Expires the time budget even while the unknown poll count is still allowed.
    func testUnknownClearsFocusAfterGraceDuration() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        _ = policy.update(.editable("wechat-input", pid: 42), at: start)
        _ = policy.update(.unknown(pid: 42), at: start.addingTimeInterval(0.25))

        XCTAssertEqual(policy.update(.unknown(pid: 42), at: start.addingTimeInterval(1.25)), .clear)
        XCTAssertNil(policy.currentFocus)
        XCTAssertEqual(policy.update(.unknown(pid: 42), at: start.addingTimeInterval(1.5)), .none)
        XCTAssertNil(policy.currentFocus)
    }

    func testDifferentAppUnknownClearsImmediately() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        _ = policy.update(.editable("wechat-input", pid: 42), at: start)

        XCTAssertEqual(policy.update(.unknown(pid: 99), at: start.addingTimeInterval(0.1)), .clear)
    }

    func testConfirmedNoEditableFocusClearsImmediately() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        _ = policy.update(.editable("wechat-input", pid: 42), at: start)

        XCTAssertEqual(policy.update(.confirmedNoEditableFocus, at: start.addingTimeInterval(0.1)), .clear)
    }

    func testWindowFallbackOnlyRunsWhenFocusedElementIsUnavailable() {
        XCTAssertFalse(FocusWakeupController.shouldUseEditableWindowFallback(focusedElementWasUnavailable: false))
        XCTAssertTrue(FocusWakeupController.shouldUseEditableWindowFallback(focusedElementWasUnavailable: true))
    }

    /// Retains a previously verified foreground target when resolution is unavailable.
    func testUnavailableResolverRetainsExistingForegroundOwner() {
        XCTAssertTrue(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 42, resolvedOwnerPID: nil
        ))
    }

    /// Allows role-query grace only for the same resolved foreground owner.
    func testUnavailableRoleRetainsSameResolvedOwner() {
        XCTAssertTrue(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 42, resolvedOwnerPID: 42
        ))
    }

    /// Rejects missing or invalid foreground ownership without inventing a target.
    func testUnavailableLookupRejectsMissingOrInvalidForegroundPID() {
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: nil, retainedPID: 42, resolvedOwnerPID: nil
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 0, retainedPID: 0, resolvedOwnerPID: nil
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: -1, retainedPID: -1, resolvedOwnerPID: nil
        ))
    }

    /// Requires an earlier editable proof before any unavailable lookup gets grace.
    func testUnavailableLookupRejectsMissingRetainedOwner() {
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: nil, resolvedOwnerPID: nil
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: nil, resolvedOwnerPID: 42
        ))
    }

    /// Prevents a role-query failure from replacing the retained target's owner.
    func testUnavailableLookupRejectsChangedResolvedOwner() {
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 42, resolvedOwnerPID: 99
        ))
    }

    /// Clears ownership when the foreground changes, including during resolution failure.
    func testUnavailableLookupRejectsChangedForeground() {
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 99, retainedPID: 42, resolvedOwnerPID: nil
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 99, retainedPID: 42, resolvedOwnerPID: 42
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 99, retainedPID: 42, resolvedOwnerPID: 99
        ))
    }

    /// Keeps an inactive floating-panel owner out of the foreground-only unknown grace.
    func testUnavailableInactiveFloatingPanelOwnerCannotBeRetained() {
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 99, resolvedOwnerPID: 99
        ))
        XCTAssertFalse(FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 99, resolvedOwnerPID: nil
        ))
    }

    /// Leaves an unknown input unarmed when no earlier editable target exists.
    func testUnknownWithoutPreviousEditableProofCannotArm() {
        var policy = FocusWakeupRetentionPolicy<String>(config: config)

        XCTAssertEqual(policy.update(.unknown(pid: 42)), .none)
        XCTAssertNil(policy.currentFocus)
    }

    /// Keeps the original target during classified lookup failure and its recovery.
    func testClassifiedUnknownKeepsOriginalTargetWithoutRearming() {
        let start = Date(timeIntervalSince1970: 100)
        var policy = FocusWakeupRetentionPolicy<String>(config: config)
        _ = policy.update(.editable("original-input", pid: 42), at: start)
        let shouldRetain = FocusWakeupController.shouldRetainUnavailableFocus(
            foregroundPID: 42, retainedPID: 42, resolvedOwnerPID: nil
        )
        let probe: FocusWakeupRetentionPolicy<String>.Probe = shouldRetain
            ? .unknown(pid: 42) : .confirmedNoEditableFocus

        XCTAssertEqual(policy.update(probe, at: start.addingTimeInterval(0.25)), .keep("original-input"))
        XCTAssertEqual(policy.update(probe, at: start.addingTimeInterval(0.5)), .keep("original-input"))
        XCTAssertEqual(policy.currentFocus, "original-input")
        XCTAssertEqual(
            policy.update(.editable("original-input", pid: 42), at: start.addingTimeInterval(0.75)),
            .keep("original-input")
        )
        XCTAssertEqual(policy.currentFocus, "original-input")
    }
}
