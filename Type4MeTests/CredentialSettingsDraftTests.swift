import XCTest
@testable import Type4Me

@MainActor
final class CredentialSettingsDraftTests: XCTestCase {
    private var fields: [CredentialField] {
        LLMProviderRegistry.configType(for: .deepseek)?.credentialFields ?? []
    }

    /// Saved, unknown and cleared states remain distinguishable after a live language change.
    func testSecurePresencePlaceholderUpdatesAcrossLanguages() {
        for (language, saved, unknown) in [(AppLanguage.zh, "已保存", "尚未读取"), (.en, "Saved", "Not loaded")] {
            XCTAssertEqual(CredentialSettingsDraft.securePlaceholder(
                original: "API Key", storedValue: true, hasStoredConfiguration: true,
                isEdited: false, hasDraftValue: false, language: language
            ), saved)
            XCTAssertEqual(CredentialSettingsDraft.securePlaceholder(
                original: "API Key", storedValue: nil, hasStoredConfiguration: true,
                isEdited: false, hasDraftValue: false, language: language
            ), unknown)
            XCTAssertEqual(CredentialSettingsDraft.securePlaceholder(
                original: "API Key", storedValue: true, hasStoredConfiguration: true,
                isEdited: true, hasDraftValue: false, language: language
            ), "API Key")
        }
    }

    /// Saved presence must not put masking text or previously revealed keys into public values.
    func testPresenceSnapshotKeepsSecretsOutOfValues() throws {
        let saved = CredentialPresenceSnapshot(
            values: ["model": "old-model"], secureFieldNames: ["apiKey"], hasStoredConfiguration: true
        )
        let draft = CredentialSettingsDraft.snapshot(
            fields: fields, saved: saved,
            values: ["model": "new-model", "apiKey": "synthetic-revealed-key"], editedSecureFields: []
        )
        XCTAssertNil(draft.values["apiKey"])
        XCTAssertEqual(draft.values["model"], "new-model")
        XCTAssertEqual(draft.hasValue(for: try XCTUnwrap(fields.first { $0.key == "apiKey" })), true)
    }

    /// Clearing one old key overrides legacy presence without declaring other keys absent.
    func testExplicitClearOverridesLegacyPresence() throws {
        let schema = VolcanoASRConfig.credentialFields
        let saved = CredentialPresenceSnapshot(
            values: ["appKey": "app"], secureFieldNames: nil, hasStoredConfiguration: true,
            knownPlaintextSecretFields: ["apiKey"]
        )
        let draft = CredentialSettingsDraft.snapshot(
            fields: schema, saved: saved, values: ["apiKey": "", "appKey": "app"],
            editedSecureFields: ["apiKey"]
        )
        XCTAssertEqual(draft.hasValue(for: try XCTUnwrap(schema.first { $0.key == "apiKey" })), false)
        XCTAssertNil(draft.hasValue(for: try XCTUnwrap(schema.first { $0.key == "accessKey" })))
    }

    /// Public defaults must not make an unsaved, unknown secret appear selectable.
    func testDefaultsDoNotInventStoredCredentials() {
        let saved = CredentialPresenceSnapshot(
            values: [:], secureFieldNames: nil, hasStoredConfiguration: false
        )
        let draft = CredentialSettingsDraft.snapshot(
            fields: fields, saved: saved, values: ["model": "default-model"], editedSecureFields: []
        )
        XCTAssertFalse(draft.hasStoredConfiguration)
        XCTAssertFalse(ModelSettingsHelpers.credentialSummary(for: LLMProvider.deepseek, snapshot: draft).canSelect)
    }

    /// Only explicitly edited keys override real credentials; hidden provider keys survive.
    func testResolutionPreservesUntouchedSecretsAndExplicitlyClearsEditedKey() {
        let schema = StepFunASRConfig.credentialFields
        let values = CredentialSettingsDraft.resolvedValues(
            fields: schema,
            stored: ["apiKey": "authorized", "stepPlanApiKey": "other-key", "region": "china"],
            draft: ["apiKey": "stale-revealed", "region": "global"], editedSecureFields: []
        )
        XCTAssertEqual(values["apiKey"], "authorized")
        XCTAssertEqual(values["stepPlanApiKey"], "other-key")
        XCTAssertEqual(values["region"], "global")
        let cleared = CredentialSettingsDraft.resolvedValues(
            fields: schema, stored: values, draft: [:], editedSecureFields: ["apiKey"]
        )
        XCTAssertEqual(cleared["apiKey"], "")
        XCTAssertEqual(cleared["stepPlanApiKey"], "other-key")
    }

    /// A saved App ID with an uninspected token retains the legacy authentication path.
    func testVolcanoInferencePreservesLegacyChoiceWithoutReadingToken() {
        let saved = CredentialPresenceSnapshot(
            values: ["appKey": "legacy-app"], secureFieldNames: nil, hasStoredConfiguration: true
        )
        XCTAssertEqual(CredentialSettingsDraft.inferredVolcanoAuthMode(
            values: saved.values, snapshot: saved
        ), VolcanoASRConfig.authModeLegacy)
        XCTAssertEqual(CredentialSettingsDraft.inferredVolcanoAuthMode(
            values: ["authMode": VolcanoASRConfig.authModeAPIKey], snapshot: saved
        ), VolcanoASRConfig.authModeAPIKey)
    }
}
