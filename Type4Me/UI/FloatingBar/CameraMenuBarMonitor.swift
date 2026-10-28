import AppKit
import ApplicationServices

/// Reads only menu item rectangles, never document content or menu commands.
@MainActor
final class CameraMenuBarMonitor {
    private enum Configuration {
        static let messagingTimeout: Float = 0.06
        static let probeDeadline: TimeInterval = 0.4
        static let maximumItems = 24
        static let refreshInterval: TimeInterval = 4
        static let refreshTolerance: TimeInterval = 1
    }

    var onChange: (([NSRect]?) -> Void)?
    private(set) var occupiedFrames: [NSRect]?
    private let queue = DispatchQueue(label: "com.mytype.camera-companion.menu", qos: .utility)
    private let notifications = NSWorkspace.shared.notificationCenter
    private var tokens: [NSObjectProtocol] = []
    private var generation = 0
    private var running = false
    private var busy = false
    private var pending: (generation: Int, pid: pid_t, primaryTop: CGFloat)?
    private var refreshTimer: Timer?

    /// Starts bounded metadata reads when the foreground application or space changes.
    func start() {
        guard !running else { return }
        running = true
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            tokens.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Configuration.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(invalidate: false) }
        }
        refreshTimer?.tolerance = Configuration.refreshTolerance
        refresh()
    }

    deinit {
        refreshTimer?.invalidate()
        for token in tokens { notifications.removeObserver(token) }
    }

    /// Coalesces requests so a slow application's accessibility server cannot build a queue.
    ///
    /// Args:
    ///   invalidate: Clears old geometry after app/space changes; quiet rechecks keep it until replaced.
    func refresh(invalidate: Bool = true) {
        guard running, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let primaryTop = NSScreen.screens.first?.frame.maxY else { return }
        generation &+= 1
        pending = (generation, pid, primaryTop)
        if invalidate {
            occupiedFrames = nil
            onChange?(nil)
        }
        launchPending()
    }

    /// Dispatches at most one metadata probe and discards superseded results.
    private func launchPending() {
        guard !busy, let request = pending else { return }
        pending = nil
        busy = true
        queue.async { [weak self] in
            let frames = Self.readMenuFrames(pid: request.pid, primaryTop: request.primaryTop)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.busy = false
                if self.generation == request.generation {
                    if self.occupiedFrames != frames {
                        self.occupiedFrames = frames
                        self.onChange?(frames)
                    }
                }
                self.launchPending()
            }
        }
    }

    /// Reads first-level menu geometry with time and item limits, without requesting access.
    ///
    /// Args:
    ///   pid: Foreground application whose menu strip may overlap the companion.
    ///   primaryTop: Primary display top used to convert AX's top-left coordinates.
    /// Returns:
    ///   AppKit rectangles or nil when a complete reliable snapshot is unavailable.
    nonisolated private static func readMenuFrames(pid: pid_t, primaryTop: CGFloat) -> [NSRect]? {
        guard AXIsProcessTrusted() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + Configuration.probeDeadline
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Configuration.messagingTimeout)
        var rawMenu: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &rawMenu) == .success,
              let rawMenu, CFGetTypeID(rawMenu) == AXUIElementGetTypeID() else { return nil }
        let menu = rawMenu as! AXUIElement
        AXUIElementSetMessagingTimeout(menu, Configuration.messagingTimeout)
        var rawItems: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &rawItems) == .success,
              let items = rawItems as? [AXUIElement], items.count <= Configuration.maximumItems else { return nil }
        var frames: [NSRect] = []
        for item in items {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            AXUIElementSetMessagingTimeout(item, Configuration.messagingTimeout)
            var rawPosition: CFTypeRef?
            var rawSize: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &rawPosition) == .success,
                  AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &rawSize) == .success,
                  let rawPosition, let rawSize,
                  CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &point),
                  AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
                  [point.x, point.y, size.width, size.height].allSatisfy(\.isFinite) else { return nil }
            if size.width > 0, size.height > 0 {
                frames.append(NSRect(x: point.x, y: primaryTop - point.y - size.height,
                                     width: size.width, height: size.height))
            }
        }
        return frames
    }
}
