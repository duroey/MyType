import Foundation

/// Keeps optional local inference independent of ordinary history search.
enum AgentSemanticSearchPreference {
    static let storageKey = "tf_agentSemanticSearchEnabled"
    static let defaultEnabled = false

    /// Reads explicit consent without enabling inference merely because a model exists.
    ///
    /// Returns:
    ///   Whether the user opted into local semantic history search.
    static var isEnabled: Bool { isEnabled(in: .standard) }

    /// Resolves first-run behavior using an injectable preference store.
    ///
    /// Args:
    ///   defaults: Store containing the optional semantic-search choice.
    ///
    /// Returns:
    ///   False until the user saves an explicit choice.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: storageKey) as? Bool) ?? defaultEnabled
    }
}
