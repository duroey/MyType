import Foundation

/// A transient content-search lead, with no authority to launch an application.
struct AgentsViewSearchHit: Decodable, Equatable, Sendable {
    let sessionID: String
    let agent: String
    let snippet: String
    let ordinal: Int?
    let ordinalRange: [Int]?
    let timestamp: Date?
    let score: Double?
    let subordinate: Bool

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case agent, snippet, ordinal, timestamp, score, subordinate
        case ordinalRange = "ordinal_range"
    }

    /// Creates an evidence-bearing lead without treating its rank as confidence.
    ///
    /// Args:
    ///   sessionID: Identifier emitted by the search backend.
    ///   agent: Backend provider identifier, independent of the Desktop application name.
    ///   snippet: Matching conversation text, kept only for the current search.
    ///   ordinal: Optional archive message number, never a native GUI message ID.
    ///   ordinalRange: Optional archive message range surrounding the match.
    ///   timestamp: Optional timestamp of the matching message.
    ///   score: Optional backend ranking score, never an automatic-open probability.
    ///   subordinate: Whether the hit belongs to a subordinate conversation unit.
    init(
        sessionID: String, agent: String, snippet: String, ordinal: Int? = nil,
        ordinalRange: [Int]? = nil, timestamp: Date? = nil, score: Double? = nil, subordinate: Bool = false
    ) {
        self.sessionID = sessionID
        self.agent = agent
        self.snippet = snippet
        self.ordinal = ordinal
        self.ordinalRange = ordinalRange
        self.timestamp = timestamp
        self.score = score
        self.subordinate = subordinate
    }

    /// Decodes the backend schema while accepting timestamps with or without fractions.
    ///
    /// Args:
    ///   decoder: JSON decoder positioned at one search match.
    ///
    /// Raises:
    ///   DecodingError: Required identity or text fields have an incompatible type.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try values.decode(String.self, forKey: .sessionID)
        agent = try values.decode(String.self, forKey: .agent)
        snippet = try values.decode(String.self, forKey: .snippet)
        ordinal = try values.decodeIfPresent(Int.self, forKey: .ordinal)
        ordinalRange = try values.decodeIfPresent([Int].self, forKey: .ordinalRange)
        score = try values.decodeIfPresent(Double.self, forKey: .score)
        subordinate = try values.decodeIfPresent(Bool.self, forKey: .subordinate) ?? false
        if let value = try values.decodeIfPresent(String.self, forKey: .timestamp) {
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            timestamp = precise.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        } else {
            timestamp = nil
        }
    }
}

enum AgentsViewSearchError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration
    case queryTooLong
    case unavailable
    case unauthorized
    case timedOut
    case rejected(status: Int)
    case invalidResponse
    case responseTooLarge
    case networkFailure(code: Int)
    case indexUpdating
    case messageTimeFilterUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return L("本地会话搜索配置无效。", "The local session-search configuration is invalid.")
        case .queryTooLong:
            return L("查找内容过长，请缩短后重试。", "The search request is too long. Shorten it and try again.")
        case .unavailable:
            return L("本地会话搜索服务未运行。", "The local session-search service is unavailable.")
        case .unauthorized:
            return L("本地会话搜索服务需要授权。", "The local session-search service requires authorization.")
        case .timedOut:
            return L("本地会话搜索超时，请重试。", "The local session search timed out. Try again.")
        case .rejected(let status):
            return L("本地会话搜索请求被拒绝（\(status)）。", "The local session-search request was rejected (\(status)).")
        case .invalidResponse:
            return L("本地会话搜索返回了无法识别的数据。", "The local session-search response could not be recognized.")
        case .responseTooLarge:
            return L("本地会话搜索结果超过大小上限。", "The local session-search response exceeded its size limit.")
        case .networkFailure(let code):
            return L("本地会话搜索连接失败（\(code)）。", "The local session-search connection failed (\(code)).")
        case .indexUpdating:
            return L("会话索引尚未确认完整，部分内容可能还未加入，请查看索引状态。", "Index coverage is not yet confirmed. Some content may be missing; check the index status.")
        case .messageTimeFilterUnavailable:
            return L("当前搜索服务暂不支持按对话时间查找。", "The current search service cannot filter by conversation time.")
        }
    }
}

/// Searches a local AgentsView service without importing its launch commands or credentials.
actor AgentsViewSearchService {
    enum SearchMode: Equatable, Sendable {
        case keyword
        case semantic
    }

    typealias SemanticAvailability = @Sendable () async -> Bool
    typealias RequestExecutor = @Sendable (URLRequest, Configuration) async throws -> (Data, HTTPURLResponse)

    struct Configuration: Decodable, Equatable, Sendable {
        private static let maximumTimeoutSeconds: TimeInterval = 60
        var endpoint = "http://127.0.0.1:18742"
        var requestTimeoutSeconds: TimeInterval = 15
        var resourceTimeoutSeconds: TimeInterval = 30
        var maximumResponseBytes = 262_144
        var maximumQueryCharacters = 512
        var maximumResults = 20
        var maximumWakeSearchHits = 120
        var maximumWakeResponseBytes = 1_048_576
        var maximumSnippetCharacters = 400
        var maximumSessionIdentifierCharacters = 256
        var maximumOrdinalRangeEntries = 32

        /// Reads non-secret packaged defaults, preserving explicit configuration failures.
        ///
        /// Args:
        ///   bundle: Application bundle containing the JSON resource.
        ///
        /// Returns:
        ///   Packaged settings, or typed defaults when a development binary has no resource.
        ///
        /// Raises:
        ///   AgentsViewSearchError: The existing resource cannot be read or decoded.
        static func bundled(in bundle: Bundle = .main) throws -> Configuration {
            guard let url = bundle.url(forResource: "AgentsViewSearchConfig", withExtension: "json") else {
                return Configuration()
            }
            do {
                return try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
            } catch {
                throw AgentsViewSearchError.invalidConfiguration
            }
        }

        /// Rejects external hosts, embedded credentials, endpoint paths and invalid bounds.
        ///
        /// Returns:
        ///   A root HTTP URL with an explicit numeric loopback address.
        ///
        /// Raises:
        ///   AgentsViewSearchError: Any endpoint or resource limit is invalid.
        func validatedEndpoint() throws -> URL {
            guard let components = URLComponents(string: endpoint),
                  components.scheme == "http", let host = components.host,
                  ["127.0.0.1", "::1", "[::1]"].contains(host),
                  components.user == nil, components.password == nil,
                  components.query == nil, components.fragment == nil,
                  components.path.isEmpty || components.path == "/",
                  components.port.map({ (1...65_535).contains($0) }) ?? true,
                  requestTimeoutSeconds.isFinite, requestTimeoutSeconds > 0,
                  resourceTimeoutSeconds.isFinite, resourceTimeoutSeconds >= requestTimeoutSeconds,
                  resourceTimeoutSeconds <= Self.maximumTimeoutSeconds,
                  maximumResponseBytes > 0, maximumQueryCharacters > 0, maximumResults > 0,
                  (1...500).contains(maximumWakeSearchHits), (1...4_194_304).contains(maximumWakeResponseBytes),
                  maximumSnippetCharacters > 0, maximumSessionIdentifierCharacters > 0,
                  maximumOrdinalRangeEntries > 0,
                  let url = components.url else { throw AgentsViewSearchError.invalidConfiguration }
            return url
        }
    }

    private struct Response: Decodable {
        let matches: [AgentsViewSearchHit]
        let messageTimeFilterApplied: Bool?

        private enum CodingKeys: String, CodingKey {
            case matches
            case messageTimeFilterApplied = "message_time_filter_applied"
        }
    }

    static let shared = AgentsViewSearchService()
    private let accessCheck: @Sendable () throws -> Void
    private let settings: Result<Configuration, AgentsViewSearchError>
    private let semanticAvailability: SemanticAvailability
    private let requestExecutor: RequestExecutor
    private(set) var lastSearchMode: SearchMode?

    /// Creates a search boundary using explicit fixtures or a non-secret bundle resource.
    ///
    /// Args:
    ///   accessCheck: Current session permission; fixtures explicitly supply an isolated policy.
    ///   configuration: Optional settings for deterministic fixture checks.
    ///   semanticAvailability: Whether the owned local helper and optional model are ready.
    ///   requestExecutor: Optional bounded transport used by isolated fixtures.
    init(
        accessCheck: @escaping @Sendable () throws -> Void = { try AgentSessionPrivacy.requireAccess() },
        configuration: Configuration? = nil,
        semanticAvailability: @escaping SemanticAvailability = {
            await MainActor.run { AgentIndexService.shared.semanticSearchAvailable }
        },
        requestExecutor: @escaping RequestExecutor = AgentsViewSearchService.execute
    ) {
        self.accessCheck = accessCheck
        self.semanticAvailability = semanticAvailability
        self.requestExecutor = requestExecutor
        do {
            let value = try configuration ?? Configuration.bundled()
            _ = try value.validatedEndpoint()
            settings = .success(value)
        } catch {
            settings = .failure(.invalidConfiguration)
        }
    }

    /// Retrieves transient content leads and keeps the best hit for each independent session.
    ///
    /// Args:
    ///   query: User's request to resume prior work, never sent outside loopback.
    ///
    /// Returns:
    ///   Backend-ranked leads with bounded snippets; an empty query returns no leads.
    ///
    /// Raises:
    ///   AgentSessionPrivacyError: Local session permission is absent or withdrawn before returning results.
    ///   AgentsViewSearchError: Configuration, HTTP, schema or size validation failed.
    ///   CancellationError: The owning routing task was replaced or cancelled.
    func search(_ query: String) async throws -> [AgentsViewSearchHit] {
        try accessCheck()
        try Task.checkCancellation()
        return try await search(query, agent: nil, configuration: settings.get())
    }

    /// Searches an already resolved topic with independent source and message-time constraints.
    ///
    /// Args:
    ///   query: Topic and metadata resolved by the wake router, including any explicit refinement.
    ///
    /// Returns:
    ///   Distinct conversations with evidence satisfying every explicit constraint.
    ///
    /// Raises:
    ///   Error: Transport, configuration or unsupported message-time filtering failed.
    func search(_ query: AgentSearchQuery) async throws -> [AgentsViewSearchHit] {
        try accessCheck()
        var configuration = try settings.get()
        configuration.maximumResults = configuration.maximumWakeSearchHits
        configuration.maximumResponseBytes = configuration.maximumWakeResponseBytes
        return try await search(query.text, agent: query.agent, configuration: configuration,
                                messageInterval: query.messageInterval, timezoneIdentifier: query.timezoneIdentifier)
    }

    /// Retrieves a finite wider pool for handoff suggestions without changing normal wake search.
    ///
    /// Args:
    ///   query: Role-specific text derived from the user's original request.
    ///   agent: Optional explicit provider constraint, either codex or claude.
    ///   maximumResults: Maximum message hits requested before local session aggregation.
    ///   maximumResponseBytes: Byte limit for the wider response.
    ///
    /// Returns:
    ///   Distinct session leads after the bounded backend hit limit.
    ///
    /// Raises:
    ///   Error: Invalid bounds, configuration, cancellation or search failure.
    func searchForHandoff(
        _ query: String, agent: String?, maximumResults: Int, maximumResponseBytes: Int
    ) async throws -> [AgentsViewSearchHit] {
        try accessCheck()
        guard (1...500).contains(maximumResults), (1...4_194_304).contains(maximumResponseBytes) else {
            throw AgentsViewSearchError.invalidConfiguration
        }
        var configuration = try settings.get()
        configuration.maximumResults = maximumResults
        configuration.maximumResponseBytes = maximumResponseBytes
        return try await search(query, agent: agent, configuration: configuration)
    }

    /// Selects an available local search mode and bounds semantic failure recovery to one keyword read.
    ///
    /// Args:
    ///   query: Search text, kept on the loopback service.
    ///   agent: Optional validated provider filter.
    ///   configuration: Transport and result bounds.
    ///   messageInterval: Optional matching-message dates, with an exclusive end.
    ///   timezoneIdentifier: User time zone used to resolve relative dates.
    ///
    /// Returns:
    ///   Sanitized, session-deduplicated search leads.
    ///
    /// Raises:
    ///   Error: Validation, cancellation or transport failure.
    private func search(
        _ query: String, agent: String?, configuration: Configuration,
        messageInterval: DateInterval? = nil, timezoneIdentifier: String? = nil
    ) async throws -> [AgentsViewSearchHit] {
        try accessCheck()
        try Task.checkCancellation()
        lastSearchMode = nil
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty || messageInterval != nil else { return [] }
        guard value.count <= configuration.maximumQueryCharacters else { throw AgentsViewSearchError.queryTooLong }
        let semanticReady: Bool
        if value.isEmpty { semanticReady = false }
        else { semanticReady = await semanticAvailability() }
        try accessCheck()
        let mode: SearchMode = semanticReady ? .semantic : .keyword
        try Task.checkCancellation()
        do {
            let hits = try await searchOnce(value, agent: agent, configuration: configuration, mode: mode,
                                            messageInterval: messageInterval, timezoneIdentifier: timezoneIdentifier)
            try accessCheck()
            lastSearchMode = mode
            return hits
        } catch {
            try accessCheck()
            try Task.checkCancellation()
            guard mode == .semantic, Self.shouldUseKeyword(after: error) else { throw error }
            let hits = try await searchOnce(value, agent: agent, configuration: configuration, mode: .keyword,
                                            messageInterval: messageInterval, timezoneIdentifier: timezoneIdentifier)
            try accessCheck()
            lastSearchMode = .keyword
            return hits
        }
    }

    /// Performs one bounded request without weakening constraints when the chosen mode changes.
    ///
    /// Args:
    ///   query: Trimmed topic text that stays on the local service.
    ///   agent: Optional owning-provider filter.
    ///   configuration: Validated transport and response bounds.
    ///   mode: Local keyword search or explicitly available local semantic search.
    ///   messageInterval: Optional matching-message interval.
    ///   timezoneIdentifier: User time zone retained across fallback.
    ///
    /// Returns:
    ///   Validated, session-deduplicated leads.
    ///
    /// Raises:
    ///   Error: Transport, response validation or cancellation failed.
    private func searchOnce(
        _ query: String, agent: String?, configuration: Configuration, mode: SearchMode,
        messageInterval: DateInterval?, timezoneIdentifier: String?
    ) async throws -> [AgentsViewSearchHit] {
        try accessCheck()
        try Task.checkCancellation()
        if mode == .keyword, !query.isEmpty, Self.keywordPattern(query).isEmpty { return [] }
        let request = try Self.request(query: query, configuration: configuration, agent: agent,
                                       messageInterval: messageInterval, timezoneIdentifier: timezoneIdentifier, mode: mode)
        do {
            let (data, response) = try await requestExecutor(request, configuration)
            try accessCheck()
            try Task.checkCancellation()
            guard response.url == request.url else { throw AgentsViewSearchError.invalidResponse }
            switch response.statusCode {
            case 200: break
            case 401, 403: throw AgentsViewSearchError.unauthorized
            default: throw AgentsViewSearchError.rejected(status: response.statusCode)
            }
            return try Self.decodeResponse(data, configuration: configuration,
                                            agent: agent, messageInterval: messageInterval, excludeSubordinate: !query.isEmpty)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentSessionPrivacyError {
            throw error
        } catch let error as AgentsViewSearchError {
            throw error
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            switch error.code {
            case .timedOut: throw AgentsViewSearchError.timedOut
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                throw AgentsViewSearchError.unavailable
            default: throw AgentsViewSearchError.networkFailure(code: error.errorCode)
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw AgentsViewSearchError.invalidResponse
        }
    }

    /// Allows one lexical retry only for an unavailable or timed-out semantic backend.
    ///
    /// Args:
    ///   error: Failure from the semantic request.
    ///
    /// Returns:
    ///   False for cancellation, authorization, malformed data, unsafe endpoints and invalid filters.
    nonisolated static func shouldUseKeyword(after error: Error) -> Bool {
        switch error as? AgentsViewSearchError {
        case .unavailable, .timedOut: return true
        case .rejected(let status): return (500...599).contains(status)
        default: return false
        }
    }

    /// Reads a local response without proxy forwarding, redirects, cookies or unbounded buffering.
    ///
    /// Args:
    ///   request: Validated local request built by this service.
    ///   configuration: Deadlines and maximum response bytes.
    ///
    /// Returns:
    ///   HTTP metadata and, on success, the bounded response body.
    ///
    /// Raises:
    ///   Error: Transport, size validation or cancellation failed.
    nonisolated private static func execute(
        _ request: URLRequest, configuration: Configuration
    ) async throws -> (Data, HTTPURLResponse) {
        let transport = URLSessionConfiguration.ephemeral
        transport.connectionProxyDictionary = [:]
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.httpShouldSetCookies = false
        transport.requestCachePolicy = .reloadIgnoringLocalCacheData
        transport.timeoutIntervalForRequest = configuration.requestTimeoutSeconds
        transport.timeoutIntervalForResource = configuration.resourceTimeoutSeconds
        let session = URLSession(configuration: transport, delegate: AgentsViewNoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw AgentsViewSearchError.invalidResponse }
            guard response.statusCode == 200 else { return (Data(), response) }
            if response.expectedContentLength > Int64(configuration.maximumResponseBytes) {
                throw AgentsViewSearchError.responseTooLarge
            }
            var body: [UInt8] = []
            for try await byte in bytes {
                try Task.checkCancellation()
                guard body.count < configuration.maximumResponseBytes else { throw AgentsViewSearchError.responseTooLarge }
                body.append(byte)
            }
            try Task.checkCancellation()
            return (Data(body), response)
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Builds a local content-search request, including this fork's message-time extension.
    ///
    /// Args:
    ///   query: Validated user request.
    ///   configuration: Endpoint, deadline and result bounds.
    ///   agent: Optional owning-provider constraint for wake or handoff lookup.
    ///   messageInterval: Optional half-open bounds on the matching message, not the session lifetime.
    ///   timezoneIdentifier: User timezone retained independently of the UTC request bounds.
    ///   mode: Keyword by default; semantic mode requires a ready local model.
    ///
    /// Returns:
    ///   A local HTTP GET request; only semantic mode includes semantic-search consent.
    ///
    /// Raises:
    ///   AgentsViewSearchError: The endpoint is not a numeric loopback root URL.
    nonisolated static func request(
        query: String, configuration: Configuration, agent: String? = nil,
        messageInterval: DateInterval? = nil, timezoneIdentifier: String? = nil, mode: SearchMode = .keyword
    ) throws -> URLRequest {
        let endpoint = try configuration.validatedEndpoint()
        guard query.count <= configuration.maximumQueryCharacters else { throw AgentsViewSearchError.queryTooLong }
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw AgentsViewSearchError.invalidConfiguration
        }
        components.path = "/api/v1/search/content"
        let timeOnly = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && messageInterval != nil
        components.queryItems = [
            URLQueryItem(name: "pattern", value: timeOnly ? "." : (mode == .semantic ? query : keywordPattern(query))),
            URLQueryItem(name: "mode", value: timeOnly ? "regex" : (mode == .semantic ? "hybrid" : "fts")),
            URLQueryItem(name: "in", value: "messages"),
            URLQueryItem(name: "include_one_shot", value: "true"), URLQueryItem(name: "exclude_system", value: "true"),
            URLQueryItem(name: "limit", value: String(configuration.maximumResults)),
        ]
        if !timeOnly, mode == .semantic { components.queryItems?.append(URLQueryItem(name: "scope", value: "top")) }
        if let agent {
            guard archiveApplication(for: agent) != nil else { throw AgentsViewSearchError.invalidConfiguration }
            let filter = agent == "antigravity" ? "antigravity,antigravity-cli" : agent
            components.queryItems?.append(URLQueryItem(name: "agent", value: filter))
        }
        if let messageInterval {
            guard messageInterval.duration > 0, messageInterval.duration.isFinite,
                  messageInterval.start.timeIntervalSince1970.isFinite,
                  messageInterval.end.timeIntervalSince1970.isFinite else {
                throw AgentsViewSearchError.invalidConfiguration
            }
            let formatter = ISO8601DateFormatter()
            components.queryItems?.append(URLQueryItem(name: "message_from", value: formatter.string(from: messageInterval.start)))
            components.queryItems?.append(URLQueryItem(name: "message_to", value: formatter.string(from: messageInterval.end)))
        }
        if let timezoneIdentifier {
            guard TimeZone(identifier: timezoneIdentifier) != nil else { throw AgentsViewSearchError.invalidConfiguration }
            components.queryItems?.append(URLQueryItem(name: "timezone", value: timezoneIdentifier))
        }
        // Go's query decoder treats literal plus signs as spaces; preserve the user's text.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw AgentsViewSearchError.invalidConfiguration }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: configuration.requestTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !timeOnly, mode == .semantic {
            request.setValue("semantic", forHTTPHeaderField: "X-AgentsView-Search-Intent")
        }
        return request
    }

    /// Keeps keyword text in the backend's plain-input path, including its local CJK tokenizer.
    ///
    /// Args:
    ///   query: User-entered topic, possibly containing quoted text.
    ///
    /// Returns:
    ///   Plain text without double-quote syntax that could opt into raw FTS expressions.
    nonisolated static func keywordPattern(_ query: String) -> String {
        query.replacingOccurrences(of: "\"", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates evidence and deduplicates exact identities without merging equal titles or forks.
    ///
    /// Args:
    ///   data: Bounded backend JSON payload.
    ///   configuration: Result, snippet and identifier bounds.
    ///   agent: Optional owning-provider restriction, independently rechecked after transport.
    ///   messageInterval: Optional half-open interval requiring an explicit backend capability receipt.
    ///   excludeSubordinate: Retains top-level scope when keyword mode cannot send a scope parameter.
    ///
    /// Returns:
    ///   At most the configured number of distinct provider-qualified sessions.
    ///
    /// Raises:
    ///   AgentsViewSearchError: The response schema or required evidence is invalid.
    nonisolated static func decodeResponse(
        _ data: Data, configuration: Configuration, agent: String? = nil, messageInterval: DateInterval? = nil,
        excludeSubordinate: Bool = false
    ) throws -> [AgentsViewSearchHit] {
        _ = try configuration.validatedEndpoint()
        guard data.count <= configuration.maximumResponseBytes else { throw AgentsViewSearchError.responseTooLarge }
        let decoded: Response
        do { decoded = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw AgentsViewSearchError.invalidResponse }
        if messageInterval != nil, decoded.messageTimeFilterApplied != true {
            throw AgentsViewSearchError.messageTimeFilterUnavailable
        }
        var hits: [AgentsViewSearchHit] = []
        var indexes: [String: Int] = [:]
        for hit in decoded.matches {
            guard matchesSource(hit.agent, requested: agent) else { continue }
            guard !excludeSubordinate || !hit.subordinate else { continue }
            if let messageInterval {
                guard let timestamp = hit.timestamp, timestamp >= messageInterval.start,
                      timestamp < messageInterval.end else { continue }
            }
            guard !hit.sessionID.isEmpty, hit.sessionID.count <= configuration.maximumSessionIdentifierCharacters,
                  !hit.sessionID.contains("\0"), archiveApplication(for: hit.agent) != nil,
                  hit.ordinal.map({ $0 >= 0 }) ?? true,
                  hit.ordinalRange.map({ $0.count <= configuration.maximumOrdinalRangeEntries && $0.allSatisfy { $0 >= 0 } }) ?? true,
                  hit.score.map({ $0.isFinite }) ?? true else { continue }
            let snippet = String(hit.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(configuration.maximumSnippetCharacters))
            guard !snippet.isEmpty, !snippet.contains("\0") else { continue }
            let bounded = AgentsViewSearchHit(sessionID: hit.sessionID, agent: hit.agent, snippet: snippet,
                                             ordinal: hit.ordinal, ordinalRange: hit.ordinalRange,
                                             timestamp: hit.timestamp, score: hit.score, subordinate: hit.subordinate)
            let key = hit.agent + ":" + hit.sessionID
            if let index = indexes[key] {
                if (bounded.score ?? -.infinity) > (hits[index].score ?? -.infinity) { hits[index] = bounded }
            } else if hits.count < configuration.maximumResults {
                indexes[key] = hits.count
                hits.append(bounded)
            }
        }
        return hits
    }

    /// Groups backend sources for a user-facing provider filter without changing recorded source identity.
    nonisolated static func matchesSource(_ source: String, requested: String?) -> Bool {
        requested == nil || requested == source || (requested == "antigravity" && source == "antigravity-cli")
    }

    /// Labels evidence by provider without granting any desktop navigation authority.
    nonisolated static func archiveApplication(for source: String) -> AgentDesktopApplication? {
        switch source {
        case "codex": return .codex
        case "claude": return .claudeCode
        case "workbuddy": return .workBuddy
        case "antigravity", "antigravity-cli": return .antigravity
        default: return nil
        }
    }

    /// Only the adapters that verify membership in the native app can try an unmapped archive ID.
    nonisolated static func archiveSession(for hit: AgentsViewSearchHit) -> AgentSessionDescriptor? {
        let prefix = hit.agent + ":"
        guard !hit.subordinate, hit.sessionID.hasPrefix(prefix) else { return nil }
        let id = String(hit.sessionID.dropFirst(prefix.count))
        let application: AgentDesktopApplication
        let capability: AgentSessionOpenCapability
        switch hit.agent {
        case "workbuddy":
            guard WorkBuddyNativeSession.isValidID(id) else { return nil }
            application = .workBuddy
            capability = .workBuddyNativeNavigation
        case "antigravity", "antigravity-cli":
            guard UUID(uuidString: id) != nil else { return nil }
            application = .antigravity
            capability = .antigravityLocalNavigation
        default:
            return nil
        }
        return .init(sessionID: id, application: application, title: "", workspacePath: nil,
                     updatedAt: hit.timestamp?.timeIntervalSince1970 ?? 0, matchTexts: [], openCapability: capability)
    }

    /// Joins a search identity to one exact native conversation without guessing from paths.
    ///
    /// Args:
    ///   hit: Backend search lead, with no trusted Desktop destination URL.
    ///   sessions: Current native metadata catalog reloaded by the router.
    ///
    /// Returns:
    ///   The uniquely identified native conversation, or nil for missing, invalid or ambiguous mappings.
    nonisolated static func nativeSession(
        for hit: AgentsViewSearchHit, in sessions: [AgentSessionDescriptor]
    ) -> AgentSessionDescriptor? {
        switch hit.agent {
        case "codex":
            let prefix = "codex:"
            guard hit.sessionID.hasPrefix(prefix) else { return nil }
            let nativeID = String(hit.sessionID.dropFirst(prefix.count))
            guard AgentSessionMetadataValidation.isValidIdentifier(nativeID) else { return nil }
            let matches = sessions.filter { $0.application == .codex && !$0.isChatGPTConversation && $0.sessionID == nativeID }
            return matches.count == 1 ? matches.first : nil
        case "claude":
            guard let engineID = UUID(uuidString: hit.sessionID) else { return nil }
            let matches = sessions.filter {
                $0.application == .claudeCode && AgentSessionMetadataValidation.isValidClaudeNativeIdentifier($0.sessionID)
                    && $0.engineSessionID.flatMap { UUID(uuidString: $0) } == engineID
            }
            return matches.count == 1 ? matches.first : nil
        case "workbuddy":
            guard let archive = archiveSession(for: hit) else { return nil }
            let matches = sessions.filter { $0.application == .workBuddy && $0.sessionID == archive.sessionID }
            return matches.count == 1 ? matches.first : nil
        case "antigravity":
            guard let archive = archiveSession(for: hit), let nativeID = UUID(uuidString: archive.sessionID) else { return nil }
            let matches = sessions.filter { $0.application == .antigravity && UUID(uuidString: $0.sessionID) == nativeID }
            return matches.count == 1 ? matches.first : nil
        default:
            return nil
        }
    }
}

/// Refuses redirects so a local search query cannot be forwarded to an external host.
private final class AgentsViewNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    /// Keeps the original response instead of following any HTTP redirect.
    ///
    /// Args:
    ///   session: Ephemeral local search session.
    ///   task: Current search request.
    ///   response: Redirect response received from the local service.
    ///   request: Proposed redirected request, which is never executed.
    ///   completionHandler: Receives nil to reject the redirect.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
