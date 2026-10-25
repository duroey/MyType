import Foundation
import XCTest
@testable import Type4Me

final class AgentsViewSearchFallbackTests: XCTestCase {
    private let emptyResponse = Data(#"{"matches":[]}"#.utf8)

    /// Searches once by keyword when semantic setup is absent, without asking an embedding service.
    ///
    /// Raises:
    ///   Error: The isolated request could not be executed or decoded.
    func testMissingModelSelectsOnlyKeywordRequest() async throws {
        let fixture = SearchTransportFixture(steps: [.response(200, emptyResponse)])
        let service = makeService(fixture: fixture, semanticReady: false)
        let hits = try await service.search("中文打包 MyType")
        let requests = await fixture.requests
        let mode = await service.lastSearchMode
        XCTAssertTrue(hits.isEmpty)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(queryValues(try XCTUnwrap(requests.first))["mode"], "fts")
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "X-AgentsView-Search-Intent"))
        XCTAssertEqual(mode, .keyword)
    }

    /// Retries transient or unavailable semantic backends exactly once using the same local keyword query.
    ///
    /// Raises:
    ///   Error: An isolated request could not be executed or decoded.
    func testSemanticUnavailableAndTimeoutFallBackOnce() async throws {
        let failures: [SearchTransportFixture.Step] = [
            .response(501, Data()), .response(503, Data()), .response(504, Data()), .failure(.timedOut),
        ]
        for failure in failures {
            let fixture = SearchTransportFixture(steps: [failure, .response(200, emptyResponse)])
            let service = makeService(fixture: fixture, semanticReady: true)
            _ = try await service.search("中文关键词")
            let requests = await fixture.requests
            let mode = await service.lastSearchMode
            XCTAssertEqual(requests.map { queryValues($0)["mode"] }, ["hybrid", "fts"])
            XCTAssertEqual(requests.map { queryValues($0)["pattern"] }, ["中文关键词", "中文关键词"])
            XCTAssertEqual(mode, .keyword)
        }
    }

    /// Preserves provider, exact message interval and bounded response requirements during fallback.
    ///
    /// Raises:
    ///   Error: Fixture JSON or the bounded response could not be decoded.
    func testFallbackRetainsSourceAndMessageTimeConstraints() async throws {
        let body = Data(#"{"matches":[{"session_id":"codex:bounded","agent":"codex","snippet":"delivery","timestamp":"1970-01-01T00:00:15Z"}],"message_time_filter_applied":true}"#.utf8)
        let fixture = SearchTransportFixture(steps: [.response(503, Data()), .response(200, body)])
        let service = makeService(fixture: fixture, semanticReady: true)
        let query = AgentSearchQuery(
            text: "MyType + 打包", agent: "codex",
            messageInterval: DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20)),
            timezoneIdentifier: "Asia/Shanghai", isRefinement: false
        )
        let hits = try await service.search(query)
        let requests = await fixture.requests
        XCTAssertEqual(hits.map(\.sessionID), ["codex:bounded"])
        XCTAssertEqual(requests.count, 2)
        let semantic = queryValues(requests[0])
        let keyword = queryValues(requests[1])
        for key in ["pattern", "agent", "message_from", "message_to", "timezone", "limit", "in", "exclude_system"] {
            XCTAssertEqual(semantic[key], keyword[key], key)
        }
        XCTAssertEqual(keyword["agent"], "codex")
        XCTAssertEqual(keyword["message_from"], "1970-01-01T00:00:10Z")
        XCTAssertEqual(keyword["message_to"], "1970-01-01T00:00:20Z")
        XCTAssertEqual(keyword["limit"], "120")
        XCTAssertNil(keyword["scope"])
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "X-AgentsView-Search-Intent"))
    }

    /// Does not retry failed lexical recovery or create an unbounded request loop.
    ///
    /// Raises:
    ///   Error: Unexpected fixture errors escaped the service.
    func testKeywordRecoveryFailureStopsAfterSecondRequest() async throws {
        let fixture = SearchTransportFixture(steps: [.response(503, Data()), .response(503, Data())])
        let service = makeService(fixture: fixture, semanticReady: true)
        do {
            _ = try await service.search("delivery")
            XCTFail("Both bounded attempts failed")
        } catch {
            XCTAssertEqual(error as? AgentsViewSearchError, .rejected(status: 503))
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 2)
    }

    /// Fails closed on auth, client errors, redirects, malformed bodies and oversized successful responses.
    ///
    /// Raises:
    ///   Error: Unexpected fixture errors escaped the service.
    func testSecurityAndResponseFailuresNeverTriggerKeywordRetry() async throws {
        let failures: [(SearchTransportFixture.Step, AgentsViewSearchError)] = [
            (.response(401, Data()), .unauthorized),
            (.response(403, Data()), .unauthorized),
            (.response(400, Data()), .rejected(status: 400)),
            (.response(302, Data()), .rejected(status: 302)),
            (.response(200, Data("not JSON".utf8)), .invalidResponse),
            (.response(200, Data(repeating: 0, count: 262_145)), .responseTooLarge),
        ]
        for (failure, expected) in failures {
            let fixture = SearchTransportFixture(steps: [failure])
            let service = makeService(fixture: fixture, semanticReady: true)
            do {
                _ = try await service.search("delivery")
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? AgentsViewSearchError, expected)
            }
            let requests = await fixture.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    /// Preserves task cancellation instead of issuing another history read.
    ///
    /// Raises:
    ///   Error: Unexpected fixture errors escaped the service.
    func testCancelledTransportNeverFallsBack() async throws {
        let fixture = SearchTransportFixture(steps: [.failure(.cancelled)])
        let service = makeService(fixture: fixture, semanticReady: true)
        do {
            _ = try await service.search("delivery")
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
    }

    /// Rejects unsupported time-filter receipts even when semantic search otherwise returns valid JSON.
    ///
    /// Raises:
    ///   Error: Unexpected fixture errors escaped the service.
    func testMissingDateReceiptDoesNotRelaxSearch() async throws {
        let fixture = SearchTransportFixture(steps: [.response(200, emptyResponse)])
        let service = makeService(fixture: fixture, semanticReady: true)
        let query = AgentSearchQuery(
            text: "delivery", agent: nil,
            messageInterval: DateInterval(start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20)),
            timezoneIdentifier: "UTC", isRefinement: false
        )
        do {
            _ = try await service.search(query)
            XCTFail("The requested message-time boundary was not acknowledged")
        } catch {
            XCTAssertEqual(error as? AgentsViewSearchError, .messageTimeFilterUnavailable)
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
    }

    /// A valid empty semantic result does not trigger a second query with different ranking.
    ///
    /// Raises:
    ///   Error: The isolated response could not be decoded.
    func testSuccessfulEmptySemanticResultDoesNotFallBack() async throws {
        let fixture = SearchTransportFixture(steps: [.response(200, emptyResponse)])
        let service = makeService(fixture: fixture, semanticReady: true)
        let hits = try await service.search("no matching topic")
        let requests = await fixture.requests
        let mode = await service.lastSearchMode
        XCTAssertTrue(hits.isEmpty)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(mode, .semantic)
    }

    /// Invalid remote endpoints fail before either local or semantic transport is invoked.
    ///
    /// Raises:
    ///   Error: Unexpected fixture errors escaped the service.
    func testExternalEndpointFailsBeforeTransport() async throws {
        let fixture = SearchTransportFixture(steps: [])
        var configuration = AgentsViewSearchService.Configuration()
        configuration.endpoint = "https://example.com"
        let service = AgentsViewSearchService(accessCheck: {}, configuration: configuration, semanticAvailability: { true }) { request, settings in
            try await fixture.execute(request, configuration: settings)
        }
        do {
            _ = try await service.search("private topic")
            XCTFail("External endpoint must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentsViewSearchError, .invalidConfiguration)
        }
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// Connects the real mode selection and validation to a finite in-memory transport.
    ///
    /// Args:
    ///   fixture: Synthetic transport with no filesystem or network access.
    ///   semanticReady: Whether the optional local runtime is ready in this scenario.
    ///
    /// Returns:
    ///   An isolated search service using the production request and response logic.
    private func makeService(fixture: SearchTransportFixture, semanticReady: Bool) -> AgentsViewSearchService {
        AgentsViewSearchService(accessCheck: {}, configuration: .init(), semanticAvailability: { semanticReady }) { request, configuration in
            try await fixture.execute(request, configuration: configuration)
        }
    }

    /// Reads structured query fields from a fixture request without changing URL escaping.
    ///
    /// Args:
    ///   request: The request emitted by the real search builder.
    ///
    /// Returns:
    ///   Query values keyed by their unique field names.
    private func queryValues(_ request: URLRequest) -> [String: String] {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [:] }
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                          uniquingKeysWith: { first, _ in first })
    }
}

private actor SearchTransportFixture {
    enum Step: Sendable {
        case response(Int, Data)
        case failure(URLError.Code)
    }

    private let steps: [Step]
    private(set) var requests: [URLRequest] = []

    /// Creates a finite synthetic response sequence with no network access.
    ///
    /// Args:
    ///   steps: Ordered HTTP responses or network errors to return.
    init(steps: [Step]) { self.steps = steps }

    /// Records one request and refuses additional reads after the supplied sequence.
    ///
    /// Args:
    ///   request: The local request emitted by the real search service.
    ///   configuration: Production limits retained in the transport contract.
    ///
    /// Returns:
    ///   One synthetic body and HTTP response with the exact original URL.
    ///
    /// Raises:
    ///   URLError: The supplied failure, or an unexpected additional request.
    func execute(_ request: URLRequest, configuration: AgentsViewSearchService.Configuration) throws -> (Data, HTTPURLResponse) {
        let index = requests.count
        requests.append(request)
        guard index < steps.count, let url = request.url else { throw URLError(.badServerResponse) }
        switch steps[index] {
        case .failure(let code): throw URLError(code)
        case .response(let status, let data):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (data, response)
        }
    }
}
