import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class IntelliSenseSettingsTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "Type4MeTests.IntelliSenseSettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("intelli-sense-settings-\(UUID().uuidString).json")
    }

    /// Verifies that correction learning is built in while expression learning stays opt-in.
    func testDefaultPolicyEnablesSharedCorrectionLearning() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let settings = await IntelliSenseSettingsStore(
            fileURL: url,
            userDefaultsSuiteName: suite
        ).load()

        XCTAssertTrue(settings.privacyPolicyAvailable)
        XCTAssertTrue(settings.correctionDetectionEnabled)
        XCTAssertFalse(settings.expressionLearningEnabled)
        XCTAssertTrue(settings.blacklistedApps.isEmpty)
    }

    /// Keeps shared learning guidance and engine-capability wording available after language changes.
    func testSharedVocabularyGuidanceFollowsLanguageChanges() {
        for language in [AppLanguage.zh, .en, .zh] {
            let learning = SharedVocabularyCopy.text(.learning, language: language)
            let hotwords = SharedVocabularyCopy.text(.hotwords, language: language)
            XCTAssertTrue(learning.contains(language == .zh ? "普通听写和语音润色" : "Dictation and Voice Polish"))
            XCTAssertTrue(learning.contains(language == .zh ? "管理" : "Manage"))
            XCTAssertTrue(hotwords.contains(language == .zh ? "支持热词的识别引擎" : "engines that support hotwords"))
        }
    }

    /// Verifies that an obsolete disabled preference cannot turn off built-in correction learning.
    func testLegacyCorrectionPreferenceCannotDisableSharedLearning() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: IntelliSenseSettingsStore.legacyCorrectionDefaultsKey)
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)

        let migrated = await store.load()
        defaults.set(true, forKey: IntelliSenseSettingsStore.legacyCorrectionDefaultsKey)
        await store.invalidateCache()
        let secondLoad = await store.load()

        XCTAssertTrue(migrated.correctionDetectionEnabled)
        XCTAssertTrue(secondLoad.correctionDetectionEnabled)
        XCTAssertTrue(defaults.bool(forKey: IntelliSenseSettingsStore.migrationDefaultsKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let persisted = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(persisted.contains("correctionDetectionEnabled"))
    }

    func testSaveNormalizesBlacklistAndRoundTrips() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)
        var settings = IntelliSenseSettings()
        settings.blacklistedApps = [
            BlacklistedApp(bundleIdentifier: " com.example.App ", displayName: " Example "),
            BlacklistedApp(bundleIdentifier: "com.example.app", displayName: "Duplicate"),
            BlacklistedApp(bundleIdentifier: "", displayName: "Invalid"),
        ]

        let saved = try await store.save(settings)
        await store.invalidateCache()
        let reloaded = await store.load()

        XCTAssertEqual(saved.blacklistedApps, [
            BlacklistedApp(bundleIdentifier: "com.example.App", displayName: "Example")
        ])
        XCTAssertEqual(reloaded, saved)
    }

    func testCorruptFileFallsBackWithoutOverwritingIt() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("not-json".utf8)
        try original.write(to: url)

        let settings = await IntelliSenseSettingsStore(
            fileURL: url,
            userDefaultsSuiteName: suite
        ).load()

        XCTAssertEqual(settings, .unavailablePrivacyPolicy)
        XCTAssertFalse(settings.correctionDetectionEnabled)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    /// Verifies that old context switches disappear without resetting privacy or learning preferences.
    func testLegacyContextSwitchesMigrateWithoutChangingUserPreferences() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: IntelliSenseSettingsStore.migrationDefaultsKey)
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"schemaVersion":1,"applicationAwarenessEnabled":false,"contextAwarenessEnabled":false,"correctionDetectionEnabled":true,"expressionLearningEnabled":false,"blacklistedApps":[{"bundleIdentifier":"com.example.Secret","displayName":"Secret"}]}"#.utf8)
        try original.write(to: url)

        let settings = await IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite).load()

        XCTAssertTrue(settings.privacyPolicyAvailable)
        XCTAssertTrue(settings.correctionDetectionEnabled)
        XCTAssertFalse(settings.expressionLearningEnabled)
        XCTAssertTrue(settings.isBlacklisted(bundleIdentifier: "com.example.Secret"))
        XCTAssertEqual(settings.schemaVersion, IntelliSenseSettings.currentSchemaVersion)
        let persisted = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(persisted.contains("applicationAwarenessEnabled"))
        XCTAssertFalse(persisted.contains("contextAwarenessEnabled"))
        XCTAssertFalse(persisted.contains("correctionDetectionEnabled"))
        XCTAssertFalse(persisted.contains("privacyPolicyAvailable"))
    }

    /// Migrates disabled legacy learning without changing expression preferences or exclusions.
    func testLegacyDisabledCorrectionSwitchIsRetiredForBothSupportedSchemas() async throws {
        for schema in [1, 2] {
            let (defaults, suite) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: IntelliSenseSettingsStore.migrationDefaultsKey)
            let url = makeURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let original = Data("""
            {"schemaVersion":\(schema),"correctionDetectionEnabled":false,"expressionLearningEnabled":true,"blacklistedApps":[{"bundleIdentifier":"com.example.Secret","displayName":"Secret"}]}
            """.utf8)
            try original.write(to: url)
            let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)

            let settings = await store.load()
            await store.invalidateCache()
            let reloaded = await store.load()

            XCTAssertTrue(settings.correctionDetectionEnabled)
            XCTAssertTrue(settings.expressionLearningEnabled)
            XCTAssertTrue(settings.isBlacklisted(bundleIdentifier: "com.example.Secret"))
            XCTAssertEqual(settings.schemaVersion, 3)
            XCTAssertEqual(settings, reloaded)
            let persisted = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            )
            XCTAssertNil(persisted["correctionDetectionEnabled"])
        }
    }

    /// Verifies that a current-schema file needs no retired learning switch.
    func testCurrentSchemaLoadsWithoutCorrectionSwitch() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"schemaVersion":3,"expressionLearningEnabled":false,"blacklistedApps":[]}"#.utf8)
        try original.write(to: url)

        let settings = await IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite).load()

        XCTAssertTrue(settings.privacyPolicyAvailable)
        XCTAssertTrue(settings.correctionDetectionEnabled)
        XCTAssertFalse(settings.expressionLearningEnabled)
    }

    /// Ensures a supported older in-memory schema always encodes a readable current document.
    func testEncodingLegacyInMemorySettingsWritesCurrentSchema() throws {
        let oldSettings = IntelliSenseSettings(schemaVersion: 2, expressionLearningEnabled: true)

        let data = try JSONEncoder().encode(oldSettings)
        let reloaded = try JSONDecoder().decode(IntelliSenseSettings.self, from: data)

        XCTAssertEqual(reloaded.schemaVersion, IntelliSenseSettings.currentSchemaVersion)
        XCTAssertTrue(reloaded.correctionDetectionEnabled)
        XCTAssertTrue(reloaded.expressionLearningEnabled)
    }

    /// Rejects unknown schemas and prevents the settings UI from overwriting their privacy policy.
    func testUnknownSchemaFailsClosedAndCannotBeSavedOver() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"schemaVersion":999,"correctionDetectionEnabled":true,"expressionLearningEnabled":true,"blacklistedApps":[{"bundleIdentifier":"com.example.Secret","displayName":"Secret"}]}"#.utf8)
        try original.write(to: url)
        let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)
        let settings = await store.load()

        XCTAssertFalse(settings.privacyPolicyAvailable)
        XCTAssertFalse(settings.correctionDetectionEnabled)
        do {
            try await store.save(settings)
            XCTFail("Unavailable privacy policy must never overwrite the original settings.")
        } catch {
            XCTAssertTrue(error is IntelliSenseSettingsStore.SettingsError)
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    /// Rejects a fresh default object when the store's existing policy file cannot be read.
    func testFreshDefaultsCannotOverwriteCorruptPolicy() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("not-json".utf8)
        try original.write(to: url)
        let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)

        do {
            try await store.save(IntelliSenseSettings())
            XCTFail("Fresh defaults must not replace an unreadable privacy policy.")
        } catch {
            XCTAssertTrue(error is IntelliSenseSettingsStore.SettingsError)
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    /// Preserves malformed legacy files instead of silently reinterpreting them as valid policy.
    func testMalformedLegacyCorrectionFieldFailsClosed() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"schemaVersion":2,"correctionDetectionEnabled":"false","expressionLearningEnabled":false,"blacklistedApps":[]}"#.utf8)
        try original.write(to: url)

        let settings = await IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite).load()

        XCTAssertFalse(settings.privacyPolicyAvailable)
        XCTAssertFalse(settings.correctionDetectionEnabled)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    /// Treats an absent blacklist as damaged policy instead of silently assuming no excluded apps.
    func testMissingBlacklistFailsClosed() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(#"{"schemaVersion":1,"correctionDetectionEnabled":false,"expressionLearningEnabled":false}"#.utf8)
        try original.write(to: url)

        let settings = await IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite).load()

        XCTAssertFalse(settings.privacyPolicyAvailable)
        XCTAssertFalse(settings.correctionDetectionEnabled)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
