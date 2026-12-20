import AppKit
import Darwin
import Foundation
import Security

/// Failure categories deliberately omit native tokens, conversation text and URLs.
enum AntigravityRuntimeError: Error, LocalizedError, Equatable {
    case unavailable, untrustedRuntime, invalidRegistry, invalidResponse, responseTooLarge, navigationUnavailable, warmingUp
    case conversationUnconfirmedAfterActivation

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return L("Antigravity 未运行。", "Antigravity is not running.")
        case .untrustedRuntime:
            return L("无法验证 Antigravity 本地连接，请重新打开该应用后重试。", "Could not verify the local Antigravity connection. Reopen the app and try again.")
        case .invalidRegistry:
            return L("Antigravity 本地连接记录不可用。", "The local Antigravity connection record is unavailable.")
        case .invalidResponse, .responseTooLarge, .warmingUp:
            return L("无法读取 Antigravity 的当前状态。", "Could not read the current Antigravity state.")
        case .navigationUnavailable:
            return L("暂时无法定位 Antigravity 会话，请打开该应用后重试。", "Could not locate the Antigravity conversation. Open the app and try again.")
        case .conversationUnconfirmedAfterActivation:
            return AgentConversationOpenResult.applicationOnlyMessage(.antigravity, language: AppLanguage.current)
        }
    }
}

/// Reads the desktop app's native loopback API without starting an agent or adding hooks.
enum AntigravityLocalRuntime {
    private enum ObservationRPC: String, CaseIterable {
        case summaries = "GetAllCascadeTrajectories"
        case backgroundTasks = "ListBackgroundTasks"
        case trajectorySteps = "GetCascadeTrajectorySteps"

        var path: String { "/exa.language_server_pb.LanguageServerService/" + rawValue }
    }

    struct Endpoint: Sendable {
        let applicationURL: URL
        let httpPort: Int
        let httpsPort: Int?
        let process: AgentIndexProcessIdentity
        let appProcess: AgentIndexProcessIdentity
        let maximumDescriptors: Int
        fileprivate let csrfToken: String

        var identity: String { "\(process.pid):\(process.startMilliseconds)" }
        var appProcessID: Int32 { appProcess.pid }
        var renderer: AntigravityRenderer { AntigravityRenderer(httpPort: httpPort, httpsPort: httpsPort) }

        /// Rechecks native process generations, the parent relationship and every advertised listener.
        ///
        /// Returns:
        ///   True only while both originally verified processes still own this connection.
        func isCurrent() -> Bool {
            guard AgentIndexProcessIdentity.read(pid: process.pid) == process,
                  AgentIndexProcessIdentity.read(pid: appProcess.pid) == appProcess,
                  AntigravityLocalRuntime.parentProcessID(process.pid) == appProcess.pid,
                  AntigravityLocalRuntime.ownsLoopbackListener(
                    pid: process.pid, port: httpPort, maximumDescriptors: maximumDescriptors) else { return false }
            guard let httpsPort else { return true }
            return AntigravityLocalRuntime.ownsLoopbackListener(
                pid: process.pid, port: httpsPort, maximumDescriptors: maximumDescriptors)
        }
    }

    struct Registration: Decodable {
        let pid: Int32
        let httpPort: Int
        let httpsPort: Int
        let csrfToken: String
        var subclientType: String?

        // HTTP-only Hub builds explicitly register zero for the disabled HTTPS listener.
        var httpsListener: Int? { httpsPort == 0 && subclientType == "hub" ? nil : httpsPort }

        /// Checks the native record's exact filename, ports and header-safe token.
        ///
        /// Args:
        ///   filename: Actual entry in the private desktop daemon directory.
        /// Returns:
        ///   False for ambiguous filenames, malformed ports or unsafe token bytes.
        func isValid(filename: String) -> Bool {
            guard pid > 0, (1...65_535).contains(httpPort), filename == "hub_\(httpPort).json",
                  AntigravityLocalRuntime.isValidToken(csrfToken) else { return false }
            guard let httpsListener else { return true }
            return (1...65_535).contains(httpsListener) && httpPort != httpsListener
        }
    }

    /// Finds the one signed desktop runtime recorded beneath this user's data directory.
    ///
    /// Args:
    ///   configuration: Registry, process and transport bounds.
    ///   home: User home, replaceable by an isolated fixture.
    ///   applicationURL: Exact installed application chosen for a foreground open request.
    /// Returns:
    ///   A verified endpoint, or nil when no desktop daemon is present.
    /// Raises:
    ///   Error: Access is disabled, metadata is unsafe, or several live endpoints are ambiguous.
    static func discover(configuration: AgentNotificationConfiguration,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         applicationURL: URL? = nil) throws -> Endpoint? {
        try requireAccess()
        let directory = home.appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        try validateDirectoryTree(home: home, directory: directory)
        let installed = applicationURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity")
        guard let installed,
              AgentDesktopLauncherService.isValidApplication(at: installed, bundleIdentifier: "com.google.antigravity") else {
            return nil
        }
        let application = installed.resolvingSymlinksInPath().standardizedFileURL
        let runtimePath = application.appendingPathComponent("Contents/Resources/bin/language_server").path
        let appPath = application.appendingPathComponent("Contents/MacOS/Antigravity").path
        var endpoints: [Endpoint] = []
        for filename in try entries(in: directory, maximumEntries: configuration.maximumRegistryEntries) {
            try requireAccess()
            guard filename.hasPrefix("hub_"), filename.hasSuffix(".json") else { continue }
            let recordURL = directory.appendingPathComponent(filename)
            // Stale or partially replaced registrations cannot authorize any request.
            guard let bytes = try? readOwnedFile(recordURL, maximumBytes: configuration.maximumRegistryFileBytes,
                                                 privatePermissions: true),
                  let record = try? JSONDecoder().decode(Registration.self, from: bytes),
                  record.isValid(filename: filename),
                  let process = AgentIndexProcessIdentity.read(pid: record.pid), process.executable == runtimePath,
                  let parent = parentProcessID(record.pid),
                  let appProcess = AgentIndexProcessIdentity.read(pid: parent), appProcess.executable == appPath,
                  trustedProcess(pid: record.pid, identifier: "language_server", signingTeam: configuration.antigravitySigningTeamIdentifier),
                  trustedProcess(pid: parent, identifier: "com.google.antigravity", signingTeam: configuration.antigravitySigningTeamIdentifier) else {
                continue
            }
            let endpoint = Endpoint(applicationURL: application, httpPort: record.httpPort, httpsPort: record.httpsListener,
                                    process: process, appProcess: appProcess,
                                    maximumDescriptors: configuration.maximumAntigravityDescriptors, csrfToken: record.csrfToken)
            guard endpoint.isCurrent() else { continue }
            endpoints.append(endpoint)
        }
        guard endpoints.count <= 1 else { throw AntigravityRuntimeError.untrustedRuntime }
        try requireAccess()
        return endpoints.first
    }

    /// Fetches native conversation summaries through the verified local runtime.
    ///
    /// Args:
    ///   endpoint: Previously verified Google desktop daemon.
    ///   configuration: Timeout and body-size bounds.
    /// Returns:
    ///   Bounded JSON; its contents are never logged or persisted here.
    /// Raises:
    ///   Error: Consent, process identity, transport or response validation failed.
    static func summaries(endpoint: Endpoint, configuration: AgentNotificationConfiguration) async throws -> Data {
        let request = try summaryRequest(httpPort: endpoint.httpPort, csrfToken: endpoint.csrfToken,
                                         timeout: configuration.ioTimeoutSeconds)
        return try await readObservation(request, endpoint: endpoint, configuration: configuration)
    }

    /// Lists the live native background tasks, with their owning conversation IDs.
    ///
    /// Args:
    ///   endpoint: Previously verified Google desktop daemon.
    ///   configuration: Timeout and body-size bounds.
    /// Returns:
    ///   Bounded native background-task JSON.
    static func backgroundTasks(endpoint: Endpoint, configuration: AgentNotificationConfiguration) async throws -> Data {
        let request = try observationRequest(.backgroundTasks, body: [:], httpPort: endpoint.httpPort,
                                             csrfToken: endpoint.csrfToken, timeout: configuration.ioTimeoutSeconds)
        return try await readObservation(request, endpoint: endpoint, configuration: configuration)
    }

    /// Reads the native step at a live task's offset without rehydrating the conversation.
    ///
    /// Args:
    ///   endpoint: Previously verified Google desktop daemon.
    ///   configuration: Timeout and body-size bounds.
    ///   sessionID: Exact native conversation UUID from the live task list.
    ///   stepIndex: Native task step index.
    /// Returns:
    ///   Bounded native JSON with the requested step at the start of the response.
    static func timerStep(endpoint: Endpoint, configuration: AgentNotificationConfiguration,
                          sessionID: String, stepIndex: UInt32) async throws -> Data {
        let request = try timerStepRequest(httpPort: endpoint.httpPort, csrfToken: endpoint.csrfToken,
                                           timeout: configuration.ioTimeoutSeconds, sessionID: sessionID, stepIndex: stepIndex)
        return try await readObservation(request, endpoint: endpoint, configuration: configuration)
    }

    /// Applies the same consent and listener-identity checks to every observation.
    ///
    /// Args:
    ///   request: An allowlisted read request built from the verified endpoint.
    ///   endpoint: Previously verified Google desktop daemon.
    ///   configuration: Timeout and body-size bounds.
    /// Returns:
    ///   Bounded response bytes from the same runtime generation.
    private static func readObservation(_ request: URLRequest, endpoint: Endpoint,
                                        configuration: AgentNotificationConfiguration) async throws -> Data {
        try requireAccess()
        guard endpoint.isCurrent() else { throw AntigravityRuntimeError.untrustedRuntime }
        let data = try await execute(request, configuration: configuration,
                                     maximumBytes: configuration.maximumAntigravityResponseBytes)
        try requireAccess()
        guard endpoint.isCurrent() else { throw AntigravityRuntimeError.untrustedRuntime }
        return data
    }

    /// Validates the installed Google application before an explicit user choice can start it.
    ///
    /// Args:
    ///   applicationURL: Exact bundle chosen by the desktop launcher.
    ///   configuration: Pinned Google publisher identity.
    /// Raises:
    ///   Error: Permission, bundle identity or strict installed signature validation failed.
    static func validateApplication(_ applicationURL: URL, configuration: AgentNotificationConfiguration) throws {
        try requireAccess()
        guard configuration.antigravitySigningTeamIdentifier == "EQHXZ8M8AV",
              AgentDesktopLauncherService.isValidApplication(at: applicationURL, bundleIdentifier: "com.google.antigravity") else {
            throw AntigravityRuntimeError.untrustedRuntime
        }
        var installed: SecStaticCode?
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"com.google.antigravity\" and certificate leaf[subject.OU] = \"EQHXZ8M8AV\""
        guard SecStaticCodeCreateWithPath(applicationURL as CFURL, [], &installed) == errSecSuccess, let installed,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(installed, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            throw AntigravityRuntimeError.untrustedRuntime
        }
        try requireAccess()
    }

    /// Builds a fixed loopback read request for the complete native summary list.
    ///
    /// Args:
    ///   httpPort: Verified loopback listener port.
    ///   csrfToken: Native token retained only in memory.
    ///   timeout: Request deadline in seconds.
    /// Returns:
    ///   A JSON request for all conversation summaries so callers can filter native parent relationships locally.
    /// Raises:
    ///   AntigravityRuntimeError: Port, timeout or header value is malformed.
    static func summaryRequest(httpPort: Int, csrfToken: String, timeout: TimeInterval) throws -> URLRequest {
        // The native filter can omit top-level conversations started directly by the user.
        try observationRequest(.summaries, body: ["excludeSubtrajectories": false],
                               httpPort: httpPort, csrfToken: csrfToken, timeout: timeout)
    }

    /// Requests the live task's exact step suffix using the native UI response format.
    ///
    /// Args:
    ///   httpPort: Verified loopback listener port.
    ///   csrfToken: Native token retained only in memory.
    ///   timeout: Request deadline in seconds.
    ///   sessionID: Exact native conversation UUID.
    ///   stepIndex: Native step index from the task snapshot.
    /// Returns:
    ///   A fixed local read request with rehydration disabled.
    static func timerStepRequest(httpPort: Int, csrfToken: String, timeout: TimeInterval,
                                 sessionID: String, stepIndex: UInt32) throws -> URLRequest {
        guard UUID(uuidString: sessionID) != nil else { throw AntigravityRuntimeError.invalidRegistry }
        return try observationRequest(.trajectorySteps, body: [
            "cascadeId": sessionID, "stepOffset": stepIndex, "disableRehydration": true,
            "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI",
        ], httpPort: httpPort, csrfToken: csrfToken, timeout: timeout)
    }

    /// Builds a POST request with a fixed observation path and a header-safe native token.
    ///
    /// Args:
    ///   rpc: One of the native read-only operations.
    ///   body: Operation-specific JSON object.
    ///   httpPort: Verified loopback listener port.
    ///   csrfToken: Native token retained only in memory.
    ///   timeout: Request deadline in seconds.
    /// Returns:
    ///   An authenticated loopback observation request.
    private static func observationRequest(_ rpc: ObservationRPC, body: [String: Any], httpPort: Int,
                                            csrfToken: String, timeout: TimeInterval) throws -> URLRequest {
        guard (1...65_535).contains(httpPort), isValidToken(csrfToken), timeout.isFinite, timeout > 0,
              let url = URL(string: "http://127.0.0.1:\(httpPort)\(rpc.path)") else {
            throw AntigravityRuntimeError.invalidRegistry
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Restricts a native CSRF token to a small header-safe opaque value.
    ///
    /// Args:
    ///   token: Secret native token retained only in memory.
    /// Returns:
    ///   False for empty, excessively long or control-containing header values.
    private static func isValidToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 4_096 && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Enforces the existing conversation permission shared by all inbox sources.
    ///
    /// Raises:
    ///   Error: Conversation access has been withdrawn or the task was cancelled.
    static func requireAccess() throws {
        try Task.checkCancellation()
        try AgentSessionPrivacy.requireAccess()
    }

    /// Reads only a validated loopback URL, refusing proxying, cookies and redirects.
    ///
    /// Args:
    ///   request: Locally constructed request for a verified native listener.
    ///   configuration: Network deadline defaults.
    ///   maximumBytes: Maximum retained HTTP response body.
    /// Returns:
    ///   Successful bounded response bytes.
    /// Raises:
    ///   Error: A remote URL, redirect, HTTP failure, oversized body or cancellation occurs.
    static func execute(_ request: URLRequest, configuration: AgentNotificationConfiguration,
                        maximumBytes: Int) async throws -> Data {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "http", components.host == "127.0.0.1",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let port = components.port, (1...65_535).contains(port), maximumBytes > 0 else {
            throw AntigravityRuntimeError.untrustedRuntime
        }
        let isObservation = ObservationRPC.allCases.contains { $0.path == components.percentEncodedPath }
        guard (request.httpMethod == "POST" && isObservation)
                || (request.httpMethod == "GET" && components.percentEncodedPath == "/json/list") else {
            throw AntigravityRuntimeError.untrustedRuntime
        }
        let session = makeSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw AntigravityRuntimeError.invalidResponse
            }
            if [502, 503].contains(response.statusCode) { throw AntigravityRuntimeError.warmingUp }
            guard response.statusCode == 200 else { throw AntigravityRuntimeError.invalidResponse }
            guard response.expectedContentLength <= Int64(maximumBytes) else {
                throw AntigravityRuntimeError.responseTooLarge
            }
            var body: [UInt8] = []
            if response.expectedContentLength > 0 {
                body.reserveCapacity(Int(response.expectedContentLength))
            }
            for try await byte in bytes {
                try Task.checkCancellation()
                guard body.count < maximumBytes else { throw AntigravityRuntimeError.responseTooLarge }
                body.append(byte)
            }
            try Task.checkCancellation()
            return Data(body)
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Creates an ephemeral transport that cannot forward local tokens through a proxy or redirect.
    ///
    /// Args:
    ///   configuration: Per-request and resource deadline.
    /// Returns:
    ///   A caller-owned session that must be invalidated after use.
    static func makeSession(configuration: AgentNotificationConfiguration) -> URLSession {
        let transport = URLSessionConfiguration.ephemeral
        transport.connectionProxyDictionary = [:]
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.httpShouldSetCookies = false
        transport.requestCachePolicy = .reloadIgnoringLocalCacheData
        transport.timeoutIntervalForRequest = configuration.ioTimeoutSeconds
        transport.timeoutIntervalForResource = configuration.ioTimeoutSeconds
        return URLSession(configuration: transport, delegate: AntigravityNoRedirectDelegate(), delegateQueue: nil)
    }

    /// Checks every fixed directory component without following symlinks.
    ///
    /// Args:
    ///   home: Expected owning user directory.
    ///   directory: Descendant native metadata directory.
    /// Raises:
    ///   AntigravityRuntimeError: A component is outside home, linked, writable by others or not owned.
    static func validateDirectoryTree(home: URL, directory: URL) throws {
        let root = home.standardizedFileURL
        let target = directory.standardizedFileURL
        guard target.path.hasPrefix(root.path + "/"),
              AgentHandoffDeliveryService.isOwnedItem(root, kind: mode_t(S_IFDIR), privatePermissions: false) else {
            throw AntigravityRuntimeError.invalidRegistry
        }
        var current = root
        for part in target.path.dropFirst(root.path.count + 1).split(separator: "/") {
            current.appendPathComponent(String(part), isDirectory: true)
            guard AgentHandoffDeliveryService.isOwnedItem(current, kind: mode_t(S_IFDIR), privatePermissions: false) else {
                throw AntigravityRuntimeError.invalidRegistry
            }
        }
    }

    /// Opens a small owned regular file with no symlink following and a hard byte limit.
    ///
    /// Args:
    ///   url: Metadata file below an independently checked directory tree.
    ///   maximumBytes: Maximum accepted size, including growth during reading.
    ///   privatePermissions: Requires no group or other access for secret native records.
    /// Returns:
    ///   One stable file read.
    /// Raises:
    ///   Error: Ownership, type, permissions, file stability or byte bounds fail.
    static func readOwnedFile(_ url: URL, maximumBytes: Int, privatePermissions: Bool) throws -> Data {
        guard maximumBytes > 0, maximumBytes < Int.max else { throw AntigravityRuntimeError.invalidRegistry }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw AntigravityRuntimeError.invalidRegistry }
        defer { Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_uid == getuid(), before.st_mode & S_IFMT == S_IFREG,
              before.st_mode & (privatePermissions ? 0o077 : 0o022) == 0,
              before.st_size >= 0, before.st_size <= maximumBytes else { throw AntigravityRuntimeError.invalidRegistry }
        var buffer = [UInt8](repeating: 0, count: maximumBytes + 1)
        var count = 0
        while count < buffer.count {
            let readCount = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress!.advanced(by: count), bytes.count - count)
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount >= 0 else { throw AntigravityRuntimeError.invalidRegistry }
            if readCount == 0 { break }
            count += readCount
        }
        var after = stat()
        guard count <= maximumBytes, fstat(descriptor, &after) == 0,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw AntigravityRuntimeError.invalidRegistry }
        return Data(buffer.prefix(count))
    }

    /// Enumerates a private metadata directory without accepting an unbounded entry list.
    ///
    /// Args:
    ///   directory: Independently verified native metadata directory.
    ///   maximumEntries: Hard ceiling on directory entries other than dot entries.
    /// Returns:
    ///   Stable sorted filenames, with no conversation or credential contents.
    /// Raises:
    ///   AntigravityRuntimeError: The directory cannot be read or exceeds its configured bound.
    static func entries(in directory: URL, maximumEntries: Int) throws -> [String] {
        guard maximumEntries > 0, let handle = opendir(directory.path) else { throw AntigravityRuntimeError.invalidRegistry }
        defer { closedir(handle) }
        var result: [String] = []
        while let entry = readdir(handle) {
            let nameLength = Int(entry.pointee.d_namlen) + 1
            let filename = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: nameLength) { String(cString: $0) }
            }
            if filename == "." || filename == ".." { continue }
            guard result.count < maximumEntries else { throw AntigravityRuntimeError.invalidRegistry }
            result.append(filename)
        }
        return result.sorted()
    }

    /// Reads the current same-user process parent from the kernel.
    ///
    /// Args:
    ///   pid: Native daemon process to inspect.
    /// Returns:
    ///   Its parent PID, or nil when process identity cannot be read.
    static func parentProcessID(_ pid: Int32) -> Int32? {
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, size) == size,
              information.pbi_uid == getuid() else { return nil }
        return Int32(information.pbi_ppid)
    }

    /// Confirms that the exact same-user native process owns the requested IPv4 loopback listener.
    ///
    /// Args:
    ///   pid: Already identified native daemon or desktop app PID.
    ///   port: Port from its owned metadata file.
    ///   maximumDescriptors: Hard bound on the process's open-file inventory.
    /// Returns:
    ///   False for stale, public, wildcard or unverifiable listeners.
    static func ownsLoopbackListener(pid: Int32, port: Int, maximumDescriptors: Int) -> Bool {
        guard pid > 0, AgentIndexProcessIdentity.read(pid: pid) != nil,
              (1...65_535).contains(port), (64...16_384).contains(maximumDescriptors) else { return false }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: maximumDescriptors)
        let capacity = Int32(descriptors.count * MemoryLayout<proc_fdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, capacity)
        guard bytes > 0, bytes < capacity else { return false }
        for descriptor in descriptors.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
            where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_kind == SOCKINFO_TCP, socket.psi.soi_family == AF_INET else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            if tcp.tcpsi_state == TSI_S_LISTEN,
               UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port,
               tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") { return true }
        }
        return false
    }

    /// Validates the live executable's signature against Google's desktop publisher and exact identifier.
    ///
    /// Args:
    ///   pid: Kernel-identified process at the expected installed executable path.
    ///   identifier: Google desktop app or its native language-server signing identifier.
    ///   signingTeam: Packaged Google developer identity, never user input.
    /// Returns:
    ///   True only for valid installed and currently running Google code.
    private static func trustedProcess(pid: Int32, identifier: String, signingTeam: String) -> Bool {
        guard signingTeam.count == 10,
              signingTeam.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              ["language_server", "com.google.antigravity"].contains(identifier) else { return false }
        let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(signingTeam)\""
        var requirement: SecRequirement?
        var dynamic: SecCode?
        var installed: SecStaticCode?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: pid] as CFDictionary, [], &dynamic) == errSecSuccess,
              let dynamic, SecCodeCheckValidity(dynamic, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(dynamic, [], &installed) == errSecSuccess, let installed,
              SecStaticCodeCheckValidity(installed, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            return false
        }
        return true
    }
}

/// Keeps local native requests on their original listener, including WebSocket handshakes.
private final class AntigravityNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    /// Refuses every proposed redirect rather than forwarding a native token or navigation request.
    ///
    /// Args:
    ///   session: Caller-owned native transport.
    ///   task: Current local request.
    ///   response: Server redirect response.
    ///   request: Proposed redirected destination, which is not followed.
    ///   completionHandler: Receives nil to preserve the original redirect failure.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
