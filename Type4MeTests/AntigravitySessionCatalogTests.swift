import Foundation
import XCTest
@testable import Type4Me

final class AntigravitySessionCatalogTests: XCTestCase {
    private var home: URL!
    private let identifier = "11111111-1111-4111-8111-111111111111"

    /// Creates only isolated, same-user native-format fixtures.
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    /// Removes this test's isolated native metadata without touching installed applications.
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    /// Discovers exact offline UUIDs with real log evidence and leaves native titles unspecified.
    func testOfflineTranscriptIsAnUnnamedCandidateWithoutStartingApplication() throws {
        _ = try writeTranscript()
        let sessions = try AntigravitySessionCatalog(home: home, accessCheck: {}).loadSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.sessionID, identifier)
        XCTAssertEqual(sessions.first?.application, .antigravity)
        XCTAssertEqual(sessions.first?.title, "")
        XCTAssertEqual(sessions.first?.matchTexts, [])
        XCTAssertNil(sessions.first?.workspacePath)
        XCTAssertEqual(sessions.first?.openCapability, .antigravityLocalNavigation)
        XCTAssertEqual(AgentSessionDescriptor.displayTitle("", language: .zh), "未命名会话")
        XCTAssertEqual(AgentSessionDescriptor.displayTitle("", language: .en), "Untitled conversation")
    }

    /// Finds native records longer than an 8 KiB fragment without scanning an unbounded history.
    func testBoundedChunkProbeHandlesLargeFirstAndLastRecords() throws {
        let file = try writeTranscript()
        let text = String(repeating: "x", count: 12_000)
        var data = Data()
        for (index, source, type) in [(0, "USER_EXPLICIT", "USER_INPUT"), (1, "MODEL", "PLANNER_RESPONSE")] {
            data.append(try JSONSerialization.data(withJSONObject: ["step_index": index, "source": source,
                "type": type, "status": "DONE", "content": text]))
            data.append(10)
        }
        try data.write(to: file)
        XCTAssertEqual(try AntigravitySessionCatalog(home: home, accessCheck: {}).loadSessions().map(\.sessionID), [identifier])
    }

    /// Rejects artifact-only directories, invalid identities, links and incomplete log records.
    func testOfflineCatalogDoesNotPromoteArtifactsOrUnsafeFiles() throws {
        let transcript = try writeTranscript()
        try FileManager.default.removeItem(at: transcript)
        try Data("Artifact title is not a conversation title".utf8).write(to: transcript.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("task.md"))
        XCTAssertTrue(try AntigravitySessionCatalog(home: home, accessCheck: {}).loadSessions().isEmpty)
        let external = home.appendingPathComponent("external.jsonl")
        try Data(record.utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: transcript, withDestinationURL: external)
        XCTAssertTrue(try AntigravitySessionCatalog(home: home, accessCheck: {}).loadSessions().isEmpty)
    }

    /// Never reads native files when access is denied.
    func testDeniedCatalogFailsBeforeReadingNativeDirectories() {
        XCTAssertThrowsError(try AntigravitySessionCatalog(home: home, accessCheck: {
            throw AgentSessionPrivacyError.accessRequired
        }).loadSessions()) {
            XCTAssertEqual($0 as? AgentSessionPrivacyError, .accessRequired)
        }
    }

    /// Uses real native titles and excludes cloud, child and duplicate canonical UUIDs during enrichment.
    func testNativeSummaryEnrichmentFiltersMembershipAndUsesNativeTitle() async throws {
        _ = try writeTranscript()
        let summaries = try AntigravityInboxProjection.decodeSummaries(Data("""
            {"trajectorySummaries":{
              "\(identifier)":{"summary":"Native summary","annotations":{"title":"Native title"},"lastModifiedTime":"2026-11-09T00:00:00Z"},
              "22222222-2222-4222-8222-222222222222":{"summary":"child","trajectoryMetadata":{"parentConversationId":"\(identifier)"}},
              "33333333-3333-4333-8333-333333333333":{"summary":"cloud","cloud":true}
            }}
            """.utf8))
        let catalog = AntigravitySessionCatalog(home: home, accessCheck: {}, nativeLoader: { summaries })
        let snapshot = AgentSessionCatalogSnapshot(sessions: try catalog.loadSessions(), unavailableApplications: [])
        let enriched = try await catalog.enrich(snapshot)
        XCTAssertEqual(enriched.sessions.map(\.sessionID), [identifier])
        XCTAssertEqual(enriched.sessions.first?.title, "Native title")
    }

    /// Drops native enrichment after access is revoked across its asynchronous read boundary.
    func testNativeEnrichmentRechecksPermissionAfterAwait() async throws {
        let gate = PermissionGate()
        let catalog = AntigravitySessionCatalog(home: home, accessCheck: { try gate.check() }, nativeLoader: {
            gate.revoke()
            return [:]
        })
        do {
            _ = try await catalog.enrich(.init(sessions: [], unavailableApplications: []))
            XCTFail("Revoked access must discard the native response")
        } catch { XCTAssertEqual(error as? AgentSessionPrivacyError, .accessRequired) }
    }

    /// Discards all prior providers and skips Antigravity when WorkBuddy withdraws access before its loader.
    func testSharedCatalogDoesNotReadAntigravityAfterWithdrawal() {
        let gate = PermissionGate()
        let catalog = AgentSessionCatalog(accessCheck: { try gate.check() }, codexLoader: { [] }, claudeLoader: { [] },
            workBuddyLoader: { gate.revoke(); return [] }, antigravityLoader: { XCTFail("Permission was withdrawn"); return [] })
        XCTAssertThrowsError(try catalog.loadSessions()) {
            XCTAssertEqual($0 as? AgentSessionPrivacyError, .accessRequired)
        }
    }

    /// Ignores descriptors from another app even when a provider supplies the same synthetic title.
    func testSharedAntigravityLoaderCannotImportAnotherApplication() throws {
        let native = AgentSessionDescriptor(sessionID: identifier, application: .antigravity, title: "", workspacePath: nil,
            updatedAt: 1, matchTexts: [], openCapability: .antigravityLocalNavigation)
        let foreign = AgentSessionDescriptor(sessionID: identifier, application: .workBuddy, title: "", workspacePath: nil,
            updatedAt: 1, matchTexts: [], openCapability: .workBuddyNativeNavigation)
        let catalog = AgentSessionCatalog(accessCheck: {}, codexLoader: { [] }, claudeLoader: { [] }, workBuddyLoader: { [] },
            antigravityLoader: { [native, foreign] })
        XCTAssertEqual(try catalog.loadSessions().sessions, [native])
    }

    private var record: String {
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"Fixture topic\"}\n"
    }

    /// Writes a complete native-format user record at the fixed UUID log location.
    private func writeTranscript() throws -> URL {
        let logs = home.appendingPathComponent(".gemini/antigravity/brain/\(identifier)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let file = logs.appendingPathComponent("transcript.jsonl")
        try Data(record.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    private final class PermissionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = true

        /// Checks a synchronized test-only permission value.
        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if !allowed { throw AgentSessionPrivacyError.accessRequired }
        }

        /// Revokes only this fixture's permission state.
        func revoke() { lock.lock(); defer { lock.unlock() }; allowed = false }
    }
}
