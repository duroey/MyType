import Foundation
import Security

/// Non-secret information used by menus without reading credential bytes.
struct CredentialPresenceSnapshot {
    let values: [String: String]
    let secureFieldNames: Set<String>?
    let hasStoredConfiguration: Bool
    var knownPlaintextSecretFields: Set<String> = []
    var secureFieldPresenceOverrides: [String: Bool] = [:]

    /// Checks a field without retrieving its secret value.
    ///
    /// Args:
    ///   field: Field whose saved presence should be inspected.
    ///
    /// Returns:
    ///   Whether a value is saved, or nil when an old secure item has not been inspected.
    func hasValue(for field: CredentialField) -> Bool? {
        if field.isSecure {
            if let override = secureFieldPresenceOverrides[field.key] { return override }
            if knownPlaintextSecretFields.contains(field.key) { return true }
            return secureFieldNames.map { $0.contains(field.key) }
        }
        return !(values[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
    }
}

extension Notification.Name {
    static let asrCredentialsDidLoad = Notification.Name("asrCredentialsDidLoad")
}

enum KeychainService {

    private enum LegacyCredentialSource {
        case file, defaults, currentKeychain, legacyKeychain
    }

    private struct LegacyCredentialRead {
        var values: [String: String] = [:]
        var sources: [String: LegacyCredentialSource] = [:]
    }

    private struct StorageConfiguration {
        let scalarService: String
        let groupedService: String
        let legacyScalarService: String
        let legacyGroupedService: String
        let credentialsURL: URL?

        static let production = StorageConfiguration(
            scalarService: "com.mytype.scalar",
            groupedService: "com.mytype.grouped",
            legacyScalarService: "com.type4me.scalar",
            legacyGroupedService: "com.type4me.grouped",
            credentialsURL: nil
        )

        /// Default for XCTest runs that do not request their own isolated namespace.
        /// The per-process directory keeps ephemeral test keys away from another test run's ciphertext.
        static let xctestDefault = StorageConfiguration(
            scalarService: "com.mytype.tests.scalar",
            groupedService: "com.mytype.tests.grouped",
            legacyScalarService: "com.mytype.tests.legacy.scalar",
            legacyGroupedService: "com.mytype.tests.legacy.grouped",
            credentialsURL: PrivateVaultRegistry.defaultTestingDirectory.appendingPathComponent("credentials.json")
        )
    }

    private static let lock = NSLock()
    private static var cachedCredentials: [String: Any]?
    // Old Keychain presence is not proof that the replacement local store contains a key.
    private static let presenceIndexKey = "_localSecureCredentialFieldNames"
    private static let legacyPresenceIndexKey = "_secureCredentialFieldNames"
    private static let clearedSecureFieldsKey = "_clearedSecureCredentialFieldNames"
    private static let clearedScalarAccountsKey = "_clearedScalarCredentialAccounts"
    private static let authorizedCacheLock = NSLock()
    private static var authorizedASRCredentials: [ASRProvider: [String: String]] = [:]
    private static var authorizedLLMCredentials: [LLMProvider: [String: String]] = [:]
    /// A failed selected-provider migration stays blocked until an explicit retry or relaunch.
    private static var selectedStepFunMigrationDeferred = false

    #if DEBUG
    private static let runningUnderXCTest: Bool = {
        let process = ProcessInfo.processInfo
        let processName = process.processName.lowercased()
        return process.environment["XCTestConfigurationFilePath"] != nil
            || processName == "xctest"
            || processName.hasSuffix("packagetests")
            || (CommandLine.arguments.first?.contains(".xctest") == true)
    }()
    #else
    /// Release builds contain no XCTest routing and always use production storage.
    private static let runningUnderXCTest = false
    #endif

    private static var testingStorageConfiguration: StorageConfiguration?
    private static var testingCredentialDefaults: UserDefaults?
    private static var testingCredentialDefaultsDomain: String?

    /// Keeps credential-related preferences inside the isolated namespace during tests.
    private static var credentialDefaults: UserDefaults {
        testingCredentialDefaults ?? .standard
    }

    /// Explicit per-test isolation wins; any other XCTest run falls back to a
    /// file-backed namespace so a test can never reach production credentials.
    private static var activeStorageConfiguration: StorageConfiguration {
        testingStorageConfiguration ?? (runningUnderXCTest ? .xctestDefault : .production)
    }

    private static var keychainScalarService: String {
        activeStorageConfiguration.scalarService
    }

    private static var keychainGroupedService: String {
        activeStorageConfiguration.groupedService
    }

    private static var legacyKeychainScalarService: String {
        activeStorageConfiguration.legacyScalarService
    }

    private static var legacyKeychainGroupedService: String {
        activeStorageConfiguration.legacyGroupedService
    }

    static var credentialsFileURL: URL {
        activeStorageConfiguration.credentialsURL
            ?? AppIdentity.appSupportDirectory().appendingPathComponent("credentials.json")
    }

    private static var credentialsURL: URL {
        credentialsFileURL
    }

    /// Reports the active credential-storage policy without reading any credential or system vault.
    static var usesLocalCredentialStorage: Bool { true }

    /// Uses the same private file implementation in production and isolated tests.
    private static var localCredentialStore: LocalCredentialFileStore {
        LocalCredentialFileStore(directory: credentialsURL.deletingLastPathComponent())
    }

    /// Shares encrypted storage with face memory and every application-owned login token.
    private static var privateCredentialVault: PrivateDataVault {
        PrivateVaultRegistry.vault(directory: credentialsURL.deletingLastPathComponent(), testing: isUsingTestStorage)
    }

    static var privateVaultIsUnlocked: Bool { privateCredentialVault.isUnlocked }

    /// Drops all plaintext process caches when the central vault is no longer usable.
    static func invalidatePrivateVaultCaches() {
        lock.lock()
        defer { lock.unlock() }
        cachedCredentials = nil
        clearAuthorizedCredentialCache()
    }

    /// Encrypts existing local credentials after the user unlocks the single application key.
    ///
    /// Throws:
    ///   Storage or migration failures, preserving original values until encrypted persistence succeeds.
    static func migratePrivateStorageIntoVault() throws {
        let vault = privateCredentialVault
        guard vault.isUnlocked else { throw KeychainReadError.locked(errSecInteractionNotAllowed) }
        let namespaces: Set<String> = [keychainScalarService, keychainGroupedService,
                                       legacyKeychainScalarService, legacyKeychainGroupedService]
        _ = try vault.migrateLegacyItems(namespaces: namespaces)
        // Existing schema migrations retain explicit clears and persist public metadata last.
        migrateStoredCredentials()
        lock.lock()
        defer { lock.unlock() }
        let dict = try _loadAllUnlocked()
        for provider in ASRProvider.allCases {
            let fields = asrCredentialFields(for: provider)
            let remaining = splitCredentials(stringDictionary(dict[asrStorageKey(for: provider)]), using: fields).secure
            guard remaining.isEmpty else { throw KeychainReadError.migrationIncomplete }
        }
        for provider in LLMProvider.allCases {
            let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
            let remaining = splitCredentials(stringDictionary(dict[llmStorageKey(for: provider)]), using: fields).secure
            guard remaining.isEmpty else { throw KeychainReadError.migrationIncomplete }
        }
        // A swallowed legacy migration error must not be reported as a fully encrypted profile.
        for key in ["tf_accessKey", "tf_llmApiKey"] {
            guard nonempty(dict[key] as? String) == nil,
                  nonempty(credentialDefaults.string(forKey: key)) == nil else {
                throw KeychainReadError.migrationIncomplete
            }
        }
        guard nonempty(stringDictionary(dict[asrStorageKey(for: .aliyun)])["apiKey"]) == nil else {
            throw KeychainReadError.migrationIncomplete
        }
        let oldBatch = stringDictionary(dict["tf_asr_\(legacyStepFunBatchRawValue)"])
        guard splitCredentials(oldBatch, using: asrCredentialFields(for: .stepfun)).secure.isEmpty,
              credentialDefaults.string(forKey: selectedProviderKey) != legacyStepFunBatchRawValue else {
            throw KeychainReadError.migrationIncomplete
        }
        clearAuthorizedCredentialCache()
    }

    /// Indicates whether credential operations are redirected away from production storage.
    static var isUsingTestStorage: Bool {
        testingStorageConfiguration != nil || runningUnderXCTest
    }

    /// Redirects credential reads and writes to an isolated namespace for tests.
    ///
    /// Args:
    ///   directory: Temporary directory that should contain the test credentials file.
    ///   namespace: Unique keychain service prefix reserved for the current test.
    ///   isolateDefaults: Whether credential preferences should use a test-only defaults suite.
    static func useIsolatedStorageForTesting(directory: URL, namespace: String, isolateDefaults: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        cachedCredentials = nil
        selectedStepFunMigrationDeferred = false
        clearAuthorizedCredentialCache()
        #if DEBUG
        failNextCredentialsFileSaveForTesting = false
        secureReadErrorsForTesting = [:]
        secureReadAccountsForTesting = []
        secureWriteAccountsForTesting = []
        secureDeleteAccountsForTesting = []
        failNextSecureSaveAccountForTesting = nil
        failNextSecureDeleteAccountForTesting = nil
        #endif
        testingStorageConfiguration = StorageConfiguration(
            scalarService: "\(namespace).scalar",
            groupedService: "\(namespace).grouped",
            legacyScalarService: "\(namespace).legacy.scalar",
            legacyGroupedService: "\(namespace).legacy.grouped",
            credentialsURL: directory.appendingPathComponent("credentials.json")
        )
        if let domain = testingCredentialDefaultsDomain {
            testingCredentialDefaults?.removePersistentDomain(forName: domain)
        }
        testingCredentialDefaults = nil
        testingCredentialDefaultsDomain = nil
        if isolateDefaults {
            let domain = "\(namespace).defaults"
            testingCredentialDefaults = UserDefaults(suiteName: domain)
            testingCredentialDefaults?.removePersistentDomain(forName: domain)
            testingCredentialDefaultsDomain = domain
        }
    }

    /// Restores production credential storage after an isolated test finishes.
    static func resetStorageAfterTesting() {
        lock.lock()
        defer { lock.unlock() }
        cachedCredentials = nil
        selectedStepFunMigrationDeferred = false
        clearAuthorizedCredentialCache()
        #if DEBUG
        failNextCredentialsFileSaveForTesting = false
        secureReadErrorsForTesting = [:]
        secureReadAccountsForTesting = []
        secureWriteAccountsForTesting = []
        secureDeleteAccountsForTesting = []
        failNextSecureSaveAccountForTesting = nil
        failNextSecureDeleteAccountForTesting = nil
        #endif
        testingStorageConfiguration = nil
        if let domain = testingCredentialDefaultsDomain {
            testingCredentialDefaults?.removePersistentDomain(forName: domain)
        }
        testingCredentialDefaults = nil
        testingCredentialDefaultsDomain = nil
    }

    // MARK: - Core read/write (now supports nested objects)

    /// Load without acquiring lock — caller must hold `lock`.
    private static func _loadAllUnlocked() throws -> [String: Any] {
        guard let data = try localCredentialStore.readFile(named: credentialsURL.lastPathComponent) else { return [:] }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KeychainReadError.invalidData
        }
        for key in [presenceIndexKey, legacyPresenceIndexKey, clearedSecureFieldsKey] {
            if let value = dict[key], !(value is [String: [String]]) { throw KeychainReadError.invalidData }
        }
        if let value = dict[clearedScalarAccountsKey], !(value is [String]) { throw KeychainReadError.invalidData }
        cachedCredentials = dict
        return dict
    }

    /// Thread-safe load.
    private static func loadAll() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        do { return try _loadAllUnlocked() }
        catch {
            NSLog("[KeychainService] Local credential metadata is unavailable")
            return [:]
        }
    }

    #if DEBUG
    /// Test seam: makes the next credentials-file write fail.
    nonisolated(unsafe) static var failNextCredentialsFileSaveForTesting = false
    /// Isolated credential tests can model a locked or unavailable item without using Security.
    nonisolated(unsafe) static var secureReadErrorsForTesting: [String: KeychainReadError] = [:]
    nonisolated(unsafe) static var secureReadAccountsForTesting: [String] = []
    nonisolated(unsafe) static var secureWriteAccountsForTesting: [String] = []
    nonisolated(unsafe) static var secureDeleteAccountsForTesting: [String] = []
    nonisolated(unsafe) static var failNextSecureSaveAccountForTesting: String?
    nonisolated(unsafe) static var failNextSecureDeleteAccountForTesting: String?

    /// Provides test-only preferences without accessing the user's normal defaults domain.
    static var credentialDefaultsForTesting: UserDefaults {
        precondition(testingCredentialDefaults != nil, "An isolated credential namespace is required")
        return testingCredentialDefaults!
    }
    #endif

    private static func saveAll(_ dict: [String: Any]) throws {
        #if DEBUG
        if isUsingTestStorage && failNextCredentialsFileSaveForTesting {
            failNextCredentialsFileSaveForTesting = false
            throw CocoaError(.fileWriteUnknown)
        }
        #endif
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        try localCredentialStore.writeFile(data, named: credentialsURL.lastPathComponent)
    }

    private struct LocalCredentialItem: Hashable {
        let service: String
        let account: String
    }

    private enum CredentialTransactionError: Error, LocalizedError {
        case rollbackFailed

        var errorDescription: String? {
            L("凭据保存未完成，旧凭据恢复也失败。请在设置中核对凭据后重试。",
              "Credential saving failed and the previous credential could not be restored. Check credentials in Settings before retrying.")
        }
    }

    /// Lists only the private files that a write or deletion may actually change.
    ///
    /// Args:
    ///   service: Current local namespace.
    ///   account: Credential account being changed.
    ///   includesLegacy: Whether the operation deletes its legacy local fallback too.
    /// Returns:
    ///   Exact file identities to snapshot before mutation.
    private static func mutationItems(service: String, account: String, includesLegacy: Bool) -> [LocalCredentialItem] {
        var items = [LocalCredentialItem(service: service, account: account)]
        if includesLegacy {
            if service == keychainGroupedService {
                items.append(LocalCredentialItem(service: legacyKeychainGroupedService, account: account))
            } else if service == keychainScalarService {
                items.append(LocalCredentialItem(service: legacyKeychainScalarService, account: account))
            }
        }
        return items
    }

    /// Restores exact previous private bytes if a credential or final metadata write fails.
    ///
    /// The caller holds `lock`; the closure must commit metadata last and do no throwing work
    /// after that atomic commit. Snapshots and restoration stay inside the same encrypted store.
    ///
    /// Args:
    ///   items: Exact private files the operation may change.
    ///   changes: Private mutations followed by the atomic metadata commit, when needed.
    /// Throws:
    ///   The original error after successful restoration, or a visible rollback failure.
    private static func withCredentialRollback(
        items: [LocalCredentialItem], changes: () throws -> Void
    ) throws {
        guard !items.isEmpty else { try changes(); return }
        let vault = privateCredentialVault
        try vault.withExclusiveAccess {
            var snapshots: [(LocalCredentialItem, Data?)] = []
            for item in items {
                snapshots.append((item, try loadPrivateCredentialData(service: item.service, account: item.account)))
            }
            do {
                try changes()
            } catch {
                let originalError = error
                var restored = true
                for (item, originalData) in snapshots.reversed() {
                    do {
                        if let originalData {
                            try vault.save(originalData, namespace: item.service, account: item.account)
                        } else {
                            try vault.delete(namespace: item.service, account: item.account)
                        }
                    } catch { restored = false }
                }
                guard restored else { throw CredentialTransactionError.rollbackFailed }
                throw originalError
            }
        }
    }

    // MARK: - Scalar key-value (for LLM keys and misc)

    static func save(key: String, value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try privateCredentialVault.withExclusiveAccess {
            var dict = try _loadAllUnlocked()
            if nonempty(value) == nil {
                setScalarCleared(key, cleared: true, in: &dict)
                try withCredentialRollback(items: mutationItems(service: keychainScalarService, account: key, includesLegacy: true)) {
                    try deleteSecureValueCheckingKeychain(service: keychainScalarService, account: key)
                    try saveAll(dict)
                }
                cachedCredentials = dict
                return
            }
            let wasCleared = scalarIsCleared(key, in: dict)
            if wasCleared {
                setScalarCleared(key, cleared: false, in: &dict)
            }
            try withCredentialRollback(items: mutationItems(service: keychainScalarService, account: key, includesLegacy: false)) {
                try saveSecureString(value, service: keychainScalarService, account: key)
                if wasCleared { try saveAll(dict) }
            }
            if wasCleared { cachedCredentials = dict }
        }
    }

    /// Loads a scalar secret from the current keychain service.
    ///
    /// Args:
    ///   key: Secret account name.
    ///
    /// Returns:
    ///   The secret value, falling back to the legacy Type4Me keychain service when needed.
    static func load(key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        do {
            let dict = try _loadAllUnlocked()
            guard !scalarIsCleared(key, in: dict) else { return nil }
            let data = try loadSecureDataCheckingKeychain(service: keychainScalarService, account: key)
                ?? loadSecureDataCheckingKeychain(service: legacyKeychainScalarService, account: key)
            guard let data else { return nil }
            guard let value = String(data: data, encoding: .utf8) else { throw KeychainReadError.invalidData }
            return value
        } catch {
            NSLog("[KeychainService] Scalar credential unavailable account=%@", key)
            return nil
        }
    }

    /// Reads a scalar secret from the current namespace without showing authorization UI.
    ///
    /// Args:
    ///   key: Dedicated account consumed by a client that does not use legacy fallback.
    ///
    /// Returns:
    ///   The current secret, or nil only when the account genuinely does not exist.
    ///
    /// Throws:
    ///   `KeychainReadError` when a locked, unauthorized or malformed item cannot be read.
    static func loadCurrentScalarCheckingKeychain(key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        let dict = try _loadAllUnlocked()
        guard !scalarIsCleared(key, in: dict) else { return nil }
        guard let data = try loadSecureDataCheckingKeychain(
            service: keychainScalarService, account: key, allowsInteraction: false
        ) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw KeychainReadError.invalidData
        }
        return value
    }

    @discardableResult
    static func delete(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try privateCredentialVault.withExclusiveAccess {
                var dict = try _loadAllUnlocked()
                setScalarCleared(key, cleared: true, in: &dict)
                try withCredentialRollback(items: mutationItems(service: keychainScalarService, account: key, includesLegacy: true)) {
                    try deleteSecureValueCheckingKeychain(service: keychainScalarService, account: key)
                    try saveAll(dict)
                }
                cachedCredentials = dict
                return true
            }
        } catch {
            NSLog("[KeychainService] Local credential removal failed")
            return false
        }
    }

    // MARK: - Selected ASR Provider (UserDefaults)

    private static let selectedProviderKey = "tf_selectedASRProvider"

    static var selectedASRProvider: ASRProvider {
        get {
            let raw = credentialDefaults.string(forKey: selectedProviderKey)
            // Retain provider identity for display. Starting recognition must validate migration
            // separately so this compatibility alias can never imply a switch to streaming.
            if raw == legacyStepFunBatchRawValue { return .stepfun }
            guard let raw, let provider = ASRProvider(rawValue: raw) else { return .volcano }
            return provider
        }
        set {
            let previous = selectedASRProvider
            let hadPendingMigration = credentialDefaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue
            credentialDefaults.set(newValue.rawValue, forKey: selectedProviderKey)
            guard previous != newValue || hadPendingMigration else { return }
            NotificationCenter.default.post(name: .asrProviderDidChange, object: newValue)
            NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
        }
    }

    /// Resolves the user's provider selection without falling back after a failed migration.
    ///
    /// Returns:
    ///   The provider whose configuration may be used to start recognition.
    ///
    /// Throws:
    ///   ASRProviderSelectionError when the selected legacy batch setup is not yet committed.
    static func validatedSelectedASRProvider() throws -> ASRProvider {
        if credentialDefaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue {
            migrateSelectedStepFunBatchIfNeeded()
        }
        guard credentialDefaults.string(forKey: selectedProviderKey) != legacyStepFunBatchRawValue else {
            throw ASRProviderSelectionError.pendingStepFunBatchMigration
        }
        return selectedASRProvider
    }

    #if HAS_CLOUD_SUBSCRIPTION
    // MARK: - Last BYOK Provider (for edition switching)

    private static let lastBYOKProviderKey = "tf_lastBYOKProvider"

    static var lastBYOKProvider: ASRProvider {
        get {
            guard let raw = credentialDefaults.string(forKey: lastBYOKProviderKey),
                  let provider = ASRProvider(rawValue: raw)
            else { return .volcano }
            return provider
        }
        set {
            credentialDefaults.set(newValue.rawValue, forKey: lastBYOKProviderKey)
        }
    }
    #endif

    // MARK: - ASR Credentials (provider-aware)

    private static func asrStorageKey(for provider: ASRProvider) -> String {
        "tf_asr_\(provider.rawValue)"
    }

    static func saveASRCredentials(for provider: ASRProvider, values: [String: String]) throws {
        lock.lock()
        authorizedCacheLock.lock()
        authorizedASRCredentials.removeValue(forKey: provider)
        authorizedCacheLock.unlock()
        do {
            try privateCredentialVault.withExclusiveAccess {
                var dict = try _loadAllUnlocked()
                let storageKey = asrStorageKey(for: provider)
                let fields = asrCredentialFields(for: provider)
                let split = splitCredentials(values, using: fields)
                let previousNames = Set((dict[presenceIndexKey] as? [String: [String]])?[storageKey] ?? [])
                    .union((dict[legacyPresenceIndexKey] as? [String: [String]])?[storageKey] ?? [])
                setPresenceIndex(for: storageKey, secure: split.secure, in: &dict)
                setClearedSecureFields(clearedSecureFields(for: storageKey, in: dict)
                    .union(previousNames.subtracting(split.secure.keys)).subtracting(split.secure.keys),
                                       for: storageKey, in: &dict)
                if split.plaintext.isEmpty {
                    dict.removeValue(forKey: storageKey)
                } else {
                    dict[storageKey] = split.plaintext
                }
                let items = fields.contains(where: \.isSecure)
                    ? mutationItems(service: keychainGroupedService, account: storageKey, includesLegacy: split.secure.isEmpty) : []
                try withCredentialRollback(items: items) {
                    if fields.contains(where: \.isSecure) {
                        if split.secure.isEmpty {
                            try deleteSecureValueCheckingKeychain(service: keychainGroupedService, account: storageKey)
                        } else {
                            try saveSecureValues(split.secure, account: storageKey)
                        }
                    }
                    try saveAll(dict)
                }
                cachedCredentials = dict
                cacheAuthorizedASRCredentials(compatibleASRCredentials(for: provider, stored: values), for: provider)
            }
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    /// Saves a settings draft without reading or rewriting secrets the user did not edit.
    ///
    /// Args:
    ///   provider: ASR provider whose settings are being edited.
    ///   values: Complete public draft plus any revealed or user-entered secret values.
    ///   editedSecureFields: Secure field names intentionally changed by the user.
    ///
    /// Throws:
    ///   Storage or authorization errors; a rejected preservation read never mutates a secure item.
    static func saveASRCredentialEdits(
        for provider: ASRProvider, values: [String: String], editedSecureFields: Set<String>
    ) throws {
        lock.lock()
        do {
            try privateCredentialVault.withExclusiveAccess {
                let updated = try saveCredentialEdits(
                    storageKey: asrStorageKey(for: provider), fields: asrCredentialFields(for: provider),
                    values: values, editedSecureFields: editedSecureFields,
                    authorizedValues: cachedASRCredentials(for: provider)
                )
                if let updated {
                    cacheAuthorizedASRCredentials(compatibleASRCredentials(for: provider, stored: updated), for: provider)
                }
            }
            lock.unlock()
        } catch {
            if !editedSecureFields.isEmpty {
                authorizedCacheLock.lock()
                authorizedASRCredentials.removeValue(forKey: provider)
                authorizedCacheLock.unlock()
            }
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    static func loadASRCredentials(for provider: ASRProvider) -> [String: String]? {
        do {
            return try loadASRCredentialsForUse(for: provider)
        } catch {
            NSLog(
                "[KeychainService] Failed to load ASR credentials provider=%@: %@",
                provider.rawValue,
                String(describing: error)
            )
            return nil
        }
    }

    /// Reuses credentials already authorized in this process for an explicit foreground use.
    ///
    /// Args:
    ///   provider: ASR provider whose actual credentials are needed.
    ///
    /// Returns:
    ///   Authorized credentials, or nil when the requested group is genuinely empty.
    ///
    /// Throws:
    ///   Credential storage errors, or an unresolved selected StepFun migration error.
    static func loadASRCredentialsForUse(for provider: ASRProvider) throws -> [String: String]? {
        if provider == .stepfun,
           credentialDefaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue {
            authorizedCacheLock.lock()
            authorizedASRCredentials.removeValue(forKey: provider)
            authorizedCacheLock.unlock()
            _ = try validatedSelectedASRProvider()
        }
        if let cached = cachedASRCredentials(for: provider) { return cached }
        return try loadASRCredentialsCheckingKeychain(for: provider)
    }

    /// Loads ASR credentials while preserving keychain read failures.
    ///
    /// Args:
    ///   provider: ASR provider whose credential group should be loaded.
    ///
    /// Returns:
    ///   Merged plaintext and secure credentials, or `nil` when no credentials exist.
    ///
    /// Throws:
    ///   `KeychainReadError` when the secure credential item cannot be read.
    static func loadASRCredentialsCheckingKeychain(
        for provider: ASRProvider
    ) throws -> [String: String]? {
        if provider == .stepfun { migrateSelectedStepFunBatchIfNeeded() }
        lock.lock()
        var succeeded = false
        defer {
            if !succeeded {
                authorizedCacheLock.lock()
                authorizedASRCredentials.removeValue(forKey: provider)
                authorizedCacheLock.unlock()
            }
            lock.unlock()
        }
        return try privateCredentialVault.withExclusiveAccess {
            let fields = asrCredentialFields(for: provider)
            if fields.contains(where: \.isSecure), !privateCredentialVault.isUnlocked {
                throw KeychainReadError.locked(errSecInteractionNotAllowed)
            }
            let dict = try _loadAllUnlocked()
            let storageKey = asrStorageKey(for: provider)
            let clearedFields = clearedSecureFields(for: storageKey, in: dict)
            let plaintext = stringDictionary(dict[storageKey]).filter { !clearedFields.contains($0.key) }
            let secure = fields.contains(where: \.isSecure)
                ? try loadSecureValuesCheckingKeychain(account: storageKey, excluding: clearedFields)
                : [:]
            let merged = plaintext.merging(secure) { _, secure in secure }.filter { !clearedFields.contains($0.key) }
            let legacy = provider == .volcano && VolcanoASRConfig(credentials: merged) == nil
                ? try legacyCredentialsCheckingKeychain(in: dict, isASR: true, excluding: clearedFields) : LegacyCredentialRead()
            let compatible = compatibleASRCredentials(for: provider, stored: merged, legacy: legacy.values)
            if fields.contains(where: \.isSecure) {
                try finishCredentialLoad(storageKey: storageKey, fields: fields, resolved: compatible,
                                         plaintext: plaintext, legacySources: legacy.sources)
                cacheAuthorizedASRCredentials(compatible, for: provider)
            }
            succeeded = true
            return compatible.isEmpty ? nil : compatible
        }
    }

    /// Reads one non-secure value from the cached credentials file without touching the Keychain.
    /// Safe to call while rendering lists.
    static func loadASRPlaintextValue(for provider: ASRProvider, key: String) -> String? {
        let value = stringDictionary(loadAll()[asrStorageKey(for: provider)])[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static func loadASRConfig(for provider: ASRProvider) -> (any ASRProviderConfig)? {
        do {
            return try loadASRConfigForUse(for: provider)
        } catch {
            NSLog(
                "[KeychainService] Failed to load ASR config provider=%@: %@",
                provider.rawValue,
                String(describing: error)
            )
            return nil
        }
    }

    /// Builds an ASR configuration using only credentials authorized for this process when available.
    ///
    /// Args:
    ///   provider: Provider to use for a recognition session.
    ///
    /// Returns:
    ///   A validated provider configuration, or nil when required credentials are missing.
    ///
    /// Throws:
    ///   Keychain access errors or an unresolved selected legacy-provider migration error.
    static func loadASRConfigForUse(for provider: ASRProvider) throws -> (any ASRProviderConfig)? {
        guard let configType = ASRProviderRegistry.configType(for: provider) else { return nil }
        if let values = try loadASRCredentialsForUse(for: provider) {
            return configType.init(credentials: values)
        }
        let defaults: [String: String] = Dictionary(uniqueKeysWithValues: configType.credentialFields.compactMap { field in
            field.defaultValue.isEmpty ? nil : (field.key, field.defaultValue)
        })
        return configType.init(credentials: defaults)
    }

    /// Loads an ASR configuration without collapsing keychain failures into missing credentials.
    ///
    /// Args:
    ///   provider: ASR provider whose configuration should be created.
    ///
    /// Returns:
    ///   A provider configuration, or `nil` when required credentials are genuinely absent.
    ///
    /// Throws:
    ///   `KeychainReadError` when secure credentials exist but are not currently readable,
    ///   or `ASRProviderSelectionError` while the selected legacy provider is unresolved.
    static func loadASRConfigCheckingKeychain(
        for provider: ASRProvider
    ) throws -> (any ASRProviderConfig)? {
        if provider == .stepfun {
            // Covers callers that load the selected config through the non-throwing wrapper.
            _ = try validatedSelectedASRProvider()
        }
        guard let configType = ASRProviderRegistry.configType(for: provider) else {
            return nil
        }

        if let values = try loadASRCredentialsCheckingKeychain(for: provider) {
            return configType.init(credentials: values)
        }

        // Fallback: build config from default field values (e.g. Apple ASR needs no API key)
        let defaultValues: [String: String] = Dictionary(
            uniqueKeysWithValues: configType.credentialFields.compactMap { field in
                guard !field.defaultValue.isEmpty else { return nil }
                return (field.key, field.defaultValue)
            }
        )

        if defaultValues.isEmpty && configType.credentialFields.isEmpty {
            return configType.init(credentials: [:])
        }

        return configType.init(credentials: defaultValues)
    }

    /// Load config for the currently selected provider.
    static func loadSelectedASRConfig() -> (any ASRProviderConfig)? {
        loadASRConfig(for: selectedASRProvider)
    }

    // MARK: - Legacy ASR convenience (volcano-specific, kept for migration)

    static func loadASRConfig() -> VolcanoASRConfig? {
        loadASRConfig(for: .volcano) as? VolcanoASRConfig
    }

    // MARK: - Selected LLM Provider (UserDefaults)

    private static let selectedLLMProviderKey = "tf_selectedLLMProvider"

    static var selectedLLMProvider: LLMProvider {
        get {
            guard let raw = credentialDefaults.string(forKey: selectedLLMProviderKey),
                  let provider = LLMProvider(rawValue: raw)
            else { return .doubao }
            return provider
        }
        set {
            let previous = selectedLLMProvider
            credentialDefaults.set(newValue.rawValue, forKey: selectedLLMProviderKey)
            guard previous != newValue else { return }
            NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
        }
    }

    // MARK: - LLM Credentials (provider-aware)

    private static func llmStorageKey(for provider: LLMProvider) -> String {
        "tf_llm_\(provider.rawValue)"
    }

    struct BundledLocalImportResult {
        var asrImported: Bool
        var llmImported: Bool
        var scalarAccountsImported: Set<String>
        var initializeASRSelection: Bool
        var initializeLLMSelection: Bool
    }

    private struct BundledGroupPlan {
        let storageKey: String
        let secure: [String: String]
        let needsSecureWrite: Bool
        let initializeSelection: Bool
    }

    /// Fills missing local keys from an authorized bundle without reading the old system vault.
    ///
    /// Args:
    ///   asrProvider: Provider carried by the bundled ASR configuration.
    ///   asrValues: Complete payload values; public fields initialize only a genuinely empty profile.
    ///   llmProvider: Provider carried by the bundled LLM configuration.
    ///   llmValues: Complete bundled LLM values.
    ///   scalarValues: Dedicated scalar credentials carried by the same payload.
    ///   initializeASR: Whether the caller permits first-install ASR initialization.
    ///   initializeLLM: Whether the caller permits first-install LLM initialization.
    /// Returns:
    ///   Actual local writes and selection initialization permitted after all writes committed.
    /// Throws:
    ///   Metadata or local-file errors; unreadable items are never treated as missing.
    static func importBundledLocalCredentials(
        asrProvider: ASRProvider, asrValues: [String: String],
        llmProvider: LLMProvider, llmValues: [String: String], scalarValues: [String: String],
        initializeASR: Bool, initializeLLM: Bool
    ) throws -> BundledLocalImportResult {
        lock.lock()
        do {
            let result = try privateCredentialVault.withExclusiveAccess {
                var dict = try _loadAllUnlocked()
                let asr = try planBundledGroup(
                    storageKey: asrStorageKey(for: asrProvider), fields: asrCredentialFields(for: asrProvider),
                    supplied: asrValues, mayInitialize: initializeASR, dict: &dict)
                let llm = try planBundledGroup(
                    storageKey: llmStorageKey(for: llmProvider),
                    fields: LLMProviderRegistry.configType(for: llmProvider)?.credentialFields ?? [],
                    supplied: llmValues, mayInitialize: initializeLLM, dict: &dict)
                var missingScalars: [String: String] = [:]
                for (account, value) in scalarValues where !scalarIsCleared(account, in: dict) {
                    if try loadSecureDataCheckingKeychain(service: keychainScalarService, account: account) == nil {
                        missingScalars[account] = value
                    }
                }
                // Finish every preservation read before the first replacement write.
                if asr.needsSecureWrite { try saveSecureValues(asr.secure, account: asr.storageKey) }
                if llm.needsSecureWrite { try saveSecureValues(llm.secure, account: llm.storageKey) }
                for (account, value) in missingScalars {
                    try saveSecureString(value, service: keychainScalarService, account: account)
                }
                try saveAll(dict)
                cachedCredentials = dict
                clearAuthorizedCredentialCache()
                return BundledLocalImportResult(
                    asrImported: asr.needsSecureWrite, llmImported: llm.needsSecureWrite,
                    scalarAccountsImported: Set(missingScalars.keys),
                    initializeASRSelection: asr.initializeSelection, initializeLLMSelection: llm.initializeSelection)
            }
            lock.unlock()
            NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
            return result
        } catch {
            clearAuthorizedCredentialCache()
            lock.unlock()
            throw error
        }
    }

    /// Plans one bundle merge under the storage lock while retaining actual local secrets and clears.
    ///
    /// Args:
    ///   storageKey: Destination provider group.
    ///   fields: Schema including hidden historical secrets.
    ///   supplied: Validated bundled configuration.
    ///   mayInitialize: Whether an empty, never-imported profile may receive public defaults.
    ///   dict: Verified metadata transaction, updated without storing new secret values.
    /// Returns:
    ///   A secure-file replacement plan and whether first-install selection is appropriate.
    /// Throws:
    ///   Local group read or decoding errors.
    private static func planBundledGroup(
        storageKey: String, fields: [CredentialField], supplied: [String: String],
        mayInitialize: Bool, dict: inout [String: Any]
    ) throws -> BundledGroupPlan {
        let stored = stringDictionary(dict[storageKey])
        let splitStored = splitCredentials(stored, using: fields)
        let splitSupplied = splitCredentials(supplied, using: fields)
        let cleared = clearedSecureFields(for: storageKey, in: dict)
        let currentData = try loadSecureDataCheckingKeychain(service: keychainGroupedService, account: storageKey)
        let data = try currentData ?? loadSecureDataCheckingKeychain(service: legacyKeychainGroupedService, account: storageKey)
        let existing: [String: String]
        if let data {
            guard let values = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw KeychainReadError.invalidData
            }
            existing = values
        } else { existing = [:] }
        var merged = splitStored.secure.merging(existing) { _, actual in actual }
            .filter { !cleared.contains($0.key) }
        for (key, value) in splitSupplied.secure where merged[key] == nil && !cleared.contains(key) {
            merged[key] = value
        }
        let oldPresence = (dict[legacyPresenceIndexKey] as? [String: [String]])?[storageKey] ?? []
        // Matching partial writes can be completed after a previous import failed before metadata committed.
        let existingMatchesPayload = existing.allSatisfy { splitSupplied.secure[$0.key] == $0.value }
        let initialize = mayInitialize && stored.isEmpty && cleared.isEmpty && oldPresence.isEmpty
            && existingMatchesPayload
        let publicValues = initialize ? splitSupplied.plaintext : splitStored.plaintext
        if publicValues.isEmpty { dict.removeValue(forKey: storageKey) }
        else { dict[storageKey] = publicValues }
        setPresenceIndex(for: storageKey, secure: merged, in: &dict)
        return BundledGroupPlan(storageKey: storageKey, secure: merged,
                                needsSecureWrite: !merged.isEmpty && (currentData == nil || existing != merged),
                                initializeSelection: initialize)
    }

    static func saveLLMCredentials(for provider: LLMProvider, values: [String: String]) throws {
        lock.lock()
        authorizedCacheLock.lock()
        authorizedLLMCredentials.removeValue(forKey: provider)
        authorizedCacheLock.unlock()
        do {
            try privateCredentialVault.withExclusiveAccess {
                var dict = try _loadAllUnlocked()
                let storageKey = llmStorageKey(for: provider)
                let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
                let split = splitCredentials(values, using: fields)
                let previousNames = Set((dict[presenceIndexKey] as? [String: [String]])?[storageKey] ?? [])
                    .union((dict[legacyPresenceIndexKey] as? [String: [String]])?[storageKey] ?? [])
                setPresenceIndex(for: storageKey, secure: split.secure, in: &dict)
                setClearedSecureFields(clearedSecureFields(for: storageKey, in: dict)
                    .union(previousNames.subtracting(split.secure.keys)).subtracting(split.secure.keys),
                                       for: storageKey, in: &dict)
                if split.plaintext.isEmpty {
                    dict.removeValue(forKey: storageKey)
                } else {
                    dict[storageKey] = split.plaintext
                }
                let items = fields.contains(where: \.isSecure)
                    ? mutationItems(service: keychainGroupedService, account: storageKey, includesLegacy: split.secure.isEmpty) : []
                try withCredentialRollback(items: items) {
                    if fields.contains(where: \.isSecure) {
                        if split.secure.isEmpty {
                            try deleteSecureValueCheckingKeychain(service: keychainGroupedService, account: storageKey)
                        } else {
                            try saveSecureValues(split.secure, account: storageKey)
                        }
                    }
                    try saveAll(dict)
                }
                cachedCredentials = dict
                cacheAuthorizedLLMCredentials(compatibleLLMCredentials(for: provider, stored: values), for: provider)
            }
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    /// Persists an LLM settings draft while treating unedited secret fields as opaque.
    ///
    /// Args:
    ///   provider: LLM provider whose settings should be saved.
    ///   values: Full public draft and any secret values currently present in the editor.
    ///   editedSecureFields: Secret fields explicitly edited, including deliberate clearing.
    ///
    /// Throws:
    ///   Storage errors, including denied reads needed to preserve unedited secret fields.
    static func saveLLMCredentialEdits(
        for provider: LLMProvider, values: [String: String], editedSecureFields: Set<String>
    ) throws {
        lock.lock()
        do {
            try privateCredentialVault.withExclusiveAccess {
                let updated = try saveCredentialEdits(
                    storageKey: llmStorageKey(for: provider),
                    fields: LLMProviderRegistry.configType(for: provider)?.credentialFields ?? [],
                    values: values, editedSecureFields: editedSecureFields,
                    authorizedValues: cachedLLMCredentials(for: provider)
                )
                if let updated {
                    cacheAuthorizedLLMCredentials(compatibleLLMCredentials(for: provider, stored: updated), for: provider)
                }
            }
            lock.unlock()
        } catch {
            if !editedSecureFields.isEmpty {
                authorizedCacheLock.lock()
                authorizedLLMCredentials.removeValue(forKey: provider)
                authorizedCacheLock.unlock()
            }
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    static func loadLLMCredentials(for provider: LLMProvider) -> [String: String]? {
        do {
            return try loadLLMCredentialsForUse(for: provider)
        } catch {
            NSLog(
                "[KeychainService] Failed to load LLM credentials provider=%@: %@",
                provider.rawValue,
                String(describing: error)
            )
            return nil
        }
    }

    /// Loads credentials for foreground LLM work while reusing a successful process authorization.
    ///
    /// Args:
    ///   provider: LLM provider whose secret is needed by the requested action.
    ///
    /// Returns:
    ///   Actual authorized credentials, or nil when the group is empty.
    ///
    /// Throws:
    ///   Credential storage errors when a cache miss requires a secure read.
    static func loadLLMCredentialsForUse(for provider: LLMProvider) throws -> [String: String]? {
        if let cached = cachedLLMCredentials(for: provider) { return cached }
        return try loadLLMCredentialsCheckingKeychain(for: provider)
    }

    /// Loads LLM credentials while preserving keychain read failures.
    ///
    /// Args:
    ///   provider: LLM provider whose credential group should be loaded.
    ///
    /// Returns:
    ///   Merged plaintext and secure credentials, or `nil` when no credentials exist.
    ///
    /// Throws:
    ///   `KeychainReadError` when the secure credential item cannot be read.
    static func loadLLMCredentialsCheckingKeychain(
        for provider: LLMProvider
    ) throws -> [String: String]? {
        lock.lock()
        var succeeded = false
        defer {
            if !succeeded {
                authorizedCacheLock.lock()
                authorizedLLMCredentials.removeValue(forKey: provider)
                authorizedCacheLock.unlock()
            }
            lock.unlock()
        }
        return try privateCredentialVault.withExclusiveAccess {
            let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
            if fields.contains(where: \.isSecure), !privateCredentialVault.isUnlocked {
                throw KeychainReadError.locked(errSecInteractionNotAllowed)
            }
            let dict = try _loadAllUnlocked()
            let storageKey = llmStorageKey(for: provider)
            let clearedFields = clearedSecureFields(for: storageKey, in: dict)
            let plaintext = stringDictionary(dict[storageKey]).filter { !clearedFields.contains($0.key) }
            let secure = fields.contains(where: \.isSecure)
                ? try loadSecureValuesCheckingKeychain(account: storageKey, excluding: clearedFields)
                : [:]
            let merged = plaintext.merging(secure) { _, secure in secure }.filter { !clearedFields.contains($0.key) }
            let legacy = provider == .doubao && LLMProviderRegistry.configType(for: provider)?.init(credentials: merged) == nil
                ? try legacyCredentialsCheckingKeychain(in: dict, isASR: false, excluding: clearedFields) : LegacyCredentialRead()
            let compatible = compatibleLLMCredentials(for: provider, stored: merged, legacy: legacy.values)
            if fields.contains(where: \.isSecure) {
                try finishCredentialLoad(storageKey: storageKey, fields: fields, resolved: compatible,
                                         plaintext: plaintext, legacySources: legacy.sources)
            }
            cacheAuthorizedLLMCredentials(compatible, for: provider)
            succeeded = true
            return compatible.isEmpty ? nil : compatible
        }
    }

    static func loadLLMProviderConfig(for provider: LLMProvider) -> (any LLMProviderConfig)? {
        do { return try loadLLMProviderConfigForUse(for: provider) }
        catch {
            NSLog("[KeychainService] LLM configuration unavailable provider=%@", provider.rawValue)
            return nil
        }
    }

    /// Reads foreground model configuration without hiding locked-vault or storage failures.
    ///
    /// Args:
    ///   provider: Provider captured by the requesting operation.
    /// Returns:
    ///   Authorized configuration, or nil for genuinely missing or incomplete credentials.
    /// Throws:
    ///   The original credential read failure, for centralized authorization recovery.
    static func loadLLMProviderConfigForUse(for provider: LLMProvider) throws -> (any LLMProviderConfig)? {
        guard let configType = LLMProviderRegistry.configType(for: provider) else { return nil }
        if let values = try loadLLMCredentialsForUse(for: provider) {
            return configType.init(credentials: values)
        }
        if provider == .codexCLI {
            return configType.init(credentials: ["model": "gpt-5.6-luna"])
        }
        return nil
    }

    /// Load config for the currently selected LLM provider.
    static func loadSelectedLLMConfig() -> (any LLMProviderConfig)? {
        loadLLMProviderConfig(for: selectedLLMProvider)
    }

    // MARK: - LLM Config convenience (backward compat)

    static func saveLLMCredentials(apiKey: String, model: String, baseURL: String = "") throws {
        try saveLLMCredentials(for: .doubao, values: [
            "apiKey": apiKey, "model": model, "baseURL": baseURL,
        ])
    }

    /// Load LLMConfig for the currently selected provider.
    static func loadLLMConfig() -> LLMConfig? {
        guard let config = loadSelectedLLMConfig() else { return nil }
        return config.toLLMConfig()
    }

    // MARK: - ASR Usage Tracking (local)

    private static let asrUsageKey = "tf_asrUsageSeconds"

    /// Total ASR usage in seconds (local estimate).
    static var asrUsageSeconds: Double {
        get { credentialDefaults.double(forKey: asrUsageKey) }
        set { credentialDefaults.set(newValue, forKey: asrUsageKey) }
    }

    /// Add seconds from a completed ASR session.
    static func addASRUsage(seconds: Double) {
        asrUsageSeconds += seconds
    }

    // MARK: - Non-interactive configuration summaries

    /// Returns ASR configuration metadata without reading or migrating a secure item.
    ///
    /// Args:
    ///   provider: Provider to describe for menus and settings lists.
    ///
    /// Returns:
    ///   Public values and saved secret field names; absent old metadata remains unknown.
    static func asrCredentialPresence(for provider: ASRProvider) -> CredentialPresenceSnapshot {
        let dict = loadAll()
        let key = asrStorageKey(for: provider)
        let clearedFields = clearedSecureFields(for: key, in: dict)
        let stored = stringDictionary(dict[key]).filter { !clearedFields.contains($0.key) }
        let legacy = provider == .volcano
            ? legacyPlaintextCredentials(in: dict, isASR: true).filter { !clearedFields.contains($0.key) } : [:]
        var values = compatibleASRCredentials(for: provider, stored: stored, legacy: legacy)
        if provider == .volcano, stored["authMode"] == nil, legacy["authMode"] == nil {
            values.removeValue(forKey: "authMode")
        }
        return credentialPresence(storageKey: key, values: values, fields: asrCredentialFields(for: provider),
                                  dict: dict, hasStoredValues: !stored.isEmpty || !legacy.isEmpty,
                                  omitsAuthModeDefault: provider == .volcano)
    }

    /// Returns LLM configuration metadata without loading API keys.
    ///
    /// Args:
    ///   provider: Provider whose saved configuration should be described.
    ///
    /// Returns:
    ///   A snapshot containing no secret values and no authorization side effects.
    static func llmCredentialPresence(for provider: LLMProvider) -> CredentialPresenceSnapshot {
        let dict = loadAll()
        let key = llmStorageKey(for: provider)
        let clearedFields = clearedSecureFields(for: key, in: dict)
        let stored = stringDictionary(dict[key]).filter { !clearedFields.contains($0.key) }
        let legacy = provider == .doubao
            ? legacyPlaintextCredentials(in: dict, isASR: false).filter { !clearedFields.contains($0.key) } : [:]
        let values = compatibleLLMCredentials(for: provider, stored: stored, legacy: legacy)
        return credentialPresence(storageKey: key, values: values,
                                  fields: LLMProviderRegistry.configType(for: provider)?.credentialFields ?? [],
                                  dict: dict, hasStoredValues: !stored.isEmpty || !legacy.isEmpty)
    }

    /// Returns only credentials already authorized during this application process.
    ///
    /// Args:
    ///   provider: Provider needed by a background task.
    ///
    /// Returns:
    ///   An in-memory authorized configuration, or nil; never opens the keychain.
    static func cachedASRCredentials(for provider: ASRProvider) -> [String: String]? {
        if asrCredentialFields(for: provider).contains(where: \.isSecure), !privateCredentialVault.isUnlocked {
            clearAuthorizedCredentialCache()
            return nil
        }
        authorizedCacheLock.lock()
        defer { authorizedCacheLock.unlock() }
        return authorizedASRCredentials[provider]
    }

    /// Returns only LLM credential values already authorized during this process.
    ///
    /// Args:
    ///   provider: Provider requested by foreground or background work.
    ///
    /// Returns:
    ///   Cached actual values, or nil; this method never opens a secure item.
    static func cachedLLMCredentials(for provider: LLMProvider) -> [String: String]? {
        if LLMProviderRegistry.configType(for: provider)?.credentialFields.contains(where: \.isSecure) == true,
           !privateCredentialVault.isUnlocked {
            clearAuthorizedCredentialCache()
            return nil
        }
        authorizedCacheLock.lock()
        defer { authorizedCacheLock.unlock() }
        return authorizedLLMCredentials[provider]
    }

    /// Resolves background LLM work only from an explicitly authorized in-memory value.
    ///
    /// Args:
    ///   provider: Provider used by optional background correction learning.
    ///
    /// Returns:
    ///   A cached configuration, or nil so the caller can use its local fallback.
    static func cachedLLMProviderConfig(for provider: LLMProvider) -> (any LLMProviderConfig)? {
        guard let type = LLMProviderRegistry.configType(for: provider) else { return nil }
        if !type.credentialFields.contains(where: \.isSecure) {
            return loadLLMProviderConfig(for: provider)
        }
        return cachedLLMCredentials(for: provider).flatMap { type.init(credentials: $0) }
    }

    /// Includes historical IAM secrets in the same secure group as current ASR fields.
    private static func asrCredentialFields(for provider: ASRProvider) -> [CredentialField] {
        var fields = ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
        if provider == .volcano {
            fields.append(CredentialField(key: "iamSecretAccessKey", label: "IAM Secret", placeholder: "",
                                          isSecure: true, isOptional: true, defaultValue: ""))
        }
        return fields
    }

    /// Builds a display snapshot, stripping even historical plaintext secret values.
    private static func credentialPresence(
        storageKey: String, values: [String: String], fields: [CredentialField],
        dict: [String: Any], hasStoredValues: Bool, omitsAuthModeDefault: Bool = false
    ) -> CredentialPresenceSnapshot {
        let split = splitCredentials(values, using: fields)
        var publicValues = split.plaintext
        for field in fields where !field.isSecure && !field.defaultValue.isEmpty {
            if omitsAuthModeDefault && field.key == "authMode" { continue }
            if publicValues[field.key]?.isEmpty != false { publicValues[field.key] = field.defaultValue }
        }
        let index = dict[presenceIndexKey] as? [String: [String]] ?? [:]
        var savedNames = index[storageKey].map(Set.init)
        if let currentExists = try? privateCredentialPresence(service: keychainGroupedService, account: storageKey),
           let legacyExists = try? privateCredentialPresence(service: legacyKeychainGroupedService, account: storageKey),
           !currentExists, !legacyExists {
            savedNames = []
        }
        return CredentialPresenceSnapshot(
            values: publicValues, secureFieldNames: savedNames,
            hasStoredConfiguration: hasStoredValues || !(savedNames?.isEmpty ?? true),
            knownPlaintextSecretFields: Set(split.secure.keys)
        )
    }

    /// Updates non-secret field-name metadata inside an already locked file transaction.
    private static func setPresenceIndex(for key: String, secure: [String: String], in dict: inout [String: Any]) {
        var index = dict[presenceIndexKey] as? [String: [String]] ?? [:]
        index[key] = secure.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys.sorted()
        dict[presenceIndexKey] = index
    }

    /// Saves public fields independently; caller holds `lock` and the vault's cross-process lock.
    ///
    /// Args:
    ///   storageKey: Provider group being edited.
    ///   fields: Complete field schema, including hidden historical secure fields.
    ///   values: Complete public draft; unedited secret values in this dictionary are ignored.
    ///   editedSecureFields: Names of deliberately replaced or cleared secure fields.
    ///   authorizedValues: Process-local values used only to refresh a public-only edit's read cache.
    ///
    /// Returns:
    ///   Updated actual values when authorization already existed or a secure edit succeeded;
    ///   nil for a public-only edit of an unauthorized group.
    ///
    /// Throws:
    ///   Secure read/write or file persistence errors without treating authorization failure as absence.
    private static func saveCredentialEdits(
        storageKey: String, fields: [CredentialField], values: [String: String],
        editedSecureFields: Set<String>, authorizedValues: [String: String]?
    ) throws -> [String: String]? {
        var dict = try _loadAllUnlocked()
        let schemaSecureKeys = Set(fields.filter(\.isSecure).map(\.key))
        let index = dict[presenceIndexKey] as? [String: [String]] ?? [:]
        let savedSecureNames = index[storageKey].map(Set.init)
        let secureKeys = schemaSecureKeys.union(savedSecureNames ?? [])
        let edited = editedSecureFields.intersection(schemaSecureKeys)
        let publicValues = values.filter { !secureKeys.contains($0.key) && !$0.value.isEmpty }
        let originalPlaintext = stringDictionary(dict[storageKey])
        let plaintextSecrets = originalPlaintext.filter { secureKeys.contains($0.key) }

        if edited.isEmpty {
            // A settings edit must not silently become a migration or a credential deletion.
            let preserved = publicValues.merging(plaintextSecrets) { _, existing in existing }
            if preserved.isEmpty { dict.removeValue(forKey: storageKey) }
            else { dict[storageKey] = preserved }
            try saveAll(dict)
            cachedCredentials = dict
            return authorizedValues.map { authorized in
                publicValues.merging(authorized.filter { secureKeys.contains($0.key) }) { _, secret in secret }
            }
        }

        var secure: [String: String]
        if let savedSecureNames, schemaSecureKeys.isSubset(of: edited), savedSecureNames.isSubset(of: edited) {
            // All known secure-item fields are being replaced; no old secret is needed.
            secure = [:]
        } else {
            // Another process may have changed an unedited field after this process cached it.
            // Preserve from the current vault document while the enclosing file lock is held.
            secure = try loadSecureValuesForPreservation(
                account: storageKey, excluding: clearedSecureFields(for: storageKey, in: dict))
        }
        secure = plaintextSecrets.merging(secure) { _, actual in actual }
        var cleared = clearedSecureFields(for: storageKey, in: dict)
        secure = secure.filter { !cleared.contains($0.key) }
        for key in edited {
            if let value = values[key], nonempty(value) != nil {
                secure[key] = value
                cleared.remove(key)
            } else {
                secure.removeValue(forKey: key)
                cleared.insert(key)
            }
        }
        setPresenceIndex(for: storageKey, secure: secure, in: &dict)
        setClearedSecureFields(cleared, for: storageKey, in: &dict)
        if publicValues.isEmpty { dict.removeValue(forKey: storageKey) }
        else { dict[storageKey] = publicValues }
        try withCredentialRollback(items: mutationItems(
            service: keychainGroupedService, account: storageKey, includesLegacy: secure.isEmpty
        )) {
            if secure.isEmpty {
                try deleteSecureValueCheckingKeychain(service: keychainGroupedService, account: storageKey)
            } else {
                try saveSecureValues(secure, account: storageKey)
            }
            try saveAll(dict)
        }
        cachedCredentials = dict
        return publicValues.merging(secure) { _, secret in secret }
    }

    /// Returns field names the user explicitly cleared, without reading any secret values.
    ///
    /// Args:
    ///   storageKey: Credential group whose clearing decisions should be loaded.
    ///   dict: Already loaded public credential metadata.
    ///
    /// Returns:
    ///   Cleared secure field names, which must be excluded from legacy fallback.
    private static func clearedSecureFields(for storageKey: String, in dict: [String: Any]) -> Set<String> {
        let index = dict[clearedSecureFieldsKey] as? [String: [String]] ?? [:]
        return Set(index[storageKey] ?? [])
    }

    /// Records explicit clearing decisions so an old fallback cannot restore a removed secret.
    ///
    /// Args:
    ///   names: Cleared field names; secret values are never stored here.
    ///   storageKey: Provider group the decisions belong to.
    ///   dict: Public metadata transaction to update.
    private static func setClearedSecureFields(
        _ names: Set<String>, for storageKey: String, in dict: inout [String: Any]
    ) {
        var index = dict[clearedSecureFieldsKey] as? [String: [String]] ?? [:]
        if names.isEmpty { index.removeValue(forKey: storageKey) }
        else { index[storageKey] = names.sorted() }
        if index.isEmpty { dict.removeValue(forKey: clearedSecureFieldsKey) }
        else { dict[clearedSecureFieldsKey] = index }
    }

    /// Checks whether a scalar account was deliberately removed by the user.
    ///
    /// Args:
    ///   key: Scalar account name.
    ///   dict: Verified credential metadata.
    /// Returns:
    ///   Whether automatic restoration must leave this account empty.
    private static func scalarIsCleared(_ key: String, in dict: [String: Any]) -> Bool {
        (dict[clearedScalarAccountsKey] as? [String] ?? []).contains(key)
    }

    /// Persists a scalar clearing decision without storing its value in metadata.
    ///
    /// Args:
    ///   key: Scalar account name.
    ///   cleared: Whether the account must stay empty until an explicit save.
    ///   dict: Verified metadata transaction to update.
    private static func setScalarCleared(_ key: String, cleared: Bool, in dict: inout [String: Any]) {
        var names = Set(dict[clearedScalarAccountsKey] as? [String] ?? [])
        if cleared { names.insert(key) } else { names.remove(key) }
        if names.isEmpty { dict.removeValue(forKey: clearedScalarAccountsKey) }
        else { dict[clearedScalarAccountsKey] = names.sorted() }
    }

    /// Caches a configuration only after an explicit successful credential read or save.
    private static func cacheAuthorizedASRCredentials(_ values: [String: String], for provider: ASRProvider) {
        authorizedCacheLock.lock()
        let changed = authorizedASRCredentials[provider] != values
        authorizedASRCredentials[provider] = values.isEmpty ? nil : values
        authorizedCacheLock.unlock()
        guard changed else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .asrCredentialsDidLoad, object: provider)
        }
    }

    /// Clears ephemeral authorization state when changing an isolated test namespace.
    private static func clearAuthorizedCredentialCache() {
        authorizedCacheLock.lock()
        authorizedASRCredentials.removeAll()
        authorizedLLMCredentials.removeAll()
        authorizedCacheLock.unlock()
    }

    /// Records successful user-initiated LLM credential access for optional background work.
    private static func cacheAuthorizedLLMCredentials(_ values: [String: String], for provider: LLMProvider) {
        authorizedCacheLock.lock()
        authorizedLLMCredentials[provider] = values.isEmpty ? nil : values
        authorizedCacheLock.unlock()
    }

    /// Commits only the requested credential group; caller holds the storage lock.
    ///
    /// Args:
    ///   storageKey: Group that was successfully read.
    ///   fields: Field schema, including historical secrets.
    ///   resolved: Actual credentials, never used by display code.
    ///   plaintext: Original group used to detect a pending plaintext migration.
    ///   legacySources: Exact sources successfully read for this group.
    ///
    /// Throws:
    ///   Storage errors during migration; sources remain intact until all writes commit.
    private static func finishCredentialLoad(
        storageKey: String, fields: [CredentialField], resolved: [String: String],
        plaintext: [String: String], legacySources: [String: LegacyCredentialSource]
    ) throws {
        let split = splitCredentials(resolved, using: fields)
        let needsMigration = !splitCredentials(plaintext, using: fields).secure.isEmpty || !legacySources.isEmpty
        do {
            var dict = try _loadAllUnlocked()
            let names = split.secure.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys.sorted()
            let currentIndex = dict[presenceIndexKey] as? [String: [String]] ?? [:]
            if !needsMigration && currentIndex[storageKey] == names {
                return
            }
            if needsMigration {
                if !split.secure.isEmpty { try saveSecureValues(split.secure, account: storageKey) }
                if split.plaintext.isEmpty { dict.removeValue(forKey: storageKey) }
                else { dict[storageKey] = split.plaintext }
                for (key, source) in legacySources where source == .file { dict.removeValue(forKey: key) }
            }
            setPresenceIndex(for: storageKey, secure: split.secure, in: &dict)
            try saveAll(dict)
            cachedCredentials = dict
        } catch {
            if needsMigration { throw error }
            NSLog("[KeychainService] Could not persist non-secret credential status account=%@", storageKey)
            return
        }
        if needsMigration {
            for (key, source) in legacySources {
                switch source {
                case .file: break
                case .defaults: credentialDefaults.removeObject(forKey: key)
                case .currentKeychain:
                    try? deleteSecureItem(service: keychainScalarService, account: key)
                case .legacyKeychain:
                    try? deleteSecureItem(service: legacyKeychainScalarService, account: key)
                }
            }
        }
    }

    /// Resolves flat legacy fields for one requested service, retaining authorization errors.
    private static func legacyCredentialsCheckingKeychain(
        in dict: [String: Any], isASR: Bool, excluding clearedFields: Set<String> = []
    ) throws -> LegacyCredentialRead {
        var result = LegacyCredentialRead()
        for (source, target) in legacyCredentialMapping(isASR: isASR)
        where !clearedFields.contains(target) && !scalarIsCleared(source, in: dict) {
            if target == "model", result.values[target] != nil { continue }
            let value: String?
            let origin: LegacyCredentialSource
            if let plain = nonempty(dict[source] as? String) {
                value = plain
                origin = .file
            } else if let plain = nonempty(credentialDefaults.string(forKey: source)) {
                value = plain
                origin = .defaults
            } else {
                let currentData = try loadSecureDataCheckingKeychain(service: keychainScalarService, account: source)
                let data = try currentData ?? loadSecureDataCheckingKeychain(service: legacyKeychainScalarService, account: source)
                origin = currentData == nil ? .legacyKeychain : .currentKeychain
                if let data {
                    guard let decoded = String(data: data, encoding: .utf8) else { throw KeychainReadError.invalidData }
                    value = nonempty(decoded)
                } else { value = nil }
            }
            if let value { result.values[target] = value; result.sources[source] = origin }
        }
        return result
    }

    /// Inspects legacy file/default fields without probing any old keychain service.
    private static func legacyPlaintextCredentials(in dict: [String: Any], isASR: Bool) -> [String: String] {
        var values: [String: String] = [:]
        for (source, target) in legacyCredentialMapping(isASR: isASR)
        where values[target] == nil && !scalarIsCleared(source, in: dict) {
            values[target] = nonempty(dict[source] as? String) ?? nonempty(credentialDefaults.string(forKey: source))
        }
        return values
    }

    /// Maps only the two historical flat formats still supported by the application.
    private static func legacyCredentialMapping(isASR: Bool) -> [(String, String)] {
        isASR ? [("tf_appKey", "appKey"), ("tf_accessKey", "accessKey"), ("tf_resourceId", "resourceId")]
            : [("tf_llmApiKey", "apiKey"), ("tf_llmModel", "model"), ("tf_llmEndpointId", "model"), ("tf_llmBaseURL", "baseURL")]
    }

    /// Normalizes a stored value without evaluating another credential source eagerly.
    private static func nonempty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Migrates only the obsolete selected StepFun identity immediately before its use.
    private static func migrateSelectedStepFunBatchIfNeeded() {
        lock.lock()
        defer {
            if credentialDefaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue {
                selectedStepFunMigrationDeferred = true
            }
            lock.unlock()
        }
        do {
            try privateCredentialVault.withExclusiveAccess {
                guard !selectedStepFunMigrationDeferred else { return }
                guard var dict = try? _loadAllUnlocked() else {
                    NSLog("[KeychainService] Selected StepFun migration deferred; local metadata is unreadable")
                    return
                }
                guard let finish = migrateStepFunBatchProvider(in: &dict) else { return }
                do {
                    try saveAll(dict)
                    cachedCredentials = dict
                    finish()
                } catch {
                    NSLog("[KeychainService] Selected StepFun migration deferred: %@", error.localizedDescription)
                }
            }
        } catch {
            NSLog("[KeychainService] Selected StepFun migration deferred; metadata transaction is unavailable")
        }
    }

    // MARK: - Explicit legacy migration (never called by display or app startup)

    /// Migrate legacy flat keys to provider-grouped format,
    /// move Application Support directory, and migrate UserDefaults from old bundle ID.
    static func migrateIfNeeded() {
        migrateSettingsIfNeeded()
        migrateStoredCredentials()
    }

    /// Migrates non-Keychain state needed before `AppState` is constructed.
    ///
    /// This method intentionally excludes credential reads so startup can restore
    /// legacy modes and selections before creating UI state without prompting for
    /// Keychain access earlier than the normal launch lifecycle.
    static func migrateSettingsIfNeeded() {
        migrateAppSupportDirectory()
        migrateUserDefaults()
        migratePlaintextCredentialSettings()
    }

    /// Repairs historical provider identities and URLs without accessing secure storage.
    private static func migratePlaintextCredentialSettings() {
        lock.lock()
        defer { lock.unlock() }
        do {
            try privateCredentialVault.withExclusiveAccess {
                guard var dict = try? _loadAllUnlocked() else {
                    NSLog("[KeychainService] Settings migration deferred; local credential metadata is unreadable")
                    return
                }
                var changed = false
                var selectedBailian = false
                if let values = dict[asrStorageKey(for: .aliyun)] as? [String: String],
                   nonempty(values["apiKey"]) != nil, dict[asrStorageKey(for: .bailian)] == nil {
                    dict[asrStorageKey(for: .bailian)] = values
                    dict.removeValue(forKey: asrStorageKey(for: .aliyun))
                    selectedBailian = selectedASRProvider == .aliyun
                    changed = true
                }
                let key = llmStorageKey(for: .minimaxCN)
                if var values = dict[key] as? [String: String],
                   let url = values["baseURL"], url.contains("api.minimax.chat") {
                    values["baseURL"] = url.replacingOccurrences(of: "api.minimax.chat", with: "api.minimaxi.com")
                    dict[key] = values
                    changed = true
                }
                guard changed else { return }
                do {
                    try saveAll(dict)
                    cachedCredentials = dict
                    clearAuthorizedCredentialCache()
                    if selectedBailian { credentialDefaults.set(ASRProvider.bailian.rawValue, forKey: selectedProviderKey) }
                } catch {
                    NSLog("[KeychainService] Plaintext settings migration deferred: %@", error.localizedDescription)
                }
            }
        } catch {
            NSLog("[KeychainService] Settings migration deferred; metadata transaction is unavailable")
        }
    }

    static func migrateStoredCredentials() {
        lock.lock()
        selectedStepFunMigrationDeferred = false
        defer {
            if credentialDefaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue {
                selectedStepFunMigrationDeferred = true
            }
            lock.unlock()
        }
        do {
            try privateCredentialVault.withExclusiveAccess {
                guard let dict = try? _loadAllUnlocked() else {
                    NSLog("[KeychainService] Credential migration deferred; local metadata is unreadable")
                    return
                }

                var migrated = false
                var mutableDict = dict
                var legacyExternalKeysToClean = Set<String>()

                // Migrate ASR: tf_appKey/tf_accessKey/tf_resourceId → tf_asr_volcano
                let legacyASRKeys = ["tf_appKey", "tf_accessKey", "tf_resourceId"]
                let legacyASR = legacyVolcanoASRCredentials(in: dict)
                if !legacyASR.isEmpty {
                    let storageKey = asrStorageKey(for: .volcano)
                    let current = stringDictionary(mutableDict[storageKey])
                    let repaired = compatibleASRCredentials(for: .volcano, stored: current, legacy: legacyASR)
                    if repaired != current {
                        mutableDict[storageKey] = repaired
                        migrated = true
                        NSLog("[KeychainService] Migrated legacy ASR credentials to tf_asr_volcano")
                    }
                    migrated = removeLegacyFileKeys(legacyASRKeys, from: &mutableDict) || migrated
                    legacyExternalKeysToClean.formUnion(legacyASRKeys)
                }

                // Migrate mistakenly stored Bailian ASR credentials from tf_asr_aliyun → tf_asr_bailian
                if let aliyunValues = dict[asrStorageKey(for: .aliyun)] as? [String: String],
                   let apiKey = aliyunValues["apiKey"], !apiKey.isEmpty,
                   dict[asrStorageKey(for: .bailian)] == nil {
                    mutableDict[asrStorageKey(for: .bailian)] = aliyunValues
                    mutableDict.removeValue(forKey: asrStorageKey(for: .aliyun))
                    if selectedASRProvider == .aliyun {
                        selectedASRProvider = .bailian
                    }
                    migrated = true
                    NSLog("[KeychainService] Migrated Bailian ASR credentials from tf_asr_aliyun → tf_asr_bailian")
                }

                let finishStepFunMigration = migrateStepFunBatchProvider(in: &mutableDict)
                migrated = finishStepFunMigration != nil || migrated

                // Migrate LLM: tf_llmApiKey/tf_llmModel/tf_llmEndpointId/tf_llmBaseURL → tf_llm_doubao
                let legacyLLMKeys = ["tf_llmApiKey", "tf_llmModel", "tf_llmEndpointId", "tf_llmBaseURL"]
                let legacyLLM = legacyDoubaoLLMCredentials(in: dict)
                if !legacyLLM.isEmpty {
                    let storageKey = llmStorageKey(for: .doubao)
                    let current = stringDictionary(mutableDict[storageKey])
                    let repaired = compatibleLLMCredentials(for: .doubao, stored: current, legacy: legacyLLM)
                    if repaired != current {
                        mutableDict[storageKey] = repaired
                        migrated = true
                        NSLog("[KeychainService] Migrated flat LLM keys to tf_llm_doubao")
                    }
                    migrated = removeLegacyFileKeys(legacyLLMKeys, from: &mutableDict) || migrated
                    legacyExternalKeysToClean.formUnion(legacyLLMKeys)
                }

                // Migrate MiniMax CN: api.minimax.chat → api.minimaxi.com (old domain was incorrect)
                let minimaxCNKey = llmStorageKey(for: .minimaxCN)
                if var minimaxCreds = mutableDict[minimaxCNKey] as? [String: String],
                   let baseURL = minimaxCreds["baseURL"],
                   baseURL.contains("api.minimax.chat") {
                    minimaxCreds["baseURL"] = baseURL.replacingOccurrences(
                        of: "api.minimax.chat", with: "api.minimaxi.com"
                    )
                    mutableDict[minimaxCNKey] = minimaxCreds
                    migrated = true
                    NSLog("[KeychainService] Migrated MiniMax CN base URL: api.minimax.chat → api.minimaxi.com")
                }

                let defaultsRepaired = repairCredentialDefaults(in: &mutableDict)
                let secureFieldsMigrated = migrateSecureCredentialGroups(in: &mutableDict)

                if migrated || defaultsRepaired || secureFieldsMigrated {
                    do {
                        try saveAll(mutableDict)
                        cachedCredentials = mutableDict
                        clearAuthorizedCredentialCache()
                        cleanLegacyExternalCredentialSources(legacyExternalKeysToClean)
                        finishStepFunMigration?()
                    } catch {
                        NSLog("[KeychainService] Failed to persist credential migration: %@", error.localizedDescription)
                    }
                } else {
                    cleanLegacyExternalCredentialSources(legacyExternalKeysToClean)
                }
            }
        } catch {
            NSLog("[KeychainService] Credential migration deferred; metadata transaction is unavailable")
        }
    }

    /// StepFun used to be two providers (`stepfun` realtime, `stepfunBatch` batch). Fold the batch
    /// credentials into `stepfun` as its batch recognition mode. A Step Plan key moves to
    /// `stepPlanApiKey` so it never overwrites the standard realtime key.
    static let legacyStepFunBatchRawValue = "stepfunBatch"
    /// Backup for the standard key not chosen when realtime and batch used different keys.
    /// Nothing reads it automatically; it only prevents silently deleting a credential.
    static let stepFunUnusedStandardKeyAccount = "tf_asr_stepfun_unusedStandardKey"

    private static let stepFunBatchMigrationCompletedKey = "tf_stepFunBatchMigrationCompleted"

    /// Prepares a retryable migration while preserving the active recognition mode and keys.
    ///
    /// Args:
    ///   dict: Working copy of plaintext credentials, saved by the caller after secure writes.
    ///
    /// Returns:
    ///   A cleanup action to run after the file commit, or nil if no work can be committed.
    private static func migrateStepFunBatchProvider(in dict: inout [String: Any]) -> (() -> Void)? {
        let legacyStorageKey = "tf_asr_\(legacyStepFunBatchRawValue)"
        let defaults = credentialDefaults
        let selectedRawValue = defaults.string(forKey: selectedProviderKey)
        let wasSelected = selectedRawValue == legacyStepFunBatchRawValue
        let wasLastBYOK = defaults.string(forKey: "tf_lastBYOKProvider") == legacyStepFunBatchRawValue
        let legacyPlaintext = stringDictionary(dict[legacyStorageKey])
        let legacySecure: [String: String]
        do {
            legacySecure = try loadSecureValuesCheckingKeychain(account: legacyStorageKey)
        } catch {
            NSLog("[KeychainService] StepFun batch migration deferred; source credential read failed: %@", error.localizedDescription)
            return nil
        }

        // Notifications while the migration lock is held could re-enter KeychainService.
        let finishMigration = {
            if wasSelected { defaults.set(ASRProvider.stepfun.rawValue, forKey: selectedProviderKey) }
            if wasLastBYOK { defaults.set(ASRProvider.stepfun.rawValue, forKey: "tf_lastBYOKProvider") }
            _ = deleteSecureValue(service: keychainGroupedService, account: legacyStorageKey)
        }
        // A committed migration can still have a legacy item if deletion was denied. Retry only
        // cleanup: re-merging could overwrite a recognition-mode choice made since the commit.
        if dict[stepFunBatchMigrationCompletedKey] as? Bool == true {
            guard !legacyPlaintext.isEmpty || !legacySecure.isEmpty || wasSelected || wasLastBYOK else { return nil }
            dict.removeValue(forKey: legacyStorageKey)
            return finishMigration
        }
        guard !legacyPlaintext.isEmpty || !legacySecure.isEmpty || wasSelected || wasLastBYOK else { return nil }

        let storageKey = asrStorageKey(for: .stepfun)
        var plaintext = stringDictionary(dict[storageKey])
        var secure: [String: String]
        do {
            secure = try loadSecureValuesCheckingKeychain(account: storageKey)
        } catch {
            NSLog("[KeychainService] StepFun batch migration deferred; destination credential read failed: %@", error.localizedDescription)
            return nil
        }
        let existingAPIKey = secure["apiKey"] ?? plaintext["apiKey"] ?? ""
        let legacyAPIKey = (legacySecure["apiKey"] ?? legacyPlaintext["apiKey"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let accessMode = legacyPlaintext["accessMode"].flatMap(StepFunBatchAccessMode.init(rawValue:)) ?? .stepPlan
        for key in ["apiKey", "stepPlanApiKey"] {
            if (secure[key] ?? "").isEmpty, let plainKey = plaintext[key], !plainKey.isEmpty {
                secure[key] = plainKey
            }
            plaintext.removeValue(forKey: key)
        }
        var unusedStandardKey: String?
        if !legacyAPIKey.isEmpty {
            switch accessMode {
            case .stepPlan:
                if (secure["stepPlanApiKey"] ?? "").isEmpty { secure["stepPlanApiKey"] = legacyAPIKey }
            case .standard:
                if existingAPIKey.isEmpty {
                    secure["apiKey"] = legacyAPIKey
                } else if existingAPIKey != legacyAPIKey {
                    unusedStandardKey = wasSelected ? existingAPIKey : legacyAPIKey
                    if wasSelected { secure["apiKey"] = legacyAPIKey }
                }
            }
        }
        plaintext["accessMode"] = accessMode.rawValue
        let hasRealtimeSelection = selectedRawValue == ASRProvider.stepfun.rawValue
        let hasModePreference = plaintext[ASRRecognitionMode.credentialKey] != nil
        if wasSelected || (!hasRealtimeSelection && !hasModePreference && existingAPIKey.isEmpty) {
            plaintext[ASRRecognitionMode.credentialKey] = ASRRecognitionMode.batch.rawValue
        }

        do {
            authorizedCacheLock.lock()
            authorizedASRCredentials.removeValue(forKey: .stepfun)
            authorizedCacheLock.unlock()
            if let unusedStandardKey {
                try saveSecureValues(["apiKey": unusedStandardKey], account: stepFunUnusedStandardKeyAccount)
            }
            if !secure.isEmpty { try saveSecureValues(secure, account: storageKey) }
        } catch {
            NSLog("[KeychainService] StepFun batch migration deferred; local credential write failed: %@", error.localizedDescription)
            return nil
        }
        dict[storageKey] = plaintext
        dict.removeValue(forKey: legacyStorageKey)
        dict[stepFunBatchMigrationCompletedKey] = true
        return finishMigration
    }

    #if DEBUG
    /// Test seam: stores credentials under a storage key that no longer maps to an `ASRProvider`.
    static func seedLegacyASRCredentialsForTesting(
        storageKey: String,
        plaintext: [String: String],
        secure: [String: String]
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try privateCredentialVault.withExclusiveAccess {
            var dict = try _loadAllUnlocked()
            if plaintext.isEmpty {
                dict.removeValue(forKey: storageKey)
            } else {
                dict[storageKey] = plaintext
            }
            if secure.isEmpty {
                _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
            } else {
                try saveSecureValues(secure, account: storageKey)
            }
            try saveAll(dict)
            cachedCredentials = dict
        }
    }

    /// Seeds only the isolated legacy namespace to verify MyType's Type4Me fallback.
    ///
    /// Args:
    ///   account: Credential group name.
    ///   values: Synthetic secure values for the test.
    ///
    /// Throws:
    ///   A storage error if isolated storage is not active or the fixture cannot be saved.
    static func seedLegacyGroupedValuesForTesting(account: String, values: [String: String]) throws {
        guard isUsingTestStorage else { throw KeychainError.saveFailed(errSecNotAvailable) }
        let data = try JSONSerialization.data(withJSONObject: values)
        try saveSecureData(data, service: legacyKeychainGroupedService, account: account)
    }

    static func loadSecureValuesForTesting(account: String) -> [String: String] {
        loadSecureValues(account: account)
    }

    static func deleteSecureValuesForTesting(account: String) {
        _ = deleteSecureValue(service: keychainGroupedService, account: account)
    }

    static func hasStoredCredentialsForTesting(storageKey: String) -> Bool {
        loadAll()[storageKey] != nil || !loadSecureValues(account: storageKey).isEmpty
    }
    #endif

    private static func removeLegacyFileKeys(_ keys: [String], from dict: inout [String: Any]) -> Bool {
        var changed = false
        for key in keys {
            if dict.removeValue(forKey: key) != nil {
                changed = true
            }
        }
        return changed
    }

    private static func cleanLegacyExternalCredentialSources(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            credentialDefaults.removeObject(forKey: key)
            _ = deleteSecureValue(service: keychainScalarService, account: key)
        }
    }

    // MARK: - Local credential byte storage

    private static func saveSecureString(_ value: String, service: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidEncoding
        }
        try saveSecureData(data, service: service, account: account)
    }

    private static func loadSecureString(service: String, account: String) -> String? {
        guard let data = loadSecureData(service: service, account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveSecureValues(_ values: [String: String], account: String) throws {
        let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        try saveSecureData(data, service: keychainGroupedService, account: account)
    }

    /// Loads grouped credential values from the current local namespace.
    ///
    /// Args:
    ///   account: Grouped credential account name.
    ///
    /// Returns:
    ///   Private values, copied only from the legacy local namespace when the current item is absent.
    private static func loadSecureValues(account: String) -> [String: String] {
        do {
            return try loadSecureValuesCheckingKeychain(account: account)
        } catch {
            NSLog(
                "[KeychainService] Failed to load grouped credentials account=%@: %@",
                account,
                String(describing: error)
            )
            return [:]
        }
    }

    /// Reads old group values for a user edit without migrating or changing either local file.
    ///
    /// Args:
    ///   account: Grouped credential account to preserve.
    ///   clearedFields: Previously cleared fields excluded from the edit baseline.
    /// Returns:
    ///   Actual current or legacy values, without an implicit copy or deletion.
    /// Throws:
    ///   Local read and decoding errors before a user-save transaction starts.
    private static func loadSecureValuesForPreservation(
        account: String, excluding clearedFields: Set<String>
    ) throws -> [String: String] {
        let current = try loadSecureDataCheckingKeychain(service: keychainGroupedService, account: account)
        guard let data = try current ?? loadSecureDataCheckingKeychain(service: legacyKeychainGroupedService, account: account) else {
            return [:]
        }
        guard let values = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw KeychainReadError.invalidData
        }
        return values.filter { !clearedFields.contains($0.key) }
    }

    /// Loads grouped private values while retaining file-access errors.
    ///
    /// Args:
    ///   account: Grouped credential account name.
    ///
    /// Returns:
    ///   Secure values, including a migrated legacy value when available.
    ///
    /// Throws:
    ///   `KeychainReadError` when the keychain is locked, unavailable, or contains invalid data.
    private static func loadSecureValuesCheckingKeychain(
        account: String, excluding clearedFields: Set<String> = []
    ) throws -> [String: String] {
        if let data = try loadSecureDataCheckingKeychain(
            service: keychainGroupedService,
            account: account
        ) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw KeychainReadError.invalidData
            }
            return object.filter { !clearedFields.contains($0.key) }
        }
        guard let legacyData = try loadSecureDataCheckingKeychain(
            service: legacyKeychainGroupedService,
            account: account
        ) else {
            return [:]
        }
        guard let legacyObject = try? JSONSerialization.jsonObject(with: legacyData) as? [String: String] else {
            throw KeychainReadError.invalidData
        }
        let usable = legacyObject.filter { !clearedFields.contains($0.key) }
        if !usable.isEmpty { try? saveSecureValues(usable, account: account) }
        return usable
    }

    private static func saveSecureData(_ data: Data, service: String, account: String) throws {
        #if DEBUG
        if isUsingTestStorage { secureWriteAccountsForTesting.append(account) }
        if isUsingTestStorage && failNextSecureSaveAccountForTesting == account {
            failNextSecureSaveAccountForTesting = nil
            throw KeychainError.saveFailed(errSecNotAvailable)
        }
        #endif
        try privateCredentialVault.save(data, namespace: service, account: account)
    }

    private static func loadSecureData(service: String, account: String) -> Data? {
        do {
            return try loadSecureDataCheckingKeychain(service: service, account: account)
        } catch {
            NSLog(
                "[KeychainService] Failed to load secure item service=%@ account=%@: %@",
                service,
                account,
                String(describing: error)
            )
            return nil
        }
    }

    /// Loads one encrypted item; the historical method name remains source-compatible.
    ///
    /// Args:
    ///   service: Keychain service name.
    ///   account: Keychain account name.
    ///   allowsInteraction: Historical compatibility parameter; business reads never authorize the master key.
    ///
    /// Returns:
    ///   Secret data, or `nil` when the item does not exist.
    ///
    /// Throws:
    ///   A local storage error when the item cannot be read safely.
    private static func loadSecureDataCheckingKeychain(
        service: String,
        account: String,
        allowsInteraction: Bool = true
    ) throws -> Data? {
        #if DEBUG
        if isUsingTestStorage { secureReadAccountsForTesting.append(account) }
        if isUsingTestStorage, let error = secureReadErrorsForTesting[account] { throw error }
        #endif
        return try loadPrivateCredentialData(service: service, account: account)
    }

    /// Reads or safely migrates a private local item without granting interactive keychain access.
    ///
    /// Args:
    ///   service: Existing current or legacy application namespace.
    ///   account: Exact credential item name.
    /// Returns:
    ///   Decrypted data, or nil for a genuinely absent item.
    /// Throws:
    ///   A locked-vault or persistence failure without a plaintext fallback.
    private static func loadPrivateCredentialData(service: String, account: String) throws -> Data? {
        let vault = privateCredentialVault
        guard vault.isUnlocked else {
            // An empty profile has no secret to expose; this does not access the system keychain.
            if !vault.hasEncryptedStore, try !localCredentialStore.contains(namespace: service, account: account) {
                return nil
            }
            throw KeychainReadError.locked(errSecInteractionNotAllowed)
        }
        do {
            if try localCredentialStore.contains(namespace: service, account: account) {
                _ = try vault.migrateLegacyItems(namespaces: [service])
            }
            return try vault.load(namespace: service, account: account)
        } catch PrivateDataVault.Failure.locked {
            clearAuthorizedCredentialCache()
            throw KeychainReadError.locked(errSecInteractionNotAllowed)
        }
    }

    /// Inspects only existing local state, leaving unknown encrypted presence unknown while locked.
    ///
    /// Args:
    ///   service: Application namespace whose field-name index is being displayed.
    ///   account: Credential group identifier.
    /// Returns:
    ///   Whether the item exists, without asking the keychain to authenticate.
    /// Throws:
    ///   Unavailable encrypted presence or unsafe local-file errors.
    private static func privateCredentialPresence(service: String, account: String) throws -> Bool? {
        if try localCredentialStore.contains(namespace: service, account: account) { return true }
        return try privateCredentialVault.knownPresence(namespace: service, account: account)
    }

    /// Deletes one local item and its matching legacy local fallback.
    ///
    /// Args:
    ///   service: Keychain service name.
    ///   account: Keychain account name.
    ///
    /// Returns:
    ///   `true` when the current-service deletion succeeds or the item is already absent.
    @discardableResult
    private static func deleteSecureValue(service: String, account: String) -> Bool {
        do {
            try deleteSecureValueCheckingKeychain(service: service, account: account)
            return true
        } catch {
            NSLog(
                "[KeychainService] Failed to delete secure item service=%@ account=%@: %@",
                service,
                account,
                String(describing: error)
            )
            return false
        }
    }

    /// Deletes one local item and fails if local storage rejects the operation.
    ///
    /// Args:
    ///   service: Keychain service name.
    ///   account: Keychain account name.
    ///
    /// Throws:
    ///   `KeychainError.deleteFailed` when either current or legacy deletion fails.
    private static func deleteSecureValueCheckingKeychain(
        service: String,
        account: String
    ) throws {
        #if DEBUG
        if isUsingTestStorage && failNextSecureDeleteAccountForTesting == account {
            failNextSecureDeleteAccountForTesting = nil
            throw KeychainError.deleteFailed(errSecNotAvailable)
        }
        #endif
        try deleteSecureItem(service: service, account: account)

        let legacyService: String?
        if service == keychainScalarService {
            legacyService = legacyKeychainScalarService
        } else if service == keychainGroupedService {
            legacyService = legacyKeychainGroupedService
        } else {
            legacyService = nil
        }
        if let legacyService {
            try deleteSecureItem(service: legacyService, account: account)
        }
    }

    /// Deletes one storage item using the same fallback sequence in production and tests.
    ///
    /// Args:
    ///   service: Current or legacy service name.
    ///   account: Credential item name.
    ///
    /// Throws:
    ///   A deletion error when the backing store rejects the operation.
    private static func deleteSecureItem(service: String, account: String) throws {
        #if DEBUG
        if isUsingTestStorage { secureDeleteAccountsForTesting.append(account) }
        #endif
        try privateCredentialVault.delete(namespace: service, account: account)
    }

    // MARK: - Secure field splitting

    private static func splitCredentials(
        _ values: [String: String],
        using fields: [CredentialField]
    ) -> (plaintext: [String: String], secure: [String: String]) {
        let secureKeys = Set(fields.filter(\.isSecure).map(\.key))
        guard !secureKeys.isEmpty else {
            return (values, [:])
        }

        var plaintext: [String: String] = [:]
        var secure: [String: String] = [:]

        for (key, value) in values {
            if secureKeys.contains(key) {
                if !value.isEmpty {
                    secure[key] = value
                }
            } else if !value.isEmpty {
                plaintext[key] = value
            }
        }
        return (plaintext, secure)
    }

    static func compatibleASRCredentials(
        for provider: ASRProvider,
        stored: [String: String],
        legacy: [String: String] = [:]
    ) -> [String: String] {
        let fields = ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
        var values = compatibleCredentialValues(
            stored: stored,
            legacy: legacy,
            fields: fields
        )
        if provider == .volcano, !values.isEmpty {
            if let explicitMode = stored["authMode"] ?? legacy["authMode"],
               explicitMode == VolcanoASRConfig.authModeAPIKey
                || explicitMode == VolcanoASRConfig.authModeLegacy {
                values["authMode"] = explicitMode
            } else {
                values.removeValue(forKey: "authMode")
                values["authMode"] = VolcanoASRConfig.inferredAuthMode(in: values)
            }
        }
        return values
    }

    static func compatibleLLMCredentials(
        for provider: LLMProvider,
        stored: [String: String],
        legacy: [String: String] = [:]
    ) -> [String: String] {
        let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
        return compatibleCredentialValues(stored: stored, legacy: legacy, fields: fields)
    }

    private static func compatibleCredentialValues(
        stored: [String: String],
        legacy: [String: String],
        fields: [CredentialField]
    ) -> [String: String] {
        var result: [String: String] = [:]
        mergeNonEmpty(legacy, into: &result)
        mergeNonEmpty(stored, into: &result)

        guard !result.isEmpty else { return [:] }
        for field in fields where !field.defaultValue.isEmpty {
            if result[field.key]?.isEmpty != false {
                result[field.key] = field.defaultValue
            }
        }
        return result
    }

    private static func mergeNonEmpty(_ values: [String: String], into result: inout [String: String]) {
        for (key, value) in values where !value.isEmpty {
            result[key] = value
        }
    }

    private static func stringDictionary(_ value: Any?) -> [String: String] {
        guard let dict = value as? [String: Any] else {
            return value as? [String: String] ?? [:]
        }
        var result: [String: String] = [:]
        for (key, value) in dict {
            if let string = value as? String {
                result[key] = string
            }
        }
        return result
    }

    private static func legacyVolcanoASRCredentials(in dict: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        setLegacyValue("tf_appKey", as: "appKey", in: dict, values: &values)
        setLegacyValue("tf_accessKey", as: "accessKey", in: dict, values: &values)
        setLegacyValue("tf_resourceId", as: "resourceId", in: dict, values: &values)
        return values
    }

    private static func legacyDoubaoLLMCredentials(in dict: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        setLegacyValue("tf_llmApiKey", as: "apiKey", in: dict, values: &values)
        if let model = legacyString("tf_llmModel", in: dict)
            ?? legacyString("tf_llmEndpointId", in: dict) {
            values["model"] = model
        }
        setLegacyValue("tf_llmBaseURL", as: "baseURL", in: dict, values: &values)
        return values
    }

    private static func setLegacyValue(
        _ legacyKey: String,
        as targetKey: String,
        in dict: [String: Any],
        values: inout [String: String]
    ) {
        if let value = legacyString(legacyKey, in: dict) {
            values[targetKey] = value
        }
    }

    private static func legacyString(_ key: String, in dict: [String: Any]) -> String? {
        guard !scalarIsCleared(key, in: dict) else { return nil }
        if let value = nonempty(dict[key] as? String) { return value }
        if let value = nonempty(credentialDefaults.string(forKey: key)) { return value }
        // The caller already owns the storage lock; do not re-enter the public scalar API.
        let data = loadSecureData(service: keychainScalarService, account: key)
            ?? loadSecureData(service: legacyKeychainScalarService, account: key)
        return nonempty(data.flatMap { String(data: $0, encoding: .utf8) })
    }

    @discardableResult
    private static func repairCredentialDefaults(in dict: inout [String: Any]) -> Bool {
        var changed = false
        for provider in ASRProvider.allCases {
            let storageKey = asrStorageKey(for: provider)
            let current = stringDictionary(dict[storageKey])
            guard !current.isEmpty else { continue }
            let repaired = compatibleASRCredentials(for: provider, stored: current)
            if repaired != current {
                dict[storageKey] = repaired
                changed = true
            }
        }

        for provider in LLMProvider.allCases {
            let storageKey = llmStorageKey(for: provider)
            let current = stringDictionary(dict[storageKey])
            guard !current.isEmpty else { continue }
            let repaired = compatibleLLMCredentials(for: provider, stored: current)
            if repaired != current {
                dict[storageKey] = repaired
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private static func migrateSecureCredentialGroups(in dict: inout [String: Any]) -> Bool {
        var changed = false
        for provider in ASRProvider.allCases {
            changed = migrateSecureFields(
                in: &dict,
                storageKey: asrStorageKey(for: provider),
                fields: asrCredentialFields(for: provider)
            ) || changed
        }

        for provider in LLMProvider.allCases {
            changed = migrateSecureFields(
                in: &dict,
                storageKey: llmStorageKey(for: provider),
                fields: LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
            ) || changed
        }
        return changed
    }

    /// Moves plaintext secrets only after the merged secure group has been persisted.
    ///
    /// Args:
    ///   dict: Pending credentials-file contents.
    ///   storageKey: Group whose secure fields should move to Keychain.
    ///   fields: Provider schema identifying secrets.
    ///
    /// Returns:
    ///   True when the plaintext group changed; false on no work or a retryable storage failure.
    @discardableResult
    private static func migrateSecureFields(
        in dict: inout [String: Any],
        storageKey: String,
        fields: [CredentialField]
    ) -> Bool {
        guard let values = dict[storageKey] as? [String: String] else { return false }
        let split = splitCredentials(values, using: fields)
        guard split.plaintext.count != values.count || !split.secure.isEmpty else { return false }
        if !split.secure.isEmpty {
            do {
                let existing = try loadSecureValuesCheckingKeychain(account: storageKey)
                let merged = split.secure.merging(existing) { _, current in current }
                try saveSecureValues(merged, account: storageKey)
            } catch {
                NSLog("[KeychainService] Secure field migration deferred account=%@: %@", storageKey, error.localizedDescription)
                return false
            }
        }
        if split.plaintext.isEmpty {
            dict.removeValue(forKey: storageKey)
        } else {
            dict[storageKey] = split.plaintext
        }
        return true
    }

    // MARK: - Application Support Directory Migration

    /// Merge legacy app support files into mytype.
    ///
    /// This preserves current files and leaves old directories in place for rollback builds.
    private static func migrateAppSupportDirectory() {
        AppIdentity.migrateLegacySupportDirectories()
        migrateTypeFlowSupportDirectory()
    }

    /// Merge ~/Library/Application Support/TypeFlow/ files into mytype/ (one-time, from old project name).
    /// Uses file-level merge instead of directory rename, because other init code may create
    /// the new directory before this migration runs.
    private static func migrateTypeFlowSupportDirectory() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let oldDir = appSupport.appendingPathComponent("TypeFlow", isDirectory: true)
        let newDir = appSupport.appendingPathComponent(AppDataLocation.profileDirectoryName, isDirectory: true)

        // Old directory must exist and contain real data (credentials.json is the marker)
        guard fm.fileExists(atPath: oldDir.appendingPathComponent("credentials.json").path) else { return }

        try? fm.createDirectory(at: newDir, withIntermediateDirectories: true)

        // Move each file from old → new, skipping files that already exist in new
        guard let contents = try? fm.contentsOfDirectory(atPath: oldDir.path) else { return }
        var movedCount = 0
        let hasVault = (try? LocalCredentialFileStore(directory: newDir).containsFile(
            named: PrivateVaultSettings.vaultFileName, restrictDirectoryPermissions: false)) ?? true
        for item in contents {
            if hasVault,
               item.hasPrefix("credential-") || item == "credentials.json" {
                continue
            }
            let src = oldDir.appendingPathComponent(item)
            let dst = newDir.appendingPathComponent(item)
            if !fm.fileExists(atPath: dst.path) {
                do {
                    try fm.moveItem(at: src, to: dst)
                    movedCount += 1
                } catch {
                    NSLog("[KeychainService] Failed to migrate %@: %@", item, error.localizedDescription)
                }
            }
        }

        if movedCount > 0 {
            NSLog("[KeychainService] Migrated %d files from TypeFlow → mytype", movedCount)
        }

        // Clean up old directory if empty
        if let remaining = try? fm.contentsOfDirectory(atPath: oldDir.path), remaining.isEmpty {
            try? fm.removeItem(at: oldDir)
        }
    }

    // MARK: - UserDefaults Migration (old bundle ID)

    /// Copies `tf_` keys from legacy bundle identifiers into the current domain.
    private static func migrateUserDefaults() {
        migrateUserDefaults(from: "com.typeflow.app", marker: "tf_migratedFromTypeFlow")
        migrateUserDefaults(from: "com.type4me.app", marker: "tf_migratedFromType4Me")
    }

    /// Copies missing `tf_` keys from one legacy UserDefaults suite.
    ///
    /// Args:
    ///   suiteName: Legacy bundle identifier to read from.
    ///   marker: Current-domain marker used to avoid repeated migration.
    private static func migrateUserDefaults(from suiteName: String, marker: String) {
        guard !credentialDefaults.bool(forKey: marker) else { return }

        guard let oldDefaults = UserDefaults(suiteName: suiteName) else { return }
        let oldDict = oldDefaults.dictionaryRepresentation()
        let tfKeys = oldDict.keys.filter { $0.hasPrefix("tf_") }

        guard !tfKeys.isEmpty else {
            credentialDefaults.set(true, forKey: marker)
            return
        }

        var count = 0
        for key in tfKeys {
            // Don't overwrite if the new domain already has a value
            if credentialDefaults.object(forKey: key) == nil {
                credentialDefaults.set(oldDict[key], forKey: key)
                count += 1
            }
        }

        credentialDefaults.set(true, forKey: marker)
        if count > 0 {
            NSLog("[KeychainService] Migrated %d UserDefaults keys from %@", count, suiteName)
        }
    }
}

enum ASRProviderSelectionError: Error, Equatable, LocalizedError {
    case pendingStepFunBatchMigration

    var errorDescription: String? {
        switch self {
        case .pendingStepFunBatchMigration:
            return L(
                "阶跃星辰旧版非实时配置尚未完成迁移，已暂停识别。请重新打开 MyType 重试，或在设置中重新选择识别服务。",
                "The legacy StepFun batch configuration has not finished migrating, so recognition is paused. Restart MyType to retry, or explicitly select a recognition provider in Settings."
            )
        }
    }
}

enum KeychainError: Error {
    case invalidEncoding
    case saveFailed(OSStatus)
    case deleteFailed(OSStatus)
}

enum KeychainReadError: Error, Equatable, LocalizedError {
    case locked(OSStatus)
    case unavailable(OSStatus)
    case invalidData
    case migrationIncomplete

    /// Creates a diagnosable read error from a Security framework status code.
    ///
    /// Args:
    ///   status: Security framework status returned by `SecItemCopyMatching`.
    init(status: OSStatus) {
        switch status {
        case errSecInteractionNotAllowed,
             errSecInteractionRequired,
             errSecAuthFailed:
            self = .locked(status)
        default:
            self = .unavailable(status)
        }
    }

    var errorDescription: String? {
        switch self {
        case .locked:
            return L(
                "MyType 私密信息保险库尚未解锁，请在通用设置中统一解锁。",
                "The MyType private vault is locked. Unlock it in General Settings."
            )
        case .migrationIncomplete:
            return L("部分私密信息尚未完成加密迁移，原数据已保留。请在通用设置中重试。",
                     "Some private information has not finished migrating. Original data is retained; retry in General Settings.")
        case .unavailable(let status):
            return L(
                "无法读取本地 API 凭据（错误 \(status)）。请检查文件访问权限后重试。",
                "Unable to read local API credentials (error \(status)). Check file access and try again."
            )
        case .invalidData:
            return L(
                "本地 API 凭据格式异常。请在设置中重新保存凭据。",
                "The local API credentials are invalid. Save them again in Settings."
            )
        }
    }
}
