import Foundation
import Security
import XCTest
@testable import Type4Me

@MainActor
final class PrivateVaultControllerTests: XCTestCase {
    private final class Harness: @unchecked Sendable {
        enum Failure: Error { case missing, authorizationRequired, cancelled, unavailable }
        private let lock = NSLock()
        var existing = false
        var requiresInteractionOnSilent = false
        var cancelInteractive = false
        var forceMissingKey = false
        var failMigration = false
        var delay: TimeInterval = 0
        var onUnlockStarted: (@Sendable () -> Void)?
        var onLock: (@Sendable () -> Void)?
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
                        if !interactive && self.requiresInteractionOnSilent { throw Failure.authorizationRequired }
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
                lock: {
                    let onLock = self.lock.withLock {
                        self.lockCount += 1
                        return self.onLock
                    }
                    onLock?()
                },
                invalidateCaches: { self.lock.withLock { self.invalidationCount += 1 } },
                classifyError: { error in
                    switch error as? Failure {
                    case .missing: return .missingKey
                    case .authorizationRequired: return .authorizationRequired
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

    /// An existing protected store automatically requests shared authorization after a safe launch.
    func testExistingVaultRequiringAuthorizationUnlocksAfterLaunch() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: {
            XCTFail("Existing private data must not be presented as a new installation")
            return false
        })

        await controller.prepareAfterLaunch().value

        XCTAssertEqual(controller.state, .unlocked)
        XCTAssertEqual(harness.snapshot().policies, [false, true])
        XCTAssertEqual(harness.snapshot().migrations, 2)
        XCTAssertEqual(harness.snapshot().imports, 1)
        XCTAssertTrue(harness.snapshot().existing)
    }

    /// Cancellation suppresses later automatic prompts while an explicit retry remains available.
    func testCancelledStartupUnlockDoesNotRepeatAutomatically() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        harness.cancelInteractive = true
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: {
            XCTFail("Existing private data must not request first-run setup")
            return false
        })

        await controller.prepareAfterLaunch().value
        await controller.prepareAfterLaunch().value
        XCTAssertEqual(controller.state, .locked)
        XCTAssertEqual(harness.snapshot().policies, [false, true, false])
        XCTAssertTrue(harness.snapshot().existing)

        harness.cancelInteractive = false
        let retry = await controller.authorizeForUse()
        XCTAssertEqual(retry, .unlocked)
        XCTAssertEqual(harness.snapshot().policies, [false, true, false, true])
    }

    /// Headless and busy startup probes defer authorization without consuming a later safe chance.
    func testExistingVaultDefersAuthorizationUntilStartupIsSafe() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        let controller = PrivateVaultController(operations: harness.operations(), presentSetup: {
            XCTFail("Existing private data must not request first-run setup")
            return false
        })

        await controller.prepareAfterLaunch(presentSetupIfNeeded: false).value
        await controller.prepareAfterLaunch(shouldPresentSetup: { false }).value
        XCTAssertEqual(harness.snapshot().policies, [false, false])
        XCTAssertEqual(controller.state, .locked)

        await controller.prepareAfterLaunch().value
        XCTAssertEqual(harness.snapshot().policies, [false, false, false, true])
        XCTAssertEqual(controller.state, .unlocked)
    }

    /// A cancelled startup waiter cannot promote a delayed silent check into a system prompt.
    func testCancelledStartupTaskDoesNotAuthorizeAfterSilentCheck() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        harness.delay = 0.1
        let started = expectation(description: "Silent check started")
        harness.onUnlockStarted = { started.fulfill() }
        let controller = PrivateVaultController(operations: harness.operations())

        let startup = controller.prepareAfterLaunch()
        await fulfillment(of: [started], timeout: 2)
        startup.cancel()
        await startup.value

        XCTAssertEqual(harness.snapshot().policies, [false])
        XCTAssertEqual(controller.state, .locked)
    }

    /// Concurrent startup callers share their silent check and perform one interactive recovery.
    func testConcurrentStartupRequestsShareOneInteractiveRecovery() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        harness.delay = 0.1
        let controller = PrivateVaultController(operations: harness.operations())
        let startups = (0..<12).map { _ in controller.prepareAfterLaunch() }

        for startup in startups { await startup.value }

        XCTAssertEqual(harness.snapshot().policies, [false, true])
        XCTAssertEqual(controller.state, .unlocked)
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

    /// Business recovery checks the actual vault even when the last displayed state was unlocked.
    func testAuthorizeForUseDoesNotTrustPreviouslyUnlockedState() async {
        let harness = Harness()
        harness.existing = true
        let controller = PrivateVaultController(operations: harness.operations())
        await controller.prepareSilently()
        XCTAssertEqual(controller.state, .unlocked)

        harness.cancelInteractive = true
        let result = await controller.authorizeForUse()

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(harness.snapshot().policies, [false, true])
        XCTAssertEqual(controller.state, .locked)
    }

    /// All business waiters receive the same cancellation instead of observing mutable UI status.
    func testConcurrentBusinessAuthorizationsShareCancellationResult() async {
        let harness = Harness()
        harness.existing = true
        harness.cancelInteractive = true
        harness.delay = 0.1
        let controller = PrivateVaultController(operations: harness.operations())
        let requests = (0..<12).map { _ in Task { @MainActor in await controller.authorizeForUse() } }

        for request in requests {
            let result = await request.value
            XCTAssertEqual(result, .cancelled)
        }

        XCTAssertEqual(harness.snapshot().policies, [true])
        XCTAssertEqual(controller.state, .locked)
    }

    /// Business requests waiting on one silent failure share exactly one interactive upgrade.
    func testBusinessRequestsDuringSilentCheckShareOneUpgrade() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        harness.delay = 0.1
        let started = expectation(description: "Silent check started")
        harness.onUnlockStarted = { started.fulfill() }
        let controller = PrivateVaultController(operations: harness.operations())
        let checking = Task { @MainActor in await controller.prepareSilently() }
        await fulfillment(of: [started], timeout: 2)
        harness.onUnlockStarted = nil
        let requests = (0..<12).map { _ in Task { @MainActor in await controller.authorizeForUse() } }

        await checking.value
        for request in requests {
            let result = await request.value
            XCTAssertEqual(result, .unlocked)
        }

        XCTAssertEqual(harness.snapshot().policies, [false, true])
        XCTAssertEqual(harness.snapshot().migrations, 2)
    }

    /// Cancelling one silent-check waiter does not cancel another feature's shared recovery.
    func testCancelledBusinessWaiterDoesNotCancelSharedAuthorization() async {
        let harness = Harness()
        harness.existing = true
        harness.requiresInteractionOnSilent = true
        harness.delay = 0.1
        let started = expectation(description: "Silent check started")
        harness.onUnlockStarted = { started.fulfill() }
        let controller = PrivateVaultController(operations: harness.operations())
        let checking = Task { @MainActor in await controller.prepareSilently() }
        await fulfillment(of: [started], timeout: 2)
        harness.onUnlockStarted = nil
        let cancelled = Task { @MainActor in await controller.authorizeForUse() }
        let continuing = Task { @MainActor in await controller.authorizeForUse() }
        await Task.yield()
        cancelled.cancel()

        let cancelledResult = await cancelled.value
        let continuingResult = await continuing.value
        await checking.value

        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(continuingResult, .unlocked)
        XCTAssertEqual(harness.snapshot().policies, [false, true])
    }

    /// A migration failure during a shared silent check cannot turn into another authorization.
    func testBusinessRecoveryDoesNotUpgradeMigrationFailure() async {
        let harness = Harness()
        harness.existing = true
        harness.failMigration = true
        harness.delay = 0.1
        let started = expectation(description: "Silent check started")
        harness.onUnlockStarted = { started.fulfill() }
        let controller = PrivateVaultController(operations: harness.operations())
        let checking = Task { @MainActor in await controller.prepareSilently() }
        await fulfillment(of: [started], timeout: 2)
        let result = await controller.authorizeForUse()
        await checking.value

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(harness.snapshot().policies, [false])
        XCTAssertEqual(controller.state, .failed)
    }

    /// Termination invalidates late authorization results and drains the final cache lock afterward.
    func testTerminationSuppressesLateUnlockResultAndNotification() async {
        let harness = Harness()
        harness.existing = true
        harness.delay = 0.1
        let started = expectation(description: "Interactive unlock started")
        let locked = expectation(description: "Termination cleanup locked the vault")
        harness.onUnlockStarted = { started.fulfill() }
        harness.onLock = { locked.fulfill() }
        let observer = NotificationCenter.default.addObserver(forName: .privateVaultDidUnlock, object: nil, queue: nil) { _ in
            harness.recordUnlockNotification()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let controller = PrivateVaultController(operations: harness.operations())
        let request = Task { @MainActor in await controller.authorizeForUse() }
        await fulfillment(of: [started], timeout: 2)

        controller.releaseForTermination()
        let result = await request.value
        await fulfillment(of: [locked], timeout: 2)
        let afterTermination = await controller.authorizeForUse()

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(afterTermination, .unavailable)
        XCTAssertNotEqual(controller.state, .unlocked)
        XCTAssertEqual(harness.notificationCount(), 0)
        XCTAssertEqual(harness.snapshot().policies, [true])
        XCTAssertEqual(harness.snapshot().locks, 1)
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

    /// Only local authorization failures are recoverable; missing, damaged and migrated data stay distinct.
    func testFailureClassificationPreservesAuthorizationBoundaries() {
        let cases: [(Error, PrivateVaultController.FailureKind)] = [
            (KeychainReadError.locked(errSecInteractionNotAllowed), .authorizationRequired),
            (KeychainReadError.locked(errSecAuthFailed), .authorizationRequired),
            (PrivateDataVault.Failure.locked, .authorizationRequired),
            (PrivateVaultKeyStoreError.interactionRequired, .authorizationRequired),
            (PrivateVaultKeyStoreError.keychain(errSecInteractionRequired), .authorizationRequired),
            (PrivateVaultKeyStoreError.keychain(errSecAuthFailed), .authorizationRequired),
            (PrivateVaultKeyStoreError.cancelled, .cancelled),
            (PrivateVaultKeyStoreError.keychain(errSecUserCanceled), .cancelled),
            (KeychainReadError.unavailable(errSecUserCanceled), .cancelled),
            (PrivateVaultKeyStoreError.keyMissing, .missingKey),
            (PrivateVaultKeyStoreError.keychain(errSecItemNotFound), .unavailable),
            (KeychainReadError.invalidData, .unavailable),
            (KeychainReadError.migrationIncomplete, .unavailable),
            (KeychainReadError.unavailable(errSecNotAvailable), .unavailable),
            (PrivateDataVault.Failure.invalidEnvelope, .unavailable),
            (PrivateDataVault.Failure.invalidContents, .unavailable),
            (PrivateVaultKeyStoreError.invalidKey, .unavailable),
            (PrivateVaultKeyStoreError.verificationFailed, .unavailable),
            (PrivateVaultKeyStoreError.interactionPolicy(errSecInteractionRequired), .unavailable),
            (NSError(domain: "HTTP", code: 401, userInfo: [NSLocalizedDescriptionKey: "locked"]), .unavailable),
        ]

        for (error, expected) in cases {
            XCTAssertEqual(PrivateVaultController.failureKind(for: error), expected)
        }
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
