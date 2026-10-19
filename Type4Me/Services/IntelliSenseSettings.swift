import Foundation
import Type4MeIntelliSenseCore

extension Notification.Name {
    static let intelliSenseSettingsDidChange = Notification.Name(
        "Type4Me.intelliSenseSettingsDidChange"
    )
}

actor IntelliSenseSettingsStore {
    static let shared = IntelliSenseSettingsStore()

    static let migrationDefaultsKey = "tf_intelliSenseSettingsMigratedV1"
    static let legacyCorrectionDefaultsKey = "tf_autoCorrectionLearningEnabled"

    let fileURL: URL
    private let userDefaults: UserDefaults
    private var cached: IntelliSenseSettings?

    enum SettingsError: LocalizedError {
        case privacyPolicyUnavailable

        var errorDescription: String? {
            L(
                "无法读取已有的隐私设置，未覆盖原文件。",
                "The existing privacy settings could not be read; the original file was preserved."
            )
        }
    }

    init(fileURL: URL? = nil, userDefaultsSuiteName: String? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let directory = AppDataLocation.profileDirectory
            self.fileURL = directory.appendingPathComponent("intelli-sense-settings.json")
        }
        if let userDefaultsSuiteName {
            self.userDefaults = UserDefaults(suiteName: userDefaultsSuiteName) ?? .standard
        } else {
            self.userDefaults = .standard
        }
    }

    /// Loads built-in context policy while preserving unavailable or newer policy files.
    ///
    /// Returns:
    ///   Migrated settings, or a runtime failure state that prohibits context reads.
    func load() -> IntelliSenseSettings {
        if let cached { return cached }

        let decoded: IntelliSenseSettings?
        do {
            let data = try Data(contentsOf: fileURL)
            decoded = try JSONDecoder().decode(IntelliSenseSettings.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            decoded = nil
        } catch {
            // An unreadable blacklist must never become implicit permission to read every app.
            let fallback = IntelliSenseSettings.unavailablePrivacyPolicy
            cached = fallback
            return fallback
        }

        var settings = (decoded ?? IntelliSenseSettings()).normalized()
        let needsLegacyMigration = !userDefaults.bool(forKey: Self.migrationDefaultsKey)
        if needsLegacyMigration || decoded?.schemaVersion != settings.schemaVersion {
            if needsLegacyMigration, decoded == nil,
               userDefaults.object(forKey: Self.legacyCorrectionDefaultsKey) != nil {
                settings.correctionDetectionEnabled = userDefaults.bool(
                    forKey: Self.legacyCorrectionDefaultsKey
                )
            }
            do {
                try persist(settings)
                userDefaults.set(true, forKey: Self.migrationDefaultsKey)
            } catch {
                NSLog("[IntelliSense] settings migration save failed: %@", String(describing: error))
            }
        }

        cached = settings
        return settings
    }

    /// Saves known privacy policy without replacing an unavailable file with fallback defaults.
    ///
    /// Args:
    ///   settings: User preferences paired with a successfully loaded privacy policy.
    /// Returns:
    ///   Normalized settings that were persisted.
    /// Throws:
    ///   A policy availability error or the underlying file-writing error.
    @discardableResult
    func save(_ settings: IntelliSenseSettings) throws -> IntelliSenseSettings {
        let normalized = settings.normalized()
        guard normalized.privacyPolicyAvailable else {
            throw SettingsError.privacyPolicyUnavailable
        }
        try persist(normalized)
        cached = normalized
        Task { @MainActor in
            NotificationCenter.default.post(name: .intelliSenseSettingsDidChange, object: nil)
        }
        return normalized
    }

    func invalidateCache() {
        cached = nil
    }

    private func persist(_ settings: IntelliSenseSettings) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try data.write(to: fileURL, options: .atomic)
    }
}
