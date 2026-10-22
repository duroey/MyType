import XCTest
@testable import Type4Me

final class AgentHistorySearchSettingsTests: XCTestCase {
    /// Keeps the new feature accessible directly from the primary sidebar.
    func testConversationSearchHasOnePrimaryDestination() {
        XCTAssertEqual(SettingsTab.primaryTabs.filter { $0 == .conversationSearch }.count, 1)
        XCTAssertEqual(SettingsTab.conversationSearch.id, "conversationSearch")
        XCTAssertEqual(SettingsTab.conversationSearch.displayName, "Agent")
        XCTAssertEqual(SettingsTab.conversationSearch.icon, "text.magnifyingglass")
    }

    /// Retains incomplete-coverage wording until both a sync and coverage confirmation exist.
    func testIncompleteConversationsDoNotAppearReady() {
        var status = AgentIndexService.Status(phase: .checked)
        status.lastSyncAt = Date(timeIntervalSince1970: 1)
        let incompleteChinese = AgentHistorySearchSettingsCopy.recordStatus(status, language: .zh)
        let incompleteEnglish = AgentHistorySearchSettingsCopy.recordStatus(status, language: .en)

        XCTAssertTrue(incompleteChinese.contains("部分会话"))
        XCTAssertTrue(incompleteEnglish.contains("Some conversations"))

        status.missingDocuments = 0
        XCTAssertNotEqual(AgentHistorySearchSettingsCopy.recordStatus(status, language: .zh), incompleteChinese)
        XCTAssertNotEqual(AgentHistorySearchSettingsCopy.recordStatus(status, language: .en), incompleteEnglish)

        status.observedSkippedDocuments = 1
        XCTAssertEqual(AgentHistorySearchSettingsCopy.recordStatus(status, language: .zh), incompleteChinese)
    }

    /// Separates an available model from a searchable, complete conversation archive.
    func testReadyModelStillWaitsForConversations() {
        for language in [AppLanguage.zh, .en] {
            let componentReady = semanticStatus(searchAvailable: false, incomplete: true, language: language)
            let partiallyReady = semanticStatus(searchAvailable: true, incomplete: true, language: language)
            let ready = semanticStatus(searchAvailable: true, incomplete: false, language: language)

            XCTAssertNotEqual(componentReady, ready)
            XCTAssertNotEqual(partiallyReady, ready)
            XCTAssertTrue(componentReady.contains(language == .zh ? "等待" : "Waiting"))
            XCTAssertTrue(partiallyReady.contains(language == .zh ? "部分会话" : "Some conversations"))
        }
    }

    /// Checks copy updates with each requested language without writing real user preferences.
    func testStatusCopyCanSwitchLanguagesRepeatedly() {
        var status = AgentIndexService.Status(phase: .keywordReady)
        status.lastSyncAt = Date(timeIntervalSince1970: 1)
        let chinese = AgentHistorySearchSettingsCopy.recordStatus(status, language: .zh)
        let english = AgentHistorySearchSettingsCopy.recordStatus(status, language: .en)

        XCTAssertNotEqual(chinese, english)
        XCTAssertEqual(AgentHistorySearchSettingsCopy.recordStatus(status, language: .zh), chinese)
        XCTAssertFalse(chinese.contains("索引"))
        XCTAssertFalse(english.contains("index"))

        for phase in AgentEmbeddingService.Phase.allCases {
            let chinese = AgentHistorySearchSettingsCopy.semanticStatus(
                phase, downloadFailed: false, searchAvailable: false, conversationsIncomplete: true, language: .zh
            )
            let english = AgentHistorySearchSettingsCopy.semanticStatus(
                phase, downloadFailed: false, searchAvailable: false, conversationsIncomplete: true, language: .en
            )
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
            XCTAssertFalse(chinese.contains("端口"))
            XCTAssertFalse(chinese.contains("embedding"))
            XCTAssertFalse(english.contains("port"))
            XCTAssertFalse(english.contains("embedding"))
        }
    }

    /// Preserves the restart action for service failures while keeping normal updates incremental.
    func testRecordRecoveryMatchesUnavailableStates() {
        let unavailable: [AgentIndexService.Status.Phase] = [
            .failed, .portOccupied, .incompatible, .notRunning, .notConfigured, .helperMissing,
        ]
        for phase in unavailable {
            XCTAssertTrue(AgentHistorySearchSettingsCopy.needsRecordRetry(phase))
        }
        for phase in [AgentIndexService.Status.Phase.checked, .keywordReady, .partialFailure, .embedding, .syncing] {
            XCTAssertFalse(AgentHistorySearchSettingsCopy.needsRecordRetry(phase))
        }
    }

    /// Keeps download recovery visible and removes a stale failure after a successful setup.
    func testDownloadFailureOffersRetryUntilReady() {
        for language in [AppLanguage.zh, .en] {
            let failed = AgentHistorySearchSettingsCopy.semanticStatus(
                .failed, downloadFailed: true, searchAvailable: false, conversationsIncomplete: true, language: language
            )
            XCTAssertTrue(failed.contains(language == .zh ? "重试" : "retry"))
            let ready = AgentHistorySearchSettingsCopy.semanticStatus(
                .ready, downloadFailed: true, searchAvailable: true, conversationsIncomplete: false, language: language
            )
            XCTAssertFalse(ready.contains(language == .zh ? "重试" : "retry"))
        }
    }

    /// Builds a ready-component message without starting the runtime or local archive.
    ///
    /// Args:
    ///   searchAvailable: Whether the archive can answer searches by meaning.
    ///   incomplete: Whether some conversation content is still missing.
    ///   language: Language to render.
    ///
    /// Returns:
    ///   The corresponding user-facing setup state.
    private func semanticStatus(searchAvailable: Bool, incomplete: Bool, language: AppLanguage) -> String {
        AgentHistorySearchSettingsCopy.semanticStatus(
            .ready,
            downloadFailed: false,
            searchAvailable: searchAvailable,
            conversationsIncomplete: incomplete,
            language: language
        )
    }
}
