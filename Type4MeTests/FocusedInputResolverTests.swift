import XCTest
@testable import Type4Me

final class FocusedInputResolverTests: XCTestCase {
    private func focusedPanel() -> FocusedInputResolver.PanelEvidence {
        .init(
            ownerMatches: true, windowMatches: true, matchingWindowCount: 1,
            focusedWindowMatches: true, controlIsFocused: true, controlIsEditable: true,
            controlIsSecure: false, controlIsEnabled: true, controlIsInsideWindow: true,
            hitTestMatches: true
        )
    }

    func testInactivePanelCanOwnKeyboardFocusWithoutBeingTheFrontmostApp() {
        XCTAssertTrue(FocusedInputResolver.validatesPanel(focusedPanel()))
    }

    func testCachedBackgroundControlCannotBecomeTheDestination() {
        var evidence = focusedPanel()
        evidence.controlIsFocused = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        evidence = focusedPanel()
        evidence.hitTestMatches = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
    }

    func testPanelMustBelongToOneVisibleMatchingWindow() {
        for count in [0, 2] {
            var evidence = focusedPanel()
            evidence.matchingWindowCount = count
            XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        }
        var evidence = focusedPanel()
        evidence.windowMatches = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        evidence = focusedPanel()
        evidence.focusedWindowMatches = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
    }

    func testObscuredOutOfWindowOrWrongProcessControlIsRejected() {
        var evidence = focusedPanel()
        evidence.controlIsInsideWindow = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        evidence = focusedPanel()
        evidence.ownerMatches = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
    }

    func testSecureDisabledAndNoneditablePanelControlsAreRejected() {
        var evidence = focusedPanel()
        evidence.controlIsSecure = true
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        evidence = focusedPanel()
        evidence.controlIsEnabled = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
        evidence = focusedPanel()
        evidence.controlIsEditable = false
        XCTAssertFalse(FocusedInputResolver.validatesPanel(evidence))
    }

    func testLostPanelProofCannotFallBackToAnAppLevelGuess() {
        XCTAssertFalse(FocusedInputResolver.retainsDestination(
            originalProof: .floatingPanel, currentProof: .frontmostFallback,
            ownerMatches: true, originalHasElement: true, elementsMatch: true
        ))
    }

    func testSystemFocusCanConfirmTheSamePanelButNotAnotherControl() {
        XCTAssertTrue(FocusedInputResolver.retainsDestination(
            originalProof: .floatingPanel, currentProof: .system,
            ownerMatches: true, originalHasElement: true, elementsMatch: true
        ))
        XCTAssertFalse(FocusedInputResolver.retainsDestination(
            originalProof: .floatingPanel, currentProof: .system,
            ownerMatches: true, originalHasElement: true, elementsMatch: false
        ))
    }

    func testOpaqueNormalAppFallbackDoesNotAuthorizeAFloatingPanelOrDifferentApp() {
        XCTAssertTrue(FocusedInputResolver.retainsDestination(
            originalProof: .frontmostFallback, currentProof: .frontmostFallback,
            ownerMatches: true, originalHasElement: false, elementsMatch: false
        ))
        XCTAssertFalse(FocusedInputResolver.retainsDestination(
            originalProof: .frontmostFallback, currentProof: .floatingPanel,
            ownerMatches: true, originalHasElement: false, elementsMatch: false
        ))
        XCTAssertFalse(FocusedInputResolver.retainsDestination(
            originalProof: .frontmostFallback, currentProof: .frontmostFallback,
            ownerMatches: false, originalHasElement: false, elementsMatch: false
        ))
    }

    /// A temporary system-wide read failure can retain an exactly re-proven normal input.
    func testSystemReadFailureRevalidatesTheSameOwnerAndControl() {
        var fallbackCalls = 0
        XCTAssertTrue(FocusedInputResolver.revalidateDestination(
            originalProof: .system, originalHasElement: true,
            readSystemEvidence: { nil },
            resolveFallbackEvidence: {
                fallbackCalls += 1
                return .init(proof: .frontmostFallback, ownerMatches: true, elementsMatch: true)
            }
        ))
        XCTAssertEqual(fallbackCalls, 1)
    }

    /// Known focus changes cannot be replaced with a cached fallback even in the same app.
    func testKnownSystemFocusChangeNeverConsultsFallback() {
        XCTAssertFalse(FocusedInputResolver.revalidateDestination(
            originalProof: .system, originalHasElement: true,
            readSystemEvidence: {
                .init(proof: .system, ownerMatches: true, elementsMatch: false)
            },
            resolveFallbackEvidence: {
                XCTFail("A known different control must stop this delivery")
                return .init(proof: .frontmostFallback, ownerMatches: true, elementsMatch: true)
            }
        ))
    }

    func testSameOwnerSystemContainerCanRevalidateTheRecoveredEditor() {
        let system = FocusedInputResolver.RevalidationEvidence(
            proof: .system, ownerMatches: true, elementsMatch: false, representsContainer: true
        )
        for elementsMatch in [true, false] {
            XCTAssertEqual(FocusedInputResolver.revalidateDestination(
                originalProof: .frontmostFallback, originalHasElement: true,
                readSystemEvidence: { system },
                resolveFallbackEvidence: {
                    .init(proof: .frontmostFallback, ownerMatches: true, elementsMatch: elementsMatch)
                }
            ), elementsMatch)
        }
    }

    func testSystemContainerFromAnotherAppCannotRevalidateAnEditor() {
        XCTAssertFalse(FocusedInputResolver.revalidateDestination(
            originalProof: .frontmostFallback, originalHasElement: true,
            readSystemEvidence: {
                .init(proof: .system, ownerMatches: false, elementsMatch: false, representsContainer: true)
            },
            resolveFallbackEvidence: {
                XCTFail("Another app owns system focus")
                return .init(proof: .frontmostFallback, ownerMatches: true, elementsMatch: true)
            }
        ))
    }

    /// Re-resolution requires both the original process and the exact original control.
    func testFallbackRejectsAChangedOwnerOrControl() {
        for (ownerMatches, elementsMatch) in [(false, true), (true, false), (false, false)] {
            XCTAssertFalse(FocusedInputResolver.revalidateDestination(
                originalProof: .system, originalHasElement: true,
                readSystemEvidence: { nil },
                resolveFallbackEvidence: {
                    .init(proof: .frontmostFallback, ownerMatches: ownerMatches, elementsMatch: elementsMatch)
                }
            ))
        }
    }

    /// An ambiguous panel resolution cannot authorize normal-app input.
    func testAmbiguousFallbackResolutionDoesNotRetainFocus() {
        XCTAssertFalse(FocusedInputResolver.revalidateDestination(
            originalProof: .system, originalHasElement: true,
            readSystemEvidence: { nil }, resolveFallbackEvidence: { nil }
        ))
    }

    /// An inactive panel must retain its own independent proof rather than an app-level fallback.
    func testLostPanelSystemReadNeverUsesNormalAppFallback() {
        XCTAssertFalse(FocusedInputResolver.revalidateDestination(
            originalProof: .floatingPanel, originalHasElement: true,
            readSystemEvidence: { nil },
            resolveFallbackEvidence: {
                XCTFail("Inactive panel proof cannot be reconstructed from an ordinary app")
                return .init(proof: .frontmostFallback, ownerMatches: true, elementsMatch: true)
            }
        ))
    }
}
