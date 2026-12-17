import Foundation
import XCTest
@testable import Type4Me

final class AntigravityDesktopNavigatorTests: XCTestCase {
    private let sessionID = "00000000-0000-4000-8000-000000000001"
    private let renderer = AntigravityRenderer(httpPort: 52124, httpsPort: 52123)
    private let debugPort = 52120

    /// Retries explicit cold-start transport failures while preserving hard protocol, identity and consent failures.
    func testColdStartRetryAllowlistDoesNotRetryHardFailures() {
        for error in [URLError(.cannotConnectToHost), URLError(.networkConnectionLost), URLError(.timedOut)] {
            XCTAssertTrue(AntigravityDesktopNavigator.isTransientStartupError(error))
        }
        XCTAssertTrue(AntigravityDesktopNavigator.isTransientStartupError(AntigravityRuntimeError.warmingUp))
        let hardFailures: [Error] = [AntigravityRuntimeError.invalidResponse, AntigravityRuntimeError.untrustedRuntime,
                                     AgentSessionPrivacyError.accessRequired, CancellationError(), URLError(.cancelled)]
        for error in hardFailures {
            XCTAssertFalse(AntigravityDesktopNavigator.isTransientStartupError(error))
        }
    }

    /// Authorizes exact local top-level UUIDs only after native membership is reloaded for the explicit choice.
    func testMembershipRejectsCloudChildrenMissingAndAmbiguousNativeIDs() throws {
        let data = Data("""
            {"trajectorySummaries":{
              "\(sessionID)":{"summary":"visible"},
              "11111111-1111-4111-8111-111111111111":{"cloud":true},
              "22222222-2222-4222-8222-222222222222":{"trajectoryMetadata":{"parentConversationId":"\(sessionID)"}}
            }}
            """.utf8)
        let summaries = try AntigravityInboxProjection.decodeSummaries(data)
        XCTAssertTrue(AntigravityDesktopNavigator.confirmsMembership(sessionID: sessionID, summaries: summaries))
        for id in ["missing", "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"] {
            XCTAssertFalse(AntigravityDesktopNavigator.confirmsMembership(sessionID: id, summaries: summaries))
        }
    }

    /// Native CDP accepts JSON text frames and closes connections carrying binary commands.
    func testCommandsUseTextWebSocketFrames() throws {
        let message = try AntigravityDesktopNavigator.commandMessage(id: 7, method: "Page.getFrameTree")
        guard case .string(let text) = message else {
            XCTFail("CDP page commands must be WebSocket text frames; binary frames close the native connection.")
            return
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["id"] as? Int, 7)
        XCTAssertEqual(object["method"] as? String, "Page.getFrameTree")
        XCTAssertEqual((object["params"] as? [String: Any])?.count, 0)
    }

    /// Encoding cannot introduce JavaScript evaluation, an unknown command or an invalid receipt ID.
    func testCommandEncoderRejectsUnsupportedOperations() {
        XCTAssertThrowsError(try AntigravityDesktopNavigator.commandMessage(id: 0, method: "Page.getFrameTree"))
        XCTAssertThrowsError(try AntigravityDesktopNavigator.commandMessage(id: 1, method: "Runtime.evaluate"))
    }

    /// Uses the production message encoder for a real read-only page command when explicitly enabled.
    ///
    /// Raises:
    ///   Error: Local identity validation, connection or native CDP request fails.
    func testOptedInLiveReadOnlyCommandFrame() async throws {
        guard ProcessInfo.processInfo.environment["MYTYPE_ANTIGRAVITY_READ_PROBE"] == "1" else {
            throw XCTSkip("Enable the read-only Antigravity probe to query the current page without navigation.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var allowed = previous
        allowed[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        allowed[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(allowed, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let configuration = AgentNotificationConfiguration()
        let endpoint = try XCTUnwrap(AntigravityLocalRuntime.discover(configuration: configuration))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = home.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        try AntigravityLocalRuntime.validateDirectoryTree(home: home, directory: directory)
        let metadata = try AntigravityLocalRuntime.readOwnedFile(directory.appendingPathComponent("DevToolsActivePort"),
            maximumBytes: configuration.maximumRegistryFileBytes, privatePermissions: false)
        let port = try AntigravityDesktopNavigator.debuggerPort(metadata)
        XCTAssertTrue(AntigravityLocalRuntime.ownsLoopbackListener(pid: endpoint.appProcessID, port: port,
            maximumDescriptors: configuration.maximumAntigravityDescriptors))
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/json/list")!)
        let inventory = try await AntigravityLocalRuntime.execute(request, configuration: configuration,
            maximumBytes: configuration.maximumAntigravityResponseBytes)
        let targets = try JSONDecoder().decode([AntigravityDesktopNavigator.Target].self, from: inventory)
        let target = try AntigravityDesktopNavigator.selectTarget(targets, sessionID: sessionID,
            renderer: endpoint.renderer, debugPort: port)
        let url = try XCTUnwrap(AntigravityDesktopNavigator.socketURL(target: target, renderer: endpoint.renderer, debugPort: port))
        let session = AntigravityLocalRuntime.makeSession(configuration: configuration)
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = configuration.maximumAntigravityResponseBytes
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(configuration.ioTimeoutSeconds)) }
            catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel(); socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        socket.resume()
        try await socket.send(AntigravityDesktopNavigator.commandMessage(id: 1, method: "Page.getFrameTree"))
        let response = try await socket.receive()
        let data: Data
        switch response {
        case .string(let value): data = Data(value.utf8)
        case .data(let value): data = value
        @unknown default: throw AntigravityRuntimeError.invalidResponse
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["id"] as? Int, 1)
        XCTAssertNil(object["error"])
        let result = try XCTUnwrap(object["result"] as? [String: Any])
        XCTAssertNotNil(result["frameTree"])
        XCTAssertTrue(endpoint.isCurrent())
    }

    /// Exercises the queue's production navigation path on an explicitly selected local conversation.
    func testOptedInNormalLaunchOpensExistingConversation() async throws {
        guard let id = ProcessInfo.processInfo.environment["MYTYPE_ANTIGRAVITY_NAVIGATION_TEST_ID"],
              UUID(uuidString: id) != nil else {
            throw XCTSkip("Provide the ID of an authorized local Antigravity conversation for native navigation.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var allowed = previous
        allowed[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        allowed[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(allowed, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }

        let configuration = AgentNotificationConfiguration()
        let endpoint = try XCTUnwrap(AntigravityLocalRuntime.discover(configuration: configuration))
        let debugger = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity/DevToolsActivePort")
        try XCTSkipIf(FileManager.default.fileExists(atPath: debugger.path), "The native test requires a normal launch.")
        let received = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
        let summaries = try AntigravityInboxProjection.decodeSummaries(received)
        let target = try XCTUnwrap(summaries.first { UUID(uuidString: $0.key) == UUID(uuidString: id) }?.value)
        try XCTSkipUnless(!target.isWorking && target.waitingSteps?.isEmpty != false,
                          "Select an idle conversation without pending requests.")
        if let sideQuestion = try AntigravitySideQuestionRoute.resolve(sessionID: id, summaries: summaries,
                                                                      maximumRows: configuration.maximumSessions) {
            let storage = debugger.deletingLastPathComponent().appendingPathComponent("app_storage.json")
            let initial = try AntigravityLocalRuntime.readOwnedFile(storage,
                maximumBytes: configuration.maximumAntigravityResponseBytes, privatePermissions: false)
            XCTAssertFalse(try sideQuestion.confirmsActiveTab(initial), "Start with a different active side pane.")
            try await AgentDesktopLauncherService.shared.open(application: .antigravity, sessionID: id,
                                                              waitForReadReceipt: true)
            let opened = try AntigravityLocalRuntime.readOwnedFile(storage,
                maximumBytes: configuration.maximumAntigravityResponseBytes, privatePermissions: false)
            XCTAssertTrue(try sideQuestion.confirmsActiveTab(opened))
            XCTAssertTrue(endpoint.isCurrent())
            return
        }
        let viewed = try XCTUnwrap(AntigravityInboxProjection.date(target.annotations?.lastUserViewTime))
        let modified = try XCTUnwrap(AntigravityInboxProjection.date(target.lastModifiedTime))
        try XCTSkipUnless(viewed >= modified && target.annotations?.markedAsUnread != true,
                          "Select an already-read standard conversation.")
        try await AgentDesktopLauncherService.shared.open(application: .antigravity, sessionID: id,
                                                          waitForReadReceipt: true)
        XCTAssertTrue(endpoint.isCurrent())
    }

    /// Builds an exact native UUID route without carrying a previous conversation's project query.
    func testDestinationUsesExactNativeConversation() throws {
        let page = try XCTUnwrap(URL(string: "https://127.0.0.1:52123/settings?project=old#section"))
        let url = try renderer.destinationURL(sessionID: sessionID.uppercased(), on: page)
        XCTAssertEqual(url.absoluteString, "https://127.0.0.1:52123/c/" + sessionID)
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.query)
        XCTAssertThrowsError(try renderer.destinationURL(sessionID: "../other", on: page))
        let invalid = AntigravityRenderer(httpPort: 52124, httpsPort: 65536)
        XCTAssertThrowsError(try invalid.destinationURL(sessionID: sessionID, on: page))
    }

    /// Requires Electron's browser identifier as well as a valid exact port spelling.
    func testDebuggerPortRejectsMalformedMetadata() throws {
        XCTAssertEqual(try AntigravityDesktopNavigator.debuggerPort(Data("52120\n/devtools/browser/fixture-id\n".utf8)), debugPort)
        for value in ["52120", "0\n/devtools/browser/id", "052120\n/devtools/browser/id",
                      "52120\n/devtools/browser/../page/id", "52120\n/devtools/page/id", "52120\n/devtools/browser/id\nextra"] {
            XCTAssertThrowsError(try AntigravityDesktopNavigator.debuggerPort(Data(value.utf8)))
        }
    }

    /// Prefers a verified native renderer already showing the selected conversation.
    func testSelectsMatchingNativeRenderer() throws {
        let other = target(id: "A", url: "https://127.0.0.1:52123/settings")
        let exact = target(id: "B", url: "https://127.0.0.1:52123/c/" + sessionID + "?project=old-project")
        let result = try AntigravityDesktopNavigator.selectTarget([other, exact], sessionID: sessionID,
                                                                  renderer: renderer, debugPort: debugPort)
        XCTAssertEqual(result.id, "B")
    }

    /// Newer Hub builds display /c/<UUID>?project=… on the daemon's HTTP listener.
    func testHTTPHubRecognizesTheOpenConversationWithoutChangingOrigins() throws {
        let address = "http://127.0.0.1:52124/c/" + sessionID + "?project=old-project"
        let page = try XCTUnwrap(URL(string: address))
        XCTAssertTrue(renderer.matchesConversationURL(page, sessionID: sessionID))
        XCTAssertTrue(AntigravityDesktopNavigator.confirmsConversation(receipt(address), sessionID: sessionID,
                                                                        renderer: renderer))
        let result = try AntigravityDesktopNavigator.selectTarget([
            target(id: "A", url: "https://127.0.0.1:52123/settings"),
            target(id: "B", url: address),
        ], sessionID: sessionID, renderer: renderer, debugPort: debugPort)
        XCTAssertEqual(result.id, "B")
        let other = "00000000-0000-4000-8000-000000000002"
        XCTAssertFalse(renderer.matchesConversationURL(page, sessionID: other))
        XCTAssertEqual(try renderer.destinationURL(sessionID: other, on: page).absoluteString,
                       "http://127.0.0.1:52124/c/" + other)
    }

    func testHTTPHubRejectsMixedListenersAndUnverifiedOrigins() throws {
        for origin in [
            "http://127.0.0.1:52123", "https://127.0.0.1:52124", "http://127.0.0.1:52125",
            "http://localhost:52124", "http://example.com:52124", "http://user@127.0.0.1:52124",
            "ws://127.0.0.1:52124", "http://127.0.0.1",
        ] {
            let page = try XCTUnwrap(URL(string: origin + "/c/" + sessionID))
            XCTAssertFalse(renderer.matchesConversationURL(page, sessionID: sessionID))
            XCTAssertThrowsError(try renderer.destinationURL(sessionID: sessionID, on: page))
        }
    }

    /// Does not choose splash pages, remote sites, other native ports or embedded browser targets.
    func testRejectsNonNativePagesAndMismatchedDebuggerIdentity() {
        let rejected = [
            target(id: "A", url: "data:text/html,splash"),
            target(id: "B", url: "https://example.com/c/" + sessionID),
            target(id: "C", url: "https://127.0.0.1:52124/c/" + sessionID),
            target(id: "D", url: "https://127.0.0.1:52123/", type: "iframe"),
            target(id: "E", url: "https://127.0.0.1:52123/", socket: "ws://127.0.0.1:52120/devtools/page/OTHER"),
            target(id: "F", url: "https://127.0.0.1:52123/", socket: "ws://example.com:52120/devtools/page/F"),
            target(id: "G", url: "https://127.0.0.1:52123/", socket: "ws://127.0.0.1:52120/devtools/page/G?redirect=other")
        ]
        for candidate in rejected {
            XCTAssertNil(AntigravityDesktopNavigator.socketURL(target: candidate, renderer: renderer, debugPort: debugPort))
        }
        XCTAssertThrowsError(try AntigravityDesktopNavigator.selectTarget(rejected, sessionID: sessionID,
                                                                         renderer: renderer, debugPort: debugPort))
    }

    /// Matches only a conversation route on the verified local Antigravity renderer.
    func testNativeConversationURLUsesExactConversationAndOrigin() throws {
        let exact = "https://127.0.0.1:52123/c/" + sessionID
        XCTAssertTrue(renderer.matchesConversationURL(
            try XCTUnwrap(URL(string: exact + "?project=example")), sessionID: sessionID
        ))
        for invalid in [
            "https://127.0.0.1:52123/c/00000000-0000-4000-8000-000000000002",
            "https://127.0.0.1:52124/c/" + sessionID,
            "https://example.com:52123/c/" + sessionID,
            "http://127.0.0.1:52123/c/" + sessionID,
            "https://user@127.0.0.1:52123/c/" + sessionID,
            exact + "/more",
            "https://127.0.0.1:52123/?conversation=" + sessionID,
        ] {
            XCTAssertFalse(renderer.matchesConversationURL(
                try XCTUnwrap(URL(string: invalid)), sessionID: sessionID
            ))
        }
    }

    /// Allows a title-based search only for an unambiguous local conversation.
    func testSearchTitleRejectsDuplicateAndMissingTitles() throws {
        let differentID = "00000000-0000-4000-8000-000000000002"
        let first = try AntigravityInboxProjection.decodeSummaries(Data("""
            {"trajectorySummaries":{"\(sessionID)":{"summary":"Original","annotations":{"title":" Display title "}}}}
            """.utf8))
        let second = try AntigravityInboxProjection.decodeSummaries(Data("""
            {"trajectorySummaries":{"\(differentID)":{"summary":"display title"}}}
            """.utf8))
        XCTAssertEqual(AntigravityDesktopNavigator.uniqueSearchTitle(sessionID: sessionID, summaries: first,
                                                                     maximumCharacters: 100), "Display title")
        XCTAssertNil(AntigravityDesktopNavigator.uniqueSearchTitle(sessionID: sessionID,
            summaries: first.merging(second) { current, _ in current }, maximumCharacters: 100))
        XCTAssertNil(AntigravityDesktopNavigator.uniqueSearchTitle(sessionID: differentID, summaries: first,
                                                                   maximumCharacters: 100))
    }

    /// Requires the root frame's exact conversation and origin rather than an incidental child-frame match.
    func testReceiptConfirmsOnlyExactRootFrame() {
        let url = "https://127.0.0.1:52123/c/" + sessionID
        XCTAssertTrue(AntigravityDesktopNavigator.confirmsConversation(receipt(url), sessionID: sessionID, renderer: renderer))
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(receipt("https://example.com/c/" + sessionID),
                                                                        sessionID: sessionID, renderer: renderer))
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(receipt("https://127.0.0.1:52123/settings"),
                                                                        sessionID: sessionID, renderer: renderer))
        let childOnly: [String: Any] = ["frameTree": ["frame": ["url": "https://127.0.0.1:52123/"],
                                                     "childFrames": [["frame": ["url": url]]]]]
        XCTAssertFalse(AntigravityDesktopNavigator.confirmsConversation(childOnly, sessionID: sessionID, renderer: renderer))
    }

    /// Constructs one pure debugger target fixture without connecting to an application.
    ///
    /// Args:
    ///   id: Opaque native target ID.
    ///   url: Page origin and route under test.
    ///   type: Native target category.
    ///   socket: Optional deliberately mismatched WebSocket endpoint.
    /// Returns:
    ///   An immutable decoder-compatible target record.
    private func target(id: String, url: String, type: String = "page", socket: String? = nil) -> AntigravityDesktopNavigator.Target {
        .init(id: id, type: type, url: url,
              webSocketDebuggerUrl: socket ?? "ws://127.0.0.1:52120/devtools/page/\(id)")
    }

    /// Constructs a minimal native root-frame response for receipt validation.
    ///
    /// Args:
    ///   url: Root frame location returned by CDP.
    /// Returns:
    ///   The command result without a CDP transport envelope.
    private func receipt(_ url: String) -> [String: Any] {
        ["frameTree": ["frame": ["url": url]]]
    }
}
