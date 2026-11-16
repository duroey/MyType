import XCTest
@testable import Type4Me

final class HardwareCompanionInputTests: XCTestCase {
    /// Verifies that merely connecting a named device never opts the app into hardware mode.
    func testCompanionInputRequiresExplicitOptIn() {
        let suite = "HardwareCompanionInputTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let companion = AudioInputDevice(uid: "board", name: "MyType Companion", category: .external)
        XCTAssertFalse(HardwareCompanionInputConfiguration.isEnabled(defaults: defaults))
        XCTAssertNil(HardwareCompanionInputConfiguration.microphone(devices: [companion], defaults: defaults))
        XCTAssertNil(defaults.string(forKey: HardwareCompanionInputConfiguration.microphoneUIDKey))
    }

    /// Verifies that a missing board cannot silently use a built-in or unrelated USB microphone.
    func testEnabledCompanionRejectsAllOrdinaryInputs() {
        let suite = "HardwareCompanionInputTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HardwareCompanionInputConfiguration.enabledKey)
        defaults.set("builtin", forKey: HardwareCompanionInputConfiguration.microphoneUIDKey)
        let devices = [
            AudioInputDevice(uid: "builtin", name: "MacBook Microphone", category: .builtIn),
            AudioInputDevice(uid: "other", name: "BOYA USB Microphone", category: .external),
            AudioInputDevice(uid: "renamed-headset", name: "MyType Companion", category: .bluetooth),
        ]
        XCTAssertNil(HardwareCompanionInputConfiguration.microphone(devices: devices, defaults: defaults))
    }

    /// Verifies that reconnecting one board under a new USB UID updates its remembered identity.
    func testUniqueReplacementCompanionCanBeRemembered() {
        let suite = "HardwareCompanionInputTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HardwareCompanionInputConfiguration.enabledKey)
        defaults.set("old-port", forKey: HardwareCompanionInputConfiguration.microphoneUIDKey)
        let device = AudioInputDevice(uid: "new-port", name: "MyType Companion Microphone", category: .external)
        XCTAssertEqual(HardwareCompanionInputConfiguration.microphone(devices: [device], defaults: defaults), device)
        XCTAssertEqual(defaults.string(forKey: HardwareCompanionInputConfiguration.microphoneUIDKey), "new-port")
    }

    /// Verifies that multiple boards require a valid remembered identity rather than enumeration order.
    func testAmbiguousProductsAreUnavailableUnlessRemembered() {
        let first = HardwareCompanionInputConfiguration.Candidate(uid: "one", name: "MyType Companion Camera")
        let second = HardwareCompanionInputConfiguration.Candidate(uid: "two", name: "MyType Companion Camera")
        XCTAssertNil(HardwareCompanionInputConfiguration.selectCandidate(from: [first, second], rememberedUID: nil))
        XCTAssertNil(HardwareCompanionInputConfiguration.selectCandidate(from: [first, second], rememberedUID: "missing"))
        XCTAssertEqual(
            HardwareCompanionInputConfiguration.selectCandidate(from: [second, first], rememberedUID: "one"), first
        )
    }

    /// Verifies that an old UID cannot authorize a different product and suffix matching is bounded.
    func testRememberedUIDStillRequiresMatchingProduct() {
        let unrelated = HardwareCompanionInputConfiguration.Candidate(uid: "remembered", name: "MacBook Camera")
        XCTAssertNil(HardwareCompanionInputConfiguration.selectCandidate(from: [unrelated], rememberedUID: "remembered"))
        XCTAssertFalse(HardwareCompanionInputConfiguration.matchesProductName("MyType CompanionOther"))
        XCTAssertFalse(HardwareCompanionInputConfiguration.matchesProductName("Other MyType Companion"))
        XCTAssertTrue(HardwareCompanionInputConfiguration.matchesProductName(" mytype companion Camera "))
    }
}
