import Combine
import XCTest
@testable import Type4Me

@MainActor
final class AgentInboxSourceIssueTests: XCTestCase {
    /// Source health never changes messages, read state, pending requests, or completion receipts.
    func testSourceIssuePreservesMessagesAndDoesNotEmitAttentionCallbacks() {
        let store = immediateStore()
        let completed = session(.codex)
        let pending = session(.claudeCode)
        let request = AgentInboxRequest(id: "approval", kind: .approval, text: "Synthetic approval")
        let observedAt = Date(timeIntervalSince1970: 100)
        store.apply(.init(session: completed, status: .completed, completionID: "turn",
                          observedAt: observedAt))
        store.apply(.init(session: pending, status: .waiting, pendingRequests: [request],
                          observedAt: observedAt))
        let original = store.items
        var completions = 0
        var requests = 0
        store.onCompletion = { _ in completions += 1 }
        store.onRequest = { _ in requests += 1 }

        store.setSourceIssue(.incompatibleFormat, for: .codex)
        XCTAssertEqual(store.sourceIssues, [.codex: .incompatibleFormat])
        XCTAssertEqual(store.items, original)
        store.setSourceIssue(nil, for: .codex)
        store.apply(.init(session: completed, status: .completed, completionID: "turn",
                          observedAt: observedAt.addingTimeInterval(1)))

        XCTAssertEqual(store.items, original)
        XCTAssertTrue(store.sourceIssues.isEmpty)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(requests, 0)
    }

    /// A compatible source clears its own warning without hiding another source's warning.
    func testRecoveryClearsOnlyTheReportedSource() {
        let store = immediateStore()
        for application in AgentDesktopApplication.allCases {
            store.setSourceIssue(.incompatibleFormat, for: application)
        }
        store.setSourceIssue(nil, for: .codex)
        XCTAssertNil(store.sourceIssues[.codex])
        for application in AgentDesktopApplication.allCases where application != .codex {
            XCTAssertEqual(store.sourceIssues[application], .incompatibleFormat)
        }
        XCTAssertEqual(store.sourceIssues.count, AgentDesktopApplication.allCases.count - 1)
        XCTAssertTrue(store.items.isEmpty)
    }

    /// Repeated reports and repeated recovery do not enqueue redundant UI publications.
    func testUnchangedIssueDoesNotPublishAgain() {
        let store = immediateStore()
        var publications: [[AgentDesktopApplication: AgentInboxSourceIssue]] = []
        let subscription = store.$sourceIssues.dropFirst().sink { publications.append($0) }
        defer { subscription.cancel() }

        store.setSourceIssue(nil, for: .codex)
        store.setSourceIssue(.incompatibleFormat, for: .codex)
        store.setSourceIssue(.incompatibleFormat, for: .codex)
        store.setSourceIssue(nil, for: .codex)
        store.setSourceIssue(nil, for: .codex)
        store.clearSourceIssues()

        XCTAssertEqual(publications, [[.codex: .incompatibleFormat], [:]])
    }

    /// Restart and shutdown can reset source health without consuming any queue item.
    func testClearingSourceIssuesPreservesExistingMessages() {
        let store = immediateStore()
        store.apply(.init(session: session(.codex), status: .completed, completionID: "turn"))
        let original = store.items
        store.setSourceIssue(.incompatibleFormat, for: .codex)
        store.setSourceIssue(.incompatibleFormat, for: .claudeCode)

        store.clearSourceIssues()

        XCTAssertTrue(store.sourceIssues.isEmpty)
        XCTAssertEqual(store.items, original)
    }

    /// The persistent warning is rendered from semantic state in the current language each time.
    func testSourceIssueCopyFollowsLanguageForEverySource() {
        for application in AgentDesktopApplication.allCases {
            for language in [AppLanguage.zh, .en, .zh] {
                let copy = AgentInboxCopy.sourceIssue(.incompatibleFormat, application: application,
                                                     language: language)
                let expected = language == .zh
                    ? "暂不支持 \(application.displayName) 的消息格式，无法确认最新状态。"
                    : "\(application.displayName) updates use an unsupported format. The latest status cannot be confirmed."
                XCTAssertEqual(copy, expected)
            }
        }
    }

    /// Creates an isolated store without asynchronous completion presentation.
    ///
    /// Returns:
    ///   An empty, memory-only inbox with an immediate completion callback.
    private func immediateStore() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        return AgentInboxStore(configuration: configuration)
    }

    /// Creates synthetic metadata without reading or launching a desktop conversation.
    ///
    /// Args:
    ///   application: Source to keep independent in queue assertions.
    ///
    /// Returns:
    ///   A provider-qualified session that cannot launch a native application.
    private func session(_ application: AgentDesktopApplication) -> AgentSessionDescriptor {
        .init(sessionID: "synthetic-source-issue", application: application, title: "Synthetic inbox",
              workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .unsupported)
    }
}
