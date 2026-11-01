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

    /// Resolves acoustic behavior only while its parent workflow is enabled.
    ///
    /// Args:
    ///   userDefaults: Preference store containing the parent and acoustic choices.
    /// Returns:
    ///   The selected mode, or generic recording behavior while the parent is off.
    static func effectiveAcousticMode(userDefaults: UserDefaults = .standard) -> FocusAcousticMode {
        guard isEnabled(userDefaults: userDefaults) else { return .noisy }
        return FocusAcousticMode.resolve(userDefaults.string(forKey: FocusAcousticMode.storageKey))
    }
}
