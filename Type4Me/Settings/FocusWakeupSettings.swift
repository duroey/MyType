import Foundation

/// Resolves the parent preference without rewriting any stored child choices.
enum FocusWakeupSettings {
    static let enabledKey = "tf_focusWakeupEnabled"
    static let enabledDefault = true

    /// Reads whether the automatic focus workflow is enabled.
    ///
    /// Args:
    ///   userDefaults: Preference store containing the parent switch.
    /// Returns:
    ///   The saved value, preserving the established enabled default.
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.object(forKey: enabledKey) != nil else { return enabledDefault }
        return userDefaults.bool(forKey: enabledKey)
    }
}
