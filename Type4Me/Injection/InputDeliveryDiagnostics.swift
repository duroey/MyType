import Foundation
import os

/// Stores one bounded, content-free input diagnostic snapshot for the settings UI.
final class InputDeliveryDiagnostics: @unchecked Sendable {
    static let shared = InputDeliveryDiagnostics()

    enum FocusProof: String, Codable, Equatable, Sendable {
        case system, floatingPanel, frontmostFallback

        /// Converts only the resolver's fixed proof values.
        ///
        /// Args:
        ///   proof: Evidence used by the existing focus resolver.
        init(_ proof: FocusedInputResolver.Proof) {
            switch proof {
            case .system: self = .system
            case .floatingPanel: self = .floatingPanel
            case .frontmostFallback: self = .frontmostFallback
            }
        }
    }

    enum ControlRole: String, Codable, Equatable, Sendable {
        case textField = "AXTextField"
        case textArea = "AXTextArea"
        case comboBox = "AXComboBox"
        case searchField = "AXSearchField"
        case webArea = "AXWebArea"
        case group = "AXGroup"
        case button = "AXButton"
        case staticText = "AXStaticText"
        case window = "AXWindow"
        case menuItem = "AXMenuItem"
        case link = "AXLink"
        case image = "AXImage"
        case scrollArea = "AXScrollArea"
        case other, unknown

        /// Converts an AX role to a fixed allowlist without retaining arbitrary strings.
        ///
        /// Args:
        ///   value: Role metadata already read by the input path.
        init(whitelisting value: String?) {
            guard let value else {
                self = .unknown
                return
            }
            self = Self(rawValue: value) ?? .other
        }
    }

    enum DeliveryReason: String, Codable, Equatable, Sendable {
        /// Complete dispatch or verified insertion; this does not assert an editor receipt.
        case success
        case missingAX, postEventNotReady, noFocus, unsupported, secureInput
        case targetChanged, contextChanged, partiallyDispatched, uncertainDispatch
        case clipboardChanged, clipboardWriteFailed, clipboardBackupUnavailable, configurationInvalid, notDispatched

        fileprivate var isSpecificFailure: Bool { self != .success && self != .notDispatched }
    }

    enum FocusLookupSource: String, Codable, Equatable, Sendable {
        case system, application, window, descendant, floatingPanel, notification, click, none
    }

    enum FocusLookupFailure: String, Error, Codable, Equatable, Sendable {
        case none, noValue, unsupported, cannotComplete, deadlineExceeded
        case invalidElement, invalidValue, ambiguous, budgetExceeded, targetChanged, untrusted, failed

        /// Missing optional metadata is distinct from an interrupted or incomplete query.
        var isAbsent: Bool { self == .noValue || self == .unsupported }
    }

    /// Fixed query categories retained with the delivery, never with background polling.
    struct FocusLookupSnapshot: Codable, Equatable, Sendable {
        var source: FocusLookupSource = .none
        var failure: FocusLookupFailure = .none
        var activation: FocusAccessibilityActivation.Outcome = .notRequested
        var hasElement = false
    }

    struct ExternalFocusSnapshot: Codable, Equatable, Sendable {
        let recordedAt: Date
        let bundleIdentifier: String?
        let proof: FocusProof
        let role: ControlRole
        let isEditable: Bool?
        let isSecure: Bool?
    }

    struct DeliverySnapshot: Codable, Equatable, Sendable {
        let recordedAt: Date
        let reason: DeliveryReason
        var focusLookup: FocusLookupSnapshot?
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var lastExternalFocus: ExternalFocusSnapshot?
        var lastDelivery: DeliverySnapshot?
    }

    private static let maximumBundleIdentifierLength = 255
    private let ownBundleIdentifier: String?
    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    /// Creates an isolated diagnostic store without reading input contents or permissions.
    ///
    /// Args:
    ///   ownBundleIdentifier: App identity excluded from the external-focus snapshot.
    init(ownBundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        self.ownBundleIdentifier = ownBundleIdentifier
    }

    /// Returns the latest value snapshots without accessing applications or their controls.
    ///
    /// Returns:
    ///   At most one external focus and one delivery result, both containing only metadata.
    func snapshot() -> Snapshot {
        state.withLock { $0 }
    }

    /// Records approved metadata without letting this app's settings replace the external target.
    ///
    /// Args:
    ///   bundleIdentifier: Public application bundle identifier, never a window title or description.
    ///   proof: Fixed evidence category from focus resolution.
    ///   role: Allowlisted control role.
    ///   isEditable: Known editing capability, or nil when unavailable.
    ///   isSecure: Known secure-control classification, or nil when unavailable.
    func recordExternalFocus(
        bundleIdentifier: String?, proof: FocusProof, role: ControlRole,
        isEditable: Bool?, isSecure: Bool?
    ) {
        if let ownBundleIdentifier, bundleIdentifier == ownBundleIdentifier { return }
        let focus = ExternalFocusSnapshot(
            recordedAt: Date(), bundleIdentifier: Self.allowedBundleIdentifier(bundleIdentifier),
            proof: proof, role: role, isEditable: isEditable, isSecure: isSecure
        )
        state.withLock { $0.lastExternalFocus = focus }
    }

    /// Records one fixed result while optionally preserving the cause of a manual-paste fallback.
    ///
    /// Args:
    ///   reason: Content-free result category from the delivery attempt.
    ///   preservingSpecificFailure: Whether a generic copy must retain an existing precise failure.
    ///   focusLookup: Fixed lookup evidence from this delivery, not a later settings refresh.
    func recordDelivery(
        reason: DeliveryReason, preservingSpecificFailure: Bool = false,
        focusLookup: FocusLookupSnapshot? = nil
    ) {
        state.withLock { snapshot in
            if preservingSpecificFailure, snapshot.lastDelivery?.reason.isSpecificFailure == true { return }
            snapshot.lastDelivery = DeliverySnapshot(recordedAt: Date(), reason: reason, focusLookup: focusLookup)
        }
    }

    /// Keeps copied metadata bounded and limited to bundle-identifier characters.
    ///
    /// Args:
    ///   value: Public bundle identifier supplied by the application metadata API.
    ///
    /// Returns:
    ///   The identifier or nil when it contains arbitrary text or exceeds the bound.
    private static func allowedBundleIdentifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= maximumBundleIdentifierLength,
              value.unicodeScalars.allSatisfy({ scalar in
                  (48...57).contains(scalar.value) || (65...90).contains(scalar.value)
                      || (97...122).contains(scalar.value) || [45, 46, 95].contains(scalar.value)
              }) else { return nil }
        return value
    }
}
