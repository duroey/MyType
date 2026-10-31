import ApplicationServices
import Dispatch
import Foundation
import XCTest
@testable import Type4Me

final class FocusAccessibilityActivationTests: XCTestCase {
    /// Successful activation is cached for the same process launch, not repeated on every poll.
    func testSuccessIsCachedForTheSameLaunch() {
        let fixture = ActivationFixture()
        let helper = fixture.makeHelper()
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.1), .enabled)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.1), .enabled)
        XCTAssertEqual(fixture.calls.count, 1)
    }

    /// Unsupported application attributes are terminal for this process launch.
    func testUnsupportedAttributeIsNotRetried() {
        let fixture = ActivationFixture()
        fixture.setErrors([.attributeUnsupported])
        let helper = fixture.makeHelper()
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.1), .unsupported)
        fixture.advance(by: 20)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.1), .unsupported)
        XCTAssertEqual(fixture.calls.count, 1)
    }

    /// Transient failures wait for the configured cooldown and stop at the attempt limit.
    func testFailuresHaveCooldownAndABoundedAttemptCount() {
        let fixture = ActivationFixture()
        fixture.setErrors([.cannotComplete, .cannotComplete, .success])
        let helper = fixture.makeHelper()
        let configuration = TextDeliveryConfiguration()
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .cannotComplete)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .cannotComplete)
        XCTAssertEqual(fixture.calls.count, 1)
        fixture.advance(by: configuration.accessibilityActivationRetrySeconds + 0.1)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .cannotComplete)
        fixture.advance(by: 20)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .cannotComplete)
        XCTAssertEqual(fixture.calls.count, configuration.maximumAccessibilityActivationAttempts)
    }

    /// A reused PID cannot inherit an earlier process's cached success.
    func testPIDReuseRequiresANewLaunchIdentity() {
        let fixture = ActivationFixture()
        let helper = fixture.makeHelper()
        let original = fixture.firstIdentity
        XCTAssertEqual(helper.request(identity: original, configuration: .init(), timeout: 0.1), .enabled)
        let replacement = FocusAccessibilityActivation.ApplicationIdentity(
            processIdentifier: original.processIdentifier, launchDate: original.launchDate.addingTimeInterval(10)
        )
        fixture.install(replacement)
        XCTAssertEqual(helper.request(identity: original, configuration: .init(), timeout: 0.1), .identityUnavailable)
        XCTAssertEqual(helper.request(identity: replacement, configuration: .init(), timeout: 0.1), .enabled)
        XCTAssertEqual(fixture.calls.count, 2)
    }

    /// Missing identity is never cached and does not call a real or fake setter.
    func testMissingIdentityDoesNotPoisonALaterRequest() {
        let fixture = ActivationFixture()
        let helper = fixture.makeHelper()
        XCTAssertEqual(helper.request(identity: nil, configuration: .init(), timeout: 0.1), .identityUnavailable)
        XCTAssertEqual(helper.request(identity: nil, configuration: .init(), timeout: 0.1), .identityUnavailable)
        XCTAssertTrue(fixture.calls.isEmpty)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.1), .enabled)
    }

    /// Identity checks consume the same remaining budget as the injected setter.
    func testSetterTimeoutCannotExceedTheRemainingBudget() throws {
        let fixture = ActivationFixture()
        fixture.setProbeCost(0.005)
        let helper = fixture.makeHelper()
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.02), .enabled)
        let call = try XCTUnwrap(fixture.calls.first)
        XCTAssertGreaterThan(call.timeout, 0)
        XCTAssertLessThanOrEqual(call.timeout, 0.010_001)
    }

    /// Expired or invalid budgets never reach the setter.
    func testInvalidBudgetsDoNotAttemptActivation() {
        let fixture = ActivationFixture()
        let helper = fixture.makeHelper()
        for timeout in [0, -1, TimeInterval.nan, .infinity] {
            XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: timeout), .notRequested)
        }
        fixture.setProbeCost(1)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: .init(), timeout: 0.01), .notRequested)
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    /// Concurrent requests coalesce; a full cache never evicts an in-flight operation.
    func testConcurrentRequestsCoalesceAndProtectPendingEntries() {
        let fixture = ActivationFixture()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        fixture.setHook {
            entered.signal()
            _ = release.wait(timeout: .now() + 1)
        }
        let helper = fixture.makeHelper()
        var configuration = TextDeliveryConfiguration()
        configuration.maximumAccessibilityActivationEntries = 1
        let fixedConfiguration = configuration
        let finished = expectation(description: "first fake activation finished")
        DispatchQueue.global().async {
            XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: fixedConfiguration, timeout: 0.2), .enabled)
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.01), .pending)
        let second = FocusAccessibilityActivation.ApplicationIdentity(processIdentifier: 202, launchDate: Date(timeIntervalSince1970: 2))
        fixture.install(second)
        XCTAssertEqual(helper.request(identity: second, configuration: configuration, timeout: 0.01), .notRequested)
        release.signal()
        wait(for: [finished], timeout: 1)
        XCTAssertEqual(fixture.calls.count, 1)
    }

    /// Completed entries can be evicted without retaining an unbounded process history.
    func testCacheCapacityIsBounded() {
        let fixture = ActivationFixture()
        let helper = fixture.makeHelper()
        var configuration = TextDeliveryConfiguration()
        configuration.maximumAccessibilityActivationEntries = 1
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .enabled)
        let second = FocusAccessibilityActivation.ApplicationIdentity(processIdentifier: 202, launchDate: Date(timeIntervalSince1970: 2))
        fixture.install(second)
        fixture.advance(by: 1)
        XCTAssertEqual(helper.request(identity: second, configuration: configuration, timeout: 0.1), .enabled)
        XCTAssertEqual(helper.request(identity: fixture.firstIdentity, configuration: configuration, timeout: 0.1), .enabled)
        XCTAssertEqual(fixture.calls.count, 3)
    }
}

/// Supplies process identities, time and AX results entirely from locked fixture state.
private final class ActivationFixture: @unchecked Sendable {
    struct Call { let processIdentifier: pid_t; let timeout: TimeInterval }
    let firstIdentity = FocusAccessibilityActivation.ApplicationIdentity(processIdentifier: 101, launchDate: Date(timeIntervalSince1970: 1))
    private let lock = NSLock()
    private var identities: [pid_t: FocusAccessibilityActivation.ApplicationIdentity] = [:]
    private var uptime: TimeInterval = 100
    private var probeCost: TimeInterval = 0
    private var errors: [AXError] = [.success]
    private var recordedCalls: [Call] = []
    private var hook: (@Sendable () -> Void)?

    init() { identities[firstIdentity.processIdentifier] = firstIdentity }

    var calls: [Call] { lock.withLock { recordedCalls } }
    func install(_ identity: FocusAccessibilityActivation.ApplicationIdentity) { lock.withLock { identities[identity.processIdentifier] = identity } }
    func advance(by seconds: TimeInterval) { lock.withLock { uptime += seconds } }
    func setErrors(_ values: [AXError]) { lock.withLock { errors = values } }
    func setProbeCost(_ value: TimeInterval) { lock.withLock { probeCost = value } }
    func setHook(_ value: @escaping @Sendable () -> Void) { lock.withLock { hook = value } }

    /// Creates a helper whose every external operation is replaced by this fixture.
    ///
    /// Returns:
    ///   An isolated helper which cannot call real Accessibility APIs.
    func makeHelper() -> FocusAccessibilityActivation {
        FocusAccessibilityActivation(
            identityProvider: { [self] pid in
                lock.withLock {
                    uptime += probeCost
                    return identities[pid]
                }
            },
            setter: { [self] pid, timeout in
                let action: (AXError, (@Sendable () -> Void)?) = lock.withLock {
                    recordedCalls.append(Call(processIdentifier: pid, timeout: timeout))
                    return (errors.isEmpty ? .success : errors.removeFirst(), hook)
                }
                action.1?()
                return action.0
            },
            now: { [self] in lock.withLock { uptime } }
        )
    }
}
