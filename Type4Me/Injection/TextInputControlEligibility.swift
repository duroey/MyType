import Foundation

/// Shares metadata-only input eligibility between automatic starts and text delivery.
enum TextInputControlEligibility {
    enum Access: Equatable, Sendable {
        case blocked
        case opaque
        case verifiableText
    }

    static func isProtectedRole(_ role: String?) -> Bool {
        role?.localizedCaseInsensitiveContains("secure") == true
            || role?.localizedCaseInsensitiveContains("password") == true
    }

    /// Requires a text role or explicit editing evidence before a control can accept dictation.
    ///
    /// Args:
    ///   role: Accessibility role exposed by the exact focused control.
    ///   subrole: Optional subrole used to reject protected inputs.
    ///   isEnabled: Explicit false rejects an otherwise editable control.
    ///   isEditable: Explicit false rejects every role; true is required for custom editors.
    ///   metadataReadable: Whether role and optional security metadata were read reliably.
    /// Returns:
    ///   Blocked, an opaque editor, or a standard input eligible for temporary value verification.
    static func classify(
        role: String?, subrole: String?, isEnabled: Bool?, isEditable: Bool?, metadataReadable: Bool = true
    ) -> Access {
        guard !isProtectedRole(role), !isProtectedRole(subrole),
              isEnabled != false, isEditable != false else { return .blocked }
        guard let role, ![
            "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem",
            "AXLink", "AXStaticText", "AXImage", "AXWindow"
        ].contains(role) else { return .blocked }
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) {
            return metadataReadable ? .verifiableText : .opaque
        }
        return isEditable == true ? .opaque : .blocked
    }
}
