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

    /// Checks a fresh install receives the dedicated JEV key used by the intent classifier.
    func testImportsTypeSafeCredentialIntoEmptyStorage() throws {
        let payload = try payloadWithTypeSafeKey("test-typesafe-key")

        let outcome = try BundledCredentialBootstrap.importPayload(payload)

        XCTAssertEqual(outcome, .completed(asrImported: true, llmImported: true, typesafeImported: true))
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "test-typesafe-key")
    }

    /// Keeps a user's dedicated JEV credential when installing another beta payload.
    func testPreservesExistingTypeSafeCredential() throws {
        try KeychainService.save(key: "tf_typesafeAPIKey", value: "existing-typesafe-key")

        _ = try BundledCredentialBootstrap.importPayload(payloadWithTypeSafeKey("test-typesafe-key"))

        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "existing-typesafe-key")
    }

    /// Treats an unreadable JEV item as an error rather than permission to overwrite it.
    func testLockedTypeSafeCredentialDoesNotWriteOrMarkImported() throws {
        KeychainService.secureReadErrorsForTesting["tf_typesafeAPIKey"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        XCTAssertThrowsError(try BundledCredentialBootstrap.importPayload(
            payloadWithTypeSafeKey("test-typesafe-key")
        )) { error in
            XCTAssertEqual(error as? KeychainReadError, .locked(errSecInteractionNotAllowed))
        }

        XCTAssertTrue(KeychainService.secureWriteAccountsForTesting.isEmpty)
        XCTAssertNil(UserDefaults.standard.object(forKey: BundledCredentialBootstrap.importMarkerKey))
    }

    /// Rejects malformed header credentials before writing any provider configuration.
    func testRejectsInvalidTypeSafeCredentialBeforeWriting() throws {
        for key in ["", "   ", "key\r\nheader", "非ASCII密钥", String(repeating: "k", count: 4097)] {
            resetSecureStorageAccessCounters()

            XCTAssertThrowsError(try BundledCredentialBootstrap.importPayload(payloadWithTypeSafeKey(key)))

            XCTAssertTrue(KeychainService.secureWriteAccountsForTesting.isEmpty)
            XCTAssertNil(UserDefaults.standard.object(forKey: BundledCredentialBootstrap.importMarkerKey))
        }
    }

    /// Imports a missing JEV credential independently without changing existing provider choices.
    func testExistingProviderSelectionsStillImportMissingTypeSafeCredential() throws {
        KeychainService.selectedASRProvider = .doubaoOffline
        KeychainService.selectedLLMProvider = .ollama
        KeychainService.secureReadErrorsForTesting["tf_asr_volcano"] = .locked(errSecInteractionNotAllowed)
        KeychainService.secureReadErrorsForTesting["tf_llm_doubao"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        _ = try BundledCredentialBootstrap.importPayload(payloadWithTypeSafeKey("test-typesafe-key"))

        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, ["tf_typesafeAPIKey"])
        XCTAssertEqual(KeychainService.secureWriteAccountsForTesting, ["tf_typesafeAPIKey"])
        XCTAssertEqual(KeychainService.selectedASRProvider, .doubaoOffline)
        XCTAssertEqual(KeychainService.selectedLLMProvider, .ollama)
    }

    /// Leaves a failed secure write retryable instead of marking a partial import complete.
    func testTypeSafeWriteFailureRemainsRetryable() throws {
        let payload = try payloadWithTypeSafeKey("test-typesafe-key")
        KeychainService.failNextSecureSaveAccountForTesting = "tf_typesafeAPIKey"

        XCTAssertThrowsError(try BundledCredentialBootstrap.importPayload(payload))
        XCTAssertNil(UserDefaults.standard.object(forKey: BundledCredentialBootstrap.importMarkerKey))

        _ = try BundledCredentialBootstrap.importPayload(payload)
        XCTAssertEqual(KeychainService.load(key: "tf_typesafeAPIKey"), "test-typesafe-key")
    }

    /// Repeated launches do not re-read or recreate a previously imported JEV key.
    func testRepeatedPayloadDoesNotReadTypeSafeCredential() throws {
        let payload = try payloadWithTypeSafeKey("test-typesafe-key")
        _ = try BundledCredentialBootstrap.importPayload(payload)
        KeychainService.secureReadErrorsForTesting["tf_typesafeAPIKey"] = .locked(errSecInteractionNotAllowed)
        resetSecureStorageAccessCounters()

        XCTAssertEqual(try BundledCredentialBootstrap.importPayload(payload), .alreadyImported)
        assertNoSecureStorageAccess()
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

        let payload = try JSONDecoder().decode(
            BundledCredentialPayload.self, from: Data(contentsOf: URL(fileURLWithPath: path))
        )
        _ = try BundledCredentialBootstrap.importPayload(payload)

        XCTAssertEqual(KeychainService.selectedASRProvider, payload.asrProvider)
        XCTAssertEqual(KeychainService.selectedLLMProvider, payload.llmProvider)
        XCTAssertNotNil(KeychainService.loadASRConfig(for: payload.asrProvider))
        XCTAssertNotNil(KeychainService.loadLLMProviderConfig(for: payload.llmProvider))
        if payload.typesafeAPIKey != nil {
            XCTAssertNotNil(KeychainService.load(key: "tf_typesafeAPIKey"))
        }
        XCTAssertNotNil(UserDefaults.standard.string(forKey: BundledCredentialBootstrap.importMarkerKey))
    }

    /// Decodes an optional JEV credential using the public, backward-compatible payload format.
    ///
    /// Args:
    ///   key: Synthetic credential to place in the import payload.
    ///
    /// Returns:
    ///   A decoded first-use payload carrying the dedicated TypeSafe credential.
    ///
    /// Throws:
    ///   Encoding or decoding errors if the fixture cannot be constructed.
    private func payloadWithTypeSafeKey(_ key: String) throws -> BundledCredentialPayload {
        let data = try JSONEncoder().encode(makePayload(id: "typesafe-payload"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["typesafeAPIKey"] = key
        return try JSONDecoder().decode(
            BundledCredentialPayload.self, from: JSONSerialization.data(withJSONObject: object)
        )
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
