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

    private actor OpenRecorder {
        private(set) var opens: [(URL, URL?)] = []
        func record(_ app: URL, _ url: URL?) { opens.append((app, url)) }
    }

    func testInboxAndHistorySendTheConversationURLDirectlyToChatGPT() async throws {
        let app = URL(fileURLWithPath: "/fixture/ChatGPT.app", isDirectory: true)
        let recorder = OpenRecorder()
        let launcher = AgentDesktopLauncherService(applicationDirectories: [],
            applicationLookup: { _ in app },
            applicationValidator: { $0 == app && $1 == "com.openai.codex" },
            applicationOpener: { await recorder.record($0, $1) })
        let chat = session(.chatGPTConversation, id: uuid.uppercased())
        let result = try await launcher.openConversation(.session(chat), waitForReadReceipt: true,
                                                         sessionAccessAllowed: { true })
        XCTAssertEqual(result, .conversation)
        try await launcher.openExistingConversation(chat, inbox: AgentInboxStore(), sessionAccessAllowed: { true },
                                                    allowApplicationFallback: true)
        let opens = await recorder.opens
        XCTAssertEqual(opens.map { $0.0 }, [app, app])
        XCTAssertEqual(opens.map { $0.1?.absoluteString }, Array(repeating: "https://chatgpt.com/c/" + uuid, count: 2))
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
        let count = await recorder.opens.count
        XCTAssertEqual(count, 2)
    }

    func testMissingDesktopCannotFallBackToTheBrowser() async throws {
        let launcher = AgentDesktopLauncherService(applicationDirectories: [], applicationLookup: { _ in nil },
            applicationOpener: { _, _ in XCTFail("No application should be opened") })
        do {
            _ = try await launcher.openConversation(.session(session(.chatGPTConversation)),
                                                    waitForReadReceipt: false, sessionAccessAllowed: { true })
            XCTFail("A missing desktop was reported as a successful navigation")
        } catch {
            XCTAssertEqual(error as? AgentDesktopLauncherError, .applicationNotInstalled(.codex))
        }
    }
}
