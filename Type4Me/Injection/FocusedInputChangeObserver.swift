import AppKit
import ApplicationServices

/// Signals that keyboard focus may have changed. The caller still resolves the actual control.
@MainActor
final class FocusedInputChangeObserver {
    enum NotificationState: String {
        case unavailable, registered, received
    }

    private struct ApplicationIdentity: Equatable {
        let pid: pid_t
        let launchDate: Date?

        init(_ application: NSRunningApplication) {
            pid = application.processIdentifier
            launchDate = application.launchDate
        }
    }

    private struct Registration {
        let observer: AXObserver
        let element: AXUIElement
        let notifications: [String]

        func remove() {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            for name in notifications {
                AXObserverRemoveNotification(observer, element, name as CFString)
            }
        }
    }

    private let workspace = NSWorkspace.shared.notificationCenter
    private var workspaceTokens: [NSObjectProtocol] = []
    private var onChange: (() -> Void)?
    private var pendingChange: Task<Void, Never>?
    private var application: ApplicationIdentity?
    private var registration: Registration?
    private var receivedFocusedElementChange = false

    func start(onChange: @escaping () -> Void) {
        guard workspaceTokens.isEmpty else { return }
        self.onChange = onChange
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceTokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    FocusedInputResolver.clearWeChatFocusHint()
                    self?.signalChange()
                }
            })
        }
    }

    func stop() {
        onChange = nil
        pendingChange?.cancel()
        pendingChange = nil
        for token in workspaceTokens { workspace.removeObserver(token) }
        workspaceTokens.removeAll()
        registration?.remove()
        registration = nil
        application = nil
        receivedFocusedElementChange = false
        FocusedInputResolver.clearWeChatFocusHint()
    }

    deinit {
        pendingChange?.cancel()
        for token in workspaceTokens { workspace.removeObserver(token) }
        registration?.remove()
    }

    /// Follows one external foreground application. A rejected registration keeps the existing polling cadence.
    func follow(_ foreground: NSRunningApplication?, messagingTimeout: Float) {
        guard onChange != nil else { return }
        let target = foreground.flatMap { app -> ApplicationIdentity? in
            guard !app.isTerminated, app.processIdentifier > 0,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  AXIsProcessTrusted() else { return nil }
            return ApplicationIdentity(app)
        }
        guard target != application else { return }
        registration?.remove()
        registration = nil
        application = target
        receivedFocusedElementChange = false
        guard let target else { return }

        var observer: AXObserver?
        guard AXObserverCreate(target.pid, Self.accessibilityCallback, &observer) == .success,
              let observer else { return }
        let element = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification].filter {
            AXObserverAddNotification(observer, element, $0 as CFString, context) == .success
        }
        guard !notifications.isEmpty else { return }
        registration = Registration(observer: observer, element: element, notifications: notifications)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func notificationState(for foreground: NSRunningApplication?) -> NotificationState {
        guard let foreground, ApplicationIdentity(foreground) == application,
              registration?.notifications.contains(kAXFocusedUIElementChangedNotification) == true else {
            return .unavailable
        }
        return receivedFocusedElementChange ? .received : .registered
    }

    private func signalChange() {
        guard onChange != nil, pendingChange == nil else { return }
        pendingChange = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.pendingChange = nil
            self.onChange?()
        }
    }

    private static let accessibilityCallback: AXObserverCallback = { observer, element, notification, context in
        guard let context else { return }
        // The observer's run-loop source is installed exclusively on the main run loop.
        MainActor.assumeIsolated {
            let monitor = Unmanaged<FocusedInputChangeObserver>.fromOpaque(context).takeUnretainedValue()
            guard let registration = monitor.registration, CFEqual(observer, registration.observer) else { return }
            if notification as String == kAXFocusedUIElementChangedNotification {
                monitor.receivedFocusedElementChange = true
                FocusedInputResolver.rememberWeChatFocusNotification(element)
            } else {
                FocusedInputResolver.clearWeChatFocusHint()
            }
            monitor.signalChange()
        }
    }
}
