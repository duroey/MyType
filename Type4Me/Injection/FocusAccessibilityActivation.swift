import AppKit
import ApplicationServices
import Foundation

/// Enables Electron's documented application-level AX tree without proving keyboard focus.
final class FocusAccessibilityActivation: @unchecked Sendable {
    static let shared = FocusAccessibilityActivation()

    enum Outcome: String, Codable, Equatable, Sendable {
        case notRequested, pending, enabled, unsupported, cannotComplete, failed, identityUnavailable
    }

    struct ApplicationIdentity: Hashable, Sendable {
        let processIdentifier: pid_t
        let launchDate: Date
    }

    typealias IdentityProvider = @Sendable (pid_t) -> ApplicationIdentity?
    typealias Setter = @Sendable (pid_t, TimeInterval) -> AXError
    typealias Clock = @Sendable () -> TimeInterval

    private struct Entry {
        var outcome: Outcome = .notRequested
        var attempts = 0
        var retryAfter: TimeInterval = 0
        var lastUsedAt: TimeInterval
        var inFlight: UUID?
    }

    private enum Reservation { case cached(Outcome), attempt(UUID) }
    private let lock = NSLock()
    private var entries: [ApplicationIdentity: Entry] = [:]
    private let identityProvider: IdentityProvider
    private let setter: Setter
    private let now: Clock

    /// Creates a bounded activation helper with replaceable, content-free system boundaries.
    ///
    /// Args:
    ///   identityProvider: Resolves current process-launch identity without reading controls.
    ///   setter: Applies the application attribute with the supplied AX messaging timeout.
    ///   now: Monotonic clock for budgets and cooldowns.
    init(identityProvider: IdentityProvider? = nil, setter: Setter? = nil, now: Clock? = nil) {
        self.identityProvider = identityProvider ?? { Self.liveIdentity($0) }
        self.setter = setter ?? { Self.liveSetter($0, timeout: $1) }
        self.now = now ?? { ProcessInfo.processInfo.systemUptime }
    }

    /// Requests the documented app-level accessibility flag within the remaining query budget.
    ///
    /// Args:
    ///   application: Existing target process; it is never activated or brought forward.
    ///   configuration: Attempt, cooldown, cache and AX timeout limits.
    ///   timeout: Remaining resolver budget in seconds.
    ///
    /// Returns:
    ///   Activation state only. The caller must independently re-read and prove actual focus.
    func request(
        for application: NSRunningApplication, configuration: TextDeliveryConfiguration, timeout: TimeInterval
    ) -> Outcome {
        guard let deadline = deadline(timeout: timeout) else { return .notRequested }
        guard !application.isTerminated, let launchDate = application.launchDate else { return .identityUnavailable }
        let identity = ApplicationIdentity(processIdentifier: application.processIdentifier, launchDate: launchDate)
        return request(identity: identity, configuration: configuration, deadline: deadline)
    }

    /// Provides the same state machine to tests without creating an NSRunningApplication.
    ///
    /// Args:
    ///   identity: Known process launch, or nil when launch identity is unavailable.
    ///   configuration: Bounded activation settings.
    ///   timeout: Remaining resolver budget in seconds.
    ///
    /// Returns:
    ///   The activation state produced solely through injected boundaries.
    func request(identity: ApplicationIdentity?, configuration: TextDeliveryConfiguration, timeout: TimeInterval) -> Outcome {
        guard let deadline = deadline(timeout: timeout) else { return .notRequested }
        guard let identity else { return .identityUnavailable }
        return request(identity: identity, configuration: configuration, deadline: deadline)
    }

    /// Validates one budget without consulting an application or Accessibility.
    private func deadline(timeout: TimeInterval) -> TimeInterval? {
        let startedAt = now()
        let end = startedAt + timeout
        return timeout.isFinite && timeout > 0 && startedAt.isFinite && end.isFinite && end > startedAt ? end : nil
    }

    /// Runs at most one reserved setter outside the lock, preserving the caller's deadline.
    private func request(identity: ApplicationIdentity, configuration: TextDeliveryConfiguration, deadline: TimeInterval) -> Outcome {
        guard identity.processIdentifier > 0, identity.launchDate.timeIntervalSinceReferenceDate.isFinite else { return .identityUnavailable }
        guard configuration.maximumAccessibilityActivationAttempts > 0,
              configuration.maximumAccessibilityActivationEntries > 0,
              configuration.accessibilityActivationRetrySeconds.isFinite,
              configuration.accessibilityActivationRetrySeconds >= 0,
              configuration.accessibilityTimeoutSeconds.isFinite,
              configuration.accessibilityTimeoutSeconds > 0 else { return .notRequested }
        guard identityProvider(identity.processIdentifier) == identity else { return .identityUnavailable }
        let checkedAt = now()
        guard checkedAt.isFinite, checkedAt < deadline else { return .notRequested }
        let token: UUID
        switch reserve(identity: identity, configuration: configuration, at: checkedAt) {
        case .cached(let outcome): return outcome
        case .attempt(let owner): token = owner
        }
        guard identityProvider(identity.processIdentifier) == identity else {
            cancelReservation(identity: identity, token: token)
            return .identityUnavailable
        }
        let remaining = deadline - now()
        guard remaining.isFinite, remaining > 0 else {
            cancelReservation(identity: identity, token: token)
            return .notRequested
        }
        lock.withLock {
            if entries[identity]?.inFlight == token { entries[identity]?.attempts += 1 }
        }
        let result = Self.outcome(for: setter(identity.processIdentifier, min(remaining, configuration.accessibilityTimeoutSeconds)))
        let completedAt = now()
        lock.withLock {
            guard var entry = entries[identity], entry.inFlight == token else { return }
            entry.inFlight = nil
            entry.outcome = result
            entry.retryAfter = completedAt + configuration.accessibilityActivationRetrySeconds
            entry.lastUsedAt = completedAt
            entries[identity] = entry
        }
        return result
    }

    /// Coalesces requests and evicts only completed least-recently-used entries.
    private func reserve(identity: ApplicationIdentity, configuration: TextDeliveryConfiguration, at time: TimeInterval) -> Reservation {
        lock.withLock {
            if var entry = entries[identity] {
                entry.lastUsedAt = time
                entries[identity] = entry
                if entry.inFlight != nil { return .cached(.pending) }
                if entry.outcome == .enabled || entry.outcome == .unsupported { return .cached(entry.outcome) }
                if entry.attempts >= configuration.maximumAccessibilityActivationAttempts || time < entry.retryAfter {
                    return .cached(entry.outcome)
                }
            } else {
                while entries.count >= configuration.maximumAccessibilityActivationEntries {
                    guard let oldest = entries.filter({ $0.value.inFlight == nil })
                        .min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt })?.key else { return .cached(.notRequested) }
                    entries.removeValue(forKey: oldest)
                }
            }
            let token = UUID()
            var entry = entries[identity] ?? Entry(lastUsedAt: time)
            entry.inFlight = token
            entries[identity] = entry
            return .attempt(token)
        }
    }

    /// Releases a reservation that consumed no setter attempt, without erasing earlier failures.
    private func cancelReservation(identity: ApplicationIdentity, token: UUID) {
        lock.withLock {
            guard var entry = entries[identity], entry.inFlight == token else { return }
            if entry.attempts == 0 { entries.removeValue(forKey: identity) }
            else {
                entry.inFlight = nil
                entries[identity] = entry
            }
        }
    }

    /// Maps AX results without storing arbitrary error descriptions.
    private static func outcome(for error: AXError) -> Outcome {
        switch error {
        case .success: return .enabled
        case .attributeUnsupported, .actionUnsupported, .parameterizedAttributeUnsupported, .notImplemented: return .unsupported
        case .cannotComplete: return .cannotComplete
        case .invalidUIElement: return .identityUnavailable
        default: return .failed
        }
    }

    /// Resolves current PID and launch time only, never application or window contents.
    private static func liveIdentity(_ processIdentifier: pid_t) -> ApplicationIdentity? {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated, let launchDate = application.launchDate else { return nil }
        return ApplicationIdentity(processIdentifier: processIdentifier, launchDate: launchDate)
    }

    /// Sets Electron's documented AXManualAccessibility attribute on the application object.
    /// See https://www.electronjs.org/docs/latest/tutorial/accessibility.
    ///
    /// Args:
    ///   processIdentifier: Validated target process launch.
    ///   timeout: Remaining IPC budget; no authorization or activation is requested.
    /// Returns:
    ///   The AX setter result, with a timeout that never rounds above the supplied budget.
    private static func liveSetter(_ processIdentifier: pid_t, timeout: TimeInterval) -> AXError {
        guard AXIsProcessTrusted() else { return .apiDisabled }
        var messagingTimeout = Float(timeout)
        if Double(messagingTimeout) > timeout { messagingTimeout = messagingTimeout.nextDown }
        guard messagingTimeout.isFinite, messagingTimeout > 0 else { return .cannotComplete }
        let application = AXUIElementCreateApplication(processIdentifier)
        let configured = AXUIElementSetMessagingTimeout(application, messagingTimeout)
        guard configured == .success else { return configured }
        return AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}
