import XCTest
import Security
@testable import Type4Me

final class CredentialAccessPolicyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mytype-credential-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: UUID().uuidString, isolateDefaults: true)
    }

    override func tearDownWithError() throws {
        KeychainService.resetStorageAfterTesting()
        try FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    /// Loading and saving an offline directory must never operate on a secure item.
    func testOfflineConfigurationDoesNotAccessAnySecureStorage() throws {
        try KeychainService.saveASRCredentials(for: .doubaoOffline, values: ["runtimeDirectory": "/tmp/model"])
        _ = try KeychainService.loadASRConfigCheckingKeychain(for: .doubaoOffline)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
    }

    /// Successful use of one cloud service cannot inspect other providers' secrets.
    func testCloudReadIsLimitedToRequestedProvider() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "fixture-only"])
        KeychainService.secureReadAccountsForTesting = []
        XCTAssertNotNil(try KeychainService.loadASRCredentialsCheckingKeychain(for: .deepgram))
        XCTAssertEqual(Set(KeychainService.secureReadAccountsForTesting), ["tf_asr_deepgram"])
    }

    /// A rejected keychain read must not produce a missing-configuration result.
    func testAuthorizationFailureIsPreservedAndDoesNotUseLegacyFallback() throws {
        try KeychainService.seedLegacyGroupedValuesForTesting(account: "tf_asr_deepgram", values: ["apiKey": "old-fixture"])
        KeychainService.secureReadErrorsForTesting["tf_asr_deepgram"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .deepgram)) { error in
            XCTAssertEqual(error as? KeychainReadError, .locked(errSecInteractionNotAllowed))
        }
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_deepgram"])
    }

    /// Background work cannot retain an old authorization after a new read fails.
    func testFailedReadInvalidatesBackgroundCredentialCache() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "fixture"])
        XCTAssertNotNil(KeychainService.cachedASRCredentials(for: .deepgram))
        KeychainService.secureReadErrorsForTesting["tf_asr_deepgram"] = .unavailable(errSecNotAvailable)
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .deepgram))
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .deepgram))
    }

    /// A failed target write must leave legacy secrets in their original secure storage.
    func testLazyMigrationWriteFailurePreservesSourcesAndDoesNotWritePlaintextSecrets() throws {
        try KeychainService.save(key: "tf_appKey", value: "fixture-app")
        try KeychainService.save(key: "tf_accessKey", value: "fixture-secret")
        KeychainService.failNextSecureSaveAccountForTesting = "tf_asr_volcano"
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano))
        XCTAssertEqual(KeychainService.load(key: "tf_accessKey"), "fixture-secret")
        let file = (try? String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8)) ?? ""
        XCTAssertFalse(file.contains("fixture-secret"))
        XCTAssertFalse(KeychainService.secureDeleteAccountsForTesting.contains("tf_accessKey"))
        XCTAssertEqual(try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano)?["accessKey"], "fixture-secret")
    }

    /// An unreadable legacy field cannot be treated as absent and subsequently deleted.
    func testLazyMigrationReadFailureDoesNotDeleteAnySource() throws {
        try KeychainService.save(key: "tf_appKey", value: "fixture-app")
        try KeychainService.save(key: "tf_accessKey", value: "fixture-secret")
        KeychainService.secureReadErrorsForTesting["tf_accessKey"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano))
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        KeychainService.secureReadErrorsForTesting = [:]
        XCTAssertEqual(KeychainService.load(key: "tf_accessKey"), "fixture-secret")
    }

    /// Short-circuit migration must preserve an alternate source that was never read.
    func testLazyMigrationCleansOnlyTheSourceItRead() throws {
        let defaults = KeychainService.credentialDefaultsForTesting
        let originalApp = defaults.object(forKey: "tf_appKey")
        let originalAccess = defaults.object(forKey: "tf_accessKey")
        defer {
            defaults.set(originalApp, forKey: "tf_appKey")
            defaults.set(originalAccess, forKey: "tf_accessKey")
        }
        defaults.set("plain-app", forKey: "tf_appKey")
        defaults.set("plain-fixture", forKey: "tf_accessKey")
        try KeychainService.save(key: "tf_accessKey", value: "unread-alternate")
        XCTAssertEqual(try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano)?["accessKey"], "plain-fixture")
        XCTAssertNil(defaults.object(forKey: "tf_accessKey"))
        XCTAssertEqual(KeychainService.load(key: "tf_accessKey"), "unread-alternate")
    }

    /// A display snapshot must also redact secrets stored by much older plaintext versions.
    func testPresenceRedactsHistoricalPlaintextSecretsWithoutMigrating() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(storageKey: "tf_asr_volcano",
            plaintext: ["apiKey": "old-secret", "iamSecretAccessKey": "old-iam", "appKey": "app"], secure: [:])
        KeychainService.secureReadAccountsForTesting = []
        KeychainService.secureWriteAccountsForTesting = []
        KeychainService.secureDeleteAccountsForTesting = []
        let snapshot = KeychainService.asrCredentialPresence(for: .volcano)
        XCTAssertNil(snapshot.values["apiKey"])
        XCTAssertNil(snapshot.values["iamSecretAccessKey"])
        XCTAssertEqual(snapshot.values["appKey"], "app")
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
    }

    /// Automatic correction learning must fall back locally without requesting a cloud key.
    func testBackgroundCorrectionDoesNotReadUnrequestedLLMCredentials() async throws {
        let original = KeychainService.selectedLLMProvider
        defer { KeychainService.selectedLLMProvider = original }
        KeychainService.selectedLLMProvider = .deepseek
        try KeychainService.seedLegacyGroupedValuesForTesting(account: "tf_llm_deepseek", values: ["apiKey": "fixture"])
        KeychainService.secureReadAccountsForTesting = []
        let result = await SemanticCorrectionAnalyzer.analyze(
            original: "请使用 Tableau 输入", edited: "请使用 typeless 输入", sourceRecordID: "fixture"
        )
        guard case .unavailable = result else { return XCTFail("Expected local fallback without cloud authorization") }
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// Cache access itself never retries a rejected LLM credential read.
    func testFailedLLMReadClearsBackgroundCache() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "fixture", "model": "fixture-model"])
        XCTAssertNotNil(KeychainService.cachedLLMProviderConfig(for: .deepseek))
        KeychainService.secureReadErrorsForTesting["tf_llm_deepseek"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadLLMCredentialsCheckingKeychain(for: .deepseek))
        KeychainService.secureReadAccountsForTesting = []
        XCTAssertNil(KeychainService.cachedLLMProviderConfig(for: .deepseek))
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// An authorized cache applies the same public defaults as an ordinary provider load.
    func testAuthorizedLLMCacheBackfillsDefaultsWithoutAnotherRead() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "fixture"])
        KeychainService.secureReadAccountsForTesting = []
        XCTAssertNotNil(KeychainService.cachedLLMProviderConfig(for: .deepseek))
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// First use can migrate an obsolete selected provider without scanning unrelated secrets.
    func testSelectedLegacyStepFunMigratesOnlyItsOwnGroupOnUse() throws {
        let original = KeychainService.credentialDefaultsForTesting.object(forKey: "tf_selectedASRProvider")
        defer { KeychainService.credentialDefaultsForTesting.set(original, forKey: "tf_selectedASRProvider") }
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfunBatch", plaintext: ["accessMode": "standard"], secure: ["apiKey": "batch-fixture"])
        KeychainService.credentialDefaultsForTesting.set("stepfunBatch", forKey: "tf_selectedASRProvider")
        KeychainService.secureReadAccountsForTesting = []
        XCTAssertEqual(try KeychainService.validatedSelectedASRProvider(), .stepfun)
        let config = try XCTUnwrap(KeychainService.loadASRConfigCheckingKeychain(for: .stepfun) as? StepFunASRConfig)
        XCTAssertEqual(config.recognitionMode, .batch)
        XCTAssertTrue(KeychainService.secureReadAccountsForTesting.allSatisfy { $0.hasPrefix("tf_asr_stepfun") })
    }

    /// Editing an unselected provider still preserves its historical batch-only key.
    func testUnselectedLegacyStepFunIsMigratedWhenItsGroupIsOpened() throws {
        let original = KeychainService.selectedASRProvider
        defer { KeychainService.selectedASRProvider = original }
        KeychainService.selectedASRProvider = .doubaoOffline
        try KeychainService.saveASRCredentials(for: .stepfun, values: ["apiKey": "streaming-fixture"])
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfunBatch", plaintext: ["accessMode": "stepPlan"], secure: ["apiKey": "plan-fixture"])
        let values = try XCTUnwrap(KeychainService.loadASRCredentialsCheckingKeychain(for: .stepfun))
        XCTAssertEqual(values["apiKey"], "streaming-fixture")
        XCTAssertEqual(values["stepPlanApiKey"], "plan-fixture")
        XCTAssertEqual(KeychainService.selectedASRProvider, .doubaoOffline)
    }

    /// Public settings edits preserve an opaque secure group without any secure-storage operation.
    func testPublicASREditDoesNotAccessSecureStorageOrInventAuthorization() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfun", plaintext: ["region": "china"],
            secure: ["apiKey": "standard-fixture", "stepPlanApiKey": "plan-fixture"])
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .stepfun, values: ["region": "global", "apiKey": "ignored-value"], editedSecureFields: [])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .stepfun))
        XCTAssertNil(KeychainService.asrCredentialPresence(for: .stepfun).secureFieldNames)
        let stored = KeychainService.loadSecureValuesForTesting(account: "tf_asr_stepfun")
        XCTAssertEqual(stored, ["apiKey": "standard-fixture", "stepPlanApiKey": "plan-fixture"])
        XCTAssertEqual(KeychainService.loadASRPlaintextValue(for: .stepfun, key: "region"), "global")
    }

    /// Changing an LLM model does not read a saved key or accept an unedited key from the editor.
    func testPublicLLMEditDoesNotAccessSecureStorageOrInventAuthorization() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_llm_deepseek", plaintext: ["model": "old-model"], secure: ["apiKey": "fixture"])
        resetSecureAccessCounters()
        try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["model": "new-model", "apiKey": "ignored-value"], editedSecureFields: [])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .deepseek))
        XCTAssertEqual(KeychainService.llmCredentialPresence(for: .deepseek).values["model"], "new-model")
        XCTAssertNil(KeychainService.llmCredentialPresence(for: .deepseek).secureFieldNames)
        XCTAssertEqual(KeychainService.loadSecureValuesForTesting(account: "tf_llm_deepseek"), ["apiKey": "fixture"])
    }

    /// A public edit preserves old plaintext secret sources without performing a migration.
    func testPublicEditPreservesHistoricalPlaintextSecretsAndPresenceIndex() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: ["apiKey": "secure-fixture"])
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_volcano", plaintext: ["apiKey": "plaintext-fixture", "iamSecretAccessKey": "iam-fixture"],
            secure: ["apiKey": "secure-fixture"])
        let names = KeychainService.asrCredentialPresence(for: .volcano).secureFieldNames
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .volcano, values: ["resourceId": "new-resource"], editedSecureFields: [])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        let data = try Data(contentsOf: KeychainService.credentialsFileURL)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let group = try XCTUnwrap(dict["tf_asr_volcano"] as? [String: String])
        XCTAssertEqual(group["apiKey"], "plaintext-fixture")
        XCTAssertEqual(group["iamSecretAccessKey"], "iam-fixture")
        XCTAssertEqual(group["resourceId"], "new-resource")
        XCTAssertEqual(KeychainService.asrCredentialPresence(for: .volcano).secureFieldNames, names)
    }

    /// Public saves update already authorized values without losing the actual cached key.
    func testPublicEditUpdatesAuthorizedCachesWithoutSecureAccess() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "asr-fixture", "model": "old-model"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "llm-fixture", "model": "old-model"])
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .deepgram, values: ["model": "new-model", "apiKey": "ignored-asr"], editedSecureFields: [])
        try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["model": "new-model", "apiKey": "ignored-llm"], editedSecureFields: [])
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "asr-fixture")
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["model"], "new-model")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "llm-fixture")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["model"], "new-model")
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
    }

    /// Ordinary foreground use reuses successful authorization for both service categories.
    func testRepeatedAuthorizedUseDoesNotReadSecureStorage() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "asr-fixture"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "llm-fixture"])
        resetSecureAccessCounters()
        for _ in 0..<3 {
            XCTAssertNotNil(try KeychainService.loadASRConfigForUse(for: .deepgram))
            XCTAssertNotNil(try KeychainService.loadLLMCredentialsForUse(for: .deepseek))
        }
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// The first explicit use of an uncached provider reads only that group, once.
    func testCacheMissAuthorizesEachRequestedGroupOnce() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_deepgram", plaintext: [:], secure: ["apiKey": "asr-fixture"])
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_llm_deepseek", plaintext: ["model": "fixture-model"], secure: ["apiKey": "llm-fixture"])
        resetSecureAccessCounters()
        for _ in 0..<2 {
            XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "asr-fixture")
            XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "llm-fixture")
        }
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_deepgram", "tf_llm_deepseek"])
    }

    /// An explicit fresh check cannot silently fall back to a previously authorized value.
    func testFreshCheckDenialDoesNotUseForegroundCache() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "asr-fixture"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "llm-fixture"])
        KeychainService.secureReadErrorsForTesting = [
            "tf_asr_deepgram": .locked(errSecInteractionNotAllowed),
            "tf_llm_deepseek": .locked(errSecInteractionNotAllowed),
        ]
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .deepgram))
        XCTAssertThrowsError(try KeychainService.loadLLMCredentialsCheckingKeychain(for: .deepseek))
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .deepgram))
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .deepseek))
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsForUse(for: .deepgram))
        XCTAssertThrowsError(try KeychainService.loadLLMCredentialsForUse(for: .deepseek))
    }

    /// Editing a visible StepFun key preserves the hidden alternate key after one authorized read.
    func testPartialSecureEditPreservesUnseenStepFunKey() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfun", plaintext: ["region": "china"],
            secure: ["apiKey": "old-standard", "stepPlanApiKey": "unseen-plan"])
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .stepfun, values: ["region": "global", "apiKey": "new-standard", "stepPlanApiKey": "ignored-plan"],
            editedSecureFields: ["apiKey"])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_stepfun"])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, ["tf_asr_stepfun"])
        XCTAssertEqual(KeychainService.cachedASRCredentials(for: .stepfun)?["stepPlanApiKey"], "unseen-plan")
        XCTAssertEqual(KeychainService.loadSecureValuesForTesting(account: "tf_asr_stepfun"),
                       ["apiKey": "new-standard", "stepPlanApiKey": "unseen-plan"])
    }

    /// An unlocked vault preserves the latest alternate key instead of trusting an old process cache.
    func testPartialSecureEditPreservesLatestStepFunKeysFromTheUnlockedVault() throws {
        try KeychainService.saveASRCredentials(for: .stepfun,
            values: ["apiKey": "standard-fixture", "stepPlanApiKey": "plan-fixture"])
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .stepfun, values: ["apiKey": "replacement"], editedSecureFields: ["apiKey"])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_stepfun"])
        XCTAssertEqual(KeychainService.cachedASRCredentials(for: .stepfun)?["stepPlanApiKey"], "plan-fixture")
    }

    /// Incomplete presence metadata cannot prove that an unseen alternate key is absent.
    func testPartialSecureEditReadsAndPreservesKeyMissingFromPresenceIndex() throws {
        try KeychainService.saveASRCredentials(for: .stepfun, values: ["apiKey": "old-standard"])
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfun", plaintext: [:],
            secure: ["apiKey": "old-standard", "stepPlanApiKey": "unindexed-plan"])
        KeychainService.secureReadErrorsForTesting["tf_asr_stepfun"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsCheckingKeychain(for: .stepfun))
        KeychainService.secureReadErrorsForTesting = [:]
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .stepfun, values: ["apiKey": "replacement"], editedSecureFields: ["apiKey"])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_stepfun"])
        XCTAssertEqual(KeychainService.cachedASRCredentials(for: .stepfun)?["stepPlanApiKey"], "unindexed-plan")
    }

    /// A denied preservation read leaves both public metadata and every secret unchanged.
    func testPartialSecureEditDenialDoesNotWriteOrDelete() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfun", plaintext: ["region": "china"],
            secure: ["apiKey": "old-standard", "stepPlanApiKey": "unseen-plan"])
        let originalFile = try Data(contentsOf: KeychainService.credentialsFileURL)
        resetSecureAccessCounters()
        KeychainService.secureReadErrorsForTesting["tf_asr_stepfun"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.saveASRCredentialEdits(
            for: .stepfun, values: ["region": "global", "apiKey": "replacement"], editedSecureFields: ["apiKey"])) { error in
            XCTAssertEqual(error as? KeychainReadError, .locked(errSecInteractionNotAllowed))
        }
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalFile)
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .stepfun))
    }

    /// Historical IAM credentials remain in the secure group when the visible API key changes.
    func testPartialSecureEditPreservesHistoricalVolcanoIAMSecret() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_volcano", plaintext: ["authMode": "apiKey"],
            secure: ["apiKey": "old-key", "iamSecretAccessKey": "hidden-iam"])
        resetSecureAccessCounters()
        try KeychainService.saveASRCredentialEdits(
            for: .volcano, values: ["authMode": "apiKey", "apiKey": "replacement"], editedSecureFields: ["apiKey"])
        XCTAssertEqual(KeychainService.cachedASRCredentials(for: .volcano)?["iamSecretAccessKey"], "hidden-iam")
        XCTAssertEqual(KeychainService.loadSecureValuesForTesting(account: "tf_asr_volcano")["iamSecretAccessKey"], "hidden-iam")
    }

    /// A complete replacement uses known field-name metadata without retrieving an old secret.
    func testCompleteSecureReplacementDoesNotReadOldKeyWhenPresenceIsKnown() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["model": "fixture-model"])
        KeychainService.secureReadErrorsForTesting["tf_llm_deepseek"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadLLMCredentialsCheckingKeychain(for: .deepseek))
        resetSecureAccessCounters()
        try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["model": "fixture-model", "apiKey": "replacement"], editedSecureFields: ["apiKey"])
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.cachedLLMCredentials(for: .deepseek)?["apiKey"], "replacement")
    }

    /// Model metadata cannot be mistaken for a usable authenticated provider configuration.
    func testMissingKeyDoesNotBecomeValidAfterPublicEditOrAuthorizedRead() throws {
        try KeychainService.saveLLMCredentialEdits(for: .deepseek, values: ["model": "fixture-model"], editedSecureFields: [])
        try KeychainService.saveASRCredentialEdits(for: .deepgram, values: ["model": "fixture-model"], editedSecureFields: [])
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .deepseek))
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .deepgram))
        XCTAssertNil(try KeychainService.loadASRConfigForUse(for: .deepgram))
        XCTAssertNil(KeychainService.loadLLMProviderConfig(for: .deepseek))
        resetSecureAccessCounters()
        XCTAssertNil(try KeychainService.loadASRConfigForUse(for: .deepgram))
        XCTAssertNil(KeychainService.cachedLLMProviderConfig(for: .deepseek))
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// Deliberate clearing does not re-import an older flat key from the isolated defaults domain.
    func testClearedLLMKeyCannotBeRestoredByLegacyFallback() throws {
        KeychainService.credentialDefaultsForTesting.set("legacy-fixture", forKey: "tf_llmApiKey")
        try KeychainService.saveLLMCredentials(for: .doubao, values: ["apiKey": "current-fixture", "model": "fixture-model"])
        try KeychainService.saveLLMCredentialEdits(
            for: .doubao, values: ["apiKey": "", "model": "fixture-model"], editedSecureFields: ["apiKey"])
        resetSecureAccessCounters()
        let values = try KeychainService.loadLLMCredentialsCheckingKeychain(for: .doubao)
        XCTAssertNil(values?["apiKey"])
        XCTAssertFalse(KeychainService.secureReadAccountsForTesting.contains("tf_llmApiKey"))
        XCTAssertEqual(KeychainService.credentialDefaultsForTesting.string(forKey: "tf_llmApiKey"), "legacy-fixture")
        XCTAssertNil(KeychainService.loadLLMProviderConfig(for: .doubao))
    }

    /// A cleared key cannot return through the old grouped namespace or be copied into the new one.
    func testClearedKeyIsExcludedBeforeLegacyGroupedMigration() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "current-fixture", "model": "fixture-model"])
        try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["model": "fixture-model"], editedSecureFields: ["apiKey"])
        try KeychainService.seedLegacyGroupedValuesForTesting(account: "tf_llm_deepseek", values: ["apiKey": "legacy-fixture"])
        resetSecureAccessCounters()
        XCTAssertNil(try KeychainService.loadLLMCredentialsCheckingKeychain(for: .deepseek)?["apiKey"])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertNil(KeychainService.cachedLLMProviderConfig(for: .deepseek))
    }

    /// A selected legacy batch identity must invalidate a hot streaming cache before migration.
    func testSelectedLegacyStepFunMigrationRefreshesCachedModeAndKeys() throws {
        try KeychainService.saveASRCredentials(for: .stepfun, values: ["apiKey": "standard-fixture"])
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfunBatch", plaintext: ["accessMode": "stepPlan"], secure: ["apiKey": "plan-fixture"])
        KeychainService.credentialDefaultsForTesting.set("stepfunBatch", forKey: "tf_selectedASRProvider")
        let values = try XCTUnwrap(KeychainService.loadASRCredentialsForUse(for: .stepfun))
        XCTAssertEqual(values["recognitionMode"], "batch")
        XCTAssertEqual(values["stepPlanApiKey"], "plan-fixture")
        resetSecureAccessCounters()
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .stepfun)?["recognitionMode"], "batch")
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// An unresolved selected migration cannot reuse a previously authorized streaming key.
    func testSelectedLegacyStepFunMigrationDenialCannotUseHotCache() throws {
        try KeychainService.saveASRCredentials(for: .stepfun, values: ["apiKey": "streaming-fixture"])
        KeychainService.credentialDefaultsForTesting.set("stepfunBatch", forKey: "tf_selectedASRProvider")
        KeychainService.secureReadErrorsForTesting["tf_asr_stepfunBatch"] = .locked(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsForUse(for: .stepfun)) { error in
            XCTAssertEqual(error as? ASRProviderSelectionError, .pendingStepFunBatchMigration)
        }
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .stepfun))
    }

    /// Failed public persistence leaves the existing authorized values usable and unchanged.
    func testPublicEditFileFailureDoesNotMutateSecretsOrAuthorizedCache() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "fixture", "model": "old-model"])
        resetSecureAccessCounters()
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["model": "new-model"], editedSecureFields: []))
        XCTAssertEqual(KeychainService.cachedLLMCredentials(for: .deepseek)?["model"], "old-model")
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, [])
        XCTAssertEqual(KeychainService.secureDeleteAccountsForTesting, [])
    }

    /// A failed metadata commit after a secure write must not publish a successful cache entry.
    func testSecureEditFileFailureInvalidatesAuthorizedCacheAndKeepsSecretsOutOfJSON() throws {
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "old-fixture", "model": "old-model"])
        let originalFile = try Data(contentsOf: KeychainService.credentialsFileURL)
        KeychainService.failNextCredentialsFileSaveForTesting = true
        XCTAssertThrowsError(try KeychainService.saveLLMCredentialEdits(
            for: .deepseek, values: ["apiKey": "new-fixture", "model": "new-model"], editedSecureFields: ["apiKey"]))
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .deepseek))
        XCTAssertEqual(try Data(contentsOf: KeychainService.credentialsFileURL), originalFile)
        XCTAssertFalse(try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8).contains("new-fixture"))
    }

    /// A successful explicit migration must retire credentials cached before its public repair.
    func testExplicitMigrationInvalidatesPreviouslyAuthorizedValues() throws {
        try KeychainService.saveLLMCredentials(for: .minimaxCN, values: [
            "apiKey": "fixture", "model": "fixture-model", "baseURL": "https://api.minimax.chat/v1",
        ])
        XCTAssertNotNil(KeychainService.cachedLLMCredentials(for: .minimaxCN))
        KeychainService.migrateStoredCredentials()
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .minimaxCN))
        let values = try KeychainService.loadLLMCredentialsForUse(for: .minimaxCN)
        XCTAssertEqual(values?["baseURL"], "https://api.minimaxi.com/v1")
        XCTAssertEqual(values?["apiKey"], "fixture")
    }

    /// Resets instrumentation after fixture setup without changing the isolated credential data.
    private func resetSecureAccessCounters() {
        KeychainService.secureReadAccountsForTesting = []
        KeychainService.secureWriteAccountsForTesting = []
        KeychainService.secureDeleteAccountsForTesting = []
    }
}
