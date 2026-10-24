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
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: UUID().uuidString)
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
        let defaults = UserDefaults.standard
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
        let original = UserDefaults.standard.object(forKey: "tf_selectedASRProvider")
        defer { UserDefaults.standard.set(original, forKey: "tf_selectedASRProvider") }
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfunBatch", plaintext: ["accessMode": "standard"], secure: ["apiKey": "batch-fixture"])
        UserDefaults.standard.set("stepfunBatch", forKey: "tf_selectedASRProvider")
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
}
