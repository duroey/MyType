import Foundation
import os

/// Manages sync of local hotwords to Volcengine cloud boosting table.
/// Uses credentials already authorized in this process; background checks never open the Keychain.
enum VolcHotwordSyncManager {

    private static let logger = Logger(subsystem: "com.mytype.hotwords", category: "VolcHotwordSync")

    // UserDefaults keys
    private static let tableIDKey = "tf_volcBoostingTableID"
    private static let builtinVersionKey = "tf_volcBuiltinVersion"
    private static let dirtyKey = "tf_volcHotwordsDirty"

    private static let tableName = "mytype-hotwords"

    // MARK: - Public

    /// Current cloud boosting table ID, if any.
    static var boostingTableID: String? {
        UserDefaults.standard.string(forKey: tableIDKey)?.nilIfEmpty
    }

    /// Whether non-secret metadata confirms all IAM fields; this does not test authorization.
    static var isCloudEnabled: Bool {
        let presence = KeychainService.asrCredentialPresence(for: .volcano)
        let appID = presence.values["appKey"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKeyID = presence.values["iamAccessKeyId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretField = CredentialField(
            key: "iamSecretAccessKey", label: "", placeholder: "",
            isSecure: true, isOptional: false, defaultValue: ""
        )
        return appID?.isEmpty == false && accessKeyID?.isEmpty == false
            && presence.hasValue(for: secretField) == true
    }

    /// Mark hotwords as needing re-upload (e.g. after local edit).
    static func markDirty() {
        UserDefaults.standard.set(true, forKey: dirtyKey)
    }

    /// Sync changed hotwords for the selected cloud provider without initiating Keychain access.
    ///
    /// Args:
    ///   selectedProvider: Current selection; tests can supply one without changing app settings.
    ///   defaults: Hotword synchronization metadata; tests supply an isolated suite.
    ///
    /// Errors are logged asynchronously. Missing authorized credentials leave pending changes intact.
    static func syncIfNeeded(
        selectedProvider: ASRProvider = KeychainService.selectedASRProvider,
        defaults: UserDefaults = .standard
    ) {
        guard selectedProvider == .volcano,
              needsSync(defaults: defaults),
              let credentials = VolcBoostingTableManager.shared.cachedCredentials() else { return }

        Task.detached(priority: .utility) {
            do {
                try await performSync(credentials: credentials, defaults: defaults)
            } catch {
                logger.error("Cloud hotword sync failed: \(error.localizedDescription, privacy: .public)")
                DebugFileLogger.log("[HotwordSync] sync failed: \(error.localizedDescription)")
            }
        }
    }

    /// Force sync after user edits hotwords. Debounced by caller.
    static func syncAfterEdit() {
        markDirty()
        syncIfNeeded()
    }

    // MARK: - Internal

    /// Check local synchronization metadata before even consulting the authorized credential cache.
    private static func needsSync(defaults: UserDefaults) -> Bool {
        defaults.string(forKey: tableIDKey)?.nilIfEmpty == nil
            || defaults.bool(forKey: dirtyKey)
            || defaults.string(forKey: builtinVersionKey) != HotwordStorage.builtinVersion
    }

    /// Upload pending changes using the supplied authorized credentials and metadata store.
    ///
    /// Args:
    ///   credentials: IAM identity from this process's successful explicit credential load.
    ///   defaults: Synchronization state captured by the caller.
    private static func performSync(
        credentials: VolcBoostingTableManager.IAMCredentials, defaults: UserDefaults
    ) async throws {
        let manager = VolcBoostingTableManager.shared
        let words = HotwordStorage.loadCloudCompatible()
        let existingTableID = defaults.string(forKey: tableIDKey)?.nilIfEmpty
        let storedVersion = defaults.string(forKey: builtinVersionKey)
        let isDirty = defaults.bool(forKey: dirtyKey)
        let currentVersion = HotwordStorage.builtinVersion

        if let tableID = existingTableID {
            // Table exists: check if update needed
            let needsUpdate = isDirty || storedVersion != currentVersion
            guard needsUpdate else {
                logger.info("Cloud hotwords up to date (v\(currentVersion, privacy: .public), \(words.count) words)")
                return
            }

            try await manager.updateTable(credentials: credentials, tableID: tableID, words: words)
            defaults.set(currentVersion, forKey: builtinVersionKey)
            defaults.set(false, forKey: dirtyKey)
            DebugFileLogger.log("[HotwordSync] updated cloud table \(tableID) with \(words.count) words")

        } else {
            // No table yet: check if one already exists on the server (e.g. created manually)
            let tables = try await manager.listTables(credentials: credentials)
            if let existing = tables.first(where: { $0.tableName == tableName }) {
                // Found existing table, adopt it and update
                defaults.set(existing.tableID, forKey: tableIDKey)
                try await manager.updateTable(credentials: credentials, tableID: existing.tableID, words: words)
                defaults.set(currentVersion, forKey: builtinVersionKey)
                defaults.set(false, forKey: dirtyKey)
                DebugFileLogger.log("[HotwordSync] adopted existing cloud table \(existing.tableID), updated with \(words.count) words")

            } else {
                // Create new table
                let tableID = try await manager.createTable(
                    credentials: credentials,
                    name: tableName,
                    words: words
                )
                defaults.set(tableID, forKey: tableIDKey)
                defaults.set(currentVersion, forKey: builtinVersionKey)
                defaults.set(false, forKey: dirtyKey)
                DebugFileLogger.log("[HotwordSync] created cloud table \(tableID) with \(words.count) words")
            }
        }

        // Also update the ASRBiasSettings so recognition uses the cloud table
        var biasSettings = ASRBiasSettingsStorage.load()
        if let tableID = defaults.string(forKey: tableIDKey), !tableID.isEmpty {
            biasSettings.boostingTableID = tableID
            ASRBiasSettingsStorage.save(biasSettings)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
