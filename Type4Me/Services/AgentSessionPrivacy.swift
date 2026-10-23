import Foundation

enum AgentSessionPrivacyError: Error, LocalizedError, Equatable, Sendable {
    case accessRequired

    var errorDescription: String? {
        L("请先在 Agent 设置中允许读取本地会话。", "Allow access to local conversations in Agent settings first.")
    }
}

/// Separates an informed choice from the history switch saved by older app versions.
enum AgentSessionPrivacy {
    static let consentVersionKey = "tf_agentSessionConsentVersion"
    static let currentConsentVersion = 1
    @MainActor static var presentConsent: (() -> Void)?

    static var isAllowed: Bool { isAllowed(in: .standard) }

    /// Reads permission without treating an older enabled switch as consent.
    ///
    /// Args:
    ///   defaults: Preference store, replaceable with an isolated suite in tests.
    ///
    /// Returns:
    ///   Whether this version of the notice was accepted and access remains enabled.
    static func isAllowed(in defaults: UserDefaults) -> Bool {
        defaults.integer(forKey: consentVersionKey) == currentConsentVersion
            && defaults.bool(forKey: AgentHistorySearchPreference.storageKey)
    }

    /// Saves an explicit choice without starting services or touching conversation files.
    ///
    /// Args:
    ///   enabled: True only after the user accepts the notice; false revokes access.
    ///   defaults: Preference store, replaceable with an isolated suite in tests.
    static func saveChoice(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: AgentHistorySearchPreference.storageKey)
        defaults.set(enabled ? currentConsentVersion : 0, forKey: consentVersionKey)
    }

    /// Rejects an unconsented read, including work resumed after access was revoked.
    ///
    /// Raises:
    ///   AgentSessionPrivacyError: The user has not allowed local session access.
    static func requireAccess() throws {
        guard isAllowed else { throw AgentSessionPrivacyError.accessRequired }
    }

    /// Opens the Agent settings notice for a user action without granting permission.
    ///
    /// Returns:
    ///   True only when access was already allowed before this call.
    @MainActor @discardableResult
    static func requestAccess() -> Bool {
        guard isAllowed else {
            presentConsent?()
            return false
        }
        return true
    }

    /// Applies the choice from the visible notice or the user's off switch.
    ///
    /// Args:
    ///   enabled: Whether the user explicitly allows local session access.
    @MainActor
    static func setEnabled(_ enabled: Bool) {
        saveChoice(enabled, in: .standard)
        AgentSessionPrivacyController.shared.applyCurrentChoice()
    }
}

/// Coordinates the existing readers so a single off switch stops their owned work.
@MainActor
final class AgentSessionPrivacyController {
    static let shared = AgentSessionPrivacyController()
    private var backgroundTask: Task<Void, Never>?

    /// Starts readers only after consent, or cancels them when access is off.
    func applyCurrentChoice() {
        stop()
        guard AgentSessionPrivacy.isAllowed else {
            AgentIndexService.shared.startIfEnabled()
            AgentHandoffWindowController.shared.sessionAccessRevoked()
            AgentNewTaskWindowController.shared.sessionAccessRevoked()
            AgentInboxPanelController.shared.stop()
            backgroundTask = Task {
                await AgentRouterService.shared.sessionAccessDidChange()
                guard !Task.isCancelled else { return }
                await AgentIndexService.shared.stopPreviousHelperIfAccessIsDisabled()
            }
            return
        }
        AgentIndexService.shared.startIfEnabled()
        AgentNotificationService.shared.start()
        backgroundTask = Task {
            await AgentRouterService.shared.reconcileIndexes()
        }
    }

    /// Stops owned background work without deleting saved records or changing consent.
    func stop() {
        backgroundTask?.cancel()
        backgroundTask = nil
        AgentNotificationService.shared.stop()
        AgentIndexService.shared.stop()
    }
}
