import XCTest
@testable import Type4Me

final class VolcHotwordSyncManagerTests: XCTestCase {
    private var storageDirectory: URL!
    private var storageNamespace: String!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!

    /// Isolate both credential storage and synchronization preferences from the user's profile.
    override func setUpWithError() throws {
        try super.setUpWithError()
        let identifier = UUID().uuidString
        storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mytype-hotword-sync-tests-\(identifier)", isDirectory: true)
        storageNamespace = "com.mytype.hotword-sync-tests.\(identifier)"
        defaultsSuite = "\(storageNamespace!).defaults"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        KeychainService.useIsolatedStorageForTesting(directory: storageDirectory, namespace: storageNamespace)
        XCTAssertTrue(KeychainService.isUsingTestStorage)
    }

    /// Remove only this test's temporary profile and preference suite.
    override func tearDownWithError() throws {
        KeychainService.resetStorageAfterTesting()
        if let defaultsSuite { defaults?.removePersistentDomain(forName: defaultsSuite) }
        if let storageDirectory { try FileManager.default.removeItem(at: storageDirectory) }
        try super.tearDownWithError()
    }

    /// Selecting an offline provider leaves cloud updates pending without touching secure storage.
    func testOfflineSelectionSkipsCredentialAccessAndPreservesDirtyState() {
        defaults.set(true, forKey: "tf_volcHotwordsDirty")

        VolcHotwordSyncManager.syncIfNeeded(selectedProvider: .doubaoOffline, defaults: defaults)

        XCTAssertTrue(defaults.bool(forKey: "tf_volcHotwordsDirty"))
        XCTAssertNil(defaults.string(forKey: "tf_volcBoostingTableID"))
        assertNoSecureStorageAccess()
    }

    /// An unchanged cloud table can be checked without reading any provider's credentials.
    func testCurrentTableNeedsNoCredentialAccess() {
        defaults.set("existing-table", forKey: "tf_volcBoostingTableID")
        defaults.set(HotwordStorage.builtinVersion, forKey: "tf_volcBuiltinVersion")
        defaults.set(false, forKey: "tf_volcHotwordsDirty")

        VolcHotwordSyncManager.syncIfNeeded(selectedProvider: .volcano, defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: "tf_volcBoostingTableID"), "existing-table")
        XCTAssertFalse(defaults.bool(forKey: "tf_volcHotwordsDirty"))
        assertNoSecureStorageAccess()
    }

    /// Pending updates wait for explicit credential authorization instead of prompting in the background.
    func testPendingCloudUpdateWithoutAuthorizedCacheIsDeferred() {
        defaults.set("existing-table", forKey: "tf_volcBoostingTableID")
        defaults.set("previous-version", forKey: "tf_volcBuiltinVersion")
        defaults.set(true, forKey: "tf_volcHotwordsDirty")
        XCTAssertNil(VolcBoostingTableManager.shared.cachedCredentials())

        VolcHotwordSyncManager.syncIfNeeded(selectedProvider: .volcano, defaults: defaults)

        XCTAssertTrue(defaults.bool(forKey: "tf_volcHotwordsDirty"))
        XCTAssertEqual(defaults.string(forKey: "tf_volcBuiltinVersion"), "previous-version")
        assertNoSecureStorageAccess()
    }

    /// Presence metadata answers the availability check without retrieving the stored IAM secret.
    func testCloudAvailabilityUsesMetadataOnly() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: iamFixture)
        resetSecureStorageAccessCounters()

        XCTAssertTrue(VolcHotwordSyncManager.isCloudEnabled)

        assertNoSecureStorageAccess()
    }

    /// Historical plaintext IAM fields can be described without triggering their secure migration.
    func testLegacyIAMAvailabilityDoesNotMigrateOrAuthorizeCredentials() throws {
        let payload = try JSONSerialization.data(withJSONObject: ["tf_asr_volcano": iamFixture])
        try payload.write(to: KeychainService.credentialsFileURL, options: .atomic)

        XCTAssertTrue(VolcHotwordSyncManager.isCloudEnabled)
        XCTAssertNil(VolcBoostingTableManager.shared.cachedCredentials())

        assertNoSecureStorageAccess()
    }

    /// A background credential lookup uses only a successful explicit load in this process.
    func testIAMCacheRequiresExplicitLoadAndDoesNotReadAgain() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: iamFixture)
        // Reopening this isolated profile models a new process with persisted credentials but no authorization cache.
        KeychainService.useIsolatedStorageForTesting(directory: storageDirectory, namespace: storageNamespace)
        XCTAssertNil(VolcBoostingTableManager.shared.cachedCredentials())
        assertNoSecureStorageAccess()

        _ = try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano)
        resetSecureStorageAccessCounters()
        let credentials = try XCTUnwrap(VolcBoostingTableManager.shared.cachedCredentials())

        XCTAssertEqual(credentials.appID, "123456")
        XCTAssertEqual(credentials.accessKeyId, "test-iam-ak")
        XCTAssertEqual(credentials.secretAccessKey, "test-iam-sk")
        assertNoSecureStorageAccess()
    }

    private var iamFixture: [String: String] {
        ["appKey": "123456", "iamAccessKeyId": "test-iam-ak", "iamSecretAccessKey": "test-iam-sk"]
    }

    /// Reset only the isolated store's instrumentation after an explicit setup or credential load.
    private func resetSecureStorageAccessCounters() {
        KeychainService.secureReadAccountsForTesting = []
        KeychainService.secureWriteAccountsForTesting = []
        KeychainService.secureDeleteAccountsForTesting = []
    }

    /// Check reads and mutations together so a skipped sync cannot trigger a hidden migration.
    private func assertNoSecureStorageAccess(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(KeychainService.secureReadAccountsForTesting.isEmpty, file: file, line: line)
        XCTAssertTrue(KeychainService.secureWriteAccountsForTesting.isEmpty, file: file, line: line)
        XCTAssertTrue(KeychainService.secureDeleteAccountsForTesting.isEmpty, file: file, line: line)
    }
}
