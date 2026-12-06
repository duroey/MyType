import Foundation
import XCTest
@testable import Type4Me

final class FocusWakeupSettingsTests: XCTestCase {
    /// Keeps the established parent default while visual admission remains opt-in.
    func testDefaultParentAndChildPreferences() throws {
        let defaults = try makeDefaults()
        defer { clearDefaults(defaults) }

        XCTAssertTrue(FocusWakeupSettings.isEnabled(userDefaults: defaults))
        XCTAssertFalse(LookToSpeakSettings.isEnabled(userDefaults: defaults))
    }

    func testCameraStandbyDefaultsOnWithGazeAndRespectsTheSavedChoice() throws {
        let defaults = try makeDefaults()
        defer { clearDefaults(defaults) }
        for parent in [false, true] {
            for gaze in [false, true] {
                defaults.set(parent, forKey: FocusWakeupSettings.enabledKey)
                defaults.set(gaze, forKey: LookToSpeakSettings.enabledKey)
                defaults.removeObject(forKey: LookToSpeakSettings.standbyKey)
                XCTAssertEqual(LookToSpeakSettings.isStandbyEnabled(userDefaults: defaults), parent && gaze)
                for standby in [false, true] {
                    defaults.set(standby, forKey: LookToSpeakSettings.standbyKey)
                    XCTAssertEqual(LookToSpeakSettings.isStandbyEnabled(userDefaults: defaults), parent && gaze && standby)
                    XCTAssertEqual(defaults.bool(forKey: LookToSpeakSettings.standbyKey), standby)
                }
            }
        }
    }

    /// Requires both switches without changing either saved preference.
    func testVisualAdmissionRequiresParentAndChild() throws {
        let defaults = try makeDefaults()
        defer { clearDefaults(defaults) }

        for parent in [false, true] {
            for child in [false, true] {
                defaults.set(parent, forKey: FocusWakeupSettings.enabledKey)
                defaults.set(child, forKey: LookToSpeakSettings.enabledKey)
                XCTAssertEqual(LookToSpeakSettings.isEnabled(userDefaults: defaults), parent && child)
                XCTAssertEqual(defaults.bool(forKey: LookToSpeakSettings.enabledKey), child)
            }
        }
    }

    /// Re-enabling the parent restores the saved child choice without rewriting it.
    func testParentTogglePreservesVisualPreference() throws {
        let defaults = try makeDefaults()
        defer { clearDefaults(defaults) }
        defaults.set(true, forKey: LookToSpeakSettings.enabledKey)

        defaults.set(false, forKey: FocusWakeupSettings.enabledKey)
        XCTAssertFalse(LookToSpeakSettings.isEnabled(userDefaults: defaults))
        XCTAssertTrue(defaults.bool(forKey: LookToSpeakSettings.enabledKey))

        defaults.set(true, forKey: FocusWakeupSettings.enabledKey)
        XCTAssertTrue(LookToSpeakSettings.isEnabled(userDefaults: defaults))
    }

    /// An explicit URL auto-stop request can still use the shared gate.
    func testParentOffRetainsExplicitURLStopOverride() throws {
        let defaults = try makeDefaults()
        defer { clearDefaults(defaults) }
        defaults.set(false, forKey: FocusWakeupSettings.enabledKey)

        let policy = RecordingStopPolicy.freeze(
            autoStopEnabled: RMSGatePolicy.usesEndGateForPipelineStart(
                source: .urlScheme, focusWakeupEnabled: FocusWakeupSettings.isEnabled(userDefaults: defaults),
                autoStopOnSilenceOverride: true
            ),
            isAutomaticTrigger: false
        )
        XCTAssertTrue(policy.enabled)
        XCTAssertFalse(RMSGatePolicy.usesEndGateForPipelineStart(
            source: .hotkey, focusWakeupEnabled: false
        ))
    }

    /// Creates an isolated preferences suite without touching the user's settings.
    ///
    /// Returns:
    ///   Temporary preferences carrying their cleanup identifier.
    private func makeDefaults() throws -> UserDefaults {
        let name = "FocusWakeupSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(name, forKey: "testSuiteName")
        return defaults
    }

    /// Removes only the temporary preferences suite created by this test.
    ///
    /// Args:
    ///   defaults: The temporary preferences returned by makeDefaults().
    private func clearDefaults(_ defaults: UserDefaults) {
        guard let name = defaults.string(forKey: "testSuiteName") else { return }
        defaults.removePersistentDomain(forName: name)
    }
}
