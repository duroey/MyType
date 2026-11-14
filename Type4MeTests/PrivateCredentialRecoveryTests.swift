import Foundation
import XCTest
@testable import Type4Me

final class PrivateCredentialRecoveryTests: XCTestCase {
    private final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        private var authorizations = 0
        private var unlocked = false
        let outcome: PrivateVaultAuthorizationResult
        let recovers: Bool

        /// Configures a deterministic authorization outcome and whether access is restored.
        ///
        /// Args:
        ///   outcome: Synthetic system result to return.
        ///   recovers: Whether a successful result also unlocks this isolated fixture.
        init(outcome: PrivateVaultAuthorizationResult = .unlocked, recovers: Bool = true) {
            self.outcome = outcome
            self.recovers = recovers
        }

        /// Reads only a synthetic value, preserving the concrete locked-vault failure.
        func read() throws -> String {
            try lock.withLock {
                reads += 1
                guard unlocked else { throw PrivateDataVault.Failure.locked }
                return "fixture-configuration"
            }
        }

        /// Models a system outcome without invoking Keychain, UI or network APIs.
        func authorize() -> PrivateVaultAuthorizationResult {
            lock.withLock {
                authorizations += 1
                unlocked = outcome == .unlocked && recovers
                return outcome
            }
        }

        /// Returns synchronized operation counts without exposing any configuration value.
        func snapshot() -> (reads: Int, authorizations: Int) {
            lock.withLock { (reads, authorizations) }
        }
    }

    /// Successful authorization retries only the configuration read, not the surrounding operation.
    func testKnownLockAuthorizesOnceAndReadsAgain() async throws {
        let fixture = Fixture()
        let session = RecognitionSession()
        await session.setState(.postProcessing)
        await session.setCredentialAuthorizationForTesting { fixture.authorize() }
        let value = try await session.readPrivateConfigurationForTesting { try fixture.read() }
        XCTAssertEqual(value, "fixture-configuration")
        XCTAssertEqual(fixture.snapshot().reads, 2)
        XCTAssertEqual(fixture.snapshot().authorizations, 1)
        let requiresTarget = await session.requiresAuthorizationDeliveryTargetForTesting()
        XCTAssertTrue(requiresTarget)
    }

    /// The same recording's later processing stages must not reopen a cancelled authorization.
    func testCancelledAuthorizationIsNotRepeatedWithinSession() async {
        let fixture = Fixture(outcome: .cancelled)
        let session = RecognitionSession()
        await session.setState(.postProcessing)
        await session.setCredentialAuthorizationForTesting { fixture.authorize() }
        for _ in 0..<3 {
            do {
                _ = try await session.readPrivateConfigurationForTesting { try fixture.read() }
                XCTFail("Cancelled access must not produce credentials")
            } catch {
                XCTAssertEqual(error as? PrivateCredentialAccessError, .authorizationCancelled)
            }
        }
        XCTAssertEqual(fixture.snapshot().authorizations, 1)
    }

    /// A second locked read ends recovery rather than recursively opening another prompt.
    func testSuccessfulPromptThatDoesNotRestoreAccessStopsAfterOneRetry() async {
        let fixture = Fixture(recovers: false)
        let session = RecognitionSession()
        await session.setState(.postProcessing)
        await session.setCredentialAuthorizationForTesting { fixture.authorize() }
        do {
            _ = try await session.readPrivateConfigurationForTesting { try fixture.read() }
            XCTFail("A still-locked store must fail")
        } catch {
            XCTAssertEqual(error as? PrivateDataVault.Failure, .locked)
        }
        XCTAssertEqual(fixture.snapshot().reads, 2)
        XCTAssertEqual(fixture.snapshot().authorizations, 1)
    }

    /// Warmup remains silent and does not consume the later foreground authorization opportunity.
    func testPassiveWarmupDoesNotAuthorizeOrConsumeForegroundBudget() async throws {
        let fixture = Fixture()
        let session = RecognitionSession()
        await session.setState(.recording)
        await session.setCredentialAuthorizationForTesting { fixture.authorize() }
        do {
            _ = try await session.readPrivateConfigurationForTesting(allowsAuthorization: false) {
                try fixture.read()
            }
            XCTFail("The silent locked read must remain a failure")
        } catch { XCTAssertEqual(error as? PrivateDataVault.Failure, .locked) }
        XCTAssertEqual(fixture.snapshot().authorizations, 0)
        await session.setState(.postProcessing)
        _ = try await session.readPrivateConfigurationForTesting { try fixture.read() }
        XCTAssertEqual(fixture.snapshot().authorizations, 1)
    }

    /// Remote account errors and damaged local data never request a private-key authorization.
    func testNonAuthorizationFailuresDoNotPrompt() async {
        let failures: [Error] = [
            NSError(domain: "fixture.provider.http", code: 401),
            NSError(domain: "fixture.provider.http", code: 402),
            PrivateDataVault.Failure.invalidEnvelope,
            PrivateVaultKeyStoreError.keyMissing,
            KeychainReadError.migrationIncomplete,
        ]
        for failure in failures {
            let fixture = Fixture()
            let session = RecognitionSession()
            await session.setState(.postProcessing)
            await session.setCredentialAuthorizationForTesting { fixture.authorize() }
            do {
                _ = try await session.readPrivateConfigurationForTesting { throw failure }
                XCTFail("An unrecoverable failure must propagate")
            } catch {
                XCTAssertEqual((error as NSError).domain, (failure as NSError).domain)
                XCTAssertEqual((error as NSError).code, (failure as NSError).code)
            }
            XCTAssertEqual(fixture.snapshot().authorizations, 0)
        }
    }

    /// A cancelled caller must not reread configuration after its shared system prompt returns.
    func testCancelledTaskCannotResumeConfigurationWork() async {
        let fixture = Fixture()
        let session = RecognitionSession()
        await session.setState(.postProcessing)
        let started = expectation(description: "Synthetic authorization started")
        await session.setCredentialAuthorizationForTesting {
            started.fulfill()
            try? await Task.sleep(for: .milliseconds(50))
            return fixture.authorize()
        }
        let task = Task { try await session.readPrivateConfigurationForTesting { try fixture.read() } }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled task must not resume")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fixture.snapshot().reads, 1)
    }

    /// An ended session cannot resume credential reads or later processing when authorization finishes.
    func testEndedSessionCannotResumeAfterAuthorization() async {
        let fixture = Fixture()
        let session = RecognitionSession()
        await session.setState(.postProcessing)
        let started = expectation(description: "Synthetic authorization started")
        await session.setCredentialAuthorizationForTesting {
            started.fulfill()
            try? await Task.sleep(for: .milliseconds(50))
            return fixture.authorize()
        }
        let task = Task { try await session.readPrivateConfigurationForTesting { try fixture.read() } }
        await fulfillment(of: [started], timeout: 2)
        await session.setState(.idle)
        do {
            _ = try await task.value
            XCTFail("An ended session must not resume")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fixture.snapshot().reads, 1)
    }
}
