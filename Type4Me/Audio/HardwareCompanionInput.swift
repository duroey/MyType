@preconcurrency import AVFoundation
import Foundation

/// Centralizes the opt-in hardware source without changing the ordinary input policy.
enum HardwareCompanionInputConfiguration {
    static let enabledKey = "tf_hardwareCompanionEnabled"
    static let microphoneUIDKey = "tf_hardwareCompanionMicrophoneUID"
    static let cameraUIDKey = "tf_hardwareCompanionCameraUID"
    static let productName = "MyType Companion"
    static let inputKindUserInfoKey = "inputKind"
    static let microphoneInputKind = "microphone"

    /// Identifies the authenticated physical Pet without pretending it is an AVFoundation device.
    static var wirelessMicrophoneUID: String? {
        PetWirelessLink.shared.sourceIdentity.map { "pet-wifi:\($0):microphone" }
    }

    /// Returns the current camera source identity for source-change cancellation.
    /// Returns: Authenticated wireless identity, actual USB/default UID, or nil while unavailable.
    static func cameraIdentity() -> String? {
        if PetWirelessLink.isSelected {
            return PetWirelessLink.shared.sourceIdentity.map { "pet-wifi:\($0):camera" }
        }
        return camera()?.uniqueID
    }

    struct Candidate: Equatable, Sendable {
        let uid: String
        let name: String
    }

    /// Reads the explicit opt-in; absence never enables hardware capture.
    ///
    /// Args:
    ///   defaults: Preference store containing the companion setting.
    /// Returns:
    ///   Whether capture must exclusively use companion inputs.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Matches the USB product name and its named audio/video functions.
    ///
    /// Args:
    ///   name: Device display name supplied by AVFoundation.
    /// Returns:
    ///   True for the product itself or a space-separated function suffix.
    static func matchesProductName(_ name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.compare(productName, options: .caseInsensitive) == .orderedSame
            || normalized.range(of: productName + " ", options: [.anchored, .caseInsensitive]) != nil
    }

    /// Selects a remembered matching input or one unambiguous replacement.
    ///
    /// Args:
    ///   candidates: Discovered inputs, without opening a capture session.
    ///   rememberedUID: Previously selected companion function, if any.
    /// Returns:
    ///   A matching input; missing or ambiguous hardware is unavailable.
    static func selectCandidate(from candidates: [Candidate], rememberedUID: String?) -> Candidate? {
        let matching = candidates.filter { matchesProductName($0.name) }
        if let rememberedUID, let remembered = matching.first(where: { $0.uid == rememberedUID }) {
            return remembered
        }
        return matching.count == 1 ? matching[0] : nil
    }

    /// Resolves only companion microphones and remembers a successful selection.
    ///
    /// Args:
    ///   devices: Audio inventory; the system default is deliberately irrelevant.
    ///   defaults: Store for the opt-in and companion microphone UID.
    /// Returns:
    ///   The selected companion microphone, or nil while disabled/unavailable.
    static func microphone(
        devices: [AudioInputDevice], defaults: UserDefaults = .standard
    ) -> AudioInputDevice? {
        guard isEnabled(defaults: defaults) else { return nil }
        // A supplied preference suite has no ownership of the live application transport.
        if defaults === UserDefaults.standard, PetWirelessLink.isSelected {
            guard PetWirelessLink.shared.isConnected, let uid = wirelessMicrophoneUID else { return nil }
            return AudioInputDevice(uid: uid, name: L("MyType 伴侣（无线）", "MyType Companion (Wi-Fi)"),
                                    category: .other)
        }
        guard let selected = selectCandidate(
                from: devices.filter { $0.category == .external }.map { Candidate(uid: $0.uid, name: $0.name) },
                rememberedUID: defaults.string(forKey: microphoneUIDKey)
              ) else { return nil }
        remember(selected.uid, forKey: microphoneUIDKey, defaults: defaults)
        return devices.first { $0.uid == selected.uid }
    }

    /// Resolves the camera for the current mode without starting it or requesting permission.
    ///
    /// Returns:
    ///   The explicit companion camera when enabled, otherwise the existing default.
    static func camera() -> AVCaptureDevice? {
        guard !PetWirelessLink.isSelected else { return nil }
        guard isEnabled() else { return AVCaptureDevice.default(for: .video) }
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video, position: .unspecified
        ).devices
        guard let selected = selectCandidate(
            from: devices.map { Candidate(uid: $0.uniqueID, name: $0.localizedName) },
            rememberedUID: UserDefaults.standard.string(forKey: cameraUIDKey)
        ) else { return nil }
        remember(selected.uid, forKey: cameraUIDKey, defaults: .standard)
        return devices.first { $0.uniqueID == selected.uid }
    }

    /// Avoids redundant preference notifications while retaining a stable device identity.
    ///
    /// Args:
    ///   uid: Selected companion function UID.
    ///   key: Dedicated companion preference key.
    ///   defaults: Preference store to update after successful discovery.
    private static func remember(_ uid: String, forKey key: String, defaults: UserDefaults) {
        if defaults.string(forKey: key) != uid { defaults.set(uid, forKey: key) }
    }
}

extension Notification.Name {
    /// Sent only for an unexpected failure of a currently owned companion capture.
    static let hardwareCompanionInputUnavailable = Notification.Name("MyTypeHardwareCompanionInputUnavailable")
}
