import XCTest
@testable import Type4Me

final class FocusedInputRecoveryTests: XCTestCase {
    typealias Failure = InputDeliveryDiagnostics.FocusLookupFailure

    /// A foreground editable-looking node does not replace a missing focused control.
    func testUnfocusedEditableNodesCannotAuthorizeDelivery() {
        let result = search(states: [0: .unfocused, 1: .unfocused], edges: [0: [1]])
        XCTAssertEqual(try? result.get(), nil)
        XCTAssertEqual(result.failure, .noValue)
    }

    /// The search passes earlier editable-looking nodes to find the actual focused node.
    func testSearchSelectsOnlyTheExplicitFocusedCandidate() {
        let result = search(states: [0: .unfocused, 1: .unfocused, 2: .eligible], edges: [0: [1, 2]])
        XCTAssertEqual(try? result.get(), 2)
    }

    /// Ambiguous, protected or disabled focused controls never produce a target.
    func testAmbiguousAndBlockedFocusFailClosed() {
        XCTAssertEqual(search(states: [0: .unfocused, 1: .eligible, 2: .eligible], edges: [0: [1, 2]]).failure, .ambiguous)
        XCTAssertEqual(search(states: [0: .unfocused, 1: .blocked], edges: [0: [1]]).failure, .unsupported)
    }

    /// A partial tree cannot establish uniqueness, even when one candidate was found.
    func testNodeAndDepthBudgetsCannotReturnAnEarlyCandidate() {
        XCTAssertEqual(search(states: [0: .unfocused, 1: .eligible], edges: [0: [1, 2]], maxNodes: 2).failure, .budgetExceeded)
        XCTAssertEqual(search(states: [0: .unfocused, 1: .eligible], edges: [0: [1], 1: [2]], maxDepth: 1).failure, .budgetExceeded)
    }

    /// Expiration and unreadable subtrees preserve their cause instead of guessing.
    func testDeadlineAndReadFailureAreDistinctFromNoFocus() {
        let expired = FocusedInputRecovery.search(
            root: 0, maximumNodes: 4, maximumDepth: 4, isExpired: { true },
            inspect: { _ in .success(.eligible) }, children: { _, _ in .success([]) },
            revalidate: { _ in .success(true) }
        )
        XCTAssertEqual(expired.failure, .deadlineExceeded)
        let failed = FocusedInputRecovery.search(
            root: 0, maximumNodes: 4, maximumDepth: 4, isExpired: { false },
            inspect: { _ in .success(.eligible) }, children: { _, _ in .failure(.cannotComplete) },
            revalidate: { _ in .success(true) }
        )
        XCTAssertEqual(failed.failure, .cannotComplete)
    }

    /// Duplicate references and cycles do not manufacture multiple focus candidates.
    func testCyclesAreBoundedAndDuplicateNodesAreNotAmbiguous() {
        XCTAssertEqual(try? search(states: [0: .unfocused, 1: .eligible], edges: [0: [1, 1], 1: [0]]).get(), 1)
    }

    /// Same-app control changes or a changed window invalidate a recovered candidate.
    func testCandidateMustStillBeCurrentAfterTheSearch() {
        XCTAssertEqual(search(states: [0: .unfocused, 1: .eligible], edges: [0: [1]], revalidated: false).failure, .targetChanged)
    }

    /// A node from another process or window interrupts the real search path.
    func testWrongOwnerOrWindowCannotBeSkippedForAnotherCandidate() {
        let result = FocusedInputRecovery.search(
            root: 0, maximumNodes: 4, maximumDepth: 4, isExpired: { false },
            inspect: { node in node == 1 ? .failure(.targetChanged) : .success(.unfocused) },
            children: { node, _ in .success(node == 0 ? [1, 2] : []) },
            revalidate: { _ in XCTFail("No candidate may survive an ownership mismatch"); return .success(true) }
        )
        XCTAssertEqual(result.failure, .targetChanged)
    }

    func testClickedChildCanIdentifyItsFocusedEditor() {
        let editor = FocusedInputRecovery.focusedAncestor(
            from: 0, maximumDepth: 2,
            inspect: { .success($0 == 1 ? .eligible : .unfocused) },
            parent: { $0 == 0 ? 1 : nil }
        )
        XCTAssertEqual(editor, 1)
    }

    func testClickWithoutKeyboardFocusCannotIdentifyAnEditor() {
        let editor = FocusedInputRecovery.focusedAncestor(
            from: 0, maximumDepth: 2, inspect: { _ in .success(.unfocused) },
            parent: { $0 == 0 ? 1 : nil }
        )
        XCTAssertNil(editor)
    }

    func testClickRecoveryCannotClimbPastUnsafeOrUnreadableControl() {
        let states: [Result<FocusedInputRecovery.FocusState, Failure>] = [.success(.blocked), .failure(.targetChanged)]
        for state in states {
            XCTAssertNil(FocusedInputRecovery.focusedAncestor(
                from: 0, maximumDepth: 2, inspect: { _ in state },
                parent: { _ in XCTFail("Unsafe evidence must stop traversal"); return 1 }
            ))
        }
    }

    func testClickRecoveryStopsAtItsDepthLimit() {
        XCTAssertNil(FocusedInputRecovery.focusedAncestor(
            from: 0, maximumDepth: 1, inspect: { .success($0 == 2 ? .eligible : .unfocused) },
            parent: { $0 + 1 }
        ))
    }

    /// Existing application focus requires no accessibility flag or tree search.
    func testDirectFocusDoesNotActivateOrScan() {
        let resolution = FocusedInputRecovery.recover(
            readApplication: { .success(7) },
            activate: { XCTFail("Direct focus must not request activation"); return .enabled },
            recoverWindow: { XCTFail("Direct focus must not scan the tree"); return .init(element: nil, diagnostics: .init()) }
        )
        XCTAssertEqual(resolution.element, 7)
        XCTAssertEqual(resolution.diagnostics.source, .application)
        XCTAssertEqual(resolution.diagnostics.activation, .notRequested)
    }

    func testApplicationFocusContainerUsesItsBoundedRecovery() {
        let editors: [Int?] = [8, nil]
        for editor in editors {
            let resolution = FocusedInputRecovery.recover(
                readApplication: { .success(7) },
                activate: {
                    XCTFail("A container already supplies the recovery boundary")
                    return .enabled
                },
                recoverWindow: {
                    XCTFail("Recovery must stay inside the reported container")
                    return .init(element: nil, diagnostics: .init())
                },
                recoverContainer: { container in
                    XCTAssertEqual(container, 7)
                    return .init(element: editor, diagnostics: .init(source: .descendant, hasElement: editor != nil))
                }
            )
            XCTAssertEqual(resolution.element, editor)
            XCTAssertEqual(resolution.diagnostics.source, .descendant)
            XCTAssertEqual(resolution.diagnostics.activation, .notRequested)
        }
    }

    func testStructuralFocusDoesNotSubstituteForAnEditor() {
        XCTAssertEqual(FocusedInputRecovery.ContainerKind(role: "AXWindow"), .window)
        XCTAssertEqual(FocusedInputRecovery.ContainerKind(role: "AXGroup"), .subtree)
        XCTAssertNil(FocusedInputRecovery.ContainerKind(role: "AXTextArea"))
        XCTAssertNil(FocusedInputRecovery.ContainerKind(role: "AXButton"))
        XCTAssertTrue(FocusedInputRecovery.acceptsContainerFallback(subrole: nil, isEnabled: nil, isEditable: false))
        XCTAssertFalse(FocusedInputRecovery.acceptsContainerFallback(subrole: nil, isEnabled: true, isEditable: true))
        XCTAssertFalse(FocusedInputRecovery.acceptsContainerFallback(
            subrole: "AXSecureTextField", isEnabled: true, isEditable: nil
        ))
    }

    func testFocusedEditorWithOptionalMetadataStillRequiresAnEligibleRole() {
        XCTAssertEqual(FocusedInputRecovery.focusedState(
            role: "AXTextArea", subrole: nil, isEnabled: nil, isEditable: nil
        ), .eligible)
        XCTAssertEqual(FocusedInputRecovery.focusedState(
            role: "AXTextArea", subrole: nil, isEnabled: false, isEditable: nil
        ), .blocked)
        XCTAssertEqual(FocusedInputRecovery.focusedState(
            role: "AXTextField", subrole: "AXSecureTextField", isEnabled: true, isEditable: nil
        ), .blocked)
        XCTAssertEqual(FocusedInputRecovery.focusedState(
            role: "AXGroup", subrole: nil, isEnabled: true, isEditable: false
        ), .unfocused)
        XCTAssertEqual(FocusedInputRecovery.focusedState(
            role: "AXButton", subrole: nil, isEnabled: true, isEditable: nil
        ), .blocked)
    }

    /// The same production recovery path re-reads focus after the official app flag.
    func testActivationRequiresAFreshConcreteFocusRead() {
        var reads = 0
        let resolution = FocusedInputRecovery.recover(
            readApplication: { reads += 1; return reads == 1 ? .failure(.noValue) : .success(8) },
            activate: { .enabled },
            recoverWindow: { XCTFail("The app already exposed focus"); return .init(element: nil, diagnostics: .init()) }
        )
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(resolution.element, 8)
        XCTAssertTrue(resolution.diagnostics.hasElement)
        XCTAssertEqual(resolution.diagnostics.activation, .enabled)
    }

    /// Setting the flag alone cannot turn a nil or unfocused candidate into input proof.
    func testActivationSuccessWithMissingFocusStillCannotDispatch() {
        let resolution: FocusedInputRecovery.Resolution<Int> = FocusedInputRecovery.recover(
            readApplication: { .failure(.noValue) }, activate: { .enabled },
            recoverWindow: { .init(element: nil, diagnostics: .init(source: .descendant, failure: .noValue)) }
        )
        XCTAssertNil(resolution.element)
        XCTAssertFalse(resolution.diagnostics.hasElement)
        XCTAssertEqual(resolution.diagnostics.failure, .noValue)
    }

    /// Messaging failures remain distinguishable and do not initiate extra AX work.
    func testCannotCompleteDoesNotBecomeNoValue() {
        let resolution: FocusedInputRecovery.Resolution<Int> = FocusedInputRecovery.recover(
            readApplication: { .failure(.cannotComplete) },
            activate: { XCTFail("A failed query must not spawn more requests"); return .enabled },
            recoverWindow: { XCTFail("A failed query must stop recovery"); return .init(element: nil, diagnostics: .init()) }
        )
        XCTAssertEqual(resolution.diagnostics.failure, .cannotComplete)
    }

    /// Builds a fake AX tree without reading or writing any application or clipboard.
    private func search(
        states: [Int: FocusedInputRecovery.FocusState], edges: [Int: [Int]],
        maxNodes: Int = 16, maxDepth: Int = 4, revalidated: Bool = true
    ) -> Result<Int, Failure> {
        FocusedInputRecovery.search(
            root: 0, maximumNodes: maxNodes, maximumDepth: maxDepth, isExpired: { false },
            inspect: { .success(states[$0] ?? .unfocused) },
            children: { node, _ in .success(edges[node] ?? []) },
            revalidate: { _ in .success(revalidated) }
        )
    }
}

private extension Result where Failure == InputDeliveryDiagnostics.FocusLookupFailure {
    /// Exposes a fixed failure category without logging fake or real control contents.
    var failure: Failure? { if case .failure(let error) = self { return error }; return nil }
}
