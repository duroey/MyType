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
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.usbState = state
            self.refreshConnectionState()
        }
    }
    private var usbState = HardwareCompanionConnectionState.disabled
    private var wirelessObserver: NSObjectProtocol?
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
        wirelessObserver = NotificationCenter.default.addObserver(forName: .petWirelessConnectionChanged,
            object: PetWirelessLink.shared, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshConnectionState() }
            }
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
        if let wirelessObserver { NotificationCenter.default.removeObserver(wirelessObserver) }
        wirelessObserver = nil
        preferenceObserver = nil
        terminationObserver = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        transport.update(snapshot: snapshot, enabled: false)
        PetWirelessLink.shared.update(snapshot: snapshot, enabled: false, pairedID: nil)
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
        let wireless = enabled && PetWirelessLink.isSelected
        transport.update(snapshot: snapshot, enabled: enabled && !wireless)
        PetWirelessLink.shared.update(snapshot: snapshot, enabled: wireless,
            pairedID: wireless ? UserDefaults.standard.string(forKey: PetWirelessPairing.deviceIDKey) : nil)
        refreshConnectionState()
    }

    /// Reports the selected transport even when both physical connections are present.
    private func refreshConnectionState() {
        let state: HardwareCompanionConnectionState
        if PetWirelessLink.isSelected {
            switch PetWirelessLink.shared.connectionStatus {
            case .off, .unpaired, .waiting: state = .waitingForDevice
            case .connected: state = .connected
            case .unavailable: state = .unavailable
            }
        } else { state = usbState }
        if connectionState != state { connectionState = state }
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
    private var pendingEvents = HardwareCompanionEventBuffer()
    private var acceptsEvents = false
    private var updateScheduled = false
    private var snapshot = HardwareCompanionSnapshot.resting
    private var enabled = false
    private var lastReportedSnapshot: HardwareCompanionSnapshot?
    private var stateRevision: UInt32 = 0
    private var heartbeatSequence: UInt32 = 0
    private var manager: IOHIDManager?
    private var managerGeneration: UInt64 = 0
    private struct DeviceState {
        var failures = 0
        var isOpen = true
        var retryAt: TimeInterval = 0
        var eventCursor: UInt64
    }
    private var devices: [IOHIDDevice: DeviceState] = [:]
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
        // Live state coalesces; distinct short events retain their identities separately.
        pendingLock.lock()
        pendingUpdate = (snapshot, enabled)
        let overflow = enabled && acceptsEvents
            ? pendingEvents.append(snapshot.activity, now: ProcessInfo.processInfo.systemUptime) : false
        if !enabled { pendingEvents.discardPending() }
        let needsScheduling = !updateScheduled
        updateScheduled = true
        pendingLock.unlock()
        if overflow { logger.warning("Companion event buffer reached its bounded capacity; oldest action retired") }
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
        let stateChanged = snapshot != update.snapshot.withoutEvent
        let availabilityChanged = enabled != update.enabled
        snapshot = update.snapshot.withoutEvent
        enabled = update.enabled
        if enabled {
            if availabilityChanged {
                publishConnectionState(.waitingForDevice)
                beginDiscovery()
            }
            // Events may differ even when the current lifecycle and Agent aggregate are identical.
            if stateChanged || !devices.isEmpty { transmitToConnectedDevices() }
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
            scheduleDiscoveryRetry()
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
        pendingLock.lock()
        let cursor = pendingEvents.newestOrdinal
        pendingLock.unlock()
        devices[device] = DeviceState(isOpen: openResult == kIOReturnSuccess, eventCursor: cursor)
        guard openResult == kIOReturnSuccess else {
            logger.error("Companion HID could not open: \(Self.errorCode(openResult), privacy: .public)")
            recordFailure(device, result: openResult)
            return
        }
        logger.info("Companion display connected")
        // Establish state first; an attachment never replays events from its offline interval.
        _ = transmit(to: device, occurrence: nil)
        synchronizeEventAdmission()
    }

    /// Forgets a disconnected display; the next attachment receives the current snapshot.
    ///
    /// Args:
    ///   device: Removed HID interface.
    ///   generation: Discovery incarnation that delivered this callback.
    private func detach(_ device: IOHIDDevice, generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard generation == managerGeneration, let removed = devices.removeValue(forKey: device) else { return }
        if removed.isOpen { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        logger.info("Companion display disconnected")
        if devices.isEmpty { publishConnectionState(.waitingForDevice) }
        synchronizeEventAdmission()
    }

    /// Sends full state rather than replaying transitions, including during a heartbeat.
    private func transmitToConnectedDevices() {
        dispatchPrecondition(condition: .onQueue(queue))
        var hasMore = false
        for device in Array(devices.keys) {
            guard recoverIfNeeded(device), let state = devices[device] else { continue }
            pendingLock.lock()
            let events = pendingEvents.pending(after: state.eventCursor, now: ProcessInfo.processInfo.systemUptime)
            pendingLock.unlock()
            if events.isEmpty { _ = transmit(to: device, occurrence: nil) }
            for entry in events {
                guard transmit(to: device, occurrence: entry.activity) else { break }
                devices[device]?.eventCursor = entry.ordinal
            }
            if let state = devices[device], state.failures == 0 {
                pendingLock.lock()
                hasMore = hasMore || !pendingEvents.pending(after: state.eventCursor,
                    now: ProcessInfo.processInfo.systemUptime, limit: 1).isEmpty
                pendingLock.unlock()
            }
        }
        if let cursor = devices.values.map(\.eventCursor).min() {
            pendingLock.lock()
            pendingEvents.acknowledge(through: cursor)
            pendingLock.unlock()
        }
        synchronizeEventAdmission()
        // Bounded batches let newer stop/recording snapshots run before the remaining events.
        if hasMore { queue.async { [weak self] in self?.transmitToConnectedDevices() } }
    }

    /// Writes one report; a failure retains its event identity for bounded retry.
    ///
    /// Args:
    ///   device: Nonexclusively opened HID interface belonging to this transport.
    ///   occurrence: One queued action, or nil for an eventless current-state heartbeat.
    /// Returns: Whether IOKit accepted this exact report.
    private func transmit(to device: IOHIDDevice, occurrence: CompanionActivity?) -> Bool {
        guard devices[device]?.isOpen == true else { return false }
        // A queued heartbeat or attachment must not revive listening after a newer stop.
        pendingLock.lock()
        let latest = pendingUpdate
        pendingLock.unlock()
        let liveSnapshot = (latest?.snapshot ?? snapshot).withoutEvent
        let reportSnapshot = occurrence.map { liveSnapshot.withActivity(liveSnapshot.activity?.carrying($0)) } ?? liveSnapshot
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
            devices[device]?.failures = 0
            devices[device]?.retryAt = 0
            if reportEnabled { publishConnectionState(.connected) }
            return true
        }
        recordFailure(device, result: result)
        return false
    }

    /// Retains a discovered interface for bounded retry instead of requiring a physical replug.
    /// Args:
    ///   device: Still-enumerated HID interface.
    ///   result: Failed open or report result.
    private func recordFailure(_ device: IOHIDDevice, result: IOReturn) {
        guard var state = devices[device] else { return }
        state.failures += 1
        let failures = state.failures
        state.retryAt = ProcessInfo.processInfo.systemUptime
            + min(C.maximumRetrySeconds, C.heartbeatSeconds * pow(2, Double(min(failures - 1, 4))))
        if failures == 1 {
            logger.error("Companion state write failed: \(Self.errorCode(result), privacy: .public)")
        }
        if failures >= C.maximumConsecutiveWriteFailures, state.isOpen {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            state.isOpen = false
        }
        devices[device] = state
        if devices.values.allSatisfy({ $0.failures > 0 }) { publishConnectionState(.unavailable) }
    }

    /// Reopens after backoff and sends an eventless baseline before accepting fresh occurrences.
    /// Args: device: Discovered interface, retained until its removal callback.
    /// Returns: Whether it is available for this queue turn.
    private func recoverIfNeeded(_ device: IOHIDDevice) -> Bool {
        guard var state = devices[device], ProcessInfo.processInfo.systemUptime >= state.retryAt else { return false }
        guard !state.isOpen else { return true }
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else { recordFailure(device, result: result); return false }
        pendingLock.lock()
        state.eventCursor = pendingEvents.newestOrdinal
        pendingLock.unlock()
        state.isOpen = true
        state.failures = 0
        devices[device] = state
        return transmit(to: device, occurrence: nil)
    }

    /// Queues actions only for live interfaces; offline state is restored without old motion.
    private func synchronizeEventAdmission() {
        pendingLock.lock()
        acceptsEvents = enabled && devices.values.contains { $0.isOpen }
        if !acceptsEvents { pendingEvents.discardPending() }
        pendingLock.unlock()
    }

    /// Retries failed discovery slowly, rejecting callbacks from an earlier enable lifecycle.
    private func scheduleDiscoveryRetry() {
        let generation = managerGeneration
        queue.asyncAfter(deadline: .now() + C.maximumRetrySeconds) { [weak self] in
            guard let self, self.enabled, self.manager == nil, self.managerGeneration == generation else { return }
            self.beginDiscovery()
        }
    }

    /// Stops heartbeats and releases HID ownership after all manager callbacks drain.
    private func endDiscovery() {
        dispatchPrecondition(condition: .onQueue(queue))
        heartbeat?.cancel()
        heartbeat = nil
        for (device, state) in devices where state.isOpen { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        devices.removeAll()
        synchronizeEventAdmission()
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
