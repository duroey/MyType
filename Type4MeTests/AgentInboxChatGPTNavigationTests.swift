import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class AgentInboxChatGPTNavigationTests: XCTestCase {
    private let uuid = "d3ddfe17-a7bc-4d0c-a45a-4298e4d86704"

    /// Builds a Codex or ChatGPT conversation with independently assigned IDs and titles.
    private func session(_ capability: AgentSessionOpenCapability, id: String? = nil,
                         title: String = "Fixture") -> AgentSessionDescriptor {
        AgentSessionDescriptor(sessionID: id ?? uuid, application: .codex, title: title,
                               workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: capability)
    }

    /// A Codex read receipt consumes its completion while the identically named ChatGPT row stays active.
    func testRunningChatGPTConversationHasItsOwnIdentityAndLocalizedRow() throws {
        let inbox = AgentInboxStore()
        defer { inbox.cancelCompletionAlerts() }
        let local = session(.codexDeepLink)
        let chat = session(.chatGPTConversation, id: uuid.uppercased())
        XCTAssertEqual(chat.id, "chatgpt:" + uuid)
        XCTAssertEqual(local.id, "codex:" + uuid)
        inbox.apply(.init(session: local, status: .completed, completionID: "turn"))
        inbox.apply(.init(session: chat, status: .running))
        XCTAssertEqual(AgentInboxSummary(items: inbox.items).count, 2)
        inbox.acknowledgeCodexReadReceipts([uuid: "turn"])
        let row = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual(inbox.items.map(\.id), [chat.id])
        XCTAssertEqual(row.status, .running)
        XCTAssertFalse(row.isUnread)
        for language in [AppLanguage.zh, .en] {
            let label = AgentInboxCopy.accessibilityLabel(for: row, language: language)
            XCTAssertTrue(label.contains("ChatGPT"))
            XCTAssertTrue(label.contains(language == .zh ? "正在运行" : "Working"))
            XCTAssertTrue(AgentInboxCopy.text(.emptyDetail, language: language).contains("ChatGPT"))
        }
        let untitled = session(.chatGPTConversation, title: uuid)
        XCTAssertEqual(AgentSessionDescriptor.displayTitle(untitled.title, language: .zh), "未命名会话")
        XCTAssertEqual(AgentSessionDescriptor.displayTitle(untitled.title, language: .en), "Untitled conversation")
    }

    /// A Codex result and a ChatGPT result must have independent completion receipts.
    func testLocalReadCannotAcknowledgeAChatGPTResultWithTheSameIDs() {
        let inbox = AgentInboxStore()
        defer { inbox.cancelCompletionAlerts() }
        let chat = session(.chatGPTConversation)
        let turn = CodexInboxTurn(id: "turn", startedAt: Date())
        inbox.apply(.init(session: chat, status: .completed, completionID: turn.id, codexTurn: turn))
        XCTAssertTrue(inbox.unreadCodexCompletionTurns.isEmpty)
        inbox.acknowledgeCodexReadReceipts([uuid: turn.id])
        XCTAssertEqual(inbox.items.map(\.id), [chat.id])
        XCTAssertEqual(inbox.items.first?.isUnread, true)
    }

    /// Hiding activity lasts through duplicate observations and a delayed title, up to the end of that run.
    func testDismissedChatGPTActivityReturnsOnTheNextRunWithoutACompletionAlert() {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        let inbox = AgentInboxStore(configuration: configuration)
        var completions = 0
        inbox.onCompletion = { _ in completions += 1 }
        let unnamed = session(.chatGPTConversation, title: "")
        let named = session(.chatGPTConversation)
        inbox.apply(.init(session: unnamed, status: .running))
        inbox.dismiss(unnamed.id)
        inbox.apply(.init(session: named, status: .running))
        XCTAssertTrue(inbox.items.isEmpty)
        inbox.apply(.init(session: named, status: .idle))
        XCTAssertTrue(inbox.items.isEmpty)
        inbox.apply(.init(session: named, status: .running))
        XCTAssertEqual(inbox.items.map(\.status), [.running])
        inbox.apply(.init(session: named, status: .idle))
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(completions, 0)
    }

    /// The launcher dispatches a validated canonical HTTPS URL without opening a Codex thread.
    func testLauncherUsesThePublicChatGPTURLAndRejectsMalformedIDs() async throws {
        var urls: [URL] = []
        let launcher = AgentDesktopLauncherService(httpsOpener: { urls.append($0); return true })
        let chat = session(.chatGPTConversation, id: uuid.uppercased())
        try await launcher.openExistingConversation(chat, inbox: AgentInboxStore(), sessionAccessAllowed: { true })
        XCTAssertEqual(urls.map(\.absoluteString), ["https://chatgpt.com/c/" + uuid])
        for id in ["", "chat", uuid + "?next=x", "../" + uuid, uuid + "\u{0}", "https://example.org/"] {
            let invalid = session(.chatGPTConversation, id: id)
            XCTAssertFalse(invalid.canOpenExistingConversation)
            do {
                try await launcher.open(invalid, waitForReadReceipt: true)
                XCTFail("Invalid ChatGPT identity was accepted")
            } catch {
                XCTAssertEqual(error as? AgentDesktopLauncherError, .invalidSessionIdentifier)
            }
        }
        XCTAssertEqual(urls.count, 1)
    }
}
