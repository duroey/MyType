import Foundation
import XCTest
@testable import Type4Me

final class PrivateVaultIntegrationTests: XCTestCase {
    private var directory: URL!
    private var namespace: String!
    private var vault: PrivateDataVault!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mytype-vault-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        namespace = "mytype.vault.integration.\(UUID().uuidString)"
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: namespace, isolateDefaults: true)
        vault = PrivateVaultRegistry.vault(directory: directory, testing: true)
    }

    override func tearDownWithError() throws {
        try vault.unlock(allowInteraction: false)
        KeychainService.resetStorageAfterTesting()
        try FileManager.default.removeItem(at: directory)
    }

    /// Constructs a synthetic face without using or capturing any biometric information.
    private func profile(_ index: Int = 0) throws -> OwnerFaceProfile {
        var vector = [Float](repeating: 0, count: OwnerFaceSettings.dimension)
        vector[index] = 1
        return try OwnerFaceProfile(embeddings: [vector])
    }

    /// Builds the former 128-component format without decoding it as the new model.
    ///
    /// Args:
    ///   wrapped: Whether to use the encrypted-vault record envelope rather than the old keychain payload.
    /// Returns:
    ///   Synthetic legacy bytes containing no actual face information.
    private func previousFaceRecord(wrapped: Bool) throws -> Data {
        var vector = [Float](repeating: 0, count: 128)
        vector[0] = 1
        let oldProfile: [String: Any] = [
            "modelVersion": "opencv-sface-2021dec-v1", "embeddings": [vector],
        ]
        let object: [String: Any] = wrapped ? ["version": 1, "profile": oldProfile] : oldProfile
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Eight dense XS samples must fit their encrypted record rather than only sparse test vectors.
    func testDenseEdgeFaceEnrollmentFitsAndRoundTrips() throws {
        let samples = (0..<8).map { sample in
            (0..<512).map { index in
                Float(sin(Double(index + sample * 17) * 0.1234567))
            }
        }
        let original = try OwnerFaceProfile(embeddings: samples)
        let store = OwnerFaceProfileStore(vault: vault, legacy: .none)
        try store.save(original)
        let bytes = try XCTUnwrap(vault.load(namespace: OwnerFaceSettings.keychainService,
                                             account: OwnerFaceSettings.keychainAccount))
        XCTAssertGreaterThan(bytes.count, 32 * 1024)
        XCTAssertLessThanOrEqual(bytes.count, OwnerFaceSettings.maximumTemplateBytes)
        let reopened = try XCTUnwrap(store.load())
        XCTAssertEqual(reopened.embeddings.count, 8)
        for (actual, expected) in zip(reopened.embeddings, original.embeddings) {
            XCTAssertEqual(actual.count, 512)
            XCTAssertEqual(OwnerFaceProfile.similarity(actual, expected), 1, accuracy: 1e-6)
        }
    }

    /// Reading or a failed replacement preserves the former identity until explicit enrollment succeeds.
    func testPreviousFaceNeedsReenrollmentWithoutRewritingEncryptedRecord() throws {
        let previous = try previousFaceRecord(wrapped: true)
        try vault.save(previous, namespace: OwnerFaceSettings.keychainService,
                       account: OwnerFaceSettings.keychainAccount)
        let store = OwnerFaceProfileStore(vault: vault, legacy: .none)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(String(describing: error), "incompatibleModel")
        }
        XCTAssertEqual(try vault.load(namespace: OwnerFaceSettings.keychainService,
                                      account: OwnerFaceSettings.keychainAccount), previous)
        vault.lock()
        XCTAssertThrowsError(try store.save(profile()))
        try vault.unlock(allowInteraction: false)
        XCTAssertEqual(try vault.load(namespace: OwnerFaceSettings.keychainService,
                                      account: OwnerFaceSettings.keychainAccount), previous)
        try store.save(profile())
        XCTAssertEqual(try store.load(), try profile())
    }

    /// An incompatible old keychain item is neither imported nor deleted during a metadata refresh.
    func testPreviousKeychainFaceRemainsUntouchedUntilNewEnrollment() throws {
        let previous = try previousFaceRecord(wrapped: false)
        var deletions = 0
        let store = OwnerFaceProfileStore(vault: vault, legacy: .init(
            read: { previous }, delete: { deletions += 1 }
        ))
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(String(describing: error), "incompatibleModel")
        }
        XCTAssertEqual(deletions, 0)
        XCTAssertNil(try vault.load(namespace: OwnerFaceSettings.keychainService,
                                    account: OwnerFaceSettings.keychainAccount))
        try store.save(profile())
        XCTAssertEqual(try store.load(), try profile())
        XCTAssertEqual(deletions, 0)
    }

    /// Providers, application login tokens and face memory coexist in one encrypted document.
    func testProvidersTokensAndFaceShareEncryptedStorage() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: ["apiKey": "volcano-fixture-key"])
        try KeychainService.saveASRCredentials(for: .bailian, values: ["apiKey": "bailian-fixture-key"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "llm-fixture-key"])
        try KeychainService.save(key: "tf_githubIssueReporterCredential", value: "login-fixture-token")
        let faceStore = OwnerFaceProfileStore(vault: vault, legacy: .none)
        try faceStore.save(profile())
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .volcano)?["apiKey"], "volcano-fixture-key")
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .bailian)?["apiKey"], "bailian-fixture-key")
        XCTAssertEqual(try KeychainService.loadLLMCredentialsForUse(for: .deepseek)?["apiKey"], "llm-fixture-key")
        XCTAssertEqual(try KeychainService.loadCurrentScalarCheckingKeychain(key: "tf_githubIssueReporterCredential"),
                       "login-fixture-token")
        XCTAssertEqual(try faceStore.load(), try profile())
        let bytes = try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName))
        let diskText = String(decoding: bytes, as: UTF8.self)
        for secret in ["volcano-fixture-key", "bailian-fixture-key", "llm-fixture-key", "login-fixture-token", "embeddings"] {
            XCTAssertFalse(diskText.contains(secret))
        }
    }

    /// Locking the shared vault also removes access through already authorized provider caches.
    func testLockedVaultDoesNotAppearEmptyOrContinueUsingCachedSecrets() throws {
        try KeychainService.saveASRCredentials(for: .deepgram, values: ["apiKey": "asr-fixture-key"])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "llm-fixture-key"])
        XCTAssertNotNil(try KeychainService.loadASRCredentialsForUse(for: .deepgram))
        XCTAssertNotNil(try KeychainService.loadLLMCredentialsForUse(for: .deepseek))
        vault.lock()
        XCTAssertNil(KeychainService.cachedASRCredentials(for: .deepgram))
        XCTAssertNil(KeychainService.cachedLLMCredentials(for: .deepseek))
        XCTAssertThrowsError(try KeychainService.loadASRCredentialsForUse(for: .deepgram))
        XCTAssertTrue(KeychainService.asrCredentialPresence(for: .deepgram).secureFieldNames?.contains("apiKey") == true)
        XCTAssertThrowsError(try OwnerFaceProfileStore(vault: vault, legacy: .none).load())
        try vault.unlock(allowInteraction: false)
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "asr-fixture-key")
    }

    /// Existing private files move only after their authenticated encrypted replacement is durable.
    func testExistingLocalCredentialsMigrateAndRemainReadableAfterReopen() throws {
        let files = LocalCredentialFileStore(directory: directory)
        let original = try JSONEncoder().encode(["apiKey": "legacy-fixture-key"])
        try files.save(original, namespace: namespace + ".grouped", account: "tf_asr_deepgram")
        try KeychainService.migratePrivateStorageIntoVault()
        XCTAssertNil(try files.load(namespace: namespace + ".grouped", account: "tf_asr_deepgram"))
        XCTAssertEqual(try vault.load(namespace: namespace + ".grouped", account: "tf_asr_deepgram"), original)
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: namespace, isolateDefaults: true)
        XCTAssertEqual(try KeychainService.loadASRCredentialsForUse(for: .deepgram)?["apiKey"], "legacy-fixture-key")
    }

    /// Historical Volcano IAM secrets use the same secure field policy as the live credentials editor.
    func testHistoricalIAMSecretMigratesInsteadOfBlockingTheVault() throws {
        let metadata: [String: Any] = ["tf_asr_volcano": ["iamSecretAccessKey": "iam-fixture-secret", "appKey": "public-app"]]
        try LocalCredentialFileStore(directory: directory).writeFile(
            JSONSerialization.data(withJSONObject: metadata), named: "credentials.json")
        try KeychainService.migratePrivateStorageIntoVault()
        let text = try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("iam-fixture-secret"))
        let data = try XCTUnwrap(vault.load(namespace: namespace + ".grouped", account: "tf_asr_volcano"))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("iam-fixture-secret"))
    }

    /// A legacy face is imported once without giving that old item any new interactive permission.
    func testFaceMigrationAndExplicitForgetCannotResurrectOldIdentity() throws {
        let original = try profile()
        var reads = 0
        var deletes = 0
        let store = OwnerFaceProfileStore(vault: vault, legacy: .init(read: {
            reads += 1
            return try JSONEncoder().encode(original)
        }, delete: { deletes += 1 }))
        XCTAssertEqual(try store.load(), original)
        XCTAssertEqual(try store.load(), original)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(deletes, 1)
        try store.delete()
        XCTAssertNil(try store.load())
        XCTAssertEqual(reads, 1)
    }

    /// Refusing an old face item never prevents deliberate new enrollment under the shared key.
    func testOldFaceAuthorizationFailureDoesNotPromptOrOverwriteNewEnrollment() throws {
        var reads = 0
        let store = OwnerFaceProfileStore(vault: vault, legacy: .init(read: {
            reads += 1
            throw PrivateVaultKeyStoreError.interactionRequired
        }, delete: {}))
        XCTAssertThrowsError(try store.load())
        try store.save(profile(1))
        XCTAssertEqual(try store.load(), try profile(1))
        XCTAssertEqual(reads, 1)
    }

    /// A cached configuration cannot overwrite another process's newer unedited secret field.
    func testPartialSecretEditPreservesLatestVaultValuesInsteadOfStaleCache() throws {
        try KeychainService.saveASRCredentials(for: .stepfun,
            values: ["apiKey": "original-standard-key", "stepPlanApiKey": "original-plan-key"])
        _ = try KeychainService.loadASRCredentialsForUse(for: .stepfun)
        let otherProcessValues = ["apiKey": "other-process-standard-key", "stepPlanApiKey": "original-plan-key"]
        try vault.save(JSONEncoder().encode(otherProcessValues), namespace: namespace + ".grouped", account: "tf_asr_stepfun")
        try KeychainService.saveASRCredentialEdits(for: .stepfun,
            values: ["stepPlanApiKey": "new-plan-key"], editedSecureFields: ["stepPlanApiKey"])
        let actual = try KeychainService.loadASRCredentialsForUse(for: .stepfun)
        XCTAssertEqual(actual?["apiKey"], "other-process-standard-key")
        XCTAssertEqual(actual?["stepPlanApiKey"], "new-plan-key")
    }

    /// A failed legacy metadata commit retains plaintext for retry and cannot announce migration success.
    func testFailedFlatAndAliyunMetadataMigrationsRemainVisible() throws {
        let fixtures: [[String: Any]] = [
            ["tf_llmApiKey": "flat-fixture-secret", "tf_llmModel": "fixture-model"],
            ["tf_accessKey": "flat-fixture-secret", "tf_appKey": "fixture-app"],
            ["tf_asr_aliyun": ["apiKey": "flat-fixture-secret"]],
        ]
        for metadata in fixtures {
            try LocalCredentialFileStore(directory: directory).writeFile(
                JSONSerialization.data(withJSONObject: metadata), named: "credentials.json")
            KeychainService.failNextCredentialsFileSaveForTesting = true
            XCTAssertThrowsError(try KeychainService.migratePrivateStorageIntoVault())
            let text = try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8)
            XCTAssertTrue(text.contains("flat-fixture-secret"))
            try KeychainService.migratePrivateStorageIntoVault()
        }
    }

    /// An obsolete provider that cannot save its replacement remains an incomplete migration.
    func testFailedLegacyStepFunWriteCannotReportMigrationSuccess() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfunBatch", plaintext: ["apiKey": "old-batch-key"], secure: [:])
        KeychainService.failNextSecureSaveAccountForTesting = "tf_asr_stepfun"
        XCTAssertThrowsError(try KeychainService.migratePrivateStorageIntoVault())
        let text = try String(contentsOf: KeychainService.credentialsFileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("old-batch-key"))
        try KeychainService.migratePrivateStorageIntoVault()
    }
}
