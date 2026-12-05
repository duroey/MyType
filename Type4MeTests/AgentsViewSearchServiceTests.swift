import Foundation
import XCTest
@testable import Type4Me

final class AgentsViewSearchServiceTests: XCTestCase {
    private let codexID = "11111111-1111-4111-8111-111111111111"
    private let claudeID = "22222222-2222-4222-8222-222222222222"

    /// Sends source and exact message bounds separately from the topic embedding text.
    ///
    /// Raises:
    ///   Error: A deterministic local request could not be constructed.
    func testMessageTimeAndAgentAreIndependentRequestConstraints() throws {
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-14T16:00:00Z"))
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-15T16:00:00Z"))
        let request = try AgentsViewSearchService.request(
            query: "MyType", configuration: .init(), agent: "codex",
            messageInterval: DateInterval(start: start, end: end), timezoneIdentifier: "Asia/Shanghai"
        )
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                                uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["pattern"], "MyType")
        XCTAssertEqual(values["agent"], "codex")
        XCTAssertEqual(values["message_from"], "2026-10-14T16:00:00Z")
        XCTAssertEqual(values["message_to"], "2026-10-15T16:00:00Z")
        XCTAssertEqual(values["timezone"], "Asia/Shanghai")
        XCTAssertNil(values["date"], "Session lifetime overlap must not impersonate matched-message time")
    }

    /// Accepts only the canonical WorkBuddy provider while preserving exact message-time request bounds.
    func testWorkBuddyRequestUsesCanonicalSourceAndMessageBounds() throws {
        let interval = DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20))
        let request = try AgentsViewSearchService.request(
            query: "MyType", configuration: .init(), agent: "workbuddy", messageInterval: interval
        )
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                                uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["agent"], "workbuddy")
        XCTAssertEqual(values["pattern"], "MyType")
        XCTAssertEqual(values["message_from"], "1970-01-01T00:00:10Z")
        XCTAssertEqual(values["message_to"], "1970-01-01T00:00:20Z")
        for unsupported in ["workbody", "work buddy", "WorkBuddy", "antigravity-cli"] {
            XCTAssertThrowsError(try AgentsViewSearchService.request(
                query: "MyType", configuration: .init(), agent: unsupported
            ), unsupported)
        }
    }

    /// Rechecks WorkBuddy source, top-level scope and half-open message bounds before evidence aggregation.
    func testWorkBuddyResponseFiltersSourceScopeAndMessageTime() throws {
        let data = try payload([
            ["session_id": "workbuddy:target", "agent": "workbuddy", "snippet": "old", "timestamp": "1970-01-01T00:00:09Z", "score": 0.9],
            ["session_id": "codex:other", "agent": "codex", "snippet": "other app", "timestamp": "1970-01-01T00:00:11Z"],
            ["session_id": "workbuddy:target", "agent": "workbuddy", "snippet": "correct day", "timestamp": "1970-01-01T00:00:10Z", "score": 0.1],
            ["session_id": "workbuddy:child", "agent": "workbuddy", "snippet": "child", "timestamp": "1970-01-01T00:00:11Z", "subordinate": true],
            ["session_id": "workbuddy:end", "agent": "workbuddy", "snippet": "exclusive end", "timestamp": "1970-01-01T00:00:20Z"],
            ["session_id": "workbuddy:missing", "agent": "workbuddy", "snippet": "missing time"],
        ], timeFilterApplied: true)
        let hits = try AgentsViewSearchService.decodeResponse(
            data, configuration: .init(), agent: "workbuddy",
            messageInterval: DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20)),
            excludeSubordinate: true
        )
        XCTAssertEqual(hits.map(\.sessionID), ["workbuddy:target"])
        XCTAssertEqual(hits.first?.snippet, "correct day")
        XCTAssertEqual(try AgentsViewSearchService.decodeResponse(
            payload([["session_id": "workbuddy:target", "agent": "workbuddy", "snippet": "canonical"]]),
            configuration: .init()
        ).first?.agent, "workbuddy")
        XCTAssertTrue(try AgentsViewSearchService.decodeResponse(
            payload([["session_id": "workbuddy:target", "agent": "workbody", "snippet": "untrusted alias"]]),
            configuration: .init()
        ).isEmpty)
    }

    /// Rejects an old helper that silently ignores unknown message-time parameters.
    ///
    /// Raises:
    ///   Error: Fixture serialization failed.
    func testMessageTimeRequiresBackendCapabilityReceipt() throws {
        let interval = DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20))
        XCTAssertThrowsError(try AgentsViewSearchService.decodeResponse(
            payload([]), configuration: .init(), messageInterval: interval
        )) { error in
            XCTAssertEqual(error as? AgentsViewSearchError, .messageTimeFilterUnavailable)
        }
    }

    /// Filters metadata before collapsing a session so a wrong-day best hit cannot replace valid evidence.
    ///
    /// Raises:
    ///   Error: Fixture dates, serialization or decoding failed.
    func testMessageTimeAndProviderAreRecheckedBeforeSessionAggregation() throws {
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-14T16:00:00Z"))
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-15T16:00:00Z"))
        let data = try payload([
            ["session_id": "codex:" + codexID, "agent": "codex", "snippet": "old", "timestamp": "2026-10-14T15:59:59Z", "score": 0.9],
            ["session_id": claudeID, "agent": "claude", "snippet": "other app", "timestamp": "2026-10-15T08:00:00Z"],
            ["session_id": "codex:" + codexID, "agent": "codex", "snippet": "correct day", "timestamp": "2026-10-14T16:00:00Z", "score": 0.1],
            ["session_id": "codex:end", "agent": "codex", "snippet": "exclusive end", "timestamp": "2026-10-15T16:00:00Z"],
            ["session_id": "codex:missing", "agent": "codex", "snippet": "missing time"],
        ], timeFilterApplied: true)
        let hits = try AgentsViewSearchService.decodeResponse(
            data, configuration: .init(), agent: "codex", messageInterval: DateInterval(start: start, end: end)
        )
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.snippet, "correct day")
    }

    /// Browses a specified conversation day without embedding a meaningless filler word.
    ///
    /// Raises:
    ///   Error: Fixture request construction failed.
    func testTimeOnlyRequestUsesMessageScanWithoutSemanticScope() throws {
        let request = try AgentsViewSearchService.request(
            query: "", configuration: .init(), agent: "codex",
            messageInterval: DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20))
        )
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                                uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["mode"], "regex")
        XCTAssertEqual(values["pattern"], ".")
        XCTAssertNil(values["scope"])
    }

    /// Verifies the content endpoint uses hybrid mode and never accepts a launch URL.
    ///
    /// Raises:
    ///   Error: The deterministic request cannot be constructed.
    func testRequestUsesOnlyLocalContentSearch() throws {
        let query = "MyType 体验包 + 打包"
        let request = try AgentsViewSearchService.request(query: query, configuration: .init(), mode: .semantic)
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(url.path, "/api/v1/search/content")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(items["pattern"], query)
        XCTAssertEqual(items["mode"], "hybrid")
        XCTAssertEqual(items["scope"], "top")
        XCTAssertEqual(items["include_one_shot"], "true")
        XCTAssertEqual(items["exclude_system"], "true")
        XCTAssertTrue(components.percentEncodedQuery?.contains("%2B") ?? false)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-AgentsView-Search-Intent"), "semantic")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// Uses the local CJK-aware keyword path without opting into embedding or raw FTS expressions.
    ///
    /// Raises:
    ///   Error: The deterministic request cannot be constructed.
    func testDefaultRequestUsesPlainKeywordInputWithoutSemanticConsent() throws {
        let request = try AgentsViewSearchService.request(query: #""中文打包" OR status:500 +"#, configuration: .init())
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                                uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["mode"], "fts")
        XCTAssertEqual(values["pattern"], "中文打包  OR status:500 +")
        XCTAssertEqual(values["in"], "messages")
        XCTAssertNil(values["scope"])
        XCTAssertNil(request.value(forHTTPHeaderField: "X-AgentsView-Search-Intent"))
    }

    /// Keeps keyword fallback from surfacing subordinate units excluded by semantic top-level scope.
    ///
    /// Raises:
    ///   Error: Fixture serialization or decoding failed.
    func testKeywordResponseRetainsTopLevelConversationScope() throws {
        let data = try payload([
            ["session_id": "codex:child", "agent": "codex", "snippet": "child work", "subordinate": true],
            ["session_id": "codex:parent", "agent": "codex", "snippet": "parent work"],
        ])
        let hits = try AgentsViewSearchService.decodeResponse(data, configuration: .init(), excludeSubordinate: true)
        XCTAssertEqual(hits.map(\.sessionID), ["codex:parent"])
    }

    /// Verifies external, credential-bearing and alternate-path endpoints fail before any request.
    func testEndpointRejectsExternalHostsCredentialsAndPaths() {
        let invalid = [
            "http://localhost:18742", "http://127.0.0.2:18742", "https://127.0.0.1:18742",
            "http://example.com:18742", "http://user:secret@127.0.0.1:18742",
            "http://127.0.0.1:18742/resume", "http://127.0.0.1:18742?token=x",
            "http://127.0.0.1:18742#fragment",
        ]
        for endpoint in invalid {
            var configuration = AgentsViewSearchService.Configuration()
            configuration.endpoint = endpoint
            XCTAssertThrowsError(try configuration.validatedEndpoint(), endpoint)
        }
    }

    /// Verifies explicit IPv6 loopback remains a supported local endpoint.
    ///
    /// Raises:
    ///   Error: Valid IPv6 loopback configuration was rejected.
    func testEndpointAcceptsNumericIPv6Loopback() throws {
        var configuration = AgentsViewSearchService.Configuration()
        configuration.endpoint = "http://[::1]:18742"
        XCTAssertNoThrow(try configuration.validatedEndpoint())
    }

    /// Verifies query and response limits fail explicitly without performing network access.
    ///
    /// Raises:
    ///   Error: The synthetic oversized body could not be serialized.
    func testOversizedQueryAndResponseAreRejected() throws {
        var configuration = AgentsViewSearchService.Configuration()
        configuration.maximumQueryCharacters = 3
        XCTAssertThrowsError(try AgentsViewSearchService.request(query: "four", configuration: configuration)) { error in
            XCTAssertEqual(error as? AgentsViewSearchError, .queryTooLong)
        }
        configuration.maximumResponseBytes = 3
        XCTAssertThrowsError(try AgentsViewSearchService.decodeResponse(Data("{}xx".utf8), configuration: configuration)) { error in
            XCTAssertEqual(error as? AgentsViewSearchError, .responseTooLarge)
        }
    }

    /// Verifies actual evidence timestamps decode and snippet limits preserve a matching lead.
    ///
    /// Raises:
    ///   Error: The synthetic backend payload cannot be serialized or decoded.
    func testTimestampAndSnippetAreBounded() throws {
        var configuration = AgentsViewSearchService.Configuration()
        configuration.maximumSnippetCharacters = 4
        let data = try payload([
            ["session_id": "codex:" + codexID, "agent": "codex", "snippet": "已交付体验包",
             "ordinal": 66, "ordinal_range": [58, 66], "timestamp": "2026-10-08T12:29:40.446Z", "score": 0.03],
        ])
        let hit = try XCTUnwrap(AgentsViewSearchService.decodeResponse(data, configuration: configuration).first)
        XCTAssertEqual(hit.snippet, "已交付体")
        XCTAssertEqual(hit.ordinal, 66)
        XCTAssertEqual(hit.ordinalRange, [58, 66])
        XCTAssertNotNil(hit.timestamp)
        XCTAssertEqual(hit.score, 0.03)
    }

    /// Verifies repeated hits share one result while distinct forks remain separate.
    ///
    /// Raises:
    ///   Error: The synthetic backend payload cannot be serialized or decoded.
    func testRepeatedSessionKeepsBestEvidenceWithoutMergingForks() throws {
        let first = "codex:" + codexID
        let fork = "codex:33333333-3333-4333-8333-333333333333"
        let data = try payload([
            ["session_id": first, "agent": "codex", "snippet": "old evidence", "score": 0.01],
            ["session_id": fork, "agent": "codex", "snippet": "independent fork", "score": 0.02],
            ["session_id": first, "agent": "codex", "snippet": "best evidence", "score": 0.03],
        ])
        let hits = try AgentsViewSearchService.decodeResponse(data, configuration: .init())
        XCTAssertEqual(hits.map(\.sessionID), [first, fork])
        XCTAssertEqual(hits.first?.snippet, "best evidence")
    }

    /// Verifies missing content produces no leads and malformed JSON has a distinct error.
    ///
    /// Raises:
    ///   Error: The empty synthetic payload cannot be serialized or decoded.
    func testEmptyEvidenceNeverBecomesARecentSessionFallback() throws {
        let data = try payload([["session_id": "codex:" + codexID, "agent": "codex", "snippet": "   "]])
        XCTAssertEqual(try AgentsViewSearchService.decodeResponse(data, configuration: .init()), [])
        XCTAssertThrowsError(try AgentsViewSearchService.decodeResponse(Data("not JSON".utf8), configuration: .init())) { error in
            XCTAssertEqual(error as? AgentsViewSearchError, .invalidResponse)
        }
    }

    /// Verifies Codex search IDs can only join an existing native catalog identity.
    func testCodexMappingRequiresPrefixAndExactNativeIdentity() {
        let session = descriptor(id: codexID, application: .codex)
        let hit = AgentsViewSearchHit(sessionID: "codex:" + codexID, agent: "codex", snippet: "delivery")
        XCTAssertEqual(AgentsViewSearchService.nativeSession(for: hit, in: [session]), session)
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: []))
        XCTAssertNil(AgentsViewSearchService.nativeSession(
            for: AgentsViewSearchHit(sessionID: codexID, agent: "codex", snippet: "delivery"), in: [session]
        ))
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [session, session]))
    }

    /// Joins WorkBuddy hits only to one exact top-level identity owned by its native catalog.
    func testWorkBuddyMappingRequiresPrefixValidIDAndUniqueOwningCatalogEntry() {
        let nativeID = "local:work_2.1"
        let session = descriptor(id: nativeID, application: .workBuddy)
        let otherApp = descriptor(id: nativeID, application: .codex)
        let hit = AgentsViewSearchHit(sessionID: "workbuddy:" + nativeID, agent: "workbuddy", snippet: "delivery")
        XCTAssertEqual(AgentsViewSearchService.nativeSession(for: hit, in: [otherApp, session]), session)
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: []))
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [otherApp]))
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [session, session]))
        for identifier in [nativeID, "workbuddy:", "WorkBuddy:" + nativeID, "codex:" + nativeID,
                           "workbuddy:missing", "workbuddy:../escape", "workbuddy:" + nativeID + "/child",
                           "workbuddy:workbuddy:" + nativeID] {
            XCTAssertNil(AgentsViewSearchService.nativeSession(
                for: .init(sessionID: identifier, agent: "workbuddy", snippet: "delivery"), in: [session]
            ), identifier)
        }
        let invalid = descriptor(id: "../escape", application: .workBuddy)
        XCTAssertNil(AgentsViewSearchService.nativeSession(
            for: .init(sessionID: "workbuddy:../escape", agent: "workbuddy", snippet: "delivery"), in: [invalid]
        ))
        XCTAssertNil(AgentsViewSearchService.nativeSession(
            for: .init(sessionID: hit.sessionID, agent: "workbuddy", snippet: "child", subordinate: true), in: [session]
        ))
    }

    /// Accepts the desktop Antigravity provider and maps only one exact UUID in its owning native catalog.
    func testAntigravityRequestDecodeAndExactNativeMapping() throws {
        let request = try AgentsViewSearchService.request(query: "fixture", configuration: .init(), agent: "antigravity")
        let filter = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "agent" }?.value
        XCTAssertEqual(filter, "antigravity,antigravity-cli")
        let cli = try XCTUnwrap(AgentsViewSearchService.decodeResponse(payload([
            ["session_id": "antigravity-cli:" + codexID, "agent": "antigravity-cli", "snippet": "CLI fixture"],
        ]), configuration: .init(), agent: "antigravity").first)
        XCTAssertEqual(cli.agent, "antigravity-cli")
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: cli, in: [descriptor(id: codexID, application: .antigravity)]))
        let hit = try XCTUnwrap(AgentsViewSearchService.decodeResponse(payload([
            ["session_id": "antigravity:" + codexID, "agent": "antigravity", "snippet": "visible fixture"],
        ]), configuration: .init()).first)
        let native = descriptor(id: codexID, application: .antigravity)
        XCTAssertEqual(AgentsViewSearchService.nativeSession(for: hit, in: [native]), native)
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [descriptor(id: codexID, application: .codex)]))
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [native, native]))
        for id in [codexID, "antigravity:fake", "antigravity-cli:" + codexID, "antigravity:" + codexID + "/child"] {
            XCTAssertNil(AgentsViewSearchService.nativeSession(for: .init(sessionID: id, agent: "antigravity", snippet: "fixture"), in: [native]))
        }
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: .init(sessionID: hit.sessionID, agent: "antigravity", snippet: "child", subordinate: true), in: [native]))
    }

    /// Verifies the Claude transcript UUID joins native metadata without replacing the local ID.
    func testClaudeMappingUsesExactEngineUUIDAndPreservesNativeIdentity() {
        let session = descriptor(id: "local_native-one", application: .claudeCode, engineID: claudeID.uppercased())
        let hit = AgentsViewSearchHit(sessionID: claudeID, agent: "claude", snippet: "delivery")
        let native = AgentsViewSearchService.nativeSession(for: hit, in: [session])
        XCTAssertEqual(native?.sessionID, "local_native-one")
        XCTAssertNotEqual(native?.sessionID, hit.sessionID)
        XCTAssertNil(AgentsViewSearchService.nativeSession(
            for: AgentsViewSearchHit(sessionID: "claude:" + claudeID, agent: "claude", snippet: "delivery"), in: [session]
        ))
        XCTAssertNil(AgentsViewSearchService.nativeSession(
            for: hit, in: [descriptor(id: "local_unmapped", application: .claudeCode)]
        ))
    }

    /// Verifies an ambiguous engine-to-native association never selects a target by recency or title.
    func testClaudeDuplicateEngineMappingFailsClosed() {
        let hit = AgentsViewSearchHit(sessionID: claudeID, agent: "claude", snippet: "delivery")
        let first = descriptor(id: "local_first", application: .claudeCode, engineID: claudeID)
        let second = descriptor(id: "local_second", application: .claudeCode, engineID: claudeID)
        XCTAssertNil(AgentsViewSearchService.nativeSession(for: hit, in: [first, second]))
    }

    /// Verifies older descriptor JSON remains readable when no engine identity was saved.
    ///
    /// Raises:
    ///   Error: The synthetic legacy descriptor cannot be decoded.
    func testLegacyDescriptorDecodesWithoutEngineIdentity() throws {
        let data = Data("""
            {"sessionID":"old","application":"codex","title":"old title","updatedAt":1,
             "matchTexts":["old title"],"openCapability":"codexDeepLink"}
            """.utf8)
        let session = try JSONDecoder().decode(AgentSessionDescriptor.self, from: data)
        XCTAssertNil(session.engineSessionID)
    }

    /// Builds a synthetic response with no reads of a user's Agent history.
    ///
    /// Args:
    ///   matches: Fixture search matches.
    ///   timeFilterApplied: Optional receipt indicating that message-date constraints were enforced.
    ///
    /// Returns:
    ///   Encoded backend response JSON.
    ///
    /// Raises:
    ///   Error: Fixture JSON serialization failed.
    private func payload(_ matches: [[String: Any]], timeFilterApplied: Bool? = nil) throws -> Data {
        var body: [String: Any] = ["matches": matches]
        if let timeFilterApplied { body["message_time_filter_applied"] = timeFilterApplied }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Builds a native descriptor isolated from installed applications and history.
    ///
    /// Args:
    ///   id: Fixture native identifier.
    ///   application: Fixture owning provider.
    ///   engineID: Optional fixture transcript UUID.
    ///
    /// Returns:
    ///   A synthetic native catalog entry with identical titles across independent identities.
    private func descriptor(
        id: String, application: AgentDesktopApplication, engineID: String? = nil
    ) -> AgentSessionDescriptor {
        let capability: AgentSessionOpenCapability = switch application {
        case .codex: .codexDeepLink
        case .claudeCode: .claudeNativeDeepLink
        case .antigravity: .antigravityLocalNavigation
        case .workBuddy: .workBuddyNativeNavigation
        }
        return AgentSessionDescriptor(sessionID: id, application: application, title: "Same title", workspacePath: nil,
                                      updatedAt: 1, matchTexts: [], openCapability: capability,
                                      engineSessionID: engineID)
    }
}
