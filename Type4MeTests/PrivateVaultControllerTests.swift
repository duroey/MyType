import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class PrivateVaultControllerTests: XCTestCase {
    private final class Harness: @unchecked Sendable {
        enum Failure: Error { case missing, cancelled, unavailable }
        private let lock = NSLock()
        var existing = false
        var cancelInteractive = false
        var forceMissingKey = false
        var failMigration = false
        var delay: TimeInterval = 0
        var onUnlockStarted: (@Sendable () -> Void)?
        private(set) var unlockPolicies: [Bool] = []
        private(set) var migrationCount = 0
        private(set) var importCount = 0
        private(set) var lockCount = 0
        private(set) var invalidationCount = 0
        private(set) var unlockNotifications = 0

        /// Supplies an isolated backend without querying Keychain or displaying system UI.
        func operations() -> PrivateVaultController.Operations {
            PrivateVaultController.Operations(
                hasEncryptedStore: { self.lock.withLock { self.existing } },
                unlock: { interactive in
                    let (delay, onStarted) = self.lock.withLock { (self.delay, self.onUnlockStarted) }
                    onStarted?()
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    try self.lock.withLock {
                        self.unlockPolicies.append(interactive)
                        if interactive && self.cancelInteractive { throw Failure.cancelled }
                        if self.forceMissingKey { throw Failure.missing }
                        if !interactive && !self.existing { throw Failure.missing }
                        self.existing = true
                    }
                },
                migrate: {
                    try self.lock.withLock {
                        self.migrationCount += 1
                        if self.failMigration { throw Failure.unavailable }
                    }
                },
                importBundledCredentials: { self.lock.withLock { self.importCount += 1 } },
                lock: { self.lock.withLock { self.lockCount += 1 } },
                invalidateCaches: { self.lock.withLock { self.invalidationCount += 1 } },
                classifyError: { error in
                    switch error as? Failure {
                    case .missing: return .missingKey
                    case .cancelled: return .cancelled
                    default: return .unavailable
                    }
                }
            )
        }

        /// Captures counters only after awaited controller work has completed.
        func snapshot() -> (policies: [Bool], migrations: Int, imports: Int, locks: Int, invalidations: Int, existing: Bool) {
            lock.withLock { (unlockPolicies, migrationCount, importCount, lockCount, invalidationCount, existing) }
        }

        /// Counts shared-ready transitions without actor-unsafe notification captures.
        func recordUnlockNotification() { lock.withLock { unlockNotifications += 1 } }

        /// Reads the notification count under the same synchronization as its writer.
        func notificationCount() -> Int { lock.withLock { unlockNotifications } }
    }

    /// A normal background launch cannot authorize or create the first shared key.
    func testSilentFirstLaunchWaitsForSetupWithoutMigrationOrPrompt() async {
        let harness = Harness()
        var prompts = 0
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { prompts += 1; return true })
        await controller.prepareAfterLaunch(presentSetupIfNeeded: false).value
        XCTAssertEqual(controller.state, .needsSetup)
        XCTAssertEqual(prompts, 0)
        let result = harness.snapshot()
        XCTAssertEqual(result.policies, [false])
        XCTAssertEqual(result.migrations, 0)
        XCTAssertEqual(result.imports, 0)
        XCTAssertFalse(result.existing)
    }

    /// Skipping first-run setup suppresses repeated explanations for the rest of this launch.
    func testDecliningSetupDoesNotRepeatThePrompt() async {
        let harness = Harness()
        var prompts = 0
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { prompts += 1; return false })
        await controller.prepareAfterLaunch().value
        await controller.prepareAfterLaunch().value
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(controller.state, .needsSetup)
        XCTAssertTrue(harness.snapshot().policies.allSatisfy { !$0 })
    }

    /// A URL recording that starts during silent work must suppress the later setup explanation.
    func testLivePresentationProbeIsRecheckedAfterDelayedSilentWork() async {
        let harness = Harness()
        harness.delay = 0.1
        let started = expectation(description: "Silent authorization check started")
        harness.onUnlockStarted = { started.fulfill() }
        var mayPresent = true
        var prompts = 0
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { prompts += 1; return false })
        let startup = controller.prepareAfterLaunch(shouldPresentSetup: { mayPresent })
        await fulfillment(of: [started], timeout: 2)
        mayPresent = false
        await startup.value
        XCTAssertEqual(controller.state, .needsSetup)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(harness.snapshot().policies, [false])

        // Suppression is not a user rejection; a later safe foreground request may still explain setup.
        harness.onUnlockStarted = nil
        harness.delay = 0
        mayPresent = true
        await controller.prepareAfterLaunch(shouldPresentSetup: { mayPresent }).value
        XCTAssertEqual(prompts, 1)
    }

    /// Keychain cancellation on the initial deliberate action retains setup as retryable.
    func testCancelledInitialAuthorizationIsRetryableAndNotRepeatedAutomatically() async {
        let harness = Harness()
        harness.cancelInteractive = true
        var prompts = 0
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { prompts += 1; return true })
        await controller.prepareAfterLaunch().value
        await controller.prepareAfterLaunch().value
        XCTAssertEqual(controller.state, .needsSetup)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(harness.snapshot().policies.filter { $0 }.count, 1)
        XCTAssertFalse(harness.snapshot().existing)
    }

    /// Existing data stays locked on cancellation rather than appearing as a new installation.
    func testCancellingExistingVaultUnlockKeepsExistingRecords() async {
        let harness = Harness()
        harness.existing = true
        harness.cancelInteractive = true
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { XCTFail("No setup prompt"); return false })
        await controller.unlock()
        XCTAssertEqual(controller.state, .locked)
        XCTAssertTrue(harness.snapshot().existing)
        XCTAssertEqual(harness.snapshot().migrations, 0)
    }

    /// Concurrent deliberate requests share one authorization and one migration sequence.
    func testConcurrentUnlockRequestsUseOneOperation() async {
        let harness = Harness()
        harness.existing = true
        harness.delay = 0.1
        let controller = PrivateVaultController(operations: harness.operations())
        let tasks = (0..<12).map { _ in Task { @MainActor in await controller.unlock() } }
        for task in tasks { await task.value }
        let result = harness.snapshot()
        XCTAssertEqual(result.policies, [true])
        XCTAssertEqual(result.migrations, 2)
        XCTAssertEqual(result.imports, 1)
        XCTAssertEqual(controller.state, .unlocked)
    }

    /// An explicit request queued during a silent check is honored once after that check fails.
    func testInteractiveRequestDuringSilentPreparationIsNotLost() async {
        let harness = Harness()
        harness.delay = 0.1
        let controller = PrivateVaultController(operations: harness.operations())
        let checking = Task { @MainActor in await controller.prepareSilently() }
        await Task.yield()
        let unlocking = Task { @MainActor in await controller.unlock() }
        await checking.value
        await unlocking.value
        XCTAssertEqual(harness.snapshot().policies, [false, true])
        XCTAssertEqual(controller.state, .unlocked)
    }

    /// A failed migration re-locks cached secrets and preserves existing-store identity.
    func testMigrationFailureLocksCachesWithoutReinitialization() async {
        let harness = Harness()
        harness.existing = true
        harness.failMigration = true
        let controller = PrivateVaultController(operations: harness.operations())
        await controller.unlock()
        let result = harness.snapshot()
        XCTAssertEqual(controller.state, .failed)
        XCTAssertEqual(result.locks, 1)
        XCTAssertEqual(result.invalidations, 1)
        XCTAssertTrue(result.existing)
        XCTAssertEqual(result.imports, 0)
    }

    /// Missing master material for existing ciphertext must not invite new-install initialization.
    func testExistingVaultWithMissingKeyFailsWithoutOfferingSetup() async {
        let harness = Harness()
        harness.existing = true
        harness.forceMissingKey = true
        var prompts = 0
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: { prompts += 1; return true })
        await controller.prepareAfterLaunch().value
        XCTAssertEqual(controller.state, .failed)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(harness.snapshot().policies, [false])
        XCTAssertTrue(harness.snapshot().existing)
    }

    /// Harmless readiness checks do not repeatedly restart business features through notifications.
    func testRepeatedSuccessfulChecksPublishOneUnlockTransition() async {
        let harness = Harness()
        harness.existing = true
        let observer = NotificationCenter.default.addObserver(forName: .privateVaultDidUnlock, object: nil, queue: nil) { _ in
            harness.recordUnlockNotification()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let controller = PrivateVaultController(operations: harness.operations())
        await controller.prepareSilently()
        await controller.prepareSilently()
        XCTAssertEqual(controller.state, .unlocked)
        XCTAssertEqual(harness.notificationCount(), 1)
        XCTAssertEqual(harness.snapshot().policies, [false, false])
    }

    /// Every status renders Chinese, English and Chinese again without replacing semantic state.
    func testStateCopyFollowsLiveLanguageSwitching() {
        for state in [PrivateVaultState.checking, .needsSetup, .locked, .unlocked, .failed] {
            let chinese = [state.title(english: false), state.help(english: false), state.actionTitle(english: false)]
            let english = [state.title(english: true), state.help(english: true), state.actionTitle(english: true)]
            for index in chinese.indices {
                XCTAssertFalse(chinese[index].isEmpty)
                XCTAssertFalse(english[index].isEmpty)
                XCTAssertNotEqual(chinese[index], english[index])
            }
            XCTAssertEqual(chinese, [state.title(english: false), state.help(english: false), state.actionTitle(english: false)])
        }
    }
}
