import AppKit
import CoreGraphics
import Foundation

/// The native route was accepted, but no new read receipt authorizes consuming the selected snapshot.
enum WorkBuddyNavigationNotice: Error {
    case awaitingReadReceipt
}

/// Opens an exact existing native conversation, optionally awaiting WorkBuddy's read acknowledgement.
enum WorkBuddyDesktopNavigator {
    /// Navigates through the shipped chat deep link after native identity and membership checks.
    ///
    /// Args:
    ///   sessionID: Exact conversation selected in the inbox.
    ///   applicationURL: WorkBuddy installation selected by the existing desktop launcher.
    ///   waitForReadReceipt: Whether consuming an inbox snapshot needs a fresh native read transition.
    /// Raises:
    ///   Error: Access, identity, conversation membership, native opening or read confirmation fails.
    ///   WorkBuddyNavigationNotice: The route was accepted without a fresh target read transition.
    static func open(sessionID: String, applicationURL: URL, waitForReadReceipt: Bool = true) async throws {
        try AgentSessionPrivacy.requireAccess()
        try Task.checkCancellation()
        let destination = try destinationURL(sessionID: sessionID)
        let configuration = try AgentNotificationConfiguration.bundled()
        let home = FileManager.default.homeDirectoryForCurrentUser
        try WorkBuddyLocalState.validateApplication(applicationURL, configuration: configuration)
        let deadline = ProcessInfo.processInfo.systemUptime + configuration.workBuddyNavigationTimeoutSeconds
        var runtime = try WorkBuddyLocalState.discover(configuration: configuration, home: home, applicationURL: applicationURL)
        if runtime == nil {
            try await openApplication(applicationURL, destination: nil, timeout: configuration.workBuddyNavigationTimeoutSeconds)
            while runtime == nil, ProcessInfo.processInfo.systemUptime < deadline {
                try AgentSessionPrivacy.requireAccess()
                try Task.checkCancellation()
                runtime = try WorkBuddyLocalState.discover(configuration: configuration, home: home, applicationURL: applicationURL)
                if runtime == nil { try await Task.sleep(for: .seconds(configuration.socketPollSeconds)) }
            }
        }
        guard let runtime, runtime.isCurrent(),
              let original = try WorkBuddyLocalState.session(sessionID: sessionID, runtime: runtime,
                  configuration: configuration, home: home) else {
            throw AgentDesktopLauncherError.unsupportedSession(.workBuddy)
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw AgentDesktopLauncherError.launchTimedOut(.workBuddy) }
        try WorkBuddyLocalState.validateApplication(applicationURL, configuration: configuration)
        try await openApplication(applicationURL, destination: destination, timeout: remaining)
        guard waitForReadReceipt else { return }
        guard original.unread == true else { throw WorkBuddyNavigationNotice.awaitingReadReceipt }
        var confirmations = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            try AgentSessionPrivacy.requireAccess()
            try Task.checkCancellation()
            guard runtime.isCurrent() else { throw WorkBuddyLocalStateError.untrustedRuntime }
            let row = try WorkBuddyLocalState.session(sessionID: sessionID, runtime: runtime,
                configuration: configuration, home: home)
            let eligible = await isForeground(runtime)
            try AgentSessionPrivacy.requireAccess()
            try Task.checkCancellation()
            if confirmsRead(sessionID: sessionID, before: original, session: row, eligible: eligible && runtime.isCurrent()) {
                confirmations += 1
                if confirmations >= configuration.workBuddyNavigationConfirmationSamples { return }
            } else { confirmations = 0 }
            try await Task.sleep(for: .seconds(configuration.socketPollSeconds))
        }
        throw AgentDesktopLauncherError.launchTimedOut(.workBuddy)
    }

    /// Encodes only the native existing-chat route, without task-creation or prompt parameters.
    ///
    /// Args:
    ///   sessionID: Valid native conversation identifier.
    /// Returns:
    ///   WorkBuddy's shipped workbuddy://chat/<id> route.
    /// Raises:
    ///   AgentDesktopLauncherError: The ID cannot safely identify exactly one native chat.
    static func destinationURL(sessionID: String) throws -> URL {
        guard WorkBuddyNativeSession.isValidID(sessionID) else {
            throw AgentDesktopLauncherError.invalidSessionIdentifier
        }
        var components = URLComponents()
        components.scheme = "workbuddy"
        components.host = "chat"
        components.path = "/" + sessionID
        guard let url = components.url else { throw AgentDesktopLauncherError.invalidDestination }
        return url
    }

    /// Requires a read acknowledgement for the exact selected conversation in the foreground app.
    ///
    /// Args:
    ///   sessionID: Exact native destination requested by the user.
    ///   before: Native target state captured before issuing the route.
    ///   session: Fresh same-account native row after navigation.
    ///   eligible: Whether native process identity, foreground and unlocked-console checks still hold.
    /// Returns:
    ///   True only when WorkBuddy reports this same conversation read.
    static func confirmsRead(sessionID: String, before: WorkBuddyNativeSession?, session: WorkBuddyNativeSession?, eligible: Bool) -> Bool {
        eligible && WorkBuddyNativeSession.isValidID(sessionID)
            && before?.id == sessionID && before?.unread == true
            && session?.id == sessionID && session?.unread == false
    }

    /// Rechecks native foreground and console state without reading window contents or changing focus.
    @MainActor
    private static func isForeground(_ runtime: WorkBuddyLocalState.Runtime) -> Bool {
        let console = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == runtime.process.pid
            && console["kCGSSessionOnConsoleKey"] as? Bool == true
            && console["CGSSessionScreenIsLocked"] as? Bool != true
    }

    /// Targets the verified application explicitly and bounds both callback waiting and cancellation.
    ///
    /// Args:
    ///   applicationURL: Native installation whose signature was verified by the caller.
    ///   destination: Optional exact chat route; nil starts only the application.
    ///   timeout: Remaining bounded navigation budget in seconds.
    /// Raises:
    ///   Error: macOS opening, timeout, cancellation or returned app identity fails.
    @MainActor
    private static func openApplication(_ applicationURL: URL, destination: URL?, timeout: TimeInterval) async throws {
        try AgentSessionPrivacy.requireAccess()
        try Task.checkCancellation()
        let receipt = OpenReceipt()
        let timer = Task {
            do { try await Task.sleep(for: .seconds(timeout)) }
            catch { return }
            receipt.finish(.failure(AgentDesktopLauncherError.launchTimedOut(.workBuddy)))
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
                let completion: @Sendable (NSRunningApplication?, Error?) -> Void = { app, error in
                    guard error == nil, app?.bundleIdentifier == AgentDesktopApplication.workBuddy.bundleIdentifier,
                          app?.bundleURL?.resolvingSymlinksInPath().standardizedFileURL
                            == applicationURL.resolvingSymlinksInPath().standardizedFileURL else {
                        receipt.finish(.failure(AgentDesktopLauncherError.launchFailed(.workBuddy)))
                        return
                    }
                    receipt.finish(.success(()))
                }
                if let destination {
                    NSWorkspace.shared.open([destination], withApplicationAt: applicationURL,
                        configuration: options, completionHandler: completion)
                } else {
                    NSWorkspace.shared.openApplication(at: applicationURL, configuration: options, completionHandler: completion)
                }
            }
        } onCancel: { receipt.finish(.failure(CancellationError())) }
        try AgentSessionPrivacy.requireAccess()
        try Task.checkCancellation()
    }

    /// Resolves the macOS callback, deadline and task cancellation exactly once.
    private final class OpenReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?

        /// Registers the continuation, handling cancellation that won the race before registration.
        func install(_ continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        /// Completes the open operation once and ignores late system callbacks.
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
}
