import Security
import XCTest
@testable import Type4Me

@MainActor
final class CredentialPresencePresentationTests: XCTestCase {
    private var directory: URL!
    private var originalASR: ASRProvider!
    private var originalLLM: LLMProvider!

    /// Isolate all synthetic credential fixtures from the user's login keychain.
    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mytype-presence-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        KeychainService.useIsolatedStorageForTesting(directory: directory, namespace: "com.mytype.tests.\(UUID().uuidString)")
        guard KeychainService.isUsingTestStorage else {
            throw XCTSkip("Presence tests require isolated credential storage")
        }
        originalASR = KeychainService.selectedASRProvider
        originalLLM = KeychainService.selectedLLMProvider
    }

    /// Restore selection and remove only this test's disposable storage.
    override func tearDownWithError() throws {
        if let originalASR { KeychainService.selectedASRProvider = originalASR }
        if let originalLLM { KeychainService.selectedLLMProvider = originalLLM }
        KeychainService.resetStorageAfterTesting()
        if let directory { try FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    /// Menus and list helpers must not retrieve secrets even when repeated after a lock.
    func testRepeatedMenuAndListSummariesPerformZeroSecretReads() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: ["apiKey": "synthetic-asr-key"])
        try KeychainService.saveASRCredentials(for: .doubaoOffline, values: [
            "runtimeDirectory": directory.appendingPathComponent("not-installed").path,
        ])
        try KeychainService.saveLLMCredentials(for: .deepseek, values: ["apiKey": "synthetic-llm-key"])
        KeychainService.secureReadErrorsForTesting["tf_asr_volcano"] = .locked(errSecInteractionNotAllowed)
        KeychainService.secureReadErrorsForTesting["tf_llm_deepseek"] = .locked(errSecInteractionNotAllowed)
        KeychainService.secureReadAccountsForTesting = []

        for _ in 0..<3 {
            _ = MenuBarASRProviderAvailability.configuredItems()
            _ = MenuBarLLMProviderAvailability.configuredItems()
            for provider in ASRProvider.allCases { _ = ModelSettingsHelpers.credentialSummary(for: provider) }
            for provider in LLMProvider.allCases { _ = ModelSettingsHelpers.credentialSummary(for: provider) }
        }

        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano).status, .configured)
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: LLMProvider.deepseek).status, .configured)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// Save/delete metadata changes presence without requiring another secret read.
    func testSavedAndRemovedKeysUpdateKnownStatus() throws {
        try KeychainService.saveLLMCredentials(for: .openai, values: ["apiKey": "synthetic-key"])
        KeychainService.secureReadAccountsForTesting = []
        let saved = ModelSettingsHelpers.credentialSummary(for: LLMProvider.openai)
        XCTAssertEqual(saved.status, .configured)
        XCTAssertTrue(saved.canSelect)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])

        try KeychainService.saveLLMCredentials(for: .openai, values: [:])
        KeychainService.secureReadAccountsForTesting = []
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: LLMProvider.openai).status, .missing)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// A legacy saved group with uninspected keys stays selectable and visibly unknown.
    func testLegacyUnknownPresenceIsNotMissing() {
        let snapshot = llmSnapshot(for: .openai, secureFields: nil, stored: true)
        let summary = ModelSettingsHelpers.credentialSummary(for: LLMProvider.openai, snapshot: snapshot)
        XCTAssertEqual(summary.status, .unknown)
        XCTAssertTrue(summary.hasStoredConfiguration)
        XCTAssertTrue(summary.canSelect)

        let absent = ModelSettingsHelpers.credentialSummary(
            for: LLMProvider.openai, snapshot: llmSnapshot(for: .openai, secureFields: nil, stored: false)
        )
        XCTAssertEqual(absent.status, .unknown)
        XCTAssertFalse(absent.canSelect)

        let missing = ModelSettingsHelpers.credentialSummary(
            for: LLMProvider.openai, snapshot: llmSnapshot(for: .openai, secureFields: [], stored: true)
        )
        XCTAssertEqual(missing.status, .missing)
        XCTAssertFalse(missing.canSelect)
    }

    /// Legacy saved settings remain in the menu without inspecting their existing secure group.
    func testLegacyUnknownSavedProviderRemainsInMenu() throws {
        try KeychainService.seedLegacyASRCredentialsForTesting(
            storageKey: "tf_asr_stepfun",
            plaintext: ["recognitionMode": "streaming", "region": "china"],
            secure: ["apiKey": "synthetic-legacy-key"]
        )
        KeychainService.secureReadAccountsForTesting = []
        let item = try XCTUnwrap(MenuBarASRProviderAvailability.configuredItems().first { $0.provider == .stepfun })
        XCTAssertEqual(item.credentialStatus, .unknown)
        XCTAssertTrue(item.title.contains(L("待验证", "Not checked")))
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// Existing menu values and floating alerts update unchecked wording in both languages.
    func testUnknownMenuAndFloatingTitlesUseNotCheckedLabelInBothLanguages() throws {
        let previousLanguage = UserDefaults.standard.object(forKey: "tf_language")
        defer {
            if let previousLanguage {
                UserDefaults.standard.set(previousLanguage, forKey: "tf_language")
            } else {
                UserDefaults.standard.removeObject(forKey: "tf_language")
            }
        }
        let asr = MenuBarASRProviderItem(provider: .volcano, credentialStatus: .unknown)
        let llm = MenuBarLLMProviderItem(provider: .openai, credentialStatus: .unknown)
        for (language, unchecked) in [("zh", "待验证"), ("en", "Not checked")] {
            UserDefaults.standard.set(language, forKey: "tf_language")
            let asrAlert = try XCTUnwrap(FloatingModelAlertContent.make(for: .asr, status: .unknown))
            let llmAlert = try XCTUnwrap(FloatingModelAlertContent.make(for: .llm, status: .unknown))
            for title in [asr.title, llm.title, asrAlert.title, llmAlert.title] {
                XCTAssertTrue(title.contains(unchecked))
                XCTAssertFalse(title.contains(L("未配置", "Not configured")))
                XCTAssertFalse(title.contains(L("需配置", "Configure")))
            }
            XCTAssertEqual(asrAlert.subtitle, L(
                "使用模型时会验证已保存的凭据", "Saved credentials will be checked when the model is used"
            ))
            XCTAssertEqual(llmAlert.subtitle, asrAlert.subtitle)
        }
        XCTAssertFalse(llm.isConfigured)
    }

    /// Only known missing credentials ask for configuration; configured providers have no alert.
    func testFloatingAlertsDistinguishKnownMissingFromConfigured() throws {
        for category in ModelCategory.allCases {
            XCTAssertNil(FloatingModelAlertContent.make(for: category, status: .configured))
            let missing = try XCTUnwrap(FloatingModelAlertContent.make(for: category, status: .missing))
            XCTAssertTrue(missing.title.contains(L("需配置", "Configure")))
            XCTAssertFalse(missing.title.contains(L("待验证", "Not checked")))
        }
    }

    /// A selected provider remains visible even when its required key is known to be absent.
    func testCurrentMissingProvidersRemainInMenus() throws {
        KeychainService.selectedASRProvider = .openai
        KeychainService.selectedLLMProvider = .openai
        try KeychainService.saveASRCredentials(for: .openai, values: [:])
        try KeychainService.saveLLMCredentials(for: .openai, values: [:])
        KeychainService.secureReadAccountsForTesting = []

        let asr = try XCTUnwrap(MenuBarASRProviderAvailability.configuredItems().first { $0.provider == .openai })
        let llm = try XCTUnwrap(MenuBarLLMProviderAvailability.configuredItems().first { $0.provider == .openai })
        XCTAssertEqual(asr.credentialStatus, .missing)
        XCTAssertEqual(llm.credentialStatus, .missing)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// An explicit Volcano authentication choice must not fall back to the other saved key.
    func testVolcanoExplicitAuthenticationUsesItsOwnRequiredFields() {
        let legacyKeys: Set<String> = ["accessKey"]
        let explicitlyAPI = CredentialPresenceSnapshot(
            values: ["authMode": VolcanoASRConfig.authModeAPIKey, "appKey": "test-app"],
            secureFieldNames: legacyKeys, hasStoredConfiguration: true
        )
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: explicitlyAPI).status, .missing)

        let explicitlyLegacy = CredentialPresenceSnapshot(
            values: ["authMode": VolcanoASRConfig.authModeLegacy, "appKey": "test-app"],
            secureFieldNames: legacyKeys, hasStoredConfiguration: true
        )
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: explicitlyLegacy).status, .configured)

        let unknownLegacy = CredentialPresenceSnapshot(
            values: ["authMode": VolcanoASRConfig.authModeLegacy, "appKey": "test-app"],
            secureFieldNames: nil, hasStoredConfiguration: true
        )
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: unknownLegacy).status, .unknown)
    }

    /// Old Volcano groups infer valid legacy authentication without fabricating secret values.
    func testVolcanoMissingAuthModeRetainsLegacyInference() {
        let legacy = CredentialPresenceSnapshot(
            values: ["appKey": "test-app"], secureFieldNames: ["accessKey"], hasStoredConfiguration: true
        )
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: legacy).status, .configured)

        let api = CredentialPresenceSnapshot(values: [:], secureFieldNames: ["apiKey"], hasStoredConfiguration: true)
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: api).status, .configured)

        let missingApp = CredentialPresenceSnapshot(
            values: ["authMode": VolcanoASRConfig.authModeLegacy], secureFieldNames: nil, hasStoredConfiguration: true
        )
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: missingApp).status, .missing)
    }

    /// Snapshot defaults must not turn a real saved legacy Volcano group into API-key mode.
    func testSavedVolcanoLegacyGroupKeepsMetadataOnlyAuthenticationInference() throws {
        try KeychainService.saveASRCredentials(for: .volcano, values: [
            "appKey": "synthetic-app", "accessKey": "synthetic-access-token",
        ])
        KeychainService.secureReadAccountsForTesting = []
        let snapshot = KeychainService.asrCredentialPresence(for: .volcano)
        XCTAssertNil(snapshot.values["accessKey"])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.volcano, snapshot: snapshot).status, .configured)
        XCTAssertEqual(KeychainService.secureReadAccountsForTesting, [])
    }

    /// StepFun's active mode decides whether the standard or Step Plan key is required.
    func testStepFunPresenceFollowsRecognitionAndAccessModes() {
        let streaming = stepFunSnapshot(mode: .streaming, access: .stepPlan, secureFields: ["apiKey"])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.stepfun, snapshot: streaming).status, .configured)

        let standardBatch = stepFunSnapshot(mode: .batch, access: .standard, secureFields: ["apiKey"])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.stepfun, snapshot: standardBatch).status, .configured)

        let missingPlan = stepFunSnapshot(mode: .batch, access: .stepPlan, secureFields: ["apiKey"])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.stepfun, snapshot: missingPlan).status, .missing)

        let plan = stepFunSnapshot(mode: .batch, access: .stepPlan, secureFields: ["stepPlanApiKey"])
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.stepfun, snapshot: plan).status, .configured)

        let unknown = stepFunSnapshot(mode: .batch, access: .stepPlan, secureFields: nil)
        XCTAssertEqual(ModelSettingsHelpers.credentialSummary(for: ASRProvider.stepfun, snapshot: unknown).status, .unknown)
    }

    /// Zero credentials do not bypass validation of the local Doubao installation.
    func testDoubaoOfflinePresenceStillRequiresAnInstalledRuntime() {
        let snapshot = CredentialPresenceSnapshot(
            values: ["runtimeDirectory": directory.appendingPathComponent("not-installed").path],
            secureFieldNames: [], hasStoredConfiguration: true
        )
        let summary = ModelSettingsHelpers.credentialSummary(for: ASRProvider.doubaoOffline, snapshot: snapshot)
        XCTAssertEqual(summary.status, .missing)
        XCTAssertFalse(summary.canSelect)
    }

    /// Build the same public defaults supplied by production presence snapshots.
    ///
    /// Args:
    ///   provider: LLM provider whose public defaults should be populated.
    ///   secureFields: Known secure names, or nil for an uninspected legacy group.
    ///   stored: Whether the group has a saved configuration.
    /// Returns:
    ///   A fixture containing no secret values.
    private func llmSnapshot(
        for provider: LLMProvider, secureFields: Set<String>?, stored: Bool
    ) -> CredentialPresenceSnapshot {
        let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
        let values = Dictionary(uniqueKeysWithValues: fields.compactMap { field -> (String, String)? in
            guard !field.isSecure, !field.defaultValue.isEmpty else { return nil }
            return (field.key, field.defaultValue)
        })
        return CredentialPresenceSnapshot(values: values, secureFieldNames: secureFields, hasStoredConfiguration: stored)
    }

    /// Build a StepFun presence fixture with a complete public mode selection.
    ///
    /// Args:
    ///   mode: Realtime or batch recognition mode.
    ///   access: Standard or Step Plan batch authentication.
    ///   secureFields: Names of known saved keys, or nil when uninspected.
    /// Returns:
    ///   A fixture with public values and field names only.
    private func stepFunSnapshot(
        mode: ASRRecognitionMode, access: StepFunBatchAccessMode, secureFields: Set<String>?
    ) -> CredentialPresenceSnapshot {
        CredentialPresenceSnapshot(
            values: [ASRRecognitionMode.credentialKey: mode.rawValue, "accessMode": access.rawValue,
                     "region": StepFunASRRegion.default.rawValue],
            secureFieldNames: secureFields, hasStoredConfiguration: true
        )
    }
}
