import AudioToolbox
@preconcurrency import AVFoundation
import CoreAudio
import Foundation

enum AudioInputDeviceCategory: String, CaseIterable, Codable, Equatable {
    case bluetooth
    case builtIn
    case external
    case virtual
    case other

    var displayName: String {
        switch self {
        case .bluetooth:
            return L("蓝牙设备", "Bluetooth")
        case .builtIn:
            return L("内置麦克风", "Built-in")
        case .external:
            return L("外接/USB", "External/USB")
        case .virtual:
            return L("虚拟设备", "Virtual")
        case .other:
            return L("其他设备", "Other")
        }
    }
}

struct AudioInputDevice: Identifiable, Equatable {
    var id: String { uid }
    let uid: String
    let name: String
    let category: AudioInputDeviceCategory
}

enum AudioInputDevicePreferenceMode: String {
    case systemDefault
    case priority
}

enum AudioInputCaptureResolution: Equatable {
    case explicitDevice(uid: String)
    case systemDefault
    case unavailable
}

struct AudioInputDevicePreferenceEntry: Codable, Equatable, Identifiable {
    var id: String { uid }
    let uid: String
    let name: String
}

enum AudioInputDevicePreferenceStore {
    static let modeKey = "tf_microphonePreferenceMode"
    static let priorityEntriesKey = "tf_microphonePriorityEntries"

    static let selectedUIDKey = "tf_selectedMicrophoneUID"
    static let backupUIDKey = "tf_backupMicrophoneUID"
    private static let obsoleteSelectionModeKey = "tf_microphoneSelectionMode"
    private static let obsoletePriorityOrderKey = "tf_microphonePriorityOrder"

    static func migrateIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: modeKey) == nil {
            let storedEntries = priorityEntries(from: defaults.string(forKey: priorityEntriesKey))
            if !storedEntries.isEmpty {
                defaults.set(AudioInputDevicePreferenceMode.priority.rawValue, forKey: modeKey)
            } else {
                let legacyEntries = [
                    legacyEntry(forKey: selectedUIDKey),
                    legacyEntry(forKey: backupUIDKey),
                ].compactMap { $0 }

                if legacyEntries.isEmpty {
                    defaults.set(AudioInputDevicePreferenceMode.systemDefault.rawValue, forKey: modeKey)
                } else {
                    savePriorityEntries(legacyEntries)
                }
            }
        }

        for key in [selectedUIDKey, backupUIDKey, obsoleteSelectionModeKey, obsoletePriorityOrderKey]
            where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }

    /// Resolves an explicit source, respecting the companion requirement before ordinary priorities.
    ///
    /// Args:
    ///   devices: Current audio inventory.
    /// Returns:
    ///   Selected UID, or nil when no explicit source is available.
    static func resolvedDeviceUID(devices: [AudioInputDevice] = AudioInputDeviceDiscovery.availableInputDevices()) -> String? {
        if HardwareCompanionInputConfiguration.isEnabled() {
            return HardwareCompanionInputConfiguration.microphone(devices: devices)?.uid
        }
        return resolvedDevice(devices: devices)?.uid
    }

    /// Resolves the explicit source from the cached inventory without selecting a fallback.
    ///
    /// Returns:
    ///   The chosen UID, or nil; AudioCaptureEngine enforces missing companion failure.
    static func resolvedCachedDeviceUID() -> String? {
        let devices = cachedDevicesOrRefresh()
        if HardwareCompanionInputConfiguration.isEnabled() {
            return HardwareCompanionInputConfiguration.microphone(devices: devices)?.uid
        }
        return resolvedDevice(devices: devices)?.uid
    }

    /// Resolves the input policy used for capture. In priority mode, silently
    /// falling back to a Bluetooth system default can switch the headset to its
    /// low-bandwidth call profile and interrupt media playback, so that fallback
    /// is deliberately rejected unless the user explicitly follows the system.
    ///
    /// Args:
    ///   devices: Available audio inputs.
    ///   systemDefault: Ordinary default used only outside companion mode.
    /// Returns:
    ///   Explicit input, allowed ordinary default, or unavailable with no fallback.
    static func captureResolution(
        devices: [AudioInputDevice],
        systemDefault: AudioInputDevice?
    ) -> AudioInputCaptureResolution {
        if HardwareCompanionInputConfiguration.isEnabled() {
            guard let device = HardwareCompanionInputConfiguration.microphone(devices: devices) else {
                return .unavailable
            }
            return .explicitDevice(uid: device.uid)
        }
        guard mode() == .priority else { return .systemDefault }
        if let device = resolvedDevice(devices: devices) {
            return .explicitDevice(uid: device.uid)
        }
        guard systemDefault?.category != .bluetooth else { return .unavailable }
        return .systemDefault
    }

    static func cachedCaptureResolution() -> AudioInputCaptureResolution {
        var snapshot = AudioInputDeviceMonitor.shared.currentSnapshot()
        if snapshot.devices.isEmpty {
            AudioInputDeviceMonitor.shared.refreshSynchronously()
            snapshot = AudioInputDeviceMonitor.shared.currentSnapshot()
        }
        return captureResolution(
            devices: snapshot.devices,
            systemDefault: snapshot.systemDefaultInput
        )
    }

    static func mode() -> AudioInputDevicePreferenceMode {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: modeKey) == nil { migrateIfNeeded() }
        let rawValue = defaults.string(forKey: modeKey)
        return rawValue.flatMap(AudioInputDevicePreferenceMode.init(rawValue:)) ?? .systemDefault
    }

    static func priorityEntries() -> [AudioInputDevicePreferenceEntry] {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: modeKey) == nil { migrateIfNeeded() }
        return priorityEntries(from: defaults.string(forKey: priorityEntriesKey))
    }

    static func priorityEntries(from rawValue: String?) -> [AudioInputDevicePreferenceEntry] {
        guard let rawValue, !rawValue.isEmpty else { return [] }
        if let data = rawValue.data(using: .utf8),
           let entries = try? JSONDecoder().decode([AudioInputDevicePreferenceEntry].self, from: data) {
            return normalizedEntries(entries)
        }

        let legacyEntries = rawValue
            .split(separator: ",")
            .map { String($0) }
            .filter { !$0.isEmpty }
            .map { AudioInputDevicePreferenceEntry(uid: $0, name: $0) }
        return normalizedEntries(legacyEntries)
    }

    static func storageValue(for entries: [AudioInputDevicePreferenceEntry]) -> String {
        let normalized = normalizedEntries(entries)
        guard let data = try? JSONEncoder().encode(normalized) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func savePriorityEntries(_ entries: [AudioInputDevicePreferenceEntry]) {
        let normalized = normalizedEntries(entries)
        guard !normalized.isEmpty else {
            resetToSystemDefault(clearPriority: true)
            return
        }
        UserDefaults.standard.set(AudioInputDevicePreferenceMode.priority.rawValue, forKey: modeKey)
        UserDefaults.standard.set(storageValue(for: normalized), forKey: priorityEntriesKey)
        NotificationCenter.default.post(name: .audioInputDevicePreferenceDidChange, object: nil)
    }

    static func resetToSystemDefault(clearPriority: Bool = false) {
        UserDefaults.standard.set(AudioInputDevicePreferenceMode.systemDefault.rawValue, forKey: modeKey)
        if clearPriority {
            UserDefaults.standard.removeObject(forKey: priorityEntriesKey)
        }
        NotificationCenter.default.post(name: .audioInputDevicePreferenceDidChange, object: nil)
    }

    static func resolvedDevice(devices: [AudioInputDevice]) -> AudioInputDevice? {
        guard mode() == .priority else {
            return nil
        }
        return resolvedDevice(devices: devices, priorityEntries: priorityEntries())
    }

    static func resolvedDevice(
        devices: [AudioInputDevice],
        priorityEntries: [AudioInputDevicePreferenceEntry]
    ) -> AudioInputDevice? {
        for entry in normalizedEntries(priorityEntries) {
            if let device = devices.first(where: { $0.uid == entry.uid }) {
                return device
            }
        }
        return nil
    }

    /// The device Type4Me will use for the next recording. In priority mode,
    /// an unavailable preferred device may fall back to a non-Bluetooth system
    /// input, but never implicitly activates a Bluetooth headset microphone.
    ///
    /// Args:
    ///   devices: Available inputs.
    ///   systemDefault: Ordinary default used only outside companion mode.
    /// Returns:
    ///   The next selected input, or nil when the companion is unavailable.
    static func activeInputDevice(
        devices: [AudioInputDevice],
        systemDefault: AudioInputDevice?
    ) -> AudioInputDevice? {
        if HardwareCompanionInputConfiguration.isEnabled() {
            return HardwareCompanionInputConfiguration.microphone(devices: devices)
        }
        guard mode() == .priority else { return systemDefault }
        if let resolved = resolvedDevice(devices: devices, priorityEntries: priorityEntries()) {
            return resolved
        }
        guard systemDefault?.category != .bluetooth else { return nil }
        return systemDefault
    }

    /// Keep-alive is only useful for an actively selected Bluetooth microphone.
    /// Built-in, wired and USB microphones must not open the system-default
    /// Bluetooth input as a side effect.
    static func keepAliveInputDevice(
        devices: [AudioInputDevice],
        systemDefault: AudioInputDevice?
    ) -> AudioInputDevice? {
        let active = activeInputDevice(devices: devices, systemDefault: systemDefault)
        return active?.category == .bluetooth ? active : nil
    }

    static func cachedKeepAliveInputDevice() -> AudioInputDevice? {
        var snapshot = AudioInputDeviceMonitor.shared.currentSnapshot()
        if snapshot.devices.isEmpty {
            AudioInputDeviceMonitor.shared.refreshSynchronously()
            snapshot = AudioInputDeviceMonitor.shared.currentSnapshot()
        }
        return keepAliveInputDevice(
            devices: snapshot.devices,
            systemDefault: snapshot.systemDefaultInput
        )
    }

    static func activeCachedInputDevice() -> AudioInputDevice? {
        let snapshot = AudioInputDeviceMonitor.shared.currentSnapshot()
        return activeInputDevice(
            devices: snapshot.devices,
            systemDefault: snapshot.systemDefaultInput
        )
    }

    private static func cachedDevicesOrRefresh() -> [AudioInputDevice] {
        let cached = AudioInputDeviceMonitor.shared.currentDevices()
        if !cached.isEmpty {
            return cached
        }
        return AudioInputDeviceMonitor.shared.refreshSynchronously()
    }

    private static func legacyEntry(forKey key: String) -> AudioInputDevicePreferenceEntry? {
        guard let uid = UserDefaults.standard.string(forKey: key), !uid.isEmpty else {
            return nil
        }
        return AudioInputDevicePreferenceEntry(uid: uid, name: uid)
    }

    private static func normalizedEntries(_ entries: [AudioInputDevicePreferenceEntry]) -> [AudioInputDevicePreferenceEntry] {
        var seen = Set<String>()
        var result: [AudioInputDevicePreferenceEntry] = []
        for entry in entries {
            let uid = entry.uid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !uid.isEmpty, !seen.contains(uid) else { continue }
            seen.insert(uid)
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(AudioInputDevicePreferenceEntry(uid: uid, name: name.isEmpty ? uid : name))
        }
        return result
    }
}

enum AudioInputDeviceDiscovery {
    static func availableInputDevices() -> [AudioInputDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return discoverySession.devices.map {
            AudioInputDevice(
                uid: $0.uniqueID,
                name: $0.localizedName,
                category: category(for: $0)
            )
        }
    }

    /// Resolves the actual system default input from CoreAudio rather than
    /// inferring it from the list of available capture devices.
    static func systemDefaultInputDevice() -> AudioInputDevice? {
        guard let deviceID = defaultInputDeviceID(),
              let uid = deviceUID(deviceID),
              let name = deviceName(deviceID)
        else { return nil }
        return AudioInputDevice(
            uid: uid,
            name: name,
            category: category(
                forName: name,
                uid: uid,
                transportType: transportType(device: deviceID)
            )
        )
    }

    private static func category(for device: AVCaptureDevice) -> AudioInputDeviceCategory {
        let transport = coreAudioDeviceID(forUID: device.uniqueID).map { transportType(device: $0) }
        return category(forName: device.localizedName, uid: device.uniqueID, transportType: transport)
    }

    static func category(forName deviceName: String, uid: String, transportType: UInt32?) -> AudioInputDeviceCategory {
        let name = deviceName.lowercased()
        if name.contains("airpods") || name.contains("bluetooth") || name.contains("蓝牙") {
            return .bluetooth
        }

        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return .virtual
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire:
            return .external
        case .some:
            return .other
        case .none:
            if uid == "BuiltInMicrophoneDevice" || name.contains("macbook") || name.contains("内置") {
                return .builtIn
            }
            return .external
        }
    }

    private static func coreAudioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else {
            return nil
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        return deviceIDs.first { deviceUID($0) == uid }
    }

    private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var uid = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return uid as String
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var name = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return name as String
    }

    private static func transportType(device: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        guard status == noErr else { return 0 }
        return transport
    }
}

extension Notification.Name {
    static let audioInputDevicesDidChange = Notification.Name("Type4MeAudioInputDevicesDidChange")
    static let audioInputDevicePreferenceDidChange = Notification.Name(
        "Type4MeAudioInputDevicePreferenceDidChange"
    )
}

final class AudioInputDeviceMonitor {
    static let shared = AudioInputDeviceMonitor()

    private let queue = DispatchQueue(label: "com.type4me.audio.input-devices", qos: .utility)
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var started = false
    private var cachedSnapshot = Snapshot(devices: [], systemDefaultInput: nil)
    private var notificationPending = false

    struct Snapshot {
        let devices: [AudioInputDevice]
        let systemDefaultInput: AudioInputDevice?

        /// Compares input state without treating enumeration order as a device change.
        ///
        /// Args:
        ///   other: The snapshot to compare with this snapshot.
        ///
        /// Returns:
        ///   Whether the available inputs and system default are unchanged.
        func isEquivalent(to other: Snapshot) -> Bool {
            systemDefaultInput == other.systemDefaultInput
                && devices.sorted { $0.uid < $1.uid } == other.devices.sorted { $0.uid < $1.uid }
        }
    }

    /// Creates a monitor with an isolated notification center when needed.
    ///
    /// Args:
    ///   notificationCenter: Receives input changes after the cache is updated.
    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    func start() {
        guard !started else { return }
        started = true
        refreshSynchronously()
        addListener(selector: kAudioHardwarePropertyDevices)
        addListener(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    func currentDevices() -> [AudioInputDevice] {
        currentSnapshot().devices
    }

    /// Returns one consistent cached device list and default input under the cache lock.
    func currentSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return cachedSnapshot
    }

    /// Updates both input lists and publishes meaningful changes from every refresh path.
    ///
    /// Args:
    ///   devices: Currently available input devices.
    ///   systemDefaultInput: Current system input, or nil when unavailable.
    func replaceCachedDevices(
        _ devices: [AudioInputDevice],
        systemDefaultInput: AudioInputDevice?
    ) {
        updateCachedSnapshot { _ in
            Snapshot(devices: devices, systemDefaultInput: systemDefaultInput)
        }
    }

    /// Updates discovery results while retaining the latest known system default.
    ///
    /// Args:
    ///   devices: Inputs reported by a settings refresh or AVFoundation callback.
    func replaceCachedDevices(_ devices: [AudioInputDevice]) {
        updateCachedSnapshot { current in
            Snapshot(devices: devices, systemDefaultInput: current.systemDefaultInput)
        }
    }

    /// Atomically updates the cache and coalesces notifications on the main queue.
    ///
    /// Args:
    ///   update: Produces the next snapshot while the cache lock is held.
    private func updateCachedSnapshot(_ update: (Snapshot) -> Snapshot) {
        lock.lock()
        let next = update(cachedSnapshot)
        guard !cachedSnapshot.isEquivalent(to: next) else {
            lock.unlock()
            return
        }
        cachedSnapshot = next
        guard !notificationPending else {
            lock.unlock()
            return
        }
        notificationPending = true
        lock.unlock()

        // Every reader sees the new cache before the notification. Synchronous
        // refreshes must also update the app's effective-device baseline; otherwise
        // an unrelated CoreAudio callback can announce an old switch minutes later.
        DispatchQueue.main.async { [self] in
            lock.lock()
            notificationPending = false
            lock.unlock()
            notificationCenter.post(name: .audioInputDevicesDidChange, object: nil)
        }
    }

    private func addListener(selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue
        ) { _, _ in
            self.refreshAsynchronously()
        }
    }

    @discardableResult
    func refreshSynchronously() -> [AudioInputDevice] {
        let devices = AudioInputDeviceDiscovery.availableInputDevices()
        let systemDefaultInput = AudioInputDeviceDiscovery.systemDefaultInputDevice()
        replaceCachedDevices(devices, systemDefaultInput: systemDefaultInput)
        return devices
    }

    /// Refreshes on the audio event queue using the same change detection as UI refreshes.
    private func refreshAsynchronously() {
        refreshSynchronously()
    }
}
