import Foundation

/// Retains the error kind so a persistent settings pane can translate it when redrawn.
enum CredentialSettingsReadFailure {
    case keychain(KeychainReadError)
    case unavailable

    /// Keeps only a safe error category, without retaining or logging credential values.
    ///
    /// Args:
    ///   error: Error from the explicit credential read.
    init(_ error: Error) {
        if let error = error as? KeychainReadError { self = .keychain(error) }
        else { self = .unavailable }
    }

    var message: String {
        switch self {
        case .keychain(let error): return error.localizedDescription
        case .unavailable: return L("无法读取 API 凭证", "Unable to read API credentials")
        }
    }
}

/// Builds credential drafts without substituting display placeholders for secret values.
enum CredentialSettingsDraft {
    /// Describes a saved secret without loading its value or storing a masking token.
    ///
    /// Args:
    ///   original: Provider placeholder for a new or explicitly cleared value.
    ///   storedValue: Known saved presence, or nil for an uninspected old item.
    ///   hasStoredConfiguration: Whether this provider has saved settings.
    ///   isEdited: Whether the user replaced or cleared the draft secret.
    ///   hasDraftValue: Whether the binding contains an actual value.
    ///   language: Current language of the persistent settings surface.
    /// Returns:
    ///   A localized placeholder that cannot be mistaken for an actual credential.
    static func securePlaceholder(
        original: String, storedValue: Bool?, hasStoredConfiguration: Bool,
        isEdited: Bool, hasDraftValue: Bool, language: AppLanguage
    ) -> String {
        guard !isEdited, !hasDraftValue else { return original }
        if storedValue == true { return language == .zh ? "已保存" : "Saved" }
        if storedValue == nil && hasStoredConfiguration {
            return language == .zh ? "尚未读取" : "Not loaded"
        }
        return original
    }

    /// Combines saved presence with explicit edits without retrieving saved secrets.
    ///
    /// Args:
    ///   fields: Complete provider schema, including currently hidden secure fields.
    ///   saved: Non-secret snapshot captured when the draft was loaded.
    ///   values: Current draft values, including any explicitly revealed secrets.
    ///   editedSecureFields: Secure fields the user explicitly replaced or cleared.
    /// Returns:
    ///   Presence metadata suitable for display and draft validation.
    static func snapshot(
        fields: [CredentialField], saved: CredentialPresenceSnapshot,
        values: [String: String], editedSecureFields: Set<String>
    ) -> CredentialPresenceSnapshot {
        let secureKeys = Set(fields.filter(\.isSecure).map(\.key))
        let publicValues = values.filter { !secureKeys.contains($0.key) }
        var result = CredentialPresenceSnapshot(
            values: publicValues,
            secureFieldNames: saved.secureFieldNames,
            hasStoredConfiguration: saved.hasStoredConfiguration || values.contains {
                (secureKeys.isEmpty || editedSecureFields.contains($0.key))
                    && !($0.value.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty
            },
            knownPlaintextSecretFields: saved.knownPlaintextSecretFields
        )
        for key in editedSecureFields.intersection(secureKeys) {
            result.secureFieldPresenceOverrides[key] =
                !(values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        }
        return result
    }

    /// Resolves a draft for explicit use while retaining all untouched stored secrets.
    ///
    /// Args:
    ///   fields: Complete provider schema.
    ///   stored: Actual authorized credentials, never display placeholders.
    ///   draft: Current public values and any user-entered secret values.
    ///   editedSecureFields: Secure fields that should override their stored values.
    /// Returns:
    ///   Credentials for an explicit connection test or model request.
    static func resolvedValues(
        fields: [CredentialField], stored: [String: String],
        draft: [String: String], editedSecureFields: Set<String>
    ) -> [String: String] {
        let secureKeys = Set(fields.filter(\.isSecure).map(\.key))
        var result = stored
        for (key, value) in draft where !secureKeys.contains(key) {
            result[key] = value
        }
        for key in editedSecureFields.intersection(secureKeys) {
            result[key] = draft[key] ?? ""
        }
        return result
    }

    /// Infers Volcano's legacy authentication mode using presence rather than secret values.
    ///
    /// Args:
    ///   values: Public draft values, including any explicit authentication choice.
    ///   snapshot: Saved and edited field presence.
    /// Returns:
    ///   An explicit valid mode or the existing saved authentication path.
    static func inferredVolcanoAuthMode(
        values: [String: String], snapshot: CredentialPresenceSnapshot
    ) -> String {
        if let mode = values["authMode"],
           [VolcanoASRConfig.authModeAPIKey, VolcanoASRConfig.authModeLegacy].contains(mode) {
            return mode
        }
        let apiField = VolcanoASRConfig.credentialFields.first { $0.key == "apiKey" }
        if let apiField, snapshot.hasValue(for: apiField) == true {
            return VolcanoASRConfig.authModeAPIKey
        }
        if !(values["appKey"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty {
            return VolcanoASRConfig.authModeLegacy
        }
        return VolcanoASRConfig.authModeAPIKey
    }
}
