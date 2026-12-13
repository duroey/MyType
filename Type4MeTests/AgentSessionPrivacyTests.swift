import XCTest
@testable import Type4Me

final class AgentSessionPrivacyTests: XCTestCase {
    /// Keeps new installs and upgrades with the old enabled switch from reading sessions.
    func testOldHistorySwitchDoesNotGrantConsent() throws {
        let defaults = try isolatedDefaults()
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))
        defaults.set(true, forKey: AgentHistorySearchPreference.storageKey)
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))
    }

    /// Requires the explicit choice and stops access when either part is withdrawn.
    func testConsentAndOffSwitchControlAccess() throws {
        let defaults = try isolatedDefaults()
        AgentSessionPrivacy.saveChoice(true, in: defaults)
        XCTAssertTrue(AgentSessionPrivacy.isAllowed(in: defaults))

        defaults.set(false, forKey: AgentHistorySearchPreference.storageKey)
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))

        AgentSessionPrivacy.saveChoice(true, in: defaults)
        AgentSessionPrivacy.saveChoice(false, in: defaults)
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))
        XCTAssertEqual(defaults.integer(forKey: AgentSessionPrivacy.consentVersionKey), 0)

        defaults.set(true, forKey: AgentHistorySearchPreference.storageKey)
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))
    }

    /// Does not reuse permission for an unknown notice version.
    func testDifferentNoticeVersionNeedsANewChoice() throws {
        let defaults = try isolatedDefaults()
        AgentSessionPrivacy.saveChoice(true, in: defaults)
        defaults.set(AgentSessionPrivacy.currentConsentVersion + 1, forKey: AgentSessionPrivacy.consentVersionKey)
        XCTAssertFalse(AgentSessionPrivacy.isAllowed(in: defaults))
    }

    /// Renders every consent label again after a language change without changing permission.
    func testNoticeHasLiveBilingualCopyAndSeparatesCloudFeatures() {
        for key in AgentSessionPrivacyCopy.Key.allCases {
            let chinese = AgentSessionPrivacyCopy.text(key, language: .zh)
            let english = AgentSessionPrivacyCopy.text(key, language: .en)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
            XCTAssertEqual(AgentSessionPrivacyCopy.text(key, language: .zh), chinese)
        }
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.purpose, language: .zh).contains("Codex、Claude、Antigravity 和当前账号的 WorkBuddy"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.otherServices, language: .en).contains("confirm a handoff"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.control, language: .zh).contains("记录仍会保留在本机"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.purpose, language: .en).contains("Antigravity"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.purpose, language: .en).contains("WorkBuddy"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.sources, language: .zh).contains("ChatGPT"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.sources, language: .en).contains("ChatGPT"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.searchSourcesDetail, language: .zh).contains("原生记录缺失或不完整"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.searchSourcesDetail, language: .en).contains("Untitled conversation"))
        XCTAssertTrue(AgentSessionPrivacyCopy.text(.sources, language: .en).contains("titles and running status"))
        for key in [AgentSessionPrivacyCopy.Key.purpose, .sources] {
            for language in [AppLanguage.zh, .en, .zh] {
                let copy = AgentSessionPrivacyCopy.text(key, language: language)
                XCTAssertTrue(copy.contains("ChatGPT Work"))
                XCTAssertTrue(copy.contains(language == .zh ? "仅按标题搜索" : "by title only"))
            }
        }
    }

    /// Creates a disposable preferences domain without touching the installed app's choice.
    ///
    /// Returns:
    ///   An isolated suite removed by the test teardown.
    ///
    /// Raises:
    ///   XCTest failure when the temporary suite cannot be created.
    private func isolatedDefaults() throws -> UserDefaults {
        let name = "mytype-session-consent-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }
}
