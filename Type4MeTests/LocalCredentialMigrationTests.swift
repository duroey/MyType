import XCTest
@testable import Type4Me

final class LocalCredentialMigrationTests: XCTestCase {
    private var directory: URL!
    private var namespace: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("local-credential-migration-\(UUID().uuidString)", isDirectory: true)
        namespace = "mytype.local-migration.\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: namespace, isolateDefaults: true)
        defaults = KeychainService.credentialDefaultsForTesting
    }

    override func tearDownWithError() throws {
        KeychainService.resetStorageAfterTesting()
        try FileManager.default.removeItem(at: directory)
    }

    /// An old successful Keychain import does not skip the new file migration or change configuration.
    func testOldImportMarkerStillMigratesMissingKeysWithoutChangingPublicSettings() throws {
        defaults.set("fixture-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        KeychainService.selectedASRProvider = .apple
        KeychainService.selectedLLMProvider = .ollama
        let publicASR = ["model": "user-asr-model", "language": "user-language"]
        let publicLLM = ["model": "user-llm-model", "baseURL": "https://example.invalid/v1"]
        try writeMetadata([
            "tf_asr_deepgram": publicASR, "tf_llm_deepseek": publicLLM,
            "_secureCredentialFieldNames": ["tf_asr_deepgram": ["apiKey"], "tf_llm_deepseek": ["apiKey"]],
        ])
        let outcome = try importPayload(payload())
        XCTAssertEqual(outcome, .completed(asrImported: true, llmImported: true, typesafeImported: true))
        XCTAssertEqual(KeychainService.selectedASRProvider, .apple)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .ollama)
        let metadata = try readMetadata()
        XCTAssertEqual(metadata["tf_asr_deepgram"] as? [String: String], publicASR)
        XCTAssertEqual(metadata["tf_llm_deepseek"] as? [String: String], publicLLM)
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "bundle-asr-fixture")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "bundle-llm-fixture")
        XCTAssertEqual(try KeychainService.loadCurrentScalarCheckingKeychain(key: "tf_typesafeAPIKey"), "bundle-jev-fixture")
        XCTAssertEqual(defaults.string(forKey: BundledCredentialBootstrap.localImportMarkerKey), "fixture-payload")
    }

    /// User-entered file keys always win, including the dedicated scalar used by JEV.
    func testExistingLocalKeysAreNeverOverwrittenByBundleMigration() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "user-asr", "model": "user-model"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "user-llm", "model": "user-model"])
        try KeychainService.save(key: "tf_typesafeAPIKey", value: "user-jev")
        defaults.set("old-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        KeychainService.secureWriteAccountsForTesting = []
        let outcome = try importPayload(payload())
        XCTAssertEqual(outcome, .completed(asrImported: false, llmImported: false, typesafeImported: false))
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "user-asr")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "user-llm")
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "user-jev")
    }

    /// Bundle changes cannot undo a successful provider-field or scalar clearing decision.
    func testExplicitClearsBlockProviderAndScalarRestoration() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "old-asr"])
        try KeychainService.saveASRCredentialEdits(for: .deepgram, values: [:], editedSecureFields: ["apiKey"])
        XCTAssertTrue(KeychainService.delete(key: "tf_typesafeAPIKey"))
        defaults.set("old-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        let outcome = try importPayload(payload())
        XCTAssertEqual(outcome, .completed(asrImported: false, llmImported: true, typesafeImported: false))
        XCTAssertNil(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"])
        XCTAssertNil(try KeychainService.loadCurrentScalarCheckingKeychain(key: "tf_typesafeAPIKey"))
    }

    /// The source-compatible full-save API also retains clearing of previously known key fields.
    func testFullReplacementWithoutThePreviousKeyStaysCleared() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "old-llm", "model": "old-model"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["model": "user-model"])
        defaults.set("old-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        _ = try importPayload(payload())
        XCTAssertNil(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"])
        XCTAssertEqual(KeychainService.llmCredentialPresence(for: .deepseek).values["model"], "user-model")
    }

    /// A later deliberate scalar save clears its tombstone and remains readable after cache reset.
    func testScalarClearAndExplicitSavePersistAcrossStoreReinitialization() throws {
        try KeychainService.save(key: "tf_typesafeAPIKey", value: "first-fixture")
        XCTAssertTrue(KeychainService.delete(key: "tf_typesafeAPIKey"))
        reopenStorage()
        XCTAssertNil(KeychainService.load(key: "tf_typesafeAPIKey"))
        try KeychainService.save(key: "tf_typesafeAPIKey", value: "replacement-fixture")
        reopenStorage()
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "replacement-fixture")
    }

    /// A genuinely empty installation keeps its original bundled provider defaults.
    func testFreshInstallationStillInitializesPayloadDefaults() throws {
        _ = try importPayload(payload())
        XCTAssertEqual(KeychainService.selectedASRProvider, .deepgram)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .deepseek)
        XCTAssertEqual(KeychainService.asrCredentialPresence(for: .deepgram).values["model"], "bundle-asr-model")
        XCTAssertEqual(KeychainService.llmCredentialPresence(for: .deepseek).values["model"], "bundle-llm-model")
        let text = try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("bundle-asr-fixture"))
        XCTAssertFalse(text.contains("bundle-llm-fixture"))
        XCTAssertFalse(text.contains("bundle-jev-fixture"))
    }

    /// Completing a partial import after a scalar write failure still initializes fresh defaults.
    func testPartialImportRemainsRetryableWithoutLosingFirstInstallDefaults() throws {
        KeychainService.failNextSecureSaveAccountForTesting = "tf_typesafeAPIKey"
        XCTAssertThrowsError(try importPayload(payload()))
        XCTAssertNil(defaults.object(forKey: BundledCredentialBootstrap.localImportMarkerKey))
        _ = try importPayload(payload())
        XCTAssertEqual(KeychainService.selectedASRProvider, .deepgram)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .deepseek)
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "bundle-jev-fixture")
    }

    /// Old Keychain-only metadata is not treated as proof of a usable replacement file key.
    func testOtherHistoricalProvidersRequireNewCredentialsWithoutAutomaticVaultReads() throws {
        try writeMetadata([
            "tf_llm_openai": ["model": "user-model"],
            "_secureCredentialFieldNames": ["tf_llm_openai": ["apiKey"]],
        ])
        let snapshot = KeychainService.llmCredentialPresence(for: .openai)
        XCTAssertEqual(snapshot.secureFieldNames, [])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: LLMProvider.openai, snapshot: snapshot).status, .missing)
        XCTAssertNil(KeychainService.loadLLMProviderConfig(for: .openai))
        XCTAssertTrue(KeychainService.usesLocalCredentialStorage)
        XCTAssertEqual(KeychainService.llmCredentialPresence(for: .openai).secureFieldNames, [])
        XCTAssertEqual(KeychainService.llmCredentialPresence(for: .openai).values["model"], "user-model")
    }

    /// Malformed metadata cannot turn a missing tombstone into authorization to restore a key.
    func testInvalidMetadataStopsAllBundleWritesAndMarkerUpdates() throws {
        try Data("not-json".utf8).write(to: KeychainService.credentialsFileURL)
        resetAccessCounters()
        XCTAssertThrowsError(try importPayload(payload()))
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        XCTAssertNil(defaults.object(forKey: BundledCredentialBootstrap.localImportMarkerKey))
        XCTAssertEqual(try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8), "not-json")
    }

    /// Invalid clear-field metadata is an error instead of being ignored as an empty clear list.
    func testMalformedClearingMetadataCannotBeDiscarded() throws {
        try writeMetadata(["_clearedSecureCredentialFieldNames": "invalid-fixture"])
        resetAccessCounters()
        XCTAssertThrowsError(try importPayload(payload()))
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertNil(defaults.object(forKey: BundledCredentialBootstrap.localImportMarkerKey))
    }

    /// A metadata symlink cannot supply or receive secrets, even after an earlier successful read.
    func testLinkedMetadataStopsMutationBeforeAnyCredentialFileWrite() throws {
        _ = KeychainService.llmCredentialPresence(for: .deepseek)
        let outside = directory.appendingPathComponent("outside-metadata")
        let fixture = Data("{}".utf8)
        try fixture.write(to: outside)
        try FileManager.default.createSymbolicLink(at: KeychainService.credentialsFileURL, withDestinationURL: outside)
        resetAccessCounters()
        XCTAssertThrowsError(try importPayload(payload()))
        XCTAssertThrowsError(try KeychainService.save(key: "tf_typesafeAPIKey", value: "user-fixture"))
        XCTAssertThrowsError(try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "user-fixture"]))
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(try Data(contentsOf: outside), fixture)
    }

    /// The new import marker prevents repeated file reads after the local migration committed.
    func testLocalMigrationMarkerMakesRepeatedStartupIdempotent() throws {
        defaults.set("fixture-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        _ = try importPayload(payload())
        resetAccessCounters()
        XCTAssertEqual(try importPayload(payload()), .alreadyImported)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
    }

    /// Failed secure edits must preserve the previous on-disk bytes, not merely clear the cache.
    func testFailedSecureEditsRestoreBothProviderFilesAndTheirPublicConfiguration() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "previous-asr", "model": "previous-asr-model"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "previous-llm", "model": "previous-llm-model"])
        let originalASR = try privateBytes(service: "grouped", account: "tf_asr_deepgram")
        let originalLLM = try privateBytes(service: "grouped", account: "tf_llm_deepseek")
        let originalMetadata = try Data(contentsOf: KeychainService.credentialsFileURL)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveASRCredentialEdits(
            for: .deepgram, values: ["apiKey": "replacement-asr", "model": "replacement-asr-model"], editedSecureFields: ["apiKey"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_asr_deepgram"), originalASR)
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["apiKey": "replacement-llm", "model": "replacement-llm-model"], editedSecureFields: ["apiKey"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_llm_deepseek"), originalLLM)
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "previous-asr")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "previous-llm")
    }

    /// Legacy full-save entry points share the same rollback guarantee as the settings editor.
    func testFailedFullProviderReplacementRestoresOldSecretBytes() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "previous-asr", "model": "previous-asr-model"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "previous-llm", "model": "previous-llm-model"])
        let originalASR = try privateBytes(service: "grouped", account: "tf_asr_deepgram")
        let originalLLM = try privateBytes(service: "grouped", account: "tf_llm_deepseek")
        let originalMetadata = try Data(contentsOf: KeychainService.credentialsFileURL)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveASRCredentials(
            for: .deepgram, values: ["apiKey": "replacement-asr", "model": "replacement-asr-model"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_asr_deepgram"), originalASR)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentials(
            for: .deepseek, values: ["apiKey": "replacement-llm", "model": "replacement-llm-model"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_llm_deepseek"), originalLLM)
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "previous-asr")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "previous-llm")
    }

    /// A failed clear cannot remove the current credential and expose a different legacy fallback.
    func testFailedProviderClearRestoresCurrentAndLegacyFilesWithoutFallbackSubstitution() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "current-fixture", "model": "previous-model"])
        try KeychainService.seedLegacyGroupedValuesForTesting(account: "tf_llm_deepseek", values: ["apiKey": "stale-legacy-fixture"])
        let originalCurrent = try privateBytes(service: "grouped", account: "tf_llm_deepseek")
        let originalLegacy = try privateBytes(service: "legacy.grouped", account: "tf_llm_deepseek")
        let originalMetadata = try Data(contentsOf: KeychainService.credentialsFileURL)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["apiKey": "", "model": "replacement-model"], editedSecureFields: ["apiKey"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_llm_deepseek"), originalCurrent)
        XCTAssertEqual(try privateBytes(service: "legacy.grouped", account: "tf_llm_deepseek"), originalLegacy)
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "current-fixture")
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentials(for: .deepseek, values: ["model": "replacement-model"]))
        XCTAssertEqual(try privateBytes(service: "grouped", account: "tf_llm_deepseek"), originalCurrent)
        XCTAssertEqual(try privateBytes(service: "legacy.grouped", account: "tf_llm_deepseek"), originalLegacy)
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "current-fixture")
    }

    /// A failed scalar clear leaves the active credential and its original clearing state intact.
    func testFailedScalarClearAndDeleteKeepThePreviousCredentialUsable() throws {
        try KeychainService.save(key: "tf_typesafeAPIKey", value: "previous-jev")
        let original = try privateBytes(service: "scalar", account: "tf_typesafeAPIKey")
        let originalMetadata = try readMetadataIfPresent()
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.save(key: "tf_typesafeAPIKey", value: ""))
        XCTAssertEqual(try privateBytes(service: "scalar", account: "tf_typesafeAPIKey"), original)
        XCTAssertEqual(try readMetadataIfPresent(), originalMetadata)
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "previous-jev")
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertFalse(KeychainService.delete(key: "tf_typesafeAPIKey"))
        XCTAssertEqual(try privateBytes(service: "scalar", account: "tf_typesafeAPIKey"), original)
        XCTAssertEqual(try readMetadataIfPresent(), originalMetadata)
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "previous-jev")
        KeychainService.failNextSecureDeleteAccountForTesting = "tf_typesafeAPIKey"
        XCTAssertFalse(KeychainService.delete(key: "tf_typesafeAPIKey"))
        XCTAssertEqual(try privateBytes(service: "scalar", account: "tf_typesafeAPIKey"), original)
        XCTAssertEqual(try readMetadataIfPresent(), originalMetadata)
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "previous-jev")
    }

    /// A failed scalar replacement cannot leave a new secret hidden behind an existing clear marker.
    func testFailedScalarSaveAfterClearRestoresAbsenceAndItsTombstone() throws {
        XCTAssertTrue(KeychainService.delete(key: "tf_typesafeAPIKey"))
        let originalMetadata = try Data(contentsOf: KeychainService.credentialsFileURL)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.save(key: "tf_typesafeAPIKey", value: "uncommitted-fixture"))
        XCTAssertNil(try privateBytes(service: "scalar", account: "tf_typesafeAPIKey"))
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalMetadata)
        XCTAssertNil(KeychainService.load(key: "tf_typesafeAPIKey"))
        defaults.set("old-payload", forKey: BundledCredentialBootstrap.importMarkerKey)
        _ = try importPayload(payload())
        XCTAssertNil(KeychainService.load(key: "tf_typesafeAPIKey"))
    }

    /// Produces only synthetic ASR, LLM, and JEV values for the isolated importer.
    ///
    /// Returns:
    ///   A valid payload whose provider choices differ from the app defaults.
    private func payload() -> BundledCredentialPayload {
        BundledCredentialPayload(
            schemaVersion: 1, payloadID: "fixture-payload", asrProvider: .deepgram,
            asrCredentials: ["apiKey": "bundle-asr-fixture", "model": "bundle-asr-model"],
            llmProvider: .deepseek,
            llmCredentials: ["apiKey": "bundle-llm-fixture", "model": "bundle-llm-model"],
            typesafeAPIKey: "bundle-jev-fixture")
    }

    /// Imports a fixture using the test-only preferences suite.
    ///
    /// Args:
    ///   payload: Synthetic bundle values.
    /// Returns:
    ///   The import outcome, without consulting installed application preferences.
    private func importPayload(_ payload: BundledCredentialPayload) throws -> BundledCredentialImportOutcome {
        try BundledCredentialBootstrap.importPayload(payload, defaults: defaults)
    }

    /// Writes synthetic historical metadata directly to this test's private directory.
    ///
    /// Args:
    ///   values: Public metadata fixture, optionally containing historical index fields.
    private func writeMetadata(_ values: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: values).write(to: KeychainService.credentialsFileURL)
    }

    /// Reads only the isolated public metadata for exact-preservation assertions.
    ///
    /// Returns:
    ///   Decoded public metadata.
    private func readMetadata() throws -> [String: Any] {
        let data = try Data(contentsOf: KeychainService.credentialsFileURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Reads actual isolated private bytes to distinguish rollback from cache-only invalidation.
    ///
    /// Args:
    ///   service: Current or legacy suffix in this test's namespace.
    ///   account: Synthetic credential group or scalar name.
    /// Returns:
    ///   The exact stored bytes, or nil for an absent item.
    private func privateBytes(service: String, account: String) throws -> Data? {
        try PrivateVaultRegistry.vault(directory: directory, testing: true)
            .load(namespace: namespace + "." + service, account: account)
    }

    /// Reads isolated metadata while preserving the difference between absence and an empty document.
    ///
    /// Returns:
    ///   Complete metadata bytes, or nil when no metadata file has been committed.
    private func readMetadataIfPresent() throws -> Data? {
        try LocalCredentialFileStore(directory: directory).readFile(named: "credentials.json")
    }

    /// Clears process caches while preserving this test's local credential files.
    private func reopenStorage() {
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: namespace, isolateDefaults: true)
        defaults = KeychainService.credentialDefaultsForTesting
    }

    /// Resets test instrumentation after fixture setup without changing persisted bytes.
    private func resetAccessCounters() {
        KeychainService.secureReadAccountsForTesting = []
        KeychainService.secureWriteAccountsForTesting = []
        KeychainService.secureDeleteAccountsForTesting = []
    }
}
