import Combine
import XCTest
@testable import Type4Me

@MainActor
final class CompanionActivityIntegrationTests: XCTestCase {
    /// Source callbacks preserve short recording states before asynchronous UI observation runs.
    func testAppStatePublishesEveryPhaseAndDistinctTypedResultsSynchronously() {
        let state = makeState()
        var received: [CompanionActivity.Lifecycle] = []
        state.onCompanionLifecycleChange = { lifecycle, _ in received.append(lifecycle) }
        state.barPhase = .preparing
        state.barPhase = .recording
        state.barPhase = .processing
        state.barPhase = .recovering
        state.showRecoveryResult(text: "", message: "fixture", outcome: .failure)
        state.showMacActionResult(message: "fixture", status: .success)
        state.showMacActionResult(message: "fixture", status: .success)
        XCTAssertEqual(received, [.preparing, .listening, .processing, .recovering, .failure, .success, .success])
        state.cancel()
    }

    /// Cancelled input and generic done surfaces are not successful work.
    func testCancellationAndUnclassifiedDoneRemainNeutral() {
        let state = makeState()
        state.barPhase = .recording
        state.showCancelled()
        XCTAssertEqual(state.companionLifecycle, .neutral)
        state.barPhase = .done
        XCTAssertEqual(state.companionLifecycle, .neutral)
        state.showMacActionResult(message: "fixture", status: .unsure)
        XCTAssertEqual(state.companionLifecycle, .warning)
        state.showAgentRoutingResult(.init(outcome: .cancelled))
        XCTAssertEqual(state.companionLifecycle, .neutral)
        state.cancel()
    }

    /// Polling, streamed text and cold historical rows never fabricate fresh notifications.
    func testAgentBaselineDeduplicationAndDistinctCompletionReceipts() {
        let store = makeStore()
        var received: [CompanionAgentChange] = []
        let subscription = store.companionChanges.sink { received.append($0) }
        defer { subscription.cancel(); store.cancelCompletionAlerts() }
        store.apply(.init(session: session(), status: .completed))
        XCTAssertTrue(received.isEmpty)
        store.apply(.init(session: session(), status: .running))
        XCTAssertEqual(received.flatMap(\.events), [])
        store.apply(.init(session: session(), status: .running, preview: "streamed fixture"))
        store.apply(.init(session: session(), status: .completed, completionID: "turn-1"))
        store.apply(.init(session: session(), status: .completed, completionID: "turn-1"))
        store.apply(.init(session: session(), status: .completed, completionID: "turn-2"))
        XCTAssertEqual(received.flatMap(\.events), [.agentCompleted, .agentCompleted])
        store.markRead(session().id)
        XCTAssertEqual(received.last?.state, CompanionActivity.Agent.none)
        XCTAssertEqual(received.last?.events, [])
    }

    /// Two request IDs of the same kind are two occurrences; unchanged lists stay quiet.
    func testAgentRequestsAndInterruptionRemainTyped() {
        let store = makeStore()
        var received: [CompanionAgentChange] = []
        let subscription = store.companionChanges.sink { received.append($0) }
        defer { subscription.cancel(); store.cancelCompletionAlerts() }
        let first = AgentInboxRequest(id: "first", kind: .approval, text: "fixture")
        let second = AgentInboxRequest(id: "second", kind: .approval, text: "fixture")
        store.apply(.init(session: session(), status: .running))
        store.apply(.init(session: session(), status: .waiting, pendingRequests: [first]))
        store.apply(.init(session: session(), status: .waiting, pendingRequests: [first]))
        store.apply(.init(session: session(), status: .waiting, pendingRequests: [
            AgentInboxRequest(id: "first", kind: .approval, text: "same request, refreshed text"),
        ]))
        store.apply(.init(session: session(), status: .waiting, pendingRequests: [first, second]))
        XCTAssertEqual(received.flatMap(\.events), [.approval, .approval])
        XCTAssertEqual(received.last?.state, .approval)
        store.apply(.init(session: session(), status: .interrupted, pendingRequests: []))
        XCTAssertEqual(received.last?.events, [.agentInterrupted])
        XCTAssertEqual(received.last?.state, CompanionActivity.Agent.none)
    }

    /// Builds an isolated state without recording, querying a camera or connecting a device.
    /// Returns: A state with test-only preference and mode storage.
    private func makeState() -> AppState {
        let name = "Type4MeTests.CompanionActivity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".json")
        let state = AppState(modeStorage: ModeStorage(fileURL: path), userDefaults: defaults)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: path)
        }
        return state
    }

    /// Keeps all inbox fixtures process-local and suppresses unrelated delayed popup work.
    /// Returns: An independent synthetic inbox store.
    private func makeStore() -> AgentInboxStore {
        var configuration = AgentNotificationConfiguration()
        configuration.completionAlertDelaySeconds = 0
        return AgentInboxStore(configuration: configuration)
    }

    /// Describes one synthetic native conversation without reading any provider profile.
    /// Returns: An anonymous fixture identity.
    private func session() -> AgentSessionDescriptor {
        AgentSessionDescriptor(sessionID: "fixture", application: .codex, title: "fixture",
            workspacePath: nil, updatedAt: 1, matchTexts: [], openCapability: .codexDeepLink)
    }
}
