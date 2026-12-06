import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class AgentInboxFailedAcknowledgementTests: XCTestCase {
    /// Opening a failed update consumes that row while unrelated work remains visible.
    func testOpeningFailureRemovesItAndQuietRefreshesDoNotRestoreIt() throws {
        for application in AgentDesktopApplication.allCases {
            let (store, selected) = try failedInbox(application: application)
            let other = session(application, id: "other-work")
            store.apply(.init(session: other, status: .running, observedAt: date(3)))
            store.acknowledgeOpened(selected)
            XCTAssertEqual(store.items.map(\.id), [other.id])
            for (offset, status) in [AgentInboxStatus.failed, .unknown, .idle, .failed].enumerated() {
                store.apply(.init(session: selected.session, status: status, pendingRequests: [],
                                  preview: selected.preview, observedAt: date(Double(offset + 4))))
                XCTAssertEqual(store.items.map(\.id), [other.id])
            }
            store.apply(.init(session: selected.session, status: .running, observedAt: date(10)))
            store.apply(.init(session: selected.session, status: .failed, preview: "New failure",
                              observedAt: date(11)))
            XCTAssertEqual(store.items.first(where: { $0.id == selected.id })?.preview, "New failure")
            XCTAssertTrue(try XCTUnwrap(store.items.first(where: { $0.id == selected.id })).needsAttention)
        }
    }

    /// Explicit local acknowledgement works for a failed update without navigating or replying.
    func testGotItRemovesFailureForBothProvidersWithoutNavigation() throws {
        for application in AgentDesktopApplication.allCases {
            let (store, selected) = try failedInbox(application: application)
            let model = AgentInboxViewModel(
                opener: { _ in
                    XCTFail("Local acknowledgement must not navigate")
                    return .conversation
                },
                markRead: { store.acknowledgeOpened($0) }
            )
            XCTAssertTrue(selected.canAcknowledge)
            model.acknowledge(selected)
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertNil(model.failure)
        }
    }

    /// A fresh native read arriving before the navigation callback consumes the same failure.
    func testNativeReadDuringOpeningConsumesFailure() async throws {
        for application in AgentDesktopApplication.allCases {
            let (store, selected) = try failedInbox(application: application)
            XCTAssertTrue(selected.isUnread)
            let model = AgentInboxViewModel(opener: { _ in
                store.apply(.init(session: selected.session, status: .failed, pendingRequests: [],
                                  preview: selected.preview, nativeHasUnreadTurn: false, observedAt: self.date(3)))
                return .conversation
            }, markRead: { store.acknowledgeOpened($0) })
            await model.open(selected)
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertNil(model.failure)
        }
    }

    /// Failed native navigation preserves the notification and lets the user retry or acknowledge it.
    func testOpeningFailureUnsuccessfullyPreservesNotification() async throws {
        let (store, selected) = try failedInbox()
        let model = AgentInboxViewModel(opener: { _ in throw CocoaError(.fileNoSuchFile) },
                                       markRead: { store.acknowledgeOpened($0) })
        await model.open(selected)
        XCTAssertEqual(store.items, [selected])
        XCTAssertEqual(model.failure, .openFailed)
    }

    /// Reply and approval requests survive viewing, native read updates and local acknowledgement.
    func testFailedUpdatesWithOutstandingRequestsRemainVisible() throws {
        for kind in [AgentInboxRequest.Kind.input, .approval] {
            let (store, selected) = try failedInbox(pending: [.init(id: "pending", kind: kind, text: "Review")])
            XCTAssertFalse(selected.canAcknowledge)
            store.acknowledgeOpened(selected)
            store.apply(.init(session: selected.session, status: .failed, pendingRequests: selected.pendingRequests,
                              nativeHasUnreadTurn: false, observedAt: date(3)))
            let model = AgentInboxViewModel(markRead: { store.acknowledgeOpened($0) })
            model.acknowledge(try XCTUnwrap(store.items.first))
            XCTAssertEqual(store.items.count, 1)
            XCTAssertEqual(store.items.first?.pendingRequests, selected.pendingRequests)
            XCTAssertTrue(try XCTUnwrap(store.items.first).needsAttention)
        }
    }

    /// An old click cannot consume new work, a new error or a request that arrived during navigation.
    func testOpeningOldFailurePreservesNewerSnapshots() throws {
        for status in [AgentInboxStatus.running, .failed, .waiting, .completed] {
            let (store, selected) = try failedInbox()
            let pending: [AgentInboxRequest] = status == .waiting
                ? [.init(id: "new-request", kind: .input, text: "New question")] : []
            store.apply(.init(session: selected.session, status: status, pendingRequests: pending,
                              preview: "New state", completionID: status == .completed ? "new-turn" : nil,
                              observedAt: date(3)))
            let newer = try XCTUnwrap(store.items.first)
            store.acknowledgeOpened(selected)
            XCTAssertEqual(store.items, [newer])
        }
    }

    /// Successful navigation consumes an unchanged failed notification through the production model callback.
    func testSuccessfulOpeningThroughViewModelRemovesFailure() async throws {
        for application in AgentDesktopApplication.allCases {
            let (store, selected) = try failedInbox(application: application)
            var openedID: String?
            let model = AgentInboxViewModel(opener: { session in
                openedID = session.id
                return .conversation
            }, markRead: { store.acknowledgeOpened($0) })
            await model.open(selected)
            XCTAssertEqual(openedID, selected.id)
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertNil(model.failure)
        }
    }

    /// Creates synthetic live work followed by a failure, without accessing a desktop profile.
    ///
    /// Args:
    ///   application: Native application owning this fixture.
    ///   pending: Requests that remain unresolved after the failure.
    /// Returns:
    ///   A memory-only inbox and its exact current failure snapshot.
    /// Raises:
    ///   Error: The synthetic failure was unexpectedly absent.
    private func failedInbox(application: AgentDesktopApplication = .codex,
                             pending: [AgentInboxRequest] = []) throws -> (AgentInboxStore, AgentInboxItem) {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        let store = AgentInboxStore(configuration: configuration)
        let descriptor = session(application)
        store.apply(.init(session: descriptor, status: .running,
                          pendingRequests: [.init(id: "earlier-request", kind: .input, text: "Earlier question")],
                          observedAt: date(1)))
        store.apply(.init(session: descriptor, status: .failed, pendingRequests: pending,
                          preview: "Synthetic failure", observedAt: date(2)))
        return (store, try XCTUnwrap(store.items.first))
    }

    /// Provides a directly openable synthetic session without private navigation metadata.
    ///
    /// Args:
    ///   application: App whose navigation capability is represented.
    ///   id: Stable native conversation identity.
    /// Returns:
    ///   Provider-qualified identity for isolated navigation tests.
    private func session(_ application: AgentDesktopApplication, id: String = "failed-update") -> AgentSessionDescriptor {
        let capability: AgentSessionOpenCapability = switch application {
        case .codex: .codexDeepLink
        case .claudeCode: .claudeNativeDeepLink
        case .antigravity: .antigravityLocalNavigation
        case .workBuddy: .workBuddyNativeNavigation
        }
        return AgentSessionDescriptor(sessionID: id, application: application, title: "Synthetic task",
                                      workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: capability)
    }

    /// Provides deterministic observation times so stale-snapshot checks cannot depend on wall time.
    ///
    /// Args:
    ///   seconds: Synthetic time offset in seconds.
    /// Returns:
    ///   A timestamp used only by memory-local observations.
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
}
