import XCTest
@testable import Type4Me

final class TextInputControlEligibilityTests: XCTestCase {
    /// Standard text inputs remain usable without requiring an optional AXEditable flag.
    func testStandardTextRolesRemainEligible() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: nil, isEditable: nil
            ), .verifiableText)
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: true, isEditable: nil, metadataReadable: false
            ), .opaque)
        }
    }

    /// Secure, disabled, and explicitly noneditable controls never become recording destinations.
    func testProtectedAndDisabledMetadataAlwaysRejectsInput() {
        for role in ["AXTextField", "AXGroup"] {
            for subrole in ["AXSecureTextField", "PasswordField", "PASSWORD"] {
                XCTAssertEqual(TextInputControlEligibility.classify(
                    role: role, subrole: subrole, isEnabled: true, isEditable: true
                ), .blocked)
            }
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: false, isEditable: true
            ), .blocked)
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: true, isEditable: false
            ), .blocked)
        }
        XCTAssertEqual(TextInputControlEligibility.classify(
            role: "AXSecureTextField", subrole: nil, isEnabled: true, isEditable: true
        ), .blocked)
    }

    /// Group or web roles require explicit editing evidence rather than a text-like subrole.
    func testCustomControlsRequirePositiveEditableEvidence() {
        for role in ["AXGroup", "AXWebArea", "AXScrollArea"] {
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: "Text", isEnabled: true, isEditable: nil
            ), .blocked)
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: true, isEditable: true
            ), .opaque)
        }
    }

    /// A non-input role cannot be promoted by a generic editable flag or settable attributes.
    func testNonInputAndMissingRolesRemainBlocked() {
        for role in ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem",
                     "AXLink", "AXStaticText", "AXImage", "AXWindow"] {
            XCTAssertEqual(TextInputControlEligibility.classify(
                role: role, subrole: nil, isEnabled: true, isEditable: true
            ), .blocked)
        }
        XCTAssertEqual(TextInputControlEligibility.classify(
            role: nil, subrole: nil, isEnabled: true, isEditable: true
        ), .blocked)
    }
}
