import XCTest
import Security
@testable import Type4Me

final class BundledCredentialBootstrapTests: XCTestCase {
    private let defaultsKeys = [
        "tf_selectedASRProvider",
        "tf_selectedLLMProvider",
        BundledCredentialBootstrap.importMarkerKey,
    ]
    private var originalDefaults: [String: Any] = [:]
    private var storageDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()

        for key in defaultsKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                originalDefaults[key] = value
            }
            UserDefaults.standard.removeObject(forKey: key)
        }

        storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mytype-bootstrap-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
        KeychainService.useIsolatedStorageForTesting(
            directory: storageDirectory,
            namespace: "com.mytype.bootstrap-tests.\(UUID().uuidString)"
        )
    }

    override func tearDownWithError() throws {
        KeychainService.resetStorageAfterTesting()
        if let storageDirectory {
            try? FileManager.default.removeItem(at: storageDirectory)
        }

        for key in defaultsKeys {
            if let value = originalDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        originalDefaults.removeAll()

        try super.tearDownWithError()
    }

    func testImportsCredentialsIntoEmptyStorage() throws {
        let payload = makePayload(id: "payload-a")

        let outcome = try BundledCredentialBootstrap.importPayload(payload)

        XCTAssertEqual(outcome, .completed(asrImported: true, llmImported: true))
        XCTAssertEqual(KeychainService.selectedASRProvider, .volcano)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .doubao)
        XCTAssertEqual(
            KeychainService.loadASRCredentials(for: .volcano)?["apiKey"],
            "test-asr-key"
        )
        XCTAssertEqual(
            KeychainService.loadLLMCredentials(for: .doubao)?["apiKey"],
            "test-llm-key"
        )
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: BundledCredentialBootstrap.importMarkerKey),
            "payload-a"
        )
    }

    func testPreservesExistingCredentialsAndSelections() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: [
            "apiKey": "existing-asr-key",
            "resourceId": VolcanoASRConfig.resourceIdSeedASR,
        ])
        try KeychainService.saveLLMCredentials(for: .doubao, values: [
            "apiKey": "existing-llm-key",
            "model": "existing-model",
            "baseURL": LLMProvider.doubao.defaultBaseURL,
        ])
        KeychainService.selectedASRProvider = .volcano
        KeychainService.selectedLLMProvider = .doubao

        let outcome = try BundledCredentialBootstrap.importPayload(makePayload(id: "payload-b"))

        XCTAssertEqual(outcome, .completed(asrImported: false, llmImported: false))
        XCTAssertEqual(
            KeychainService.loadASRCredentials(for: .volcano)?["apiKey"],
            "existing-asr-key"
        )
        XCTAssertEqual(
            KeychainService.loadLLMCredentials(for: .doubao)?["apiKey"],
            "existing-llm-key"
        )
    }

    /// Existing selections bypass even unavailable cloud credentials during startup import.
    func testOfflineAndLLMSelectionsDoNotAccessSecureStorage() throws {
        KeychainService.selectedASRProvider = .doubaoOffline
        KeychainService.selectedLLMProvider = .ollama
        KeychainService.secureReadErrorsForTesting["tf_asr_volcano"] = .locked(errSecInteractionNotAllowed)
        KeychainService.secureReadErrorsForTesting["tf_llm_doubao"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        let outcome = try BundledCredentialBootstrap.importPayload(makePayload(id: "selected-offline"))

        XCTAssertEqual(outcome, .completed(asrImported: false, llmImported: false))
        XCTAssertEqual(KeychainService.selectedASRProvider, .doubaoOffline)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .ollama)
        assertNoSecureStorageAccess()
    }

    /// Non-secret presence metadata protects saved configuration even when no provider was selected.
    func testExistingMetadataSkipsSecureReadsWithoutSelections() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: ["apiKey": "existing-asr-key"])
        try KeychainService.saveLLMCredentials(for: .doubao, values: ["apiKey": "existing-llm-key"])
        KeychainService.secureReadErrorsForTesting["tf_asr_volcano"] = .locked(errSecInteractionNotAllowed)
        KeychainService.secureReadErrorsForTesting["tf_llm_doubao"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        let outcome = try BundledCredentialBootstrap.importPayload(makePayload(id: "existing-metadata"))

        XCTAssertEqual(outcome, .completed(asrImported: false, llmImported: false))
        assertNoSecureStorageAccess()
    }

    /// A denied old credential read leaves its value untouched and does not mark the payload imported.
    func testCredentialReadFailureDoesNotOverwriteOrMarkImported() throws {
        try KeychainService.seedLegacyGroupedValuesForTesting(
            account: "tf_asr_volcano", values: ["apiKey": "existing-asr-key"]
        )
        KeychainService.secureReadErrorsForTesting["tf_asr_volcano"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        XCTAssertThrowsError(try BundledCredentialBootstrap.importPayload(makePayload(id: "denied-import"))) { error in
            XCTAssertEqual(error as? KeychainReadError, .locked(errSecInteractionNotAllowed))
        }

        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_asr_volcano"])
        XCTAssertTrue(KeychainService.secureWriteAccountsForTesting.isEmpty)
        XCTAssertTrue(KeychainService.secureDeleteAccountsForTesting.isEmpty)
        XCTAssertNil(UserDefaults.standard.object(forKey: BundledCredentialBootstrap.importMarkerKey))
        KeychainService.secureReadErrorsForTesting = [:]
        XCTAssertEqual(
            try KeychainService.loadASRCredentialsCheckingKeychain(for: .volcano)?["apiKey"],
            "existing-asr-key"
        )
    }

    func testSkipsPreviouslyImportedPayload() throws {
        let payload = makePayload(id: "payload-c")
        _ = try BundledCredentialBootstrap.importPayload(payload)

        let outcome = try BundledCredentialBootstrap.importPayload(payload)

        XCTAssertEqual(outcome, .alreadyImported)
    }

    func testRejectsUnsupportedSchemaBeforeWritingCredentials() throws {
        let payload = makePayload(id: "payload-d", schemaVersion: 99)

        XCTAssertThrowsError(try BundledCredentialBootstrap.importPayload(payload)) { error in
            XCTAssertEqual(
                error as? BundledCredentialBootstrapError,
                .unsupportedSchema(99)
            )
        }
        XCTAssertNil(KeychainService.loadASRCredentials(for: .volcano))
        XCTAssertNil(KeychainService.loadLLMCredentials(for: .doubao))
    }

    func testImportsExternalPayloadWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment[
            "MYTYPE_BUNDLED_CREDENTIALS_TEST_FILE"
        ] else {
            throw XCTSkip("No external bundled credential payload supplied")
        }

        let outcome = try BundledCredentialBootstrap.importPayload(
            at: URL(fileURLWithPath: path)
        )

        XCTAssertEqual(outcome, .completed(asrImported: true, llmImported: true))
        XCTAssertNotNil(KeychainService.loadASRConfig(for: .volcano))
        XCTAssertNotNil(KeychainService.loadLLMProviderConfig(for: .doubao))
    }

    /// Creates a valid payload containing test-only credentials.
    ///
    /// Args:
    ///   id: Stable identifier used to make imports idempotent.
    ///   schemaVersion: Payload schema version to exercise.
    ///
    /// Returns:
    ///   A credential payload that can initialize the default ASR and LLM providers.
    private func makePayload(
        id: String,
        schemaVersion: Int = BundledCredentialPayload.currentSchemaVersion
    ) -> BundledCredentialPayload {
        BundledCredentialPayload(
            schemaVersion: schemaVersion,
            payloadID: id,
            asrProvider: .volcano,
            asrCredentials: [
                "apiKey": "test-asr-key",
                "resourceId": VolcanoASRConfig.resourceIdSeedASR,
            ],
            llmProvider: .doubao,
            llmCredentials: [
                "apiKey": "test-llm-key",
                "model": "test-model",
                "baseURL": LLMProvider.doubao.defaultBaseURL,
            ]
        )
    }

    /// Reset isolated secure-storage instrumentation after fixture setup.
    private func resetSecureStorageAccessCounters() {
        KeychainService.secureReadAccountsForTesting = []
        KeychainService.secureWriteAccountsForTesting = []
        KeychainService.secureDeleteAccountsForTesting = []
    }

    /// Check that a skipped import performs neither reads nor secure migrations.
    private func assertNoSecureStorageAccess(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(KeychainService.secureReadAccountsForTesting.isEmpty, file: file, line: line)
        XCTAssertTrue(KeychainService.secureWriteAccountsForTesting.isEmpty, file: file, line: line)
        XCTAssertTrue(KeychainService.secureDeleteAccountsForTesting.isEmpty, file: file, line: line)
    }
}
