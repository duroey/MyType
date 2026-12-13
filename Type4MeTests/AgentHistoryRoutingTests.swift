import Foundation
import XCTest
@testable import Type4Me

final class AgentHistoryRoutingTests: XCTestCase {
    private actor SearchGate {
        private var continuation: CheckedContinuation<[AgentsViewSearchHit]?, Never>?
        private var released = false
        private(set) var started = false

        /// Suspends a fixture lookup to reproduce cancellation during an asynchronous skip.
        ///
        /// Returns:
        ///   Nil after release, representing the explicitly disabled history provider.
        func search() async -> [AgentsViewSearchHit]? {
            started = true
            if released { return nil }
            return await withCheckedContinuation { continuation = $0 }
        }

        /// Releases a pending or future fixture lookup without touching network state.
        func release() {
            released = true
            continuation?.resume(returning: nil)
            continuation = nil
        }
    }

    private actor ChoiceGate {
        private var continuation: CheckedContinuation<AgentActivityCandidate?, Never>?
        private var released = false
        private var selected: AgentActivityCandidate?

        /// Keeps the inert picker pending until the test issues an explicit choice or cancellation.
        ///
        /// Returns:
        ///   The test-owned choice supplied at release.
        func choose() async -> AgentActivityCandidate? {
            if released { return selected }
            return await withCheckedContinuation { continuation = $0 }
        }

        /// Releases the pending picker without showing UI or navigating an installed application.
        ///
        /// Args:
        ///   candidate: Explicit synthetic choice, or nil when another command dismissed the picker.
        func release(_ candidate: AgentActivityCandidate? = nil) {
            released = true
            selected = candidate
            continuation?.resume(returning: candidate)
            continuation = nil
        }
    }

    private final class AccessGate: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = true

        /// Rejects access after the fixture revokes consent without changing real user preferences.
        ///
        /// Raises:
        ///   AgentSessionPrivacyError: Synthetic session access has been withdrawn.
        func requireAccess() throws {
            lock.lock()
            defer { lock.unlock() }
            guard allowed else { throw AgentSessionPrivacyError.accessRequired }
        }

        /// Withdraws only the permission state owned by this fixture.
        func revoke() {
            lock.lock()
            defer { lock.unlock() }
            allowed = false
        }
    }

    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var choices: [AgentActivityCandidate] = []
        private var opened: [AgentSessionDescriptor] = []
        private var queries: [AgentSearchQuery] = []

        /// Records only synthetic topic strings passed to the search boundary.
        ///
        /// Args:
        ///   query: Test-owned search text.
        func searched(_ query: AgentSearchQuery) {
            lock.lock()
            defer { lock.unlock() }
            queries.append(query)
        }

        /// Returns search topics observed by this isolated fixture.
        ///
        /// Returns:
        ///   Topics in request order.
        func searchTopics() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return queries.map(\.text)
        }

        /// Returns test-owned structured queries in their observed request order.
        func searchQueries() -> [AgentSearchQuery] {
            lock.lock()
            defer { lock.unlock() }
            return queries
        }

        /// Captures presented rows without creating a real picker or opening applications.
        ///
        /// Args:
        ///   rows: Frozen candidates produced by the router.
        func offered(_ rows: [AgentActivityCandidate]) {
            lock.lock()
            defer { lock.unlock() }
            choices = rows
        }

        /// Records inert native navigation requests for accidental-open detection.
        ///
        /// Args:
        ///   session: Native descriptor passed to the opener boundary.
        func open(_ session: AgentSessionDescriptor) {
            lock.lock()
            defer { lock.unlock() }
            opened.append(session)
        }

        /// Reads a synchronized snapshot of all externally visible router effects.
        ///
        /// Returns:
        ///   Presented candidates and accepted inert opening requests.
        func snapshot() -> ([AgentActivityCandidate], [AgentSessionDescriptor]) {
            lock.lock()
            defer { lock.unlock() }
            return (choices, opened)
        }
    }

    private var root: URL!

    /// Creates an isolated activity file so checks cannot change real user associations.
    ///
    /// Raises:
    ///   Error: The temporary directory could not be created.
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Removes only this test's temporary activity data.
    ///
    /// Raises:
    ///   Error: The temporary directory could not be removed.
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private var work: AgentSessionDescriptor {
        .init(sessionID: "22222222-2222-4222-8222-222222222222", application: .codex,
              title: "MyType 项目进度", workspacePath: nil, updatedAt: 10, matchTexts: [],
              openCapability: .chatGPTConversation)
    }

    func testWorkTitleAndCodexMessageRemainIndependentEvenWithTheSameUUID() async throws {
        let target = work
        let local = descriptor(target.sessionID, title: target.title)
        let capture = Capture()
        let chooser = ChoiceGate()
        let router = makeRouter(sessions: [local, target], capture: capture,
            chooser: { _, _, _, _ in await chooser.choose() }) { _ in
            [.init(sessionID: local.id, agent: "codex", snippet: "项目进度")]
        }
        let result = await router.handle("项目进度")
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.session.id), [target.id, local.id])
        XCTAssertEqual(rows.map(\.sourceDisplayName), ["ChatGPT Work", "Codex"])
        XCTAssertEqual(AgentActivityPickerCopy.notices(query: "项目进度", candidates: rows), [.workTitles])
        XCTAssertNil(rows.first?.evidence)
        XCTAssertEqual(rows.last?.evidence?.snippet, "项目进度")
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        let opened = await router.handle("第一条")
        await chooser.release()
        XCTAssertEqual(opened.outcome, .requestedOpen)
        XCTAssertEqual(capture.snapshot().1, [target])
        for language in [AppLanguage.zh, .en, .zh] {
            XCTAssertTrue(opened.message(language: language).contains("ChatGPT Work"))
            let notice = AgentActivityPickerCopy.text(.workTitles, language: language)
            XCTAssertTrue(notice.contains(language == .zh ? "仅按标题" : "titles only"))
        }
    }

    func testWorkScopeSkipsTranscriptSearchAndExcludesOtherProvidersAndMessageDates() async {
        let capture = Capture()
        let router = makeRouter(sessions: [work, descriptor("other", title: work.title)], capture: capture) { query in
            capture.searched(query)
            return []
        }
        let result = await router.handle("搜索 ChatGPT Work 里的 my type")
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.session), [work])
        let missing = await router.handle("ChatGPT Work 里不存在的标题")
        XCTAssertEqual(missing.outcome, .noMatch)
        let dated = await router.handle("ChatGPT Work 里昨天讨论的项目进度")
        XCTAssertEqual(dated.outcome, .historyTimeUnavailable)
        XCTAssertTrue(capture.searchTopics().isEmpty)
        let codex = await router.handle("Codex 里的项目进度")
        XCTAssertEqual(codex.outcome, .noMatch)
        XCTAssertEqual(capture.searchTopics(), ["项目进度"])
    }

    func testWorkTitleIsAvailableWhenMessageIndexIsEmptyOrUpdating() async {
        for updating in [false, true] {
            let capture = Capture()
            let router = makeRouter(sessions: [work], capture: capture) { _ in
                if updating { throw AgentsViewSearchError.indexUpdating }
                return []
            }
            let result = await router.handle("进度")
            XCTAssertEqual(result.outcome, .selectionRequired)
            let rows = await offeredRows(capture)
            XCTAssertEqual(rows.map(\.session), [work])
            XCTAssertTrue(capture.snapshot().1.isEmpty)
        }
    }

    func testWorkCatalogIsNavigationOnlyAndSurvivesAnUnavailableCodexDatabase() throws {
        let target = work
        let catalog = AgentSessionCatalog(accessCheck: {},
            codexLoader: { throw AgentSessionCatalogError.metadataUnavailable }, claudeLoader: { [] },
            workBuddyLoader: { [] }, antigravityLoader: { [] }, workHistoryLoader: { [target] })
        XCTAssertTrue(try catalog.loadSessions().sessions.isEmpty)
        XCTAssertEqual(try catalog.loadSessions(includingChatGPTWork: true).sessions, [target])
    }

    /// Keeps the previous topic when a second utterance only narrows the owning agent.
    ///
    /// Raises:
    ///   Error: Isolated activity persistence failed.
    func testProviderCorrectionKeepsTopicAndFiltersOtherApp() async throws {
        let codex = descriptor("target", title: "MyType 开发")
        let engineID = "22222222-2222-4222-8222-222222222222"
        let claude = AgentSessionDescriptor(
            sessionID: "local_other", application: .claudeCode, title: "讨论 Codex 接口", workspacePath: nil,
            updatedAt: 2, matchTexts: [], openCapability: .claudeNativeDeepLink, engineSessionID: engineID
        )
        let hits = [
            AgentsViewSearchHit(sessionID: engineID, agent: "claude", snippet: "MyType 与 Codex"),
            AgentsViewSearchHit(sessionID: "codex:target", agent: "codex", snippet: "MyType 开发"),
        ]
        let capture = Capture()
        let router = makeRouter(sessions: [codex, claude], capture: capture) { query in
            capture.searched(query)
            return hits
        }
        _ = await router.handle("My type 的开发是", launch: false)
        _ = await offeredRows(capture)
        // The command classifier cancels the old picker before routing the next utterance.
        await router.cancelPendingSelection()
        _ = await router.handle("CoDex 的那个", launch: false)
        for _ in 0..<100 {
            if capture.snapshot().0.map(\.application) == [.codex] { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(capture.searchTopics(), ["My type 的开发是", "My type 的开发是"])
        XCTAssertEqual(capture.snapshot().0.map(\.application), [.codex])
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Filters WorkBuddy evidence before presentation and opens only the native row explicitly selected.
    func testWorkBuddyHistoryRequiresChoiceBeforeExactNativeOpen() async throws {
        let first = descriptor("work-first", title: "同名会话", application: .workBuddy)
        let target = descriptor("local:work_target.2", title: "同名会话", application: .workBuddy)
        let codex = descriptor("other-app", title: "同名会话")
        let capture = Capture()
        let chooser = ChoiceGate()
        let router = makeRouter(sessions: [codex, first, target], capture: capture,
                                chooser: { _, _, _, _ in await chooser.choose() }) { query in
            capture.searched(query)
            return [
                .init(sessionID: "codex:other-app", agent: "codex", snippet: "最高排名", score: 0.9),
                .init(sessionID: "workbuddy:work-first", agent: "workbuddy", snippet: "第一条线索", score: 0.8),
                .init(sessionID: "workbuddy:local:work_target.2", agent: "workbuddy", snippet: "明确选择的线索", score: 0.1),
            ]
        }
        let result = await router.handle("WorkBuddy里的MyType")
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(capture.searchQueries().first?.agent, "workbuddy")
        XCTAssertEqual(capture.searchTopics(), ["MyType"])
        XCTAssertEqual(rows.map(\.sessionID), [first.sessionID, target.sessionID])
        XCTAssertEqual(rows.map(\.application), [.workBuddy, .workBuddy])
        XCTAssertTrue(capture.snapshot().1.isEmpty, "History rank must not dispatch a navigation request")
        let chosen = await router.handle("第二个")
        await chooser.release()
        XCTAssertEqual(chosen.outcome, .requestedOpen)
        XCTAssertEqual(chosen.application, .workBuddy)
        XCTAssertEqual(capture.snapshot().1, [target])
        XCTAssertEqual(capture.snapshot().1.first?.openCapability, .workBuddyNativeNavigation)
    }

    /// Keeps an offline Antigravity content hit pending until an explicit choice requests its exact native UUID.
    func testAntigravityHistoryRequiresChoiceBeforeExactNativeOpen() async throws {
        let id = "11111111-1111-4111-8111-111111111111"
        let target = descriptor(id, title: "", application: .antigravity)
        let capture = Capture()
        let chooser = ChoiceGate()
        let router = makeRouter(sessions: [target], capture: capture, chooser: { _, _, _, _ in await chooser.choose() }) { query in
            capture.searched(query)
            return [.init(sessionID: "antigravity:" + id, agent: "antigravity", snippet: "visible fixture", score: 1)]
        }
        let initial = await router.handle("Antigrappy里的fixture")
        XCTAssertEqual(initial.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.sessionID), [id])
        XCTAssertEqual(capture.searchQueries().first?.agent, "antigravity")
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        let selected = await router.handle("第一个")
        await chooser.release()
        XCTAssertEqual(selected.outcome, .requestedOpen)
        XCTAssertEqual(capture.snapshot().1, [target])
    }

    /// Treats Claude, WorkBuddy and Antigravity as distinct native applications for source-only filters.
    func testClaudeMetadataFilterDoesNotIncludeWorkBuddyOrAntigravity() async throws {
        let claude = descriptor("local_claude", title: "MyType", application: .claudeCode)
        let capture = Capture()
        let router = makeRouter(sessions: [
            claude, descriptor("work-target", title: "MyType", application: .workBuddy),
            descriptor("gravity-target", title: "MyType", application: .antigravity),
        ], capture: capture) { query in capture.searched(query); return [] }
        let result = await router.handle("Claude 的那个", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.application), [.claudeCode])
        XCTAssertTrue(capture.searchQueries().isEmpty)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Keeps an unavailable WorkBuddy catalog from blocking an explicitly scoped Claude lookup.
    func testWorkBuddyCatalogFailureDoesNotImpersonateClaudeFailure() async throws {
        let engineID = "22222222-2222-4222-8222-222222222222"
        let claude = AgentSessionDescriptor(
            sessionID: "local_claude", application: .claudeCode, title: "MyType", workspacePath: nil,
            updatedAt: 1, matchTexts: [], openCapability: .claudeNativeDeepLink, engineSessionID: engineID
        )
        let capture = Capture()
        let router = makeRouter(sessions: [claude], capture: capture, unavailable: [.workBuddy]) { _ in
            [.init(sessionID: engineID, agent: "claude", snippet: "MyType")]
        }
        let result = await router.handle("Claude里聊MyType", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.application), [.claudeCode])
        await router.cancelPendingSelection()
    }

    /// Reports an unmapped WorkBuddy archive lead instead of opening a similarly titled native session.
    func testUnmappedWorkBuddyHitPreservesOwningSourceAndDoesNotOpenByTitle() async throws {
        let capture = Capture()
        let router = makeRouter(
            sessions: [descriptor("work-recent", title: "MyType", application: .workBuddy)], capture: capture,
            open: { destination in
                guard case .session(let session) = destination else {
                    XCTFail("Expected a native WorkBuddy membership check")
                    return .applicationOnly
                }
                XCTAssertEqual(session.application, .workBuddy)
                XCTAssertEqual(session.sessionID, "work-missing")
                return .applicationOnly
            }
        ) { _ in [.init(sessionID: "workbuddy:work-missing", agent: "workbuddy", snippet: "MyType")] }
        let result = await router.handle("WorkBuddy里的MyType")
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.first?.application, .workBuddy)
        XCTAssertEqual(rows.first?.canOpen, true)
        let selection = await router.handle("第一条")
        XCTAssertEqual(selection.outcome, .openedProviderOnly)
        XCTAssertEqual(selection.application, .workBuddy)
        await router.cancelPendingSelection()
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Preserves half-open matched-message dates when WorkBuddy is the explicit source.
    func testWorkBuddyMessageDateIsRecheckedBeforeOfferingNativeRows() async throws {
        let target = descriptor("work-target", title: "MyType", application: .workBuddy)
        let end = descriptor("work-end", title: "MyType", application: .workBuddy)
        let capture = Capture()
        let router = makeRouter(sessions: [target, end], capture: capture) { query in
            capture.searched(query)
            let interval = try XCTUnwrap(query.messageInterval)
            return [
                .init(sessionID: "workbuddy:work-target", agent: "workbuddy", snippet: "旧消息",
                      timestamp: interval.start.addingTimeInterval(-1), score: 0.9),
                .init(sessionID: "workbuddy:work-target", agent: "workbuddy", snippet: "当天消息",
                      timestamp: interval.start, score: 0.1),
                .init(sessionID: "workbuddy:work-end", agent: "workbuddy", snippet: "结束边界",
                      timestamp: interval.end),
            ]
        }
        let result = await router.handle("WorkBuddy里昨天聊MyType", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(capture.searchQueries().first?.agent, "workbuddy")
        XCTAssertEqual(rows.map(\.sessionID), [target.sessionID])
        XCTAssertEqual(rows.first?.evidence?.snippet, "当天消息")
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Drops a WorkBuddy search response when permission is revoked while the provider is awaiting data.
    func testWorkBuddySearchCannotPresentAfterPermissionRevocation() async throws {
        let capture = Capture()
        let access = AccessGate()
        let router = makeRouter(
            sessions: [descriptor("work-target", title: "MyType", application: .workBuddy)], capture: capture,
            accessCheck: { try access.requireAccess() }
        ) { _ in
            access.revoke()
            return [.init(sessionID: "workbuddy:work-target", agent: "workbuddy", snippet: "MyType")]
        }
        let result = await router.handle("WorkBuddy里的MyType")
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertTrue(capture.snapshot().0.isEmpty)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Rechecks permission when an explicit ordinal attempts to open a previously offered WorkBuddy row.
    func testWorkBuddyChoiceCannotOpenAfterPermissionRevocation() async throws {
        let capture = Capture()
        let access = AccessGate()
        let chooser = ChoiceGate()
        let router = makeRouter(
            sessions: [descriptor("work-target", title: "MyType", application: .workBuddy)], capture: capture,
            accessCheck: { try access.requireAccess() }, chooser: { _, _, _, _ in await chooser.choose() }
        ) { _ in [.init(sessionID: "workbuddy:work-target", agent: "workbuddy", snippet: "MyType")] }
        let initial = await router.handle("WorkBuddy里的MyType")
        XCTAssertEqual(initial.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.count, 1)
        access.revoke()
        let result = await router.handle("第一个")
        await chooser.release()
        XCTAssertEqual(result.outcome, .sessionAccessRequired)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Carries dates into a source correction, but does not leak constraints into a new topic.
    func testRefinementRetainsMessageDateAndNewTopicResetsConstraints() async throws {
        let capture = Capture()
        let router = makeRouter(sessions: [descriptor("target", title: "MyType")], capture: capture) {
            capture.searched($0)
            return []
        }
        _ = await router.handle("昨天聊的MyType", launch: false)
        await router.cancelPendingSelection()
        _ = await router.handle("Codex 的那个", launch: false)
        _ = await router.handle("另外一个研究项目", launch: false)
        let queries = capture.searchQueries()
        XCTAssertEqual(queries.count, 3)
        XCTAssertEqual(queries[1].text, "MyType")
        XCTAssertEqual(queries[1].agent, "codex")
        XCTAssertEqual(queries[1].messageInterval, queries[0].messageInterval)
        XCTAssertNotNil(queries[1].messageInterval)
        XCTAssertNil(queries[2].agent)
        XCTAssertNil(queries[2].messageInterval)
        await router.cancelPendingSelection()
    }

    /// Ensures cancelled or expired topics are not reused by a later source-only utterance.
    func testCancellationAndExpirationClearRefinementTopic() async throws {
        let capture = Capture()
        let clock = FixtureClock()
        let router = makeRouter(sessions: [descriptor("target", title: "MyType")], capture: capture,
                                now: { clock.read() }) {
            capture.searched($0)
            return []
        }
        _ = await router.handle("MyType", launch: false)
        _ = await router.handle("取消", launch: false)
        _ = await router.handle("Codex 的那个", launch: false)
        XCTAssertEqual(capture.searchTopics(), ["MyType"])
        _ = await router.handle("另一个主题", launch: false)
        clock.advance(AgentSearchQuery.Configuration().contextLifetimeSeconds + 1)
        _ = await router.handle("Codex 的那个", launch: false)
        XCTAssertEqual(capture.searchTopics(), ["MyType", "另一个主题"])
        await router.cancelPendingSelection()
    }

    /// Rechecks message dates and does not use a confirmed alias to bypass explicit constraints.
    func testMessageDateRequiresEligibleEvidenceDespiteConfirmedAlias() async throws {
        let session = descriptor("target", title: "MyType")
        let store = AgentActivityStore(accessCheck: {}, fileURL: root.appendingPathComponent("dated.json"))
        let snapshot = try await store.reconcile(sessions: [session])
        let activity = try XCTUnwrap(snapshot.activities.first)
        try await store.markOpened(activityID: activity.id, sessionKey: session.id, queryAlias: "昨天聊的MyType")
        let capture = Capture()
        let router = makeRouter(sessions: [session], capture: capture, store: store) { query in
            capture.searched(query)
            let interval = try XCTUnwrap(query.messageInterval)
            return [AgentsViewSearchHit(sessionID: "codex:target", agent: "codex", snippet: "旧消息",
                                        timestamp: interval.start.addingTimeInterval(-1))]
        }
        let result = await router.handle("昨天聊的MyType", launch: false)
        XCTAssertEqual(result.outcome, .noMatch)
        XCTAssertEqual(capture.searchTopics(), ["MyType"])
        XCTAssertTrue(capture.snapshot().0.isEmpty)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        let disabled = makeRouter(sessions: [session], capture: Capture()) { _ in nil }
        let unavailable = await disabled.handle("昨天聊的MyType", launch: false)
        XCTAssertEqual(unavailable.outcome, .historyTimeUnavailable)
        XCTAssertNotEqual(unavailable.message(language: .zh), unavailable.message(language: .en))
    }

    /// Keeps available archive results when one native desktop catalog cannot be read.
    func testUnavailableNativeCatalogDoesNotHideOtherArchiveResults() async throws {
        let engineID = "22222222-2222-4222-8222-222222222222"
        let claude = AgentSessionDescriptor(
            sessionID: "local_other", application: .claudeCode, title: "MyType", workspacePath: nil,
            updatedAt: 2, matchTexts: [], openCapability: .claudeNativeDeepLink, engineSessionID: engineID
        )
        let capture = Capture()
        let router = makeRouter(sessions: [claude], capture: capture, unavailable: [.codex]) {
            capture.searched($0)
            return [AgentsViewSearchHit(sessionID: engineID, agent: "claude", snippet: "MyType")]
        }
        let incomplete = await router.handle("MyType", launch: false)
        XCTAssertEqual(incomplete.outcome, .selectionRequired)
        await router.cancelPendingSelection()
        let scoped = await router.handle("Claude里聊MyType", launch: false)
        XCTAssertEqual(scoped.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.application), [.claudeCode])
        await router.cancelPendingSelection()
    }

    /// Allows an unused provider while rejecting missing native identities in returned Codex hits.
    func testAbsentProviderDoesNotBlockHealthySearchButMissingCodexMappingIsExplicit() async throws {
        let capture = Capture()
        let session = descriptor("target", title: "MyType")
        let router = makeRouter(sessions: [session], capture: capture,
                                unavailable: [.claudeCode], absent: [.claudeCode]) { _ in
            [AgentsViewSearchHit(sessionID: "codex:target", agent: "codex", snippet: "MyType")]
        }
        let result = await router.handle("MyType", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        await router.cancelPendingSelection()
        let missing = makeRouter(sessions: [session], capture: Capture()) { _ in
            [AgentsViewSearchHit(sessionID: "codex:missing", agent: "codex", snippet: "MyType")]
        }
        let unmapped = await missing.handle("MyType", launch: false)
        XCTAssertEqual(unmapped.outcome, .selectionRequired)
        await missing.cancelPendingSelection()
    }

    func testAntigravityCLIHistoryUsesOfficialAppFallbackWithoutNativeCatalog() async throws {
        let capture = Capture()
        let identity = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let router = makeRouter(sessions: [], capture: capture, unavailable: [.antigravity], open: { destination in
            guard case .session(let session) = destination else {
                XCTFail("Expected a native Antigravity membership check")
                return .applicationOnly
            }
            XCTAssertEqual(session.application, .antigravity)
            XCTAssertEqual(UUID(uuidString: session.sessionID), identity)
            return .applicationOnly
        }) { _ in
            [.init(sessionID: "antigravity-cli:11111111-1111-4111-8111-111111111111",
                   agent: "antigravity-cli", snippet: "CLI excerpt")]
        }
        let result = await router.handle("Antigravity里的fixture")
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.sourceDisplayName, "Antigravity CLI")
        XCTAssertEqual(rows.first?.evidence?.snippet, "CLI excerpt")
        XCTAssertEqual(rows.first?.canOpen, true)
        let selection = await router.handle("第一条")
        XCTAssertEqual(selection.outcome, .openedProviderOnly)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Verifies an unnamed native session survives history matching and reaches the chooser.
    ///
    /// Raises:
    ///   Error: The isolated activity fixture could not be written or read.
    func testUnnamedHistoryMatchReachesCandidateSelection() async throws {
        let session = AgentSessionDescriptor(
            sessionID: "unnamed", application: .codex, title: "", workspacePath: nil,
            updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink
        )
        let hit = AgentsViewSearchHit(sessionID: "codex:unnamed", agent: "codex", snippet: "继续试试别的方法")
        let capture = Capture()
        let router = makeRouter(sessions: [session], capture: capture) { _ in [hit] }
        let result = await router.handle("尝试各种方法的", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(rows.map(\.sessionID), ["unnamed"])
        XCTAssertEqual(rows.first?.evidence?.snippet, hit.snippet)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Checks an explicitly supplied live query through production search, mapping and routing.
    ///
    /// Real metadata is read only; associations stay in this test's temporary directory and
    /// the chooser/opener are inert. Environment inputs opt in without embedding user data.
    ///
    /// Raises:
    ///   XCTSkip: Live query, native target ID and Codex metadata directory are not supplied.
    ///   Error: Live metadata, local search or the isolated association fixture failed.
    func testOptInLiveQueryReachesRequestedNativeSession() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let query = environment["MYTYPE_LIVE_SEARCH_QUERY"],
              let target = environment["MYTYPE_LIVE_SEARCH_TARGET"],
              let directory = environment["MYTYPE_LIVE_CODEX_HOME"] else {
            throw XCTSkip("Live session lookup requires explicit query, target and metadata path")
        }
        let metadataURL = URL(fileURLWithPath: directory, isDirectory: true)
        let catalog = AgentSessionCatalog(codexLoader: {
            try CodexMetadataSessionCatalog(metadataDirectory: metadataURL).loadSessions()
        }, claudeLoader: { [] }, workBuddyLoader: { [] }, antigravityLoader: { [] })
        let snapshot = try catalog.loadSessions()
        XCTAssertTrue(snapshot.sessions.contains { $0.application == .codex && $0.sessionID == target })
        let capture = Capture()
        var configuration = AgentsViewSearchService.Configuration()
        if let endpoint = environment["MYTYPE_LIVE_SEARCH_ENDPOINT"] { configuration.endpoint = endpoint }
        let search = AgentsViewSearchService(configuration: configuration)
        let router = makeRouter(sessions: snapshot.sessions, capture: capture) {
            try await search.search($0)
        }
        let result = await router.handle(query, launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        _ = await offeredRows(capture)
        if let followUp = environment["MYTYPE_LIVE_SEARCH_FOLLOW_UP"] {
            await router.cancelPendingSelection()
            capture.offered([])
            let refined = await router.handle(followUp, launch: false)
            XCTAssertEqual(refined.outcome, .selectionRequired)
        }
        let rows = await offeredRows(capture)
        let index = try XCTUnwrap(rows.firstIndex { $0.application == .codex && $0.sessionID == target })
        XCTAssertNotNil(rows[index].evidence)
        XCTAssertTrue(rows[index].canOpen)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        print("Live history route: target present at choice \(index + 1) of \(rows.count); native opening disabled")
        await router.cancelPendingSelection()
    }

    /// Verifies content evidence reaches a choice even when it differs from the native title.
    ///
    /// Raises:
    ///   Error: Isolated router fixture creation failed.
    func testContentMatchRequiresChoiceAndPreservesEvidenceAcrossRename() async throws {
        let session = descriptor("target", title: "评估桌面 Agent 对接方案")
        let hit = AgentsViewSearchHit(sessionID: "codex:target", agent: "codex", snippet: "已交付 MyType 体验包", ordinal: 66)
        let capture = Capture()
        let router = makeRouter(sessions: [session], capture: capture) { _ in [hit] }
        let result = await router.handle("打开 MyType 体验包", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.first?.sessionID, "target")
        XCTAssertEqual(rows.first?.evidence?.ordinal, 66)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        let renamed = AgentActivityPickerCopy.renamedCandidates(activityID: row.activityID, title: "体验包", candidates: rows)
        XCTAssertEqual(renamed.first?.evidence, rows.first?.evidence)
        await router.cancelPendingSelection()
    }

    /// Verifies no content result cannot be replaced with recent or title-matching sessions.
    ///
    /// Raises:
    ///   Error: Isolated router fixture creation failed.
    func testEmptyHistoryDoesNotFallBackToRecentTitle() async throws {
        let capture = Capture()
        let router = makeRouter(sessions: [descriptor("recent", title: "旅行相册")], capture: capture) { _ in [] }
        let result = await router.handle("打开旅行相册")
        XCTAssertEqual(result.outcome, .noMatch)
        XCTAssertTrue(capture.snapshot().0.isEmpty)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Verifies unavailable history cannot silently fall back to a confident title opening.
    ///
    /// Raises:
    ///   Error: Isolated router fixture creation failed.
    func testUnavailableSearchDoesNotOpenExactTitle() async throws {
        let capture = Capture()
        let router = makeRouter(sessions: [descriptor("recent", title: "体验包")], capture: capture) { _ in
            throw AgentsViewSearchError.unavailable
        }
        let result = await router.handle("打开体验包")
        XCTAssertEqual(result.outcome, .historySearchUnavailable)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Opens only the official app for an unmapped Codex or Claude hit, even with a same-title session.
    ///
    /// Raises:
    ///   Error: Isolated router fixture creation failed.
    func testUnmappedHitDoesNotOpenOtherSession() async throws {
        let cases: [(AgentDesktopApplication, AgentsViewSearchHit)] = [
            (.codex, .init(sessionID: "codex:missing", agent: "codex", snippet: "目标事情")),
            (.claudeCode, .init(sessionID: "22222222-2222-4222-8222-222222222222", agent: "claude", snippet: "目标事情")),
        ]
        for (application, hit) in cases {
            let capture = Capture()
            let router = makeRouter(sessions: [descriptor("recent", title: "目标事情", application: application)],
                                    capture: capture, open: { destination in
                guard case .application(let provider) = destination else {
                    XCTFail("An unmapped history ID must not open a different conversation")
                    return .applicationOnly
                }
                XCTAssertEqual(provider, application)
                return .applicationOnly
            }) { _ in [hit] }
            let result = await router.handle("目标事情")
            XCTAssertEqual(result.outcome, .selectionRequired)
            let rows = await offeredRows(capture)
            XCTAssertEqual(rows.first?.evidence?.snippet, "目标事情")
            XCTAssertEqual(rows.first?.canOpen, true)
            let selection = await router.handle("第一条")
            XCTAssertEqual(selection.outcome, .openedProviderOnly)
            XCTAssertEqual(selection.application, application)
            XCTAssertFalse(selection.handled)
            let continuation = await router.handle("继续上次")
            XCTAssertEqual(continuation.outcome, .noPreviousActivity)
            await router.cancelPendingSelection()
            XCTAssertTrue(capture.snapshot().1.isEmpty)
        }
    }

    /// Verifies a cancelled lookup cannot reopen the title route when history is skipped.
    ///
    /// Raises:
    ///   Error: Isolated router fixture creation failed.
    func testCancelledDisabledSearchCannotOpenOldTitle() async throws {
        let capture = Capture()
        let gate = SearchGate()
        let router = makeRouter(sessions: [descriptor("old", title: "旧事情")], capture: capture) { _ in
            await gate.search()
        }
        let previous = Task { await router.handle("旧事情") }
        for _ in 0..<100 {
            if await gate.started { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let started = await gate.started
        XCTAssertTrue(started)
        _ = await router.handle("取消")
        await gate.release()
        let result = await previous.value
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertTrue(capture.snapshot().0.isEmpty)
        XCTAssertTrue(capture.snapshot().1.isEmpty)
    }

    /// Verifies a previously confirmed phrase restores its native target without another search.
    ///
    /// Raises:
    ///   Error: Isolated confirmed-association persistence failed.
    func testConfirmedPhraseRestoresWithoutBackendOrTitleMatch() async throws {
        let session = descriptor("target", title: "原来的桌面对接讨论")
        let store = AgentActivityStore(accessCheck: {}, fileURL: root.appendingPathComponent("confirmed.json"))
        let snapshot = try await store.reconcile(sessions: [session])
        let activity = try XCTUnwrap(snapshot.activities.first)
        try await store.markOpened(activityID: activity.id, sessionKey: session.id, queryAlias: "MyType 体验包")
        let capture = Capture()
        let router = makeRouter(sessions: [session], capture: capture, store: store) { _ in
            throw AgentsViewSearchError.unavailable
        }
        let result = await router.handle("打开 mytype体验包")
        XCTAssertEqual(result.outcome, .requestedOpen)
        XCTAssertEqual(capture.snapshot().1.map(\.sessionID), ["target"])
    }

    /// Verifies two confirmed targets with the same phrase still require an explicit choice.
    ///
    /// Raises:
    ///   Error: Isolated association persistence failed.
    func testConfirmedPhraseCollisionNeverChoosesByRecency() async throws {
        let sessions = [descriptor("first", title: "第一件事"), descriptor("second", title: "第二件事")]
        let store = AgentActivityStore(accessCheck: {}, fileURL: root.appendingPathComponent("collision.json"))
        let snapshot = try await store.reconcile(sessions: sessions)
        for session in sessions {
            let activity = try XCTUnwrap(snapshot.activities.first { $0.sessionKeys.contains(session.id) })
            try await store.markOpened(activityID: activity.id, sessionKey: session.id, queryAlias: "体验包")
        }
        let capture = Capture()
        let router = makeRouter(sessions: sessions, capture: capture, store: store) { _ in
            throw AgentsViewSearchError.unavailable
        }
        let result = await router.handle("打开体验包", launch: false)
        XCTAssertEqual(result.outcome, .selectionRequired)
        let rows = await offeredRows(capture)
        XCTAssertEqual(Set(rows.map(\.sessionID)), Set(sessions.map(\.sessionID)))
        XCTAssertTrue(capture.snapshot().1.isEmpty)
        await router.cancelPendingSelection()
    }

    /// Verifies persistent history notices and excerpts render in either product language.
    func testHistoryCopyIsBilingualAndLinksRenderAsLabels() {
        for label in [AgentActivityPickerCopy.Label.historyEvidence, .evidenceTime, .historyReview] {
            XCTAssertNotEqual(AgentActivityPickerCopy.text(label, language: .zh), AgentActivityPickerCopy.text(label, language: .en))
        }
        let evidence = AgentActivityEvidence(snippet: "已交付 [体验包](/private/work/package.zip)，**可以继续**。", timestamp: nil, ordinal: 66)
        XCTAssertEqual(AgentActivityPickerCopy.excerpt(evidence), "已交付 体验包，可以继续。")
    }

    /// Creates a deterministic router with fully inert UI, metadata and launch boundaries.
    ///
    /// Args:
    ///   sessions: Native descriptors available to the strict identity join.
    ///   capture: Recorder for choices and launch effects.
    ///   store: Optional prepopulated confirmed associations in this test's directory.
    ///   unavailable: Providers whose catalog could not be read.
    ///   absent: Providers without any local native metadata.
    ///   accessCheck: Isolated permission boundary used to reproduce access revocation.
    ///   chooser: Optional inert chooser override for explicit-selection fixtures.
    ///   open: Optional destination assertion and navigation outcome.
    ///   now: Clock used to expire refinement context deterministically.
    ///   search: Injected history provider that never accesses real transcripts.
    ///
    /// Returns:
    ///   A router backed only by this test's isolated file.
    private func makeRouter(
        sessions: [AgentSessionDescriptor], capture: Capture, store: AgentActivityStore? = nil,
        unavailable: [AgentDesktopApplication] = [], absent: [AgentDesktopApplication] = [],
        accessCheck: @escaping @Sendable () throws -> Void = {},
        chooser: AgentRouterService.CandidateChooser? = nil,
        open: AgentRouterService.SessionOpener? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        search: @escaping AgentRouterService.ContentSearchProvider
    ) -> AgentRouterService {
        AgentRouterService(
            accessCheck: accessCheck, accessRequester: {},
            store: store ?? AgentActivityStore(accessCheck: accessCheck, fileURL: root.appendingPathComponent("activities.json")),
            catalogProvider: { .init(sessions: sessions, unavailableApplications: unavailable, absentApplications: absent) },
            opener: open ?? { destination in
                guard case .session(let session) = destination, session.canOpenExistingConversation else {
                    return .applicationOnly
                }
                capture.open(session)
                return .conversation
            },
            chooser: { query, rows, rename, link in
                capture.offered(rows)
                if let chooser { return await chooser(query, rows, rename, link) }
                return nil
            },
            resultSink: { _ in }, contentSearchProvider: search, now: now
        )
    }

    /// Supplies a synchronized clock so expiration checks require no real waiting.
    private final class FixtureClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_792_137_600)

        /// Returns the current test time.
        func read() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        /// Advances the clock by the requested fixture interval.
        ///
        /// Args:
        ///   seconds: Elapsed fixture time.
        func advance(_ seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            value.addTimeInterval(seconds)
        }
    }

    /// Creates an inert descriptor whose native identifiers need no real application.
    ///
    /// Args:
    ///   identifier: Stable fixture identifier.
    ///   title: Metadata title, deliberately independent of the historical message.
    ///   application: Owning native application.
    ///
    /// Returns:
    ///   A syntactically navigable fixture descriptor.
    private func descriptor(_ identifier: String, title: String,
                            application: AgentDesktopApplication = .codex) -> AgentSessionDescriptor {
        let capability: AgentSessionOpenCapability = switch application {
        case .codex: .codexDeepLink
        case .claudeCode: .claudeNativeDeepLink
        case .antigravity: .antigravityLocalNavigation
        case .workBuddy: .workBuddyNativeNavigation
        }
        return .init(sessionID: identifier, application: application, title: title, workspacePath: nil,
                     updatedAt: 1, matchTexts: [title], openCapability: capability)
    }

    /// Waits briefly for the asynchronously presented inert chooser to capture its rows.
    ///
    /// Args:
    ///   capture: Effect recorder owned by this test.
    ///
    /// Returns:
    ///   Recorded rows, or an empty list after the bounded observation period.
    private func offeredRows(_ capture: Capture) async -> [AgentActivityCandidate] {
        for _ in 0..<100 {
            let rows = capture.snapshot().0
            if !rows.isEmpty { return rows }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return []
    }
}
