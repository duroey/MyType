import AppKit
import Combine
import IOKit.hid
import os

/// Connection feedback for settings; it never implies that media capture is active.
enum HardwareCompanionConnectionState: Equatable, Sendable {
    case disabled
    case waitingForDevice
    case connected
    case unavailable
}

/// Mirrors semantic feedback without acquiring the companion's camera or microphone.
@MainActor
final class HardwareCompanionBridge: ObservableObject {
    static let shared = HardwareCompanionBridge()

    @Published private(set) var connectionState = HardwareCompanionConnectionState.disabled

    private lazy var transport = HardwareCompanionHIDTransport { [weak self] state in
        Task { @MainActor [weak self] in self?.connectionState = state }
    }
    private var snapshot = HardwareCompanionSnapshot.resting
    private var started = false
    private var sleeping = false
    private var terminating = false
    private var preferenceObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Keeps preference observation and the USB writer in one application-wide owner.
    private init() {}

    /// Observes the opt-in setting and lifecycle without opening disabled hardware.
    func start() {
        guard !started, !terminating else { return }
        started = true
        preferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAvailability() }
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.terminating = true
                self?.stop()
            }
        }
        for (name, sleeping) in [
            (NSWorkspace.willSleepNotification, true),
            (NSWorkspace.didWakeNotification, false),
        ] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sleeping = sleeping
                    self?.refreshAvailability()
                }
            })
        }
        refreshAvailability()
    }

    /// Sends a disabled snapshot and releases discovery without blocking the UI actor.
    func stop() {
        started = false
        if let preferenceObserver { NotificationCenter.default.removeObserver(preferenceObserver) }
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        preferenceObserver = nil
        terminationObserver = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        transport.update(snapshot: snapshot, enabled: false)
    }

    /// Caches the actual application state independently of desktop menu-bar placement.
    ///
    /// Args:
    ///   snapshot: Complete desired expression, notice, badge, language, and motion setting.
    func update(snapshot: HardwareCompanionSnapshot) {
        guard !terminating else { return }
        self.snapshot = snapshot
        if !started { start() } else { refreshAvailability() }
    }

    /// Applies the current preference; absent preferences intentionally mean disabled.
    private func refreshAvailability() {
        let enabled = started && !sleeping
            && UserDefaults.standard.bool(forKey: HardwareCompanionConfiguration.preferenceKey)
        transport.update(snapshot: snapshot, enabled: enabled)
    }
}

/// Owns all IOKit objects on one serial queue because Feature Report writes can block.
private final class HardwareCompanionHIDTransport: @unchecked Sendable {
    private typealias C = HardwareCompanionConfiguration

    private let queue = DispatchQueue(label: "com.mytype.hardware-companion.hid", qos: .utility)
    private let logger = Logger(subsystem: "com.type4me.app", category: "HardwareCompanion")
    private let onConnectionState: @Sendable (HardwareCompanionConnectionState) -> Void
    private var connectionState = HardwareCompanionConnectionState.disabled
    private let pendingLock = NSLock()
    private var pendingUpdate: (snapshot: HardwareCompanionSnapshot, enabled: Bool)?
    private var updateScheduled = false
    private var snapshot = HardwareCompanionSnapshot.resting
    private var enabled = false
    private var lastReportedSnapshot: HardwareCompanionSnapshot?
    private var stateRevision: UInt32 = 0
    private var heartbeatSequence: UInt32 = 0
    private var manager: IOHIDManager?
    private var managerGeneration: UInt64 = 0
    private var devices: [IOHIDDevice: Int] = [:]
    private var heartbeat: DispatchSourceTimer?

    /// Installs feedback without moving any IOKit ownership onto the caller's actor.
    ///
    /// Args:
    ///   onConnectionState: Callback delivered from the USB worker queue.
    init(onConnectionState: @escaping @Sendable (HardwareCompanionConnectionState) -> Void) {
        self.onConnectionState = onConnectionState
    }

    /// Gives C callbacks a lifetime bounded by the manager's cancellation handler.
    private final class DiscoveryContext {
        weak var transport: HardwareCompanionHIDTransport?
        let generation: UInt64

        /// Associates discovery events with exactly one manager incarnation.
        ///
        /// Args:
        ///   transport: Queue-isolated owner, retained independently by the app bridge.
        ///   generation: Token used to reject delayed callbacks from a cancelled manager.
        init(transport: HardwareCompanionHIDTransport, generation: UInt64) {
            self.transport = transport
            self.generation = generation
        }
    }

    /// Enqueues immutable semantic values without waiting for synchronous USB transfers.
    ///
    /// Args:
    ///   snapshot: Full state to send on a change, heartbeat, or reconnection.
    ///   enabled: Whether USB display synchronization is currently permitted.
    func update(snapshot: HardwareCompanionSnapshot, enabled: Bool) {
        // Coalesce rapid UI updates while a USB write is blocked; never replay a stale queue.
        pendingLock.lock()
        pendingUpdate = (snapshot, enabled)
        let needsScheduling = !updateScheduled
        updateScheduled = true
        pendingLock.unlock()
        if needsScheduling { queue.async { [self] in applyPendingUpdate() } }
    }

    /// Takes the most recent state from the bounded mailbox before writing to USB.
    private func applyPendingUpdate() {
        dispatchPrecondition(condition: .onQueue(queue))
        pendingLock.lock()
        let update = pendingUpdate
        pendingUpdate = nil
        updateScheduled = false
        pendingLock.unlock()
        guard let update else { return }
        let stateChanged = snapshot != update.snapshot
        let availabilityChanged = enabled != update.enabled
        guard stateChanged || availabilityChanged else { return }
        snapshot = update.snapshot
        enabled = update.enabled
        if enabled {
            if availabilityChanged {
                publishConnectionState(.waitingForDevice)
                beginDiscovery()
            }
            if stateChanged { transmitToConnectedDevices() }
        } else if availabilityChanged {
            transmitToConnectedDevices()
            endDiscovery()
            publishConnectionState(.disabled)
        }
    }

    /// Starts event-driven discovery of only the companion's vendor-defined HID usage.
    private func beginDiscovery() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard manager == nil else { return }
        managerGeneration &+= 1
        let candidate = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        let context = Unmanaged.passRetained(DiscoveryContext(transport: self, generation: managerGeneration))
        let retainedManager = Unmanaged.passRetained(candidate)
        IOHIDManagerSetDeviceMatching(candidate, [
            kIOHIDVendorIDKey: C.vendorID,
            kIOHIDProductIDKey: C.productID,
            kIOHIDDeviceUsagePageKey: C.usagePage,
            kIOHIDDeviceUsageKey: C.usage,
        ] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(candidate, { opaque, result, _, device in
            guard let opaque else { return }
            let context = Unmanaged<DiscoveryContext>.fromOpaque(opaque).takeUnretainedValue()
            context.transport?.attach(device, result: result, generation: context.generation)
        }, context.toOpaque())
        IOHIDManagerRegisterDeviceRemovalCallback(candidate, { opaque, _, _, device in
            guard let opaque else { return }
            let context = Unmanaged<DiscoveryContext>.fromOpaque(opaque).takeUnretainedValue()
            context.transport?.detach(device, generation: context.generation)
        }, context.toOpaque())
        IOHIDManagerSetDispatchQueue(candidate, queue)
        // IOKit requires retaining the manager and callback context until cancellation completes.
        IOHIDManagerSetCancelHandler(candidate) {
            context.release()
            retainedManager.release()
        }
        manager = candidate
        let result = IOHIDManagerOpen(candidate, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerActivate(candidate)
        guard result == kIOReturnSuccess else {
            logger.error("Companion discovery could not open: \(Self.errorCode(result), privacy: .public)")
            endDiscovery()
            publishConnectionState(.unavailable)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + C.heartbeatSeconds,
            repeating: C.heartbeatSeconds,
            leeway: .milliseconds(Int(C.heartbeatLeewaySeconds * 1_000))
        )
        timer.setEventHandler { [weak self] in self?.transmitToConnectedDevices() }
        heartbeat = timer
        timer.resume()
    }

    /// Opens only the matched HID interface with shared, nonexclusive ownership.
    ///
    /// Args:
    ///   device: IOKit device discovered by the exact VID, PID, and usage filter.
    ///   result: Enumeration callback status.
    ///   generation: Discovery incarnation that delivered this callback.
    private func attach(_ device: IOHIDDevice, result: IOReturn, generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard generation == managerGeneration, manager != nil, enabled,
              result == kIOReturnSuccess, devices[device] == nil,
              IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String == C.productName,
              IOHIDDeviceConformsTo(device, UInt32(C.usagePage), UInt32(C.usage)) else { return }
        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            logger.error("Companion HID could not open: \(Self.errorCode(openResult), privacy: .public)")
            if devices.isEmpty { publishConnectionState(.unavailable) }
            return
        }
        devices[device] = 0
        logger.info("Companion display connected")
        transmit(to: device)
    }

    /// Forgets a disconnected display; the next attachment receives the current snapshot.
    ///
    /// Args:
    ///   device: Removed HID interface.
    ///   generation: Discovery incarnation that delivered this callback.
    private func detach(_ device: IOHIDDevice, generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard generation == managerGeneration, devices.removeValue(forKey: device) != nil else { return }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        logger.info("Companion display disconnected")
        if devices.isEmpty { publishConnectionState(.waitingForDevice) }
    }

    /// Sends full state rather than replaying transitions, including during a heartbeat.
    private func transmitToConnectedDevices() {
        dispatchPrecondition(condition: .onQueue(queue))
        for device in Array(devices.keys) { transmit(to: device) }
    }

    /// Writes one report and stops retrying a failed interface after a bounded allowance.
    ///
    /// Args:
    ///   device: Nonexclusively opened HID interface belonging to this transport.
    private func transmit(to device: IOHIDDevice) {
        guard let previousFailures = devices[device] else { return }
        // A queued heartbeat or attachment must not revive listening after a newer stop.
        pendingLock.lock()
        let latest = pendingUpdate
        pendingLock.unlock()
        let reportSnapshot = latest?.snapshot ?? snapshot
        let reportEnabled = enabled && (latest?.enabled ?? true)
        if lastReportedSnapshot != reportSnapshot {
            stateRevision &+= 1
            lastReportedSnapshot = reportSnapshot
        }
        heartbeatSequence &+= 1
        let report = reportSnapshot.featureReport(
            enabled: reportEnabled, stateRevision: stateRevision, heartbeatSequence: heartbeatSequence
        )
        let result = report.withUnsafeBufferPointer { bytes in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(C.reportID), bytes.baseAddress!, bytes.count)
        }
        if result == kIOReturnSuccess {
            devices[device] = 0
            if reportEnabled { publishConnectionState(.connected) }
            return
        }
        let failures = previousFailures + 1
        devices[device] = failures
        if failures == 1 {
            logger.error("Companion state write failed: \(Self.errorCode(result), privacy: .public)")
        }
        if devices.values.allSatisfy({ $0 > 0 }) { publishConnectionState(.unavailable) }
        if failures >= C.maximumConsecutiveWriteFailures {
            devices.removeValue(forKey: device)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            logger.error("Companion display stopped after repeated write failures; reconnect the device to retry")
            if devices.isEmpty { publishConnectionState(.unavailable) }
        }
    }

    /// Stops heartbeats and releases HID ownership after all manager callbacks drain.
    private func endDiscovery() {
        dispatchPrecondition(condition: .onQueue(queue))
        heartbeat?.cancel()
        heartbeat = nil
        for device in devices.keys { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        devices.removeAll()
        guard let manager else { return }
        self.manager = nil
        managerGeneration &+= 1
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerCancel(manager)
    }

    /// Publishes changed transport status without exposing media or device identifiers.
    ///
    /// Args:
    ///   state: Discovery or connection outcome for the settings surface.
    private func publishConnectionState(_ state: HardwareCompanionConnectionState) {
        guard connectionState != state else { return }
        connectionState = state
        onConnectionState(state)
    }

    /// Formats IOKit's signed status as the documented hexadecimal return code.
    ///
    /// Args:
    ///   result: IOKit operation status.
    /// Returns:
    ///   A stable diagnostic code without recording user media or content.
    private static func errorCode(_ result: IOReturn) -> String {
        String(format: "0x%08x", UInt32(bitPattern: result))
    }
}
