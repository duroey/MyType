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
        static let calibrationWait: Duration = .milliseconds(1_200)
        static let calibrationPoll: Duration = .milliseconds(50)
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
    private var menuOwnerObservation: NSKeyValueObservation?
    private var snapshotOwnerPID: pid_t?

    /// Starts bounded metadata reads when the foreground application or space changes.
    func start() {
        guard !running else { return }
        running = true
        menuOwnerObservation = NSWorkspace.shared.observe(\.menuBarOwningApplication, options: [.new]) {
            [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh(invalidate: false) }
        }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            tokens.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refresh(invalidate: false)
                    self.onChange?(self.occupiedFrames)
                }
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
        menuOwnerObservation?.invalidate()
        for token in tokens { notifications.removeObserver(token) }
    }

    /// Coalesces requests so a slow application's accessibility server cannot build a queue.
    ///
    /// Args:
    ///   invalidate: Clears old geometry after app/space changes; quiet rechecks keep it until replaced.
    func refresh(invalidate: Bool = true) {
        guard running, let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier,
              let primaryTop = NSScreen.screens.first?.frame.maxY else { return }
        generation &+= 1
        pending = (generation, pid, primaryTop)
        let immediateFrames = pid == ProcessInfo.processInfo.processIdentifier ? Self.readOwnMenuFrames() : nil
        if Self.shouldInvalidateSnapshot(requested: invalidate, currentOwner: snapshotOwnerPID,
                                         incomingOwner: pid, hasImmediateGeometry: immediateFrames != nil) {
            occupiedFrames = nil
            snapshotOwnerPID = nil
            onChange?(nil)
        }
        if let frames = immediateFrames {
            pending = nil
            publish(frames, ownerPID: pid)
            return
        }
        launchPending()
    }

    /// Avoids a fake hidden interval when the calibration guide activates this app.
    ///
    /// Args:
    ///   requested: Whether the caller requested fresh geometry.
    ///   currentOwner: Menu owner of the currently published snapshot.
    ///   incomingOwner: Actual menu owner for the new refresh.
    ///   hasImmediateGeometry: Whether a complete native snapshot can be published synchronously.
    /// Returns:
    ///   True only when old metadata must be cleared before an asynchronous probe.
    nonisolated static func shouldInvalidateSnapshot(requested: Bool, currentOwner: pid_t?,
                                                     incomingOwner: pid_t, hasImmediateGeometry: Bool) -> Bool {
        !hasImmediateGeometry && (requested || currentOwner != incomingOwner)
    }

    /// Waits for current menu ownership instead of reusing a transiently missing anchor.
    ///
    /// Returns:
    ///   True when reliable menu geometry belongs to the actual current menu owner.
    func refreshForCalibration() async -> Bool {
        let ownerPID = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier ?? -1
        DebugFileLogger.log("gaze-agent: calibration menu geometry refresh requested ownerPID=\(ownerPID)")
        refresh()
        let deadline = ContinuousClock.now + Configuration.calibrationWait
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if occupiedFrames != nil,
               snapshotOwnerPID == NSWorkspace.shared.menuBarOwningApplication?.processIdentifier {
                DebugFileLogger.log("gaze-agent: calibration menu geometry ready items=\(occupiedFrames?.count ?? 0)")
                return true
            }
            do { try await Task.sleep(for: Configuration.calibrationPoll) }
            catch { return false }
        }
        DebugFileLogger.log("gaze-agent: menu geometry did not become ready before calibration deadline")
        return false
    }

    /// Publishes only menu rectangles and their owning process, never menu text.
    ///
    /// Args:
    ///   frames: Reliable metadata, or nil while placement must remain unavailable.
    ///   ownerPID: Process that actually draws the menu bar.
    private func publish(_ frames: [NSRect]?, ownerPID: pid_t) {
        let changed = occupiedFrames != frames || snapshotOwnerPID != ownerPID
        occupiedFrames = frames
        snapshotOwnerPID = ownerPID
        if changed { onChange?(frames) }
    }

    /// Reads this app's native menu elements without sending accessibility IPC to itself.
    ///
    /// Returns:
    ///   Current native rectangles, or nil when a complete snapshot is unavailable.
    private static func readOwnMenuFrames() -> [NSRect]? {
        let children = (NSApp.accessibilityMenuBar() as? NSAccessibilityProtocol)?.accessibilityChildren()
            ?? NSApp.mainMenu?.accessibilityChildren()
        guard let children,
              children.count <= Configuration.maximumItems else { return nil }
        var frames: [NSRect] = []
        for child in children {
            guard let item = child as? NSAccessibilityProtocol else { return nil }
            frames.append(item.accessibilityFrame())
        }
        return reliableMenuFrames(frames)
    }

    /// Rejects invisible or invalid metadata without treating unknown menus as empty.
    ///
    /// Args:
    ///   frames: One rectangle for each successfully read top-level menu item.
    /// Returns:
    ///   Visible finite rectangles, an explicitly empty menu, or nil for uncertainty.
    nonisolated static func reliableMenuFrames(_ frames: [NSRect]) -> [NSRect]? {
        guard frames.count <= Configuration.maximumItems,
              frames.allSatisfy({ frame in
                  [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height].allSatisfy(\.isFinite)
                      && frame.size.width >= 0 && frame.size.height >= 0
              }) else { return nil }
        let visible = frames.filter { $0.width > 0 && $0.height > 0 }
        return frames.isEmpty || !visible.isEmpty ? visible : nil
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
                    self.publish(frames, ownerPID: request.pid)
                }
                self.launchPending()
            }
        }
    }

    /// Reads first-level menu geometry with time and item limits, without requesting access.
    ///
    /// Args:
    ///   pid: Application that actually owns and draws the menu strip.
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
            frames.append(NSRect(x: point.x, y: primaryTop - point.y - size.height,
                                 width: size.width, height: size.height))
        }
        return reliableMenuFrames(frames)
    }
}
