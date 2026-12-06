import Foundation
import XCTest
@testable import Type4Me

final class AgentSessionAccessBoundaryTests: XCTestCase {
    /// Rejects every metadata provider when permission has not been granted.
    func testDeniedCatalogDoesNotReadProviders() {
        let permission = PermissionFixture(allowed: false)
        let catalog = AgentSessionCatalog(accessCheck: { try permission.check() },
            codexLoader: { permission.record("codex"); return [] },
            claudeLoader: { permission.record("claude"); return [] },
            workBuddyLoader: { permission.record("workbuddy"); return [] }, antigravityLoader: { permission.record("antigravity"); return [] })

        XCTAssertThrowsError(try catalog.loadSessions()) { error in
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("codex"), 0)
        XCTAssertEqual(permission.count("claude"), 0)
        XCTAssertEqual(permission.count("workbuddy"), 0)
    }

    /// Discards an already read provider result and prevents further reads after withdrawal.
    func testCatalogWithdrawalStopsBeforeNextProvider() {
        let permission = PermissionFixture(allowed: true)
        let candidate = descriptor()
        let catalog = AgentSessionCatalog(accessCheck: { try permission.check() },
            codexLoader: { permission.revoke(); return [candidate] },
            claudeLoader: { permission.record("claude"); return [] },
            workBuddyLoader: { permission.record("workbuddy"); return [] }, antigravityLoader: { permission.record("antigravity"); return [] })

        XCTAssertThrowsError(try catalog.loadSessions()) { error in
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("claude"), 0)
        XCTAssertEqual(permission.count("workbuddy"), 0)
    }

    /// Discards prior metadata and never reads WorkBuddy after permission is withdrawn by Claude.
    func testWithdrawalAfterSecondProviderDoesNotReadWorkBuddy() {
        let permission = PermissionFixture(allowed: true)
        let catalog = AgentSessionCatalog(accessCheck: { try permission.check() }, codexLoader: { [] },
            claudeLoader: { permission.revoke(); return [] },
            workBuddyLoader: { permission.record("workbuddy"); return [] }, antigravityLoader: { permission.record("antigravity"); return [] })

        XCTAssertThrowsError(try catalog.loadSessions()) {
            XCTAssertEqual($0 as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("workbuddy"), 0)
    }

    /// Keeps background warm-up silent while an explicit browse request opens the explanation.
    func testDeniedRouterDoesNotLoadCatalogOrPersistActivities() async {
        let permission = PermissionFixture(allowed: false)
        let file = fixturePath()
        let router = AgentRouterService(accessCheck: { try permission.check() },
            accessRequester: { permission.record("explanation") },
            store: AgentActivityStore(accessCheck: { try permission.check() }, fileURL: file),
            catalogProvider: {
                permission.record("catalog")
                return .init(sessions: [], unavailableApplications: [])
            },
            opener: { _ in
                permission.record("open")
                return .conversation
            },
            chooser: { _, _, _, _ in permission.record("chooser"); return nil },
            resultSink: { _ in permission.record("result") })

        await router.reconcileIndexes()
        XCTAssertEqual(permission.count("explanation"), 0)
        let result = await router.browse()

        XCTAssertEqual(result.outcome, .sessionAccessRequired)
        XCTAssertEqual(permission.count("explanation"), 1)
        XCTAssertEqual(permission.count("catalog"), 0)
        XCTAssertEqual(permission.count("open"), 0)
        XCTAssertEqual(permission.count("chooser"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Rejects a catalog result returned after permission was withdrawn, before creating an index.
    func testRouterWithdrawalDiscardsLateCatalog() async {
        let permission = PermissionFixture(allowed: true)
        let candidate = descriptor()
        let file = fixturePath()
        let router = AgentRouterService(accessCheck: { try permission.check() }, accessRequester: {},
            store: AgentActivityStore(accessCheck: { try permission.check() }, fileURL: file),
            catalogProvider: {
                permission.revoke()
                return .init(sessions: [candidate], unavailableApplications: [])
            }, opener: { _ in
                permission.record("open")
                return .conversation
            },
            chooser: { _, _, _, _ in permission.record("chooser"); return nil }, resultSink: { _ in })

        let result = await router.browse()

        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertEqual(permission.count("open"), 0)
        XCTAssertEqual(permission.count("chooser"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Rechecks permission inside the store actor after a reconcile waited behind earlier work.
    ///
    /// Raises:
    ///   Error: The isolated initial snapshot unexpectedly failed.
    func testQueuedActivityReconcileCannotPersistAfterWithdrawal() async throws {
        let permission = PermissionFixture(allowed: true)
        let file = fixturePath()
        let actorOccupied = expectation(description: "Earlier store read occupies the actor")
        let reconcileRequested = expectation(description: "Reconcile requested while actor is occupied")
        let releaseEarlierRead = DispatchSemaphore(value: 0)
        let timeout: TimeInterval = 2
        let store = AgentActivityStore(accessCheck: {
            try permission.check()
            permission.record("store-check")
            if permission.count("store-check") == 1 {
                actorOccupied.fulfill()
                _ = releaseEarlierRead.wait(timeout: .now() + timeout)
            }
        }, fileURL: file)
        let earlierRead = Task.detached { try await store.readSnapshot() }
        await fulfillment(of: [actorOccupied], timeout: timeout)
        let candidate = descriptor()
        let queuedReconcile = Task.detached {
            reconcileRequested.fulfill()
            return try await store.reconcile(sessions: [candidate])
        }
        await fulfillment(of: [reconcileRequested], timeout: timeout)
        permission.revoke()
        releaseEarlierRead.signal()
        _ = try await earlierRead.value

        do {
            _ = try await queuedReconcile.value
            XCTFail("Queued association work must recheck permission inside the store")
        } catch {
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    /// Blocks dependency probes and local HTTP requests before either can observe session data.
    func testDeniedSearchDoesNotProbeOrRequest() async {
        let permission = PermissionFixture(allowed: false)
        let service = AgentsViewSearchService(accessCheck: { try permission.check() }, configuration: .init(),
            semanticAvailability: { permission.record("probe"); return false },
            requestExecutor: { _, _ in permission.record("request"); throw URLError(.cancelled) })

        do {
            _ = try await service.search("synthetic topic")
            XCTFail("Session access must be required")
        } catch {
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("probe"), 0)
        XCTAssertEqual(permission.count("request"), 0)
    }

    /// Drops a late semantic response and never starts a keyword retry after withdrawal.
    func testSearchWithdrawalDropsResponseWithoutFallback() async {
        let permission = PermissionFixture(allowed: true)
        let service = AgentsViewSearchService(accessCheck: { try permission.check() }, configuration: .init(),
            semanticAvailability: { true }, requestExecutor: { request, _ in
                permission.record("request")
                permission.revoke()
                let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 503,
                                               httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            })

        do {
            _ = try await service.search("synthetic topic")
            XCTFail("A response returned after withdrawal must be discarded")
        } catch {
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("request"), 1)
        let mode = await service.lastSearchMode
        XCTAssertNil(mode)
    }

    /// Blocks history transport and source resolution before preparing any local export.
    func testDeniedHistoryDoesNotRequestOrLocateSource() async {
        let permission = PermissionFixture(allowed: false)
        let directory = fixturePath()
        let service = AgentHandoffHistoryService(accessCheck: { try permission.check() }, configuration: .init(),
            outputDirectory: directory,
            requestLoader: { _, _ in permission.record("request"); return Data() },
            sourceLocator: { _, _, _ in permission.record("source"); return directory })

        do {
            _ = try await service.load(source: descriptor())
            XCTFail("History reads require local session permission")
        } catch {
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("request"), 0)
        XCTAssertEqual(permission.count("source"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Rejects a late archive-policy response before resolving or exporting its source.
    func testHistoryWithdrawalStopsAfterPendingResponse() async {
        let permission = PermissionFixture(allowed: true)
        let directory = fixturePath()
        let service = AgentHandoffHistoryService(accessCheck: { try permission.check() }, configuration: .init(),
            outputDirectory: directory, requestLoader: { _, _ in
                permission.record("request")
                permission.revoke()
                return Data(#"{"archive_content":"dialogue","visible_history_export":true}"#.utf8)
            }, sourceLocator: { _, _, _ in permission.record("source"); return directory })

        do {
            _ = try await service.load(source: descriptor())
            XCTFail("History returned after withdrawal must not be exported")
        } catch {
            XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired)
        }
        XCTAssertEqual(permission.count("request"), 1)
        XCTAssertEqual(permission.count("source"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Checks the permission outcome renders in the current language without cached UI text.
    func testAccessRequiredFeedbackSupportsBothLanguages() {
        let result = AgentRouterResult(outcome: .sessionAccessRequired)
        XCTAssertEqual(result.historyStatus, "agent_session_access_required")
        XCTAssertTrue(result.message(language: .zh).contains("允许读取本机会话"))
        XCTAssertTrue(result.message(language: .en).contains("Allow access"))
    }

    /// Returns a synthetic descriptor that never refers to a real local conversation.
    private func descriptor() -> AgentSessionDescriptor {
        .init(sessionID: "11111111-1111-4111-8111-111111111111", application: .codex,
              title: "Synthetic session", workspacePath: nil, updatedAt: 1, matchTexts: [],
              openCapability: .codexDeepLink)
    }

    /// Returns a unique unused path without creating a directory or accessing the user's profile.
    private func fixturePath() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("session-access-" + UUID().uuidString)
            .appendingPathComponent("fixture")
    }
}

/// Supplies deterministic permission changes without reading or writing real user preferences.
private final class PermissionFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed: Bool
    private var effects: [String: Int] = [:]

    /// Creates an isolated permission decision.
    ///
    /// Args:
    ///   allowed: Whether the first operation may access synthetic session data.
    init(allowed: Bool) { self.allowed = allowed }

    /// Throws the production permission error when this fixture has no active consent.
    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        guard allowed else { throw AgentSessionPrivacyError.accessRequired }
    }

    /// Simulates revocation from another actor without modifying shared preferences.
    func revoke() {
        lock.lock()
        defer { lock.unlock() }
        allowed = false
    }

    /// Counts one synthetic side effect under a lock.
    ///
    /// Args:
    ///   name: Provider or UI effect identifier used by the assertion.
    func record(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        effects[name, default: 0] += 1
    }

    /// Returns the number of recorded effects for one synthetic boundary.
    ///
    /// Args:
    ///   name: Provider or UI effect identifier to inspect.
    ///
    /// Returns:
    ///   Recorded count, or zero when the boundary was never invoked.
    func count(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return effects[name, default: 0]
    }
}
