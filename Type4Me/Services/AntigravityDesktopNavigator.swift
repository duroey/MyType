import AppKit
import Foundation

/// Opens one existing conversation in the already running Google desktop app.
enum AntigravityDesktopNavigator {
    struct Target: Decodable, Sendable {
        let id: String
        let type: String
        let url: String
        let webSocketDebuggerUrl: String?
    }

    /// Navigates the verified native renderer without issuing an agent prompt or evaluating JavaScript.
    ///
    /// Args:
    ///   sessionID: Exact native conversation UUID selected in the inbox.
    ///   applicationURL: Application whose identity was checked by the desktop launcher.
    ///   waitForReadReceipt: Whether inbox consumption requires the exact displayed-conversation receipt.
    /// Raises:
    ///   Error: Consent, native identity, conversation existence or exact navigation cannot be verified.
    static func open(sessionID: String, applicationURL: URL, waitForReadReceipt: Bool = true) async throws {
        try AntigravityLocalRuntime.requireAccess()
        let configuration = try AgentNotificationConfiguration.bundled()
        guard let identifier = UUID(uuidString: sessionID)?.uuidString.lowercased() else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        // A live inbox already verified both signatures. Recheck the selected bundle, process
        // generations and listeners here. Always fetch a fresh catalog before navigating.
        var discovered = await AgentNotificationService.shared.currentAntigravityEndpoint
        if discovered?.applicationURL != applicationURL.resolvingSymlinksInPath().standardizedFileURL
            || discovered?.isCurrent() != true {
            try AntigravityLocalRuntime.validateApplication(applicationURL, configuration: configuration)
            discovered = try AntigravityLocalRuntime.discover(configuration: configuration, applicationURL: applicationURL)
        }
        var startupDeadline: TimeInterval?
        if discovered == nil {
            let deadline = ProcessInfo.processInfo.systemUptime
                + configuration.ioTimeoutSeconds * Double(configuration.maximumSnapshotRetries)
            startupDeadline = deadline
            try await startApplication(applicationURL, timeout: max(0, deadline - ProcessInfo.processInfo.systemUptime))
            while discovered == nil, ProcessInfo.processInfo.systemUptime < deadline {
                try AntigravityLocalRuntime.requireAccess()
                discovered = try AntigravityLocalRuntime.discover(configuration: configuration, applicationURL: applicationURL)
                if discovered == nil { try await Task.sleep(for: .seconds(configuration.socketPollSeconds)) }
            }
        }
        guard let endpoint = discovered else { throw AntigravityRuntimeError.navigationUnavailable }
        let summaries = try await readSummaries(endpoint: endpoint, configuration: configuration, startupDeadline: startupDeadline)
        guard confirmsMembership(sessionID: identifier, summaries: summaries) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = home.appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        let debuggerRecord = directory.appendingPathComponent("DevToolsActivePort")
        if !FileManager.default.fileExists(atPath: debuggerRecord.path) {
            let sideQuestion = try AntigravitySideQuestionRoute.resolve(sessionID: identifier, summaries: summaries,
                                                                        maximumRows: configuration.maximumSessions)
            let nativeRoute = sideQuestion?.ownerID ?? identifier
            let searchable = sideQuestion == nil ? summaries : summaries.filter {
                $0.value.trajectoryType != AntigravitySideQuestionRoute.trajectoryType
            }
            let title = uniqueSearchTitle(sessionID: nativeRoute, summaries: searchable,
                                          maximumCharacters: configuration.maximumPreviewCharacters)
            if let sideQuestion {
                try await AntigravityAccessibilityNavigator.openSideQuestion(sideQuestion, ownerSearchTitle: title,
                                                                             endpoint: endpoint,
                                                                             configuration: configuration,
                                                                             storageDirectory: directory)
            } else {
                try await AntigravityAccessibilityNavigator.open(sessionID: nativeRoute, searchTitle: title,
                                                                   endpoint: endpoint, configuration: configuration)
            }
            return
        }
        try AntigravityLocalRuntime.validateDirectoryTree(home: home, directory: directory)
        let metadata = try AntigravityLocalRuntime.readOwnedFile(debuggerRecord,
                                                                maximumBytes: configuration.maximumRegistryFileBytes,
                                                                privatePermissions: false)
        let debugPort = try debuggerPort(metadata)
        try validate(endpoint: endpoint, debugPort: debugPort)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(debugPort)/json/list")!,
                                 timeoutInterval: configuration.ioTimeoutSeconds)
        request.httpMethod = "GET"
        let data = try await AntigravityLocalRuntime.execute(request, configuration: configuration,
                                                            maximumBytes: configuration.maximumAntigravityResponseBytes)
        try validate(endpoint: endpoint, debugPort: debugPort)
        let targets = try JSONDecoder().decode([Target].self, from: data)
        guard targets.count <= configuration.maximumSessions else { throw AntigravityRuntimeError.responseTooLarge }
        let target = try selectTarget(targets, sessionID: identifier, httpsPort: endpoint.httpsPort, debugPort: debugPort)
        guard let socketURL = socketURL(target: target, httpsPort: endpoint.httpsPort, debugPort: debugPort) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        let session = AntigravityLocalRuntime.makeSession(configuration: configuration)
        let socket = session.webSocketTask(with: socketURL)
        socket.maximumMessageSize = configuration.maximumAntigravityResponseBytes
        let connection = Connection(socket: socket, endpoint: endpoint, debugPort: debugPort, configuration: configuration)
        defer { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(configuration.ioTimeoutSeconds)) }
            catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler {
            socket.resume()
            let initial = try await connection.command("Page.getFrameTree")
            guard let initialURL = rootFrameURL(initial), isNativePage(initialURL, httpsPort: endpoint.httpsPort) else {
                throw AntigravityRuntimeError.navigationUnavailable
            }
            if !confirmsConversation(initial, sessionID: identifier, httpsPort: endpoint.httpsPort) {
                let destination = try destinationURL(sessionID: identifier, httpsPort: endpoint.httpsPort)
                let acknowledgement = try await connection.command("Page.navigate", parameters: ["url": destination.absoluteString])
                guard acknowledgement["errorText"] == nil else { throw AntigravityRuntimeError.navigationUnavailable }
                var confirmed = !waitForReadReceipt
                for attempt in 0..<configuration.maximumSnapshotRetries {
                    if confirmed { break }
                    let current = try await connection.command("Page.getFrameTree")
                    if confirmsConversation(current, sessionID: identifier, httpsPort: endpoint.httpsPort) {
                        confirmed = true
                        break
                    }
                    if attempt + 1 < configuration.maximumSnapshotRetries {
                        try await Task.sleep(for: .seconds(configuration.socketPollSeconds))
                    }
                }
                guard confirmed else { throw AntigravityRuntimeError.navigationUnavailable }
            }
            _ = try await connection.command("Page.bringToFront")
            try validate(endpoint: endpoint, debugPort: debugPort)
            try await MainActor.run {
                try AntigravityLocalRuntime.requireAccess()
                guard let application = NSRunningApplication(processIdentifier: endpoint.appProcessID),
                      application.bundleIdentifier == "com.google.antigravity",
                      application.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == endpoint.applicationURL,
                      application.activate(options: []) else {
                    throw AntigravityRuntimeError.navigationUnavailable
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
    }

    /// Confirms one exact current local top-level native UUID, independent of offline log or search evidence.
    static func confirmsMembership(sessionID: String, summaries: [String: AntigravityNativeSummary]) -> Bool {
        guard let identifier = UUID(uuidString: sessionID) else { return false }
        let matches = summaries.filter { UUID(uuidString: $0.key) == identifier }
        return matches.count == 1 && matches.first?.value.cloud != true
            && (matches.first?.value.trajectoryMetadata?.parentConversationId ?? "").isEmpty
    }

    /// Resolves an unambiguous native display title for the app's conversation picker.
    ///
    /// Args:
    ///   sessionID: Exact local conversation validated against the native catalog.
    ///   summaries: Fresh native conversation catalog.
    ///   maximumCharacters: Hard bound on a title used as picker input.
    /// Returns:
    ///   The native display title, or nil if a text search cannot uniquely identify it.
    static func uniqueSearchTitle(sessionID: String, summaries: [String: AntigravityNativeSummary],
                                  maximumCharacters: Int) -> String? {
        guard let identifier = UUID(uuidString: sessionID),
              let selected = summaries.first(where: { UUID(uuidString: $0.key) == identifier }),
              let title = displayTitle(selected.value), title.count <= maximumCharacters,
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !summaries.contains(where: { entry in
                  entry.key != selected.key && displayTitle(entry.value)?.caseInsensitiveCompare(title) == .orderedSame
              }) else { return nil }
        return title
    }

    /// Uses the user-visible title exposed by the native conversation catalog.
    private static func displayTitle(_ summary: AntigravityNativeSummary) -> String? {
        [summary.annotations?.title, summary.summary].compactMap { value in
            value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.first(where: { !$0.isEmpty })
    }

    /// Retries only native startup connection or explicit gateway-warming failures within the original launch budget.
    private static func readSummaries(endpoint: AntigravityLocalRuntime.Endpoint,
                                      configuration: AgentNotificationConfiguration,
                                      startupDeadline: TimeInterval?) async throws -> [String: AntigravityNativeSummary] {
        while true {
            try AntigravityLocalRuntime.requireAccess()
            var settings = configuration
            if let startupDeadline {
                let remaining = startupDeadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw AntigravityRuntimeError.navigationUnavailable }
                settings.ioTimeoutSeconds = min(settings.ioTimeoutSeconds, remaining)
            }
            do {
                let data = try await AntigravityLocalRuntime.summaries(endpoint: endpoint, configuration: settings)
                return try AntigravityInboxProjection.decodeSummaries(data)
            } catch {
                guard let startupDeadline, isTransientStartupError(error) else { throw error }
                let remaining = startupDeadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw error }
                try AntigravityLocalRuntime.requireAccess()
                try await Task.sleep(for: .seconds(min(configuration.socketPollSeconds, remaining)))
            }
        }
    }

    /// Keeps malformed protocol data, rejected identity, permission failures and cancellation outside retries.
    static func isTransientStartupError(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(error.code)
        }
        return (error as? AntigravityRuntimeError) == .warmingUp
    }

    /// Starts only the explicitly selected signed application; it never creates a task or submits a prompt.
    @MainActor
    private static func startApplication(_ applicationURL: URL, timeout: TimeInterval) async throws {
        try AntigravityLocalRuntime.requireAccess()
        guard timeout.isFinite, timeout > 0 else { throw AntigravityRuntimeError.navigationUnavailable }
        let receipt = ApplicationStartReceipt()
        let timer = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            receipt.finish(.failure(AntigravityRuntimeError.navigationUnavailable))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                receipt.install(continuation)
                guard !Task.isCancelled, AgentSessionPrivacy.isAllowed else {
                    receipt.finish(.failure(CancellationError()))
                    return
                }
                let options = NSWorkspace.OpenConfiguration()
                options.activates = true
                NSWorkspace.shared.openApplication(at: applicationURL, configuration: options) { app, error in
                    guard error == nil, app?.bundleIdentifier == "com.google.antigravity",
                          app?.bundleURL?.resolvingSymlinksInPath().standardizedFileURL
                            == applicationURL.resolvingSymlinksInPath().standardizedFileURL else {
                        receipt.finish(.failure(AntigravityRuntimeError.navigationUnavailable))
                        return
                    }
                    receipt.finish(.success(()))
                }
            }
        } onCancel: { receipt.finish(.failure(CancellationError())) }
        try AntigravityLocalRuntime.requireAccess()
    }

    /// Resolves the system callback, cancellation and bounded startup deadline exactly once.
    private final class ApplicationStartReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?

        /// Installs a callback while preserving cancellation that arrived before registration.
        func install(_ continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result) }
            else { self.continuation = continuation; lock.unlock() }
        }

        /// Completes once and ignores any later system callback or timeout.
        func finish(_ result: Result<Void, Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    /// Parses Electron's owned port file, including its expected browser-debugger path.
    ///
    /// Args:
    ///   data: Bounded metadata bytes read without symlink following.
    /// Returns:
    ///   The declared local debugging port.
    /// Raises:
    ///   AntigravityRuntimeError: The port or associated debugger identity is malformed.
    static func debuggerPort(_ data: Data) throws -> Int {
        guard let value = String(data: data, encoding: .utf8) else { throw AntigravityRuntimeError.invalidRegistry }
        let lines = value.split(whereSeparator: \.isNewline)
        guard lines.count == 2, let port = Int(lines[0]), (1...65_535).contains(port),
              lines[0] == String(port), lines[1].hasPrefix("/devtools/browser/"),
              isTargetIdentifier(String(lines[1].dropFirst("/devtools/browser/".count))) else {
            throw AntigravityRuntimeError.invalidRegistry
        }
        return port
    }

    /// Selects only native application pages, preferring one already showing this conversation.
    ///
    /// Args:
    ///   targets: Bounded debugger target inventory.
    ///   sessionID: Native UUID chosen by the user.
    ///   httpsPort: Verified app renderer origin.
    ///   debugPort: Verified main-process debugging listener.
    /// Returns:
    ///   A native renderer with a matching same-listener WebSocket endpoint.
    /// Raises:
    ///   AntigravityRuntimeError: No verified native renderer is currently open.
    static func selectTarget(_ targets: [Target], sessionID: String, httpsPort: Int, debugPort: Int) throws -> Target {
        let candidates = targets.filter { socketURL(target: $0, httpsPort: httpsPort, debugPort: debugPort) != nil }
            .sorted { $0.id < $1.id }
        guard UUID(uuidString: sessionID) != nil,
              let target = candidates.first(where: { URL(string: $0.url)?.path == "/c/" + sessionID.lowercased() })
                ?? candidates.first else { throw AntigravityRuntimeError.navigationUnavailable }
        return target
    }

    /// Checks the native renderer origin and binds its target ID to the same debugging listener.
    ///
    /// Args:
    ///   target: Target returned by the verified Google main-process debugger.
    ///   httpsPort: Verified renderer origin port.
    ///   debugPort: Verified debugging port owned by that same main process.
    /// Returns:
    ///   Its exact local WebSocket URL, or nil for splash pages, external pages and mismatched targets.
    static func socketURL(target: Target, httpsPort: Int, debugPort: Int) -> URL? {
        guard target.type == "page", isTargetIdentifier(target.id),
              let pageURL = URL(string: target.url), isNativePage(pageURL, httpsPort: httpsPort),
              let value = target.webSocketDebuggerUrl, let url = URL(string: value),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "ws", components.host == "127.0.0.1", components.port == debugPort,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath == "/devtools/page/" + target.id else { return nil }
        return url
    }

    /// Builds the native conversation route from a UUID with no inherited project or authentication query.
    ///
    /// Args:
    ///   sessionID: Selected native conversation UUID.
    ///   httpsPort: Verified renderer HTTPS listener.
    /// Returns:
    ///   The exact local app route for that existing conversation.
    /// Raises:
    ///   AntigravityRuntimeError: Conversation or origin identity is invalid.
    static func destinationURL(sessionID: String, httpsPort: Int) throws -> URL {
        guard let identifier = UUID(uuidString: sessionID)?.uuidString.lowercased(), (1...65_535).contains(httpsPort) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = httpsPort
        components.path = "/c/" + identifier
        guard let url = components.url else { throw AntigravityRuntimeError.navigationUnavailable }
        return url
    }

    /// Requires a receipt from the root frame at the exact native conversation path.
    ///
    /// Args:
    ///   result: Result object from Page.getFrameTree, excluding any CDP envelope.
    ///   sessionID: Selected native conversation UUID.
    ///   httpsPort: Verified renderer origin.
    /// Returns:
    ///   False for a child-frame-only match, external origin or another conversation.
    static func confirmsConversation(_ result: [String: Any], sessionID: String, httpsPort: Int) -> Bool {
        guard let url = rootFrameURL(result) else { return false }
        return matchesConversationURL(url, sessionID: sessionID, httpsPort: httpsPort)
    }

    /// Confirms the selected UUID at the verified local renderer origin.
    ///
    /// Args:
    ///   url: Route reported by the native window or its conversation link.
    ///   sessionID: Previously verified native conversation UUID.
    ///   httpsPort: Loopback HTTPS port of the signed language server.
    /// Returns:
    ///   True for the exact conversation path on that origin.
    static func matchesConversationURL(_ url: URL, sessionID: String, httpsPort: Int) -> Bool {
        guard let identifier = UUID(uuidString: sessionID), isNativePage(url, httpsPort: httpsPort),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.percentEncodedPath == "/c/" + identifier.uuidString.lowercased()
    }

    /// Reads the root frame URL without accepting a matching child frame as navigation evidence.
    ///
    /// Args:
    ///   result: Page.getFrameTree result object.
    /// Returns:
    ///   The root frame URL, or nil for missing or malformed frame metadata.
    private static func rootFrameURL(_ result: [String: Any]) -> URL? {
        guard let tree = result["frameTree"] as? [String: Any], let frame = tree["frame"] as? [String: Any],
              let value = frame["url"] as? String else { return nil }
        return URL(string: value)
    }

    /// Accepts only the verified app renderer's numeric loopback HTTPS origin.
    ///
    /// Args:
    ///   url: Native target or frame URL.
    ///   httpsPort: Port belonging to the verified desktop daemon.
    /// Returns:
    ///   Whether the URL is the native app origin without embedded credentials.
    static func isNativePage(_ url: URL, httpsPort: Int) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme == "https" && components.host == "127.0.0.1" && components.port == httpsPort
            && components.user == nil && components.password == nil && (1...65_535).contains(httpsPort)
    }

    /// Restricts debugger identifiers to the opaque ASCII form used by Chromium.
    ///
    /// Args:
    ///   value: Native browser or page target identifier.
    /// Returns:
    ///   Whether it can safely form exactly one URL path component.
    private static func isTargetIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// Encodes one allowlisted page command for the native debugging connection.
    ///
    /// Args:
    ///   id: Positive per-connection correlation identifier.
    ///   method: One of the three supported page navigation operations.
    ///   parameters: Native page parameters, never agent messages or executable scripts.
    /// Returns:
    ///   One UTF-8 JSON text frame, as required by the native CDP endpoint.
    /// Raises:
    ///   Error: The identifier, method or JSON parameters are invalid.
    static func commandMessage(id: Int, method: String, parameters: [String: Any] = [:]) throws -> URLSessionWebSocketTask.Message {
        guard id > 0, ["Page.getFrameTree", "Page.navigate", "Page.bringToFront"].contains(method) else {
            throw AntigravityRuntimeError.navigationUnavailable
        }
        let payload = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": parameters])
        return .string(String(decoding: payload, as: UTF8.self))
    }

    /// Rechecks consent, both native process generations and main-process debugger ownership.
    ///
    /// Args:
    ///   endpoint: Exact previously verified desktop runtime.
    ///   debugPort: Port from its owned Electron metadata.
    /// Raises:
    ///   Error: Consent was revoked or the app no longer owns both native listeners.
    private static func validate(endpoint: AntigravityLocalRuntime.Endpoint, debugPort: Int) throws {
        try AntigravityLocalRuntime.requireAccess()
        guard endpoint.isCurrent(), AntigravityLocalRuntime.ownsLoopbackListener(
            pid: endpoint.appProcessID, port: debugPort, maximumDescriptors: endpoint.maximumDescriptors) else {
            throw AntigravityRuntimeError.untrustedRuntime
        }
    }

    /// Serializes the three permitted navigation commands over one caller-owned connection.
    private final class Connection {
        private let socket: URLSessionWebSocketTask
        private let endpoint: AntigravityLocalRuntime.Endpoint
        private let debugPort: Int
        private let configuration: AgentNotificationConfiguration
        private var nextID = 0

        /// Captures the independently validated target connection and its resource bounds.
        ///
        /// Args:
        ///   socket: Single WebSocket attached to the selected native renderer.
        ///   endpoint: Verified native daemon and app identity.
        ///   debugPort: Verified main-process debugging port.
        ///   configuration: Maximum messages and payload bounds.
        init(socket: URLSessionWebSocketTask, endpoint: AntigravityLocalRuntime.Endpoint,
             debugPort: Int, configuration: AgentNotificationConfiguration) {
            self.socket = socket
            self.endpoint = endpoint
            self.debugPort = debugPort
            self.configuration = configuration
        }

        /// Sends one allowlisted command and accepts only its matching bounded response.
        ///
        /// Args:
        ///   method: Page.getFrameTree, Page.navigate or Page.bringToFront.
        ///   parameters: Native route parameters, never agent prompts or executable JavaScript.
        /// Returns:
        ///   The command result object after rechecking native identity and consent.
        /// Raises:
        ///   Error: Identity, cancellation, message bounds, CDP errors or request correlation fails.
        func command(_ method: String, parameters: [String: Any] = [:]) async throws -> [String: Any] {
            try AntigravityDesktopNavigator.validate(endpoint: endpoint, debugPort: debugPort)
            nextID += 1
            let id = nextID
            let message = try AntigravityDesktopNavigator.commandMessage(id: id, method: method, parameters: parameters)
            try await socket.send(message)
            for _ in 0..<configuration.maximumSessions {
                try Task.checkCancellation()
                let message = try await socket.receive()
                let data: Data
                switch message {
                case .data(let value): data = value
                case .string(let value): data = Data(value.utf8)
                @unknown default: throw AntigravityRuntimeError.invalidResponse
                }
                guard data.count <= configuration.maximumAntigravityResponseBytes,
                      let response = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AntigravityRuntimeError.invalidResponse
                }
                guard let responseID = response["id"] as? Int else { continue }
                guard responseID == id, response["error"] == nil, let result = response["result"] as? [String: Any] else {
                    throw AntigravityRuntimeError.navigationUnavailable
                }
                try AntigravityDesktopNavigator.validate(endpoint: endpoint, debugPort: debugPort)
                return result
            }
            throw AntigravityRuntimeError.invalidResponse
        }
    }
}
