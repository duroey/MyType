import Foundation
import XCTest
@testable import Type4Me

/// Keeps inbox application identities connected to local indexing, search and native conversation routing.
final class AgentConversationIntegrationTests: XCTestCase {
    /// Requires every current inbox application to be indexed and parsed by the spoken-history search.
    ///
    /// Raises:
    ///   Error: The shipped local index or query policy cannot be decoded or rendered.
    func testInboxApplicationsHaveSearchProvidersAndEnabledIndexRoots() throws {
        let applications = AgentDesktopApplication.allCases
        let expected = Set(applications.map(providerID))
        let query = AgentSearchQuery.Configuration()
        XCTAssertEqual(Set(query.providerPatterns.keys), expected)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let resource = repository.appendingPathComponent("Type4Me/Resources/AgentIndexBootstrapConfig.json")
        let policy = try JSONDecoder().decode(AgentIndexBootstrap.Configuration.self, from: Data(contentsOf: resource))
        let text = try AgentIndexBootstrap.render(home: URL(fileURLWithPath: "/fixture/history-owner"),
            semanticEnabled: false, previous: nil, configuration: policy)
        let reconciliation = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("reconcile_agents = ") })
        for provider in expected {
            XCTAssertFalse(policy.disabledAgents.contains(provider), provider)
            XCTAssertTrue(text.contains("[agents.\(provider)]"), provider)
            XCTAssertTrue(reconciliation.contains("\"\(provider)\""), provider)
        }
        XCTAssertTrue(text.contains("current_account_only = true"))
    }

    /// Maps each indexed application to its exact catalog identity even when no native title exists.
    ///
    /// Raises:
    ///   Error: The injected metadata-only catalog unexpectedly fails.
    func testSearchAndInboxShareExactNativeCatalogIdentitiesForAllApplications() throws {
        let codex = descriptor(.codex)
        let claude = descriptor(.claudeCode)
        let antigravity = descriptor(.antigravity)
        let workBuddy = descriptor(.workBuddy)
        let catalog = AgentSessionCatalog(accessCheck: {}, codexLoader: { [codex] },
            claudeLoader: { [claude] }, workBuddyLoader: { [workBuddy] }, antigravityLoader: { [antigravity] })
        let snapshot = try catalog.loadSessions()
        XCTAssertEqual(Set(snapshot.sessions.map { $0.application.rawValue }),
                       Set(AgentDesktopApplication.allCases.map(\.rawValue)))
        for native in [codex, claude, antigravity, workBuddy] {
            let provider = providerID(native.application)
            let indexedID = native.application == .claudeCode ? try XCTUnwrap(native.engineSessionID)
                : provider + ":" + native.sessionID
            let hit = AgentsViewSearchHit(sessionID: indexedID, agent: provider, snippet: "A visible fixture reply")
            XCTAssertEqual(AgentsViewSearchService.nativeSession(for: hit, in: snapshot.sessions), native)
            XCTAssertTrue(native.canOpenExistingConversation)
        }
    }

    /// Converts the Desktop enum's Claude product name to the archive's canonical provider name.
    ///
    /// Args:
    ///   application: Application shared by the inbox and native session router.
    /// Returns:
    ///   The corresponding local archive provider identity.
    private func providerID(_ application: AgentDesktopApplication) -> String {
        application == .claudeCode ? "claude" : application.rawValue
    }

    /// Builds one title-free native metadata fixture without reading local accounts or conversations.
    ///
    /// Args:
    ///   application: Owning native application.
    /// Returns:
    ///   A descriptor with the application's specific navigation capability.
    private func descriptor(_ application: AgentDesktopApplication) -> AgentSessionDescriptor {
        let uuid = "11111111-1111-4111-8111-111111111111"
        let capability: AgentSessionOpenCapability
        switch application {
        case .codex: capability = .codexDeepLink
        case .claudeCode: capability = .claudeNativeDeepLink
        case .antigravity: capability = .antigravityLocalNavigation
        case .workBuddy: capability = .workBuddyNativeNavigation
        }
        return AgentSessionDescriptor(sessionID: application == .claudeCode ? "local_fixture" : uuid,
            application: application, title: "", workspacePath: nil, updatedAt: 1, matchTexts: [],
            openCapability: capability, engineSessionID: application == .claudeCode ? uuid : nil)
    }
}
