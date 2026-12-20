import Darwin
import Foundation
import XCTest
@testable import Type4Me

final class AntigravityLocalRuntimeTests: XCTestCase {
    private var directory: URL!

    /// Creates a private directory owned solely by this test case.
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    /// Removes only this test case's private fixture directory.
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    /// Requests all native summaries while keeping the token on the fixed read-only loopback RPC.
    func testSummaryRequestReadsAllSummariesOnLoopback() throws {
        let request = try AntigravityLocalRuntime.summaryRequest(httpPort: 52124, csrfToken: "fixture-token", timeout: 3)
        XCTAssertEqual(request.url?.absoluteString,
                       "http://127.0.0.1:52124/exa.language_server_pb.LanguageServerService/GetAllCascadeTrajectories")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-codeium-csrf-token"), "fixture-token")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Bool])
        XCTAssertEqual(object, ["excludeSubtrajectories": false])
    }

    /// Refuses unsafe ports, empty tokens and header injection before creating a network task.
    func testSummaryRequestRejectsInvalidMetadata() {
        for port in [0, -1, 65536] {
            XCTAssertThrowsError(try AntigravityLocalRuntime.summaryRequest(httpPort: port, csrfToken: "token", timeout: 3))
        }
        for token in ["", "token\r\nHeader: value", "token value", String(repeating: "a", count: 4097)] {
            XCTAssertThrowsError(try AntigravityLocalRuntime.summaryRequest(httpPort: 52124, csrfToken: token, timeout: 3))
        }
        for timeout in [0.0, -1, .infinity, .nan] {
            XCTAssertThrowsError(try AntigravityLocalRuntime.summaryRequest(httpPort: 52124, csrfToken: "token", timeout: timeout))
        }
    }

    /// Sends the exact native step offset to loopback with conversation rehydration disabled.
    func testTimerStepRequestIsReadOnlyAndConversationBound() throws {
        let sessionID = "00000000-0000-4000-8000-000000000001"
        let request = try AntigravityLocalRuntime.timerStepRequest(httpPort: 52124, csrfToken: "fixture-token",
                                                                  timeout: 3, sessionID: sessionID, stepIndex: 5)
        XCTAssertEqual(request.url?.absoluteString,
                       "http://127.0.0.1:52124/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-codeium-csrf-token"), "fixture-token")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["cascadeId"] as? String, sessionID)
        XCTAssertEqual(object["stepOffset"] as? Int, 5)
        XCTAssertEqual(object["disableRehydration"] as? Bool, true)
        XCTAssertEqual(object["trajectoryVerbosity"] as? String, "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI")
        XCTAssertThrowsError(try AntigravityLocalRuntime.timerStepRequest(httpPort: 52124, csrfToken: "fixture-token",
                                                                         timeout: 3, sessionID: "invalid", stepIndex: 5))
    }

    /// Requires native record identity to match the actual daemon filename and both port fields.
    func testRegistrationRejectsAliasesAndDuplicatePorts() throws {
        let valid = AntigravityLocalRuntime.Registration(pid: 42, httpPort: 52124, httpsPort: 52123, csrfToken: "token")
        XCTAssertTrue(valid.isValid(filename: "hub_52124.json"))
        XCTAssertEqual(valid.httpsListener, 52123)
        XCTAssertFalse(valid.isValid(filename: "hub_052124.json"))
        XCTAssertFalse(valid.isValid(filename: "hub_52123.json"))
        let duplicate = AntigravityLocalRuntime.Registration(pid: 42, httpPort: 52124, httpsPort: 52124, csrfToken: "token")
        XCTAssertFalse(duplicate.isValid(filename: "hub_52124.json"))
    }

    /// An HTTP-only desktop Hub has no HTTPS origin to trust for navigation or viewing receipts.
    func testHTTPOnlyHubRegistrationAndOrigins() throws {
        let data = Data("""
            {"pid":42,"httpPort":52124,"httpsPort":0,"csrfToken":"token","subclientType":"hub"}
            """.utf8)
        let hub = try JSONDecoder().decode(AntigravityLocalRuntime.Registration.self, from: data)
        XCTAssertTrue(hub.isValid(filename: "hub_52124.json"))
        XCTAssertFalse(hub.isValid(filename: "hub_52125.json"))
        XCTAssertNil(hub.httpsListener)
        let renderer = AntigravityRenderer(httpPort: hub.httpPort, httpsPort: hub.httpsListener)
        XCTAssertTrue(renderer.contains(try XCTUnwrap(URL(string: "http://127.0.0.1:52124/"))))
        for origin in ["https://127.0.0.1:0", "https://127.0.0.1:52124", "https://127.0.0.1:52123",
                       "http://127.0.0.1:52125"] {
            XCTAssertFalse(renderer.contains(try XCTUnwrap(URL(string: origin))))
        }
    }

    func testOnlyExplicitHTTPOnlyHubMayOmitHTTPSListener() {
        for client in [nil, "cli", ""] as [String?] {
            let record = AntigravityLocalRuntime.Registration(pid: 42, httpPort: 52124, httpsPort: 0,
                                                               csrfToken: "token", subclientType: client)
            XCTAssertFalse(record.isValid(filename: "hub_52124.json"))
        }
        for (http, https) in [(0, 0), (0, 52123), (52124, -1), (52124, 65536), (52124, 52124)] {
            let record = AntigravityLocalRuntime.Registration(pid: 42, httpPort: http, httpsPort: https,
                                                               csrfToken: "token", subclientType: "hub")
            XCTAssertFalse(record.isValid(filename: "hub_\(http).json"))
        }
    }

    /// Reads the small same-user private record while enforcing the complete byte ceiling.
    func testOwnedReadAcceptsPrivateFileAndRejectsOversizedFile() throws {
        let file = try write("native-record", permissions: 0o600)
        XCTAssertEqual(try AntigravityLocalRuntime.readOwnedFile(file, maximumBytes: 32, privatePermissions: true), Data("native-record".utf8))
        XCTAssertThrowsError(try AntigravityLocalRuntime.readOwnedFile(file, maximumBytes: 4, privatePermissions: true))
    }

    /// Rejects secret metadata readable by another user and files writable by another user.
    func testOwnedReadRejectsBroadPermissions() throws {
        let file = try write("native-record", permissions: 0o644)
        XCTAssertThrowsError(try AntigravityLocalRuntime.readOwnedFile(file, maximumBytes: 32, privatePermissions: true))
        XCTAssertNoThrow(try AntigravityLocalRuntime.readOwnedFile(file, maximumBytes: 32, privatePermissions: false))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        XCTAssertThrowsError(try AntigravityLocalRuntime.readOwnedFile(file, maximumBytes: 32, privatePermissions: false))
    }

    /// Refuses symlinks rather than following a substituted native record.
    func testOwnedReadRejectsSymbolicLink() throws {
        let file = try write("native-record", permissions: 0o600)
        let link = directory.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try AntigravityLocalRuntime.readOwnedFile(link, maximumBytes: 32, privatePermissions: true))
    }

    /// Rejects a named pipe without blocking while attempting to inspect its metadata.
    func testOwnedReadRejectsNamedPipe() throws {
        let fifo = directory.appendingPathComponent("record.pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try AntigravityLocalRuntime.readOwnedFile(fifo, maximumBytes: 32, privatePermissions: true))
    }

    /// Validates every metadata directory component and rejects a linked directory or root escape.
    func testDirectoryTreeRejectsSymbolicLinkAndEscape() throws {
        let owned = directory.appendingPathComponent("owned", isDirectory: true)
        try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        XCTAssertNoThrow(try AntigravityLocalRuntime.validateDirectoryTree(home: directory, directory: owned))
        let link = directory.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: owned)
        XCTAssertThrowsError(try AntigravityLocalRuntime.validateDirectoryTree(home: directory, directory: link))
        XCTAssertThrowsError(try AntigravityLocalRuntime.validateDirectoryTree(home: owned, directory: directory))
    }

    /// Refuses non-local HTTP destinations before a transport could observe any network data.
    func testTransportRejectsRemoteAndCredentialedURLs() async {
        for value in ["https://127.0.0.1:52124/", "http://localhost:52124/", "http://example.com:52124/",
                      "http://token@127.0.0.1:52124/"] {
            do {
                _ = try await AntigravityLocalRuntime.execute(URLRequest(url: URL(string: value)!),
                                                              configuration: .init(), maximumBytes: 32)
                XCTFail("Unsafe transport URL was accepted")
            } catch {
                XCTAssertEqual(error as? AntigravityRuntimeError, .untrustedRuntime)
            }
        }
    }

    /// Rejects local mutation RPCs and method/path substitutions before any connection is opened.
    func testTransportRejectsUnlistedLocalMethods() async {
        let requests = [
            ("POST", "/exa.language_server_pb.LanguageServerService/HandleCascadeUserInteraction"),
            ("GET", "/exa.language_server_pb.LanguageServerService/GetAllCascadeTrajectories"),
            ("GET", "/exa.language_server_pb.LanguageServerService/ListBackgroundTasks"),
            ("GET", "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps"),
            ("POST", "/exa.language_server_pb.LanguageServerService/StopBackgroundTask"),
            ("POST", "/json/list"),
            ("GET", "/json/list?redirect=elsewhere")
        ]
        for (method, path) in requests {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:52124" + path)!)
            request.httpMethod = method
            do {
                _ = try await AntigravityLocalRuntime.execute(request, configuration: .init(), maximumBytes: 32)
                XCTFail("Unlisted local operation was accepted")
            } catch {
                XCTAssertEqual(error as? AntigravityRuntimeError, .untrustedRuntime)
            }
        }
    }

    /// Probes native discovery, summaries and timer reads when explicitly enabled by the developer.
    ///
    /// Raises:
    ///   Error: The opted-in local probe cannot verify the running app or its summary protocol.
    func testOptedInLiveReadProbe() async throws {
        guard ProcessInfo.processInfo.environment["MYTYPE_ANTIGRAVITY_READ_PROBE"] == "1" else {
            throw XCTSkip("Set MYTYPE_ANTIGRAVITY_READ_PROBE=1 to read the running local app without navigation.")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var permitted = previous
        permitted[AgentSessionPrivacy.consentVersionKey] = AgentSessionPrivacy.currentConsentVersion
        permitted[AgentHistorySearchPreference.storageKey] = true
        defaults.setVolatileDomain(permitted, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }

        let configuration = AgentNotificationConfiguration()
        let endpoint = try XCTUnwrap(AntigravityLocalRuntime.discover(configuration: configuration))
        XCTAssertTrue(endpoint.isCurrent())
        let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: configuration)
        let summaries = try AntigravityInboxProjection.decodeSummaries(data)
        XCTAssertTrue(summaries.keys.allSatisfy { UUID(uuidString: $0) != nil })
        let background = try await AntigravityLocalRuntime.backgroundTasks(endpoint: endpoint, configuration: configuration)
        let schedules = try AntigravityBackgroundTasks(data: background, summaries: summaries).schedules
        if let timer = schedules.first(where: {
            Int($0.stepIndex) < (summaries[$0.sessionID]?.stepCount ?? 0)
        }) {
            let step = try await AntigravityLocalRuntime.timerStep(endpoint: endpoint, configuration: configuration,
                                                                  sessionID: timer.sessionID, stepIndex: timer.stepIndex)
            XCTAssertNotNil(try timer.isSingleTimer(in: step))
        }
        XCTAssertTrue(endpoint.isCurrent())
    }

    /// Creates one fixture file with explicit ownership-preserving POSIX permissions.
    ///
    /// Args:
    ///   text: Non-secret fixture content.
    ///   permissions: Expected POSIX file mode.
    /// Returns:
    ///   The fixture URL beneath this test's private directory.
    /// Raises:
    ///   Error: Fixture content or permissions cannot be written.
    private func write(_ text: String, permissions: Int) throws -> URL {
        let file = directory.appendingPathComponent("record.json")
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        return file
    }
}
