import AppKit
import XCTest
@testable import Type4Me

final class AgentInboxUITests: XCTestCase {
    /// Accepted native routing without a new read receipt keeps the message for its passive owner update.
    @MainActor
    func testAcceptedNativeRouteDoesNotAcknowledgeWithoutReadReceipt() async {
        let item = fixture(application: .workBuddy, status: .completed)
        var read = false
        let model = AgentInboxViewModel(opener: { _ in throw WorkBuddyNavigationNotice.awaitingReadReceipt },
            markRead: { _ in read = true })
        await model.open(item)
        XCTAssertFalse(read)
        XCTAssertNil(model.failure)
        XCTAssertNil(model.openingID)
    }

    /// Verifies persistent queue copy changes language without translating native titles.
    func testCopyAndAccessibilityFollowCurrentLanguage() {
        let item = fixture(status: .completed, pending: [
            AgentInboxRequest(id: "question", kind: .input, text: "用户原文")
        ])
        for language in [AppLanguage.zh, .en, .zh] {
            XCTAssertEqual(AgentInboxCopy.text(.title, language: language),
                           language == .zh ? "Agent 消息" : "Agent inbox")
            XCTAssertEqual(AgentInboxCopy.text(.showInbox, language: language),
                           language == .zh ? "打开消息队列" : "Open agent inbox")
            XCTAssertEqual(AgentInboxCopy.text(.opening, language: language),
                           language == .zh ? "正在打开会话…" : "Opening conversation…")
            XCTAssertEqual(AgentInboxCopy.text(.entryDetail, language: language),
                           language == .zh ? "查看 Agent 进度、完成消息和待办请求" : "View agent progress, results, and requests")
            let emptyDetail = AgentInboxCopy.text(.emptyDetail, language: language)
            for provider in ["Codex", "Claude", "Antigravity", "WorkBuddy"] { XCTAssertTrue(emptyDetail.contains(provider)) }
            XCTAssertFalse(emptyDetail.contains("ChatGPT"))
            XCTAssertTrue(emptyDetail.contains(language == .zh ? "开启本地会话后" : "With local conversations enabled"))
            XCTAssertFalse(emptyDetail.contains(language == .zh ? "另行开启" : "separately enabled"))
            let label = AgentInboxCopy.accessibilityLabel(for: item, language: language)
            XCTAssertTrue(label.contains("MyType 体验包"))
            XCTAssertTrue(label.contains(language == .zh ? "需要你回复" : "Needs your reply"))
            XCTAssertTrue(label.contains(language == .zh ? "未读" : "Unread"))
            XCTAssertFalse(label.contains(language == .zh ? "Needs your reply" : "需要你回复"))
        }
        for label in AgentInboxCopy.Label.allCases {
            XCTAssertFalse(AgentInboxCopy.text(label, language: .zh).isEmpty)
            XCTAssertFalse(AgentInboxCopy.text(label, language: .en).isEmpty)
        }
    }

    /// Keeps pending input and approval visible when a turn later reports completed.
    func testPendingRequestsTakePriorityOverTurnCompletion() {
        let item = fixture(status: .completed, pending: [
            AgentInboxRequest(id: "question", kind: .input, text: "请选择"),
            AgentInboxRequest(id: "approval", kind: .approval, text: "请批准")
        ])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: item), [.approval, .input])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: fixture(status: .completed)), [.completed])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: fixture(status: .unknown)), [.unknown])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: fixture(status: .unknown, pending: [
            AgentInboxRequest(id: "old-question", kind: .input, text: "保留的历史问题")
        ])), [.unknown, .input])
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: fixture(status: .interrupted)), [.interrupted])
    }

    @MainActor
    func testUnansweredCodexNoticeClosesWithoutAnotherUpdateAndReplayStaysQuiet() async throws {
        let store = AgentInboxStore(questionNoticeDuration: .milliseconds(30))
        let hidden = expectation(description: "Only background work remains")
        var shows = 0
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in shows += 1 },
                                                   dismiss: { hidden.fulfill() })
        store.onRequest = { [weak controller] in controller?.showRequest($0) }
        let session = fixture(status: .running).session
        let card = AgentInboxRequest(id: "async:call_A:0", kind: .input, text: "Choose?")
        store.apply(.init(session: session, status: .running, pendingRequests: [card]))
        let item = try XCTUnwrap(store.items.first)
        for language in [AppLanguage.zh, .en, .zh] {
            let label = AgentInboxCopy.accessibilityLabel(for: item, language: language)
            XCTAssertTrue(label.contains(language == .zh ? "可选择回复" : "Reply optional"))
        }
        XCTAssertEqual(controller.presentation, .needsResponse)
        await fulfillment(of: [hidden], timeout: 1)
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .unknown))
        store.apply(.init(session: session, status: .running, pendingRequests: [card], preview: "Still working"))
        XCTAssertEqual(shows, 1)
        let current = try XCTUnwrap(store.items.first)
        XCTAssertFalse(current.needsAttention)
        XCTAssertFalse(current.isUnread)
        XCTAssertEqual(current.preview, "Still working")
        XCTAssertEqual(AgentInboxCopy.statusLabels(for: current), [.running])
    }

    @MainActor
    func testClosingOrVisitingOptionalPromptSilencesOnlyThatNotice() async throws {
        let store = AgentInboxStore()
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in })
        store.onRequest = { [weak controller] in controller?.showRequest($0) }
        let session = fixture(status: .running).session
        let first = AgentInboxRequest(id: "async:a:0", kind: .input, text: "First?")
        let second = AgentInboxRequest(id: "async:b:0", kind: .input, text: "Second?")
        store.apply(.init(session: session, status: .running, pendingRequests: [first]))
        let initial = try XCTUnwrap(store.items.first)
        controller.close()
        store.apply(.init(session: session, status: .running, pendingRequests: [first]))
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(store.items.first?.pendingRequests, [])
        store.apply(.init(session: session, status: .running, pendingRequests: [first, second]))
        controller.acknowledgeOpened(initial)
        XCTAssertEqual(controller.presentation, .needsResponse)
        XCTAssertEqual(store.items.first?.pendingRequests, [second])
        let selected = try XCTUnwrap(store.items.first)
        store.apply(.init(session: session, status: .running, preview: "Next step"))
        controller.acknowledgeOpened(selected)
        await settlePublishedUpdates()
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(store.items.first?.pendingRequests, [])
        XCTAssertEqual(store.items.first?.preview, "Next step")
    }

    /// Opens each exact provider-qualified session and marks it read after acceptance only.
    @MainActor
    func testNavigationPreservesNativeIdentityForBothProviders() async {
        for provider in AgentDesktopApplication.allCases {
            let item = fixture(application: provider, status: .completed)
            var opened: [AgentSessionDescriptor] = []
            var read: [String] = []
            let model = AgentInboxViewModel(
                opener: { session in
                    XCTAssertTrue(read.isEmpty)
                    opened.append(session)
                    return .conversation
                },
                markRead: { read.append($0.id) }
            )
            await model.open(item)
            XCTAssertEqual(opened, [item.session])
            XCTAssertEqual(read, [item.id])
            XCTAssertNil(model.failure)
            XCTAssertNil(model.openingID)
        }
    }

    /// Keeps unread updates and the queue visible when the native application rejects opening.
    @MainActor
    func testFailedNavigationDoesNotConsumeUnreadUpdate() async {
        var markedRead = false
        let model = AgentInboxViewModel(
            opener: { _ in throw FixtureFailure.unavailable },
            markRead: { _ in markedRead = true }
        )
        let item = fixture(status: .completed)
        await model.open(item)
        XCTAssertFalse(markedRead)
        XCTAssertEqual(model.failedID, item.id)
        XCTAssertEqual(model.failure, .openFailed)
        XCTAssertNil(model.openingID)
        model.resetPresentation()
        XCTAssertNil(model.failure)
    }

    /// An application-only route keeps a notification unread and renders feedback in the active language.
    @MainActor
    func testApplicationOnlyOpeningKeepsInboxItemUnread() async {
        for application in AgentDesktopApplication.allCases {
            let item = fixture(application: application, status: .completed, capability: .unsupported)
            let model = AgentInboxViewModel(opener: { session in
                XCTAssertEqual(session, item.session)
                return .applicationOnly
            }, markRead: { _ in XCTFail("Opening only the application must preserve the inbox item") })
            await model.open(item)
            XCTAssertEqual(model.failedID, item.id)
            XCTAssertEqual(model.failure, .openedApplicationOnly)
            XCTAssertNil(model.openingID)
            for language in [AppLanguage.zh, .en, .zh] {
                let message = AgentInboxCopy.text(.openedApplicationOnly, language: language, application: application)
                XCTAssertEqual(message, language == .zh ? "已打开 \(application.displayName)，未能定位原会话。"
                    : "Opened \(application.displayName). The original conversation could not be located.")
            }
        }
    }

    /// Ensures only completed events reveal the panel and only manual opening requests focus.
    @MainActor
    func testCompletionPresentationDoesNotRequestFocus() {
        var reasons: [AgentInboxPresentation] = []
        var dismissed = 0
        let store = AgentInboxStore()
        let controller = AgentInboxPanelController(
            storeProvider: { store },
            present: { reasons.append($0) }, dismiss: { dismissed += 1 }
        )
        for status in [AgentInboxStatus.running, .waiting, .idle, .interrupted, .failed, .unknown] {
            controller.showCompletion(fixture(status: status))
        }
        XCTAssertTrue(reasons.isEmpty)
        controller.showCompletion(fixture(status: .completed))
        XCTAssertEqual(reasons, [.taskCompleted])
        XCTAssertEqual(reasons.first?.requestsKeyboardFocus, false)
        controller.show()
        XCTAssertEqual(reasons, [.taskCompleted, .userRequested])
        XCTAssertTrue(reasons[1].requestsKeyboardFocus)
        controller.close()
        XCTAssertEqual(dismissed, 1)
    }

    @MainActor
    func testRunningPreviewsUpdateSilentlyAndOnlyNewFailuresShowTheQueue() async {
        let store = AgentInboxStore()
        let session = fixture(status: .running).session
        var reasons: [AgentInboxPresentation] = []
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { reasons.append($0) })
        store.onFailure = { [weak controller] in controller?.showFailure($0) }
        store.apply(.init(session: session, status: .running, preview: "Old reply", previewMessageID: "old"))
        XCTAssertTrue(reasons.isEmpty)
        store.apply(.init(session: session, status: .running, preview: "New", previewMessageID: "reply"))
        await settlePublishedUpdates()
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .running, preview: "New reply", previewMessageID: "reply"))
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .running, previewMessageID: "another"))
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .running, preview: "New reply", previewMessageID: "another"))
        XCTAssertTrue(reasons.isEmpty)
        XCTAssertEqual(store.items.first?.previewMessageID, "another")
        store.apply(.init(session: session, status: .waiting))
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .failed))
        XCTAssertEqual(reasons, [.taskFailed])
        XCTAssertEqual(controller.presentation?.requestsKeyboardFocus, false)
        store.apply(.init(session: session, status: .running))
        await settlePublishedUpdates()
        XCTAssertNil(controller.presentation)
        store.apply(.init(session: session, status: .idle))
        await settlePublishedUpdates()
        XCTAssertNil(controller.presentation)
    }

    /// Native navigation keeps the persistent queue visible and preserves unanswered requests.
    @MainActor
    func testSuccessfulNavigationKeepsPanelAndOtherRowsVisible() async throws {
        let store = AgentInboxStore()
        let pending = fixture(status: .completed, pending: [
            AgentInboxRequest(id: "approval", kind: .approval, text: "请批准")
        ])
        let other = fixture(application: .claudeCode, status: .completed)
        store.apply(.init(session: pending.session, status: pending.status,
                          pendingRequests: pending.pendingRequests, completionID: "pending-turn"))
        store.apply(.init(session: other.session, status: other.status, completionID: "other-turn"))
        let selected = try XCTUnwrap(store.items.first { $0.id == pending.id })
        var isPresented = false
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { _ in isPresented = true }, dismiss: { isPresented = false }
        )
        let model = AgentInboxViewModel(opener: { _ in .conversation }, markRead: controller.acknowledgeOpened)
        controller.show()
        await model.open(selected)
        XCTAssertTrue(isPresented)
        XCTAssertEqual(controller.presentation, .userRequested)
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.items.first { $0.id == selected.id }?.pendingRequests, selected.pendingRequests)
        XCTAssertFalse(try XCTUnwrap(store.items.first { $0.id == selected.id }).isUnread)
        XCTAssertTrue(try XCTUnwrap(store.items.first { $0.id == other.id }).isUnread)
        controller.close()
        XCTAssertFalse(isPresented)
        controller.show()
        XCTAssertTrue(isPresented, "Explicitly hidden messages remain available from the menu")
    }

    /// An explicit visit to an empty inbox stays open, but consuming its last result closes it.
    @MainActor
    func testOpeningLastAntigravityResultClosesMenuCompanionAndAutomaticPanels() async throws {
        for reason in [AgentInboxPresentation.userRequested, .companionRequested, .taskCompleted] {
            let store = AgentInboxStore()
            var dismissals = 0
            let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in },
                                                       dismiss: { dismissals += 1 })
            let item = fixture(application: .antigravity, status: .completed)
            store.apply(.init(session: item.session, status: .completed, completionID: "result"))
            let selected = try XCTUnwrap(store.items.first)
            if reason == .userRequested { controller.show() }
            else if reason == .companionRequested { controller.toggle() }
            else { controller.showCompletion(selected) }
            let model = AgentInboxViewModel(opener: { _ in .conversation }, markRead: controller.acknowledgeOpened)
            await model.open(selected)
            await settlePublishedUpdates()
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertNil(controller.presentation)
            XCTAssertEqual(dismissals, 1)
            controller.show()
            await settlePublishedUpdates()
            XCTAssertEqual(controller.presentation, .userRequested)
        }
    }

    @MainActor
    func testLastRowReadBeforeNavigationReturnsClosesWithoutHidingNewWork() async throws {
        for anotherTurn in [false, true] {
            let store = AgentInboxStore()
            let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in })
            let session = fixture(application: .antigravity, status: .completed).session
            store.apply(.init(session: session, status: .completed, completionID: "initial"))
            let selected = try XCTUnwrap(store.items.first)
            controller.toggle()
            let model = AgentInboxViewModel(opener: { _ in
                store.apply(.init(session: session, status: .idle, nativeHasUnreadTurn: false))
                XCTAssertTrue(store.items.isEmpty)
                if anotherTurn {
                    store.apply(.init(session: session, status: .completed, completionID: "next"))
                }
                return .conversation
            }, markRead: controller.acknowledgeOpened)
            await model.open(selected)
            await settlePublishedUpdates()
            XCTAssertEqual(controller.presentation, anotherTurn ? .companionRequested : nil)
            XCTAssertEqual(store.items.count, anotherTurn ? 1 : 0)
        }
    }

    @MainActor
    func testNativeAntigravityReadClosesLastRowBeforeWindowConfirmationReturns() async throws {
        for reason in [AgentInboxPresentation.userRequested, .companionRequested, .taskCompleted] {
            let store = AgentInboxStore()
            let session = fixture(application: .antigravity, status: .completed).session
            store.apply(.init(session: session, status: .completed, completionID: "result"))
            let selected = try XCTUnwrap(store.items.first)
            var dismissals = 0
            let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in },
                                                       dismiss: { dismissals += 1 })
            let started = expectation(description: "Antigravity activated, waiting for the document URL")
            var finish: CheckedContinuation<Void, Never>?
            let model = AgentInboxViewModel(opener: { _ in
                await withCheckedContinuation { continuation in
                    finish = continuation
                    started.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
                return .applicationOnly
            }, markRead: { _ in XCTFail("The native read already consumed the row") })
            controller.bindNavigation(model)
            if reason == .userRequested { controller.show() }
            else if reason == .companionRequested { controller.toggle() }
            else { controller.showCompletion(selected) }
            let opening = Task { await model.open(selected) }
            await fulfillment(of: [started], timeout: 1)

            store.apply(.init(session: session, status: .idle))
            await settlePublishedUpdates()
            XCTAssertEqual(model.openingID, selected.id, "An idle heartbeat is not a read receipt")
            XCTAssertEqual(controller.presentation, reason)
            store.apply(.init(session: session, status: .idle, nativeHasUnreadTurn: false))
            await settlePublishedUpdates()
            XCTAssertNil(controller.presentation)
            XCTAssertEqual(dismissals, 1)
            XCTAssertFalse(model.isBusy)

            store.apply(.init(session: session, status: .completed, completionID: "next"))
            controller.show()
            finish?.resume()
            await opening.value
            await settlePublishedUpdates()
            XCTAssertNil(model.failure)
            XCTAssertEqual(controller.presentation, .userRequested)
            XCTAssertEqual(store.items.first?.isUnread, true)
            XCTAssertEqual(dismissals, 1)
            store.cancelCompletionAlerts()
        }
    }

    @MainActor
    func testNativeReadReleasesOnlyTheSelectedNavigationAndLeavesOtherRowsUsable() async throws {
        let store = AgentInboxStore()
        let selected = fixture(application: .antigravity, status: .completed)
        let other = fixture(application: .codex, status: .completed)
        store.apply(.init(session: selected.session, status: .completed, completionID: "first"))
        store.apply(.init(session: other.session, status: .completed, completionID: "second"))
        defer { store.cancelCompletionAlerts() }
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in })
        let model = AgentInboxViewModel(opener: { _ in
            store.apply(.init(session: other.session, status: .idle, nativeHasUnreadTurn: false))
            await self.settlePublishedUpdates()
            XCTAssertFalse(Task.isCancelled)
            store.apply(.init(session: other.session, status: .completed, completionID: "third"))
            store.apply(.init(session: selected.session, status: .idle, nativeHasUnreadTurn: false))
            await self.settlePublishedUpdates()
            XCTAssertTrue(Task.isCancelled)
            return .applicationOnly
        }, markRead: { _ in XCTFail("Must not acknowledge another row") })
        controller.bindNavigation(model)
        controller.toggle()
        let item = try XCTUnwrap(store.items.first { $0.id == selected.id })
        await model.open(item)
        XCTAssertEqual(controller.presentation, .companionRequested)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.failure)
        XCTAssertEqual(store.items.map { $0.id }, [other.id])
        XCTAssertEqual(store.items.first?.isUnread, true)
    }

    @MainActor
    func testLateAntigravityReadClearsOnlyItsOwnApplicationOnlyFeedback() async throws {
        let store = AgentInboxStore()
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in })
        let target = fixture(application: .antigravity, status: .completed).session
        store.apply(.init(session: target, status: .completed, completionID: "result"))
        let model = AgentInboxViewModel(opener: { _ in .applicationOnly },
                                        markRead: { _ in XCTFail("No exact navigation receipt") })
        controller.bindNavigation(model)
        controller.show()
        let selected = try XCTUnwrap(store.items.first)
        await model.open(selected)
        await settlePublishedUpdates()
        XCTAssertEqual(model.failure, .openedApplicationOnly)
        XCTAssertEqual(store.items, [selected])
        XCTAssertEqual(controller.presentation, .userRequested)
        store.apply(.init(session: target, status: .idle, nativeHasUnreadTurn: false))
        await settlePublishedUpdates()
        XCTAssertNil(controller.presentation)
        XCTAssertNil(model.failure)
    }

    @MainActor
    func testFailedOpenAndSourceWarningKeepManualPanelVisible() async throws {
        let store = AgentInboxStore()
        let controller = AgentInboxPanelController(storeProvider: { store }, present: { _ in })
        let session = fixture(application: .antigravity, status: .completed).session
        store.apply(.init(session: session, status: .completed, completionID: "result"))
        let selected = try XCTUnwrap(store.items.first)
        controller.show()
        let model = AgentInboxViewModel(opener: { _ in throw FixtureFailure.unavailable },
                                        markRead: controller.acknowledgeOpened)
        await model.open(selected)
        XCTAssertEqual(controller.presentation, .userRequested)
        XCTAssertEqual(store.items, [selected])
        store.setSourceIssue(.incompatibleFormat, for: .codex)
        model.acknowledge(selected)
        await settlePublishedUpdates()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(controller.presentation, .userRequested)
    }

    /// Closing a draft invalidates late native callbacks without consuming the message.
    @MainActor
    func testResetInvalidatesAnInFlightNavigationResult() async {
        let started = expectation(description: "Native opening started")
        var finish: CheckedContinuation<Void, Never>?
        var markedRead = false
        let model = AgentInboxViewModel(
            opener: { _ in
                await withCheckedContinuation { continuation in
                    finish = continuation
                    started.fulfill()
                }
                return .conversation
            }, markRead: { _ in markedRead = true }
        )
        let opening = Task { await model.open(fixture(status: .completed)) }
        await fulfillment(of: [started], timeout: 1)
        model.resetPresentation()
        finish?.resume()
        await opening.value
        XCTAssertFalse(markedRead)
        XCTAssertNil(model.openingID)
        XCTAssertNil(model.failure)
    }

    /// Both providers' completed reports are consumed locally without native navigation or read sync.
    @MainActor
    func testAcknowledgementIsLocalForBothProviders() {
        for provider in AgentDesktopApplication.allCases {
            let item = fixture(application: provider, status: .completed)
            var acknowledged: [AgentInboxItem] = []
            let model = AgentInboxViewModel(
                opener: { _ in
                    XCTFail("Acknowledging must not navigate")
                    return .conversation
                },
                markRead: { acknowledged.append($0) }
            )
            model.acknowledge(item)
            XCTAssertEqual(acknowledged, [item])
            XCTAssertNil(model.failure)
            XCTAssertFalse(model.isBusy)
        }
    }

    /// Acknowledgement copy describes MyType's local action in both supported languages.
    func testAcknowledgementCopyDoesNotPromiseNativeReadSync() {
        XCTAssertEqual(AgentInboxCopy.text(.acknowledgeHint, language: .zh),
                       "移除这条消息，不打开会话。")
        XCTAssertEqual(AgentInboxCopy.text(.acknowledgeHint, language: .en),
                       "Remove this update without opening the conversation.")
    }

    /// Neither unanswered questions nor an active agent can be acknowledged through a checkmark.
    @MainActor
    func testAcknowledgementDoesNotClearRequestsOrActiveWork() {
        let model = AgentInboxViewModel(markRead: { _ in XCTFail("Must not consume") })
        model.acknowledge(fixture(status: .running))
        model.acknowledge(fixture(status: .waiting))
        model.acknowledge(fixture(status: .completed, pending: [.init(id: "q", kind: .input, text: "Reply")]))
        model.acknowledge(fixture(status: .completed, pending: [.init(id: "p", kind: .approval, text: "Approve")]))
    }

    /// A stale visible card cannot consume a newer completion even when its preview is identical.
    @MainActor
    func testAcknowledgementDoesNotConsumeNewerCompletion() throws {
        let store = AgentInboxStore()
        let session = fixture(status: .completed).session
        store.apply(.init(session: session, status: .completed, completionID: "turn-one",
                          observedAt: Date(timeIntervalSince1970: 20)))
        let selected = try XCTUnwrap(store.items.first)
        store.apply(.init(session: session, status: .completed, completionID: "turn-two",
                          observedAt: Date(timeIntervalSince1970: 30)))
        let model = AgentInboxViewModel(markRead: { store.acknowledgeOpened($0) })
        model.acknowledge(selected)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.updatedAt, Date(timeIntervalSince1970: 30))
        XCTAssertTrue(try XCTUnwrap(store.items.first).isUnread)
        model.acknowledge(try XCTUnwrap(store.items.first))
        XCTAssertTrue(store.items.isEmpty)
    }

    /// Quiet automatic panels hide without clearing workers, and fresh attention can reveal them again.
    @MainActor
    func testAutomaticPresentationHidesWhenOnlyBackgroundWorkRemains() async {
        let store = AgentInboxStore()
        let completed = fixture(status: .completed)
        store.apply(.init(session: completed.session, status: .completed, completionID: "unread-turn"))
        let hidden = expectation(description: "Quiet notification closes")
        hidden.assertForOverFulfill = true
        var dismissals = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { _ in }, dismiss: { dismissals += 1; hidden.fulfill() }
        )
        controller.showCompletion(completed)
        store.apply(.init(session: completed.session, status: .running))
        await fulfillment(of: [hidden], timeout: 1)
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.status, .running)
        let request = AgentInboxRequest(id: "input", kind: .input, text: "请选择")
        store.apply(.init(session: completed.session, status: .waiting, pendingRequests: [request]))
        controller.showRequest(fixture(status: .waiting, pending: [request]))
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .needsResponse)
        XCTAssertEqual(controller.presentation?.requestsKeyboardFocus, false)
        XCTAssertEqual(dismissals, 1)
    }

    /// User-opened queues remain visible through later automatic alerts, worker-only and empty states.
    @MainActor
    func testManualPresentationStaysVisibleWhenAttentionClears() async {
        let store = AgentInboxStore()
        let completed = fixture(status: .completed)
        store.apply(.init(session: completed.session, status: .completed, completionID: "unread-turn"))
        var dismissals = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { _ in }, dismiss: { dismissals += 1 }
        )
        controller.showCompletion(completed)
        controller.show()
        controller.showCompletion(completed)
        store.apply(.init(session: completed.session, status: .running))
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .userRequested)
        store.dismiss(completed.id)
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .userRequested)
        XCTAssertEqual(dismissals, 0)
        controller.close()
        XCTAssertEqual(dismissals, 1)
    }

    /// Transient remove/append publications cannot hide an automatic queue with remaining requests.
    @MainActor
    func testCompletedStoreMutationKeepsPendingAttentionVisible() async {
        let store = AgentInboxStore()
        let request = AgentInboxRequest(id: "approval", kind: .approval, text: "请批准")
        let item = fixture(status: .running, pending: [request])
        store.apply(.init(session: item.session, status: .running, pendingRequests: [request]))
        var dismissals = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { _ in }, dismiss: { dismissals += 1 }
        )
        controller.showRequest(item)
        store.apply(.init(session: item.session, status: .running, pendingRequests: [request], preview: "Updated detail"))
        store.markRead(item.id)
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .needsResponse)
        XCTAssertEqual(dismissals, 0)
        XCTAssertEqual(store.items.first?.pendingRequests, [request])
    }

    /// Empty queues and only background work are quiet; requests, unread results and failures are not.
    func testQuietPolicyPreservesAttentionAndNavigationFeedback() {
        for reason in [AgentInboxPresentation.taskCompleted, .needsResponse] {
            XCTAssertTrue(reason.shouldHideWhenQuiet(items: []))
            for status in [AgentInboxStatus.running, .waiting, .interrupted] {
                XCTAssertTrue(reason.shouldHideWhenQuiet(items: [fixture(status: status)]))
            }
            for status in [AgentInboxStatus.completed, .failed, .unknown, .idle] {
                XCTAssertFalse(reason.shouldHideWhenQuiet(items: [fixture(status: status)]))
            }
            for kind in [AgentInboxRequest.Kind.input, .approval] {
                for status in [AgentInboxStatus.running, .interrupted] {
                    var item = fixture(status: status, pending: [.init(id: "request", kind: kind, text: "Review")])
                    item.isUnread = false
                    XCTAssertFalse(reason.shouldHideWhenQuiet(items: [item]))
                }
            }
            XCTAssertFalse(reason.shouldHideWhenQuiet(items: [], configurationError: true))
            XCTAssertFalse(reason.shouldHideWhenQuiet(items: [], hasSourceIssue: true))
            XCTAssertFalse(reason.shouldHideWhenQuiet(items: [], isOpening: true))
            XCTAssertFalse(reason.shouldHideWhenQuiet(items: [], hasOpenFailure: true))
        }
        XCTAssertFalse(AgentInboxPresentation.userRequested.shouldHideWhenQuiet(items: []))
        XCTAssertFalse(AgentInboxPresentation.userRequested.shouldHideWhenQuiet(items: [fixture(status: .running)]))
    }

    /// A source warning uses the existing queue entry and never reveals a hidden panel by itself.
    @MainActor
    func testSourceIssueDoesNotRevealAHiddenPanel() async {
        let store = AgentInboxStore()
        var reasons: [AgentInboxPresentation] = []
        var dismissals = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { reasons.append($0) }, dismiss: { dismissals += 1 }
        )
        controller.show()
        controller.close()
        reasons.removeAll()
        dismissals = 0

        store.setSourceIssue(.incompatibleFormat, for: .codex)
        await settlePublishedUpdates()

        XCTAssertNil(controller.presentation)
        XCTAssertTrue(reasons.isEmpty)
        XCTAssertEqual(dismissals, 0)
    }

    /// Empty and worker-only automatic panels retain warnings until every affected source recovers.
    @MainActor
    func testAutomaticPanelRetainsSourceWarningsUntilAllSourcesRecover() async {
        for hasMessages in [false, true] {
            var configuration = AgentNotificationConfiguration()
            configuration.completionAlertDelaySeconds = 0
            let store = AgentInboxStore(configuration: configuration)
            let completed = fixture(status: .completed)
            store.apply(.init(session: completed.session, status: .completed, completionID: "turn"))
            store.setSourceIssue(.incompatibleFormat, for: .codex)
            store.setSourceIssue(.incompatibleFormat, for: .claudeCode)
            var reasons: [AgentInboxPresentation] = []
            var dismissals = 0
            let controller = AgentInboxPanelController(
                storeProvider: { store }, present: { reasons.append($0) }, dismiss: { dismissals += 1 }
            )
            controller.showCompletion(completed)
            if hasMessages {
                store.apply(.init(session: completed.session, status: .running))
            } else {
                store.dismiss(completed.id)
            }
            await settlePublishedUpdates()
            XCTAssertEqual(controller.presentation, .taskCompleted)
            XCTAssertEqual(dismissals, 0)

            store.setSourceIssue(nil, for: .codex)
            await settlePublishedUpdates()
            XCTAssertEqual(controller.presentation, .taskCompleted)
            XCTAssertEqual(dismissals, 0)
            XCTAssertEqual(reasons, [.taskCompleted])

            store.setSourceIssue(nil, for: .claudeCode)
            await settlePublishedUpdates()
            XCTAssertNil(controller.presentation)
            XCTAssertEqual(dismissals, 1)
            XCTAssertEqual(store.items.count, hasMessages ? 1 : 0)
            if hasMessages { XCTAssertEqual(store.items.first?.status, .running) }
        }
    }

    /// Recovering a source never hides a queue opened explicitly by the user.
    @MainActor
    func testManualPanelRemainsVisibleAfterSourceRecovery() async {
        let store = AgentInboxStore()
        var dismissals = 0
        let controller = AgentInboxPanelController(
            storeProvider: { store }, present: { _ in }, dismiss: { dismissals += 1 }
        )
        controller.show()
        store.setSourceIssue(.incompatibleFormat, for: .codex)
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .userRequested)

        store.setSourceIssue(nil, for: .codex)
        await settlePublishedUpdates()
        XCTAssertEqual(controller.presentation, .userRequested)
        XCTAssertEqual(dismissals, 0)
        controller.close()
    }

    /// Waits for already enqueued main-queue publications without a wall-clock delay or native window.
    @MainActor
    private func settlePublishedUpdates() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Sizes one, two, and three messages naturally while excess messages use the same viewport.
    func testMeasuredHeightCapsAtThreeRowsAndShrinksWhenRemoved() {
        let layout = AgentInboxPanelLayout()
        let measurements: [AgentInboxMeasuredElement: CGFloat] = [
            .header: 80, .row("a"): 100, .row("b"): 140, .row("c"): 120, .row("d"): 400
        ]
        let one = layout.contentHeight(itemIDs: ["a"], measurements: measurements)
        let two = layout.contentHeight(itemIDs: ["a", "b"], measurements: measurements)
        let three = layout.contentHeight(itemIDs: ["a", "b", "c"], measurements: measurements)
        XCTAssertEqual(one, 80 + 100 + layout.listBottomInset)
        XCTAssertEqual(two, 80 + 2 * 140 + layout.rowSpacing + layout.listBottomInset)
        XCTAssertEqual(three, 80 + 3 * 140 + 2 * layout.rowSpacing + layout.listBottomInset)
        XCTAssertEqual(layout.contentHeight(itemIDs: ["a", "b", "c", "d"], measurements: measurements), three)
        XCTAssertEqual(layout.minimumRowHeight(itemIDs: ["a", "b", "c", "d"], measurements: measurements), 140)
        XCTAssertGreaterThan(4 * 140 + 3 * layout.rowSpacing, three - 80 - layout.listBottomInset,
                             "Even shorter later rows occupy the minimum slot, so four cannot fit")
        XCTAssertLessThan(one, two)
        XCTAssertLessThan(two, three)
        XCTAssertEqual(layout.contentHeight(itemIDs: [], measurements: [.header: 80, .empty: 110]), 190)
    }

    /// Uses fresh language, warning, and row measurements rather than a cached fixed panel height.
    func testMeasuredHeightRespondsToLanguageAndVisibleErrors() {
        let layout = AgentInboxPanelLayout()
        let chinese: [AgentInboxMeasuredElement: CGFloat] = [.header: 80, .row("a"): 110]
        let english: [AgentInboxMeasuredElement: CGFloat] = [.header: 100, .row("a"): 125, .warning: 40]
        XCTAssertEqual(layout.contentHeight(itemIDs: ["a"], measurements: english)
                       - layout.contentHeight(itemIDs: ["a"], measurements: chinese), 75)
        XCTAssertEqual(layout.contentHeight(itemIDs: ["a"], measurements: chinese), 190 + layout.listBottomInset)
    }

    /// Content growth and shrinkage keep the display's top-right corner within smaller screens.
    func testPanelFrameKeepsDisplayTopRightAndClampsToScreen() {
        let layout = AgentInboxPanelLayout()
        let screen = NSRect(x: -1200, y: 100, width: 1200, height: 800)
        let one = layout.frame(contentHeight: 200, visibleFrame: screen)
        let three = layout.frame(contentHeight: 600, visibleFrame: screen)
        XCTAssertEqual(one.maxX, screen.maxX - layout.screenInset)
        XCTAssertEqual(one.maxY, screen.maxY - layout.screenInset)
        XCTAssertEqual(one.maxX, three.maxX)
        XCTAssertEqual(one.maxY, three.maxY)
        XCTAssertEqual(three.height, 600)
        let capped = layout.frame(contentHeight: 2000, visibleFrame: screen)
        XCTAssertEqual(capped.height, screen.height - layout.screenInset * 2)
        XCTAssertTrue(screen.contains(capped))
        let shrunk = layout.frame(contentHeight: 80, visibleFrame: screen)
        XCTAssertEqual(shrunk.maxX, one.maxX)
        XCTAssertEqual(shrunk.maxY, one.maxY)
        let tiny = NSRect(x: 0, y: 0, width: 320, height: 480)
        XCTAssertTrue(tiny.contains(layout.frame(contentHeight: 700, visibleFrame: tiny)))
    }

    /// Builds a provider-qualified native conversation without reading user data.
    ///
    /// Args:
    ///   application: Native app used for exact routing assertions.
    ///   status: Current observed status.
    ///   pending: Independent unresolved native questions and approvals.
    ///   capability: Optional unsupported navigation fixture.
    ///
    /// Returns:
    ///   A deterministic unread queue item.
    private func fixture(
        application: AgentDesktopApplication = .codex,
        status: AgentInboxStatus,
        pending: [AgentInboxRequest] = [],
        capability: AgentSessionOpenCapability? = nil
    ) -> AgentInboxItem {
        let id = "12345678-1234-1234-1234-123456789abc"
        let nativeCapability: AgentSessionOpenCapability = switch application {
        case .codex: .codexDeepLink
        case .claudeCode: .claudeNativeDeepLink
        case .antigravity: .antigravityLocalNavigation
        case .workBuddy: .workBuddyNativeNavigation
        }
        let session = AgentSessionDescriptor(
            sessionID: application == .claudeCode ? "local_" + id : id,
            application: application, title: "MyType 体验包", workspacePath: "/fixture/unused",
            updatedAt: 100, matchTexts: [],
            openCapability: capability ?? nativeCapability
        )
        return AgentInboxItem(
            session: session, status: status, pendingRequests: pending,
            preview: "原始回复", updatedAt: Date(timeIntervalSince1970: 100), isUnread: true
        )
    }

    private enum FixtureFailure: Error {
        case unavailable
    }
}
