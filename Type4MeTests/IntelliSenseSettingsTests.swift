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

    /// Verifies that context is built in while correction and expression learning stay opt-in.
    func testDefaultPolicyAllowsContextWithoutEnablingLearning() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let settings = await IntelliSenseSettingsStore(
            fileURL: url,
            userDefaultsSuiteName: suite
        ).load()

        XCTAssertTrue(settings.privacyPolicyAvailable)
        XCTAssertFalse(settings.correctionDetectionEnabled)
        XCTAssertFalse(settings.expressionLearningEnabled)
        XCTAssertTrue(settings.blacklistedApps.isEmpty)
    }

    func testLegacyCorrectionPreferenceMigratesOnce() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: IntelliSenseSettingsStore.legacyCorrectionDefaultsKey)
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = IntelliSenseSettingsStore(fileURL: url, userDefaultsSuiteName: suite)

        let migrated = await store.load()
        defaults.set(false, forKey: IntelliSenseSettingsStore.legacyCorrectionDefaultsKey)
        await store.invalidateCache()
        let secondLoad = await store.load()

        XCTAssertTrue(migrated.correctionDetectionEnabled)
        XCTAssertTrue(secondLoad.correctionDetectionEnabled)
        XCTAssertTrue(defaults.bool(forKey: IntelliSenseSettingsStore.migrationDefaultsKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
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
        XCTAssertFalse(persisted.contains("privacyPolicyAvailable"))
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
        do {
            try await store.save(settings)
            XCTFail("Unavailable privacy policy must never overwrite the original settings.")
        } catch {
            XCTAssertTrue(error is IntelliSenseSettingsStore.SettingsError)
        }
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
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
