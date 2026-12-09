import Foundation

/// Shares bounded focus recovery decisions between production AX reads and isolated checks.
enum FocusedInputRecovery {
    typealias Failure = InputDeliveryDiagnostics.FocusLookupFailure
    typealias Diagnostics = InputDeliveryDiagnostics.FocusLookupSnapshot

    enum FocusState: Equatable { case unfocused, eligible, blocked }

    enum ContainerKind: Equatable {
        case application, window, subtree

        init?(role: String?) {
            switch role {
            case "AXApplication": self = .application
            case "AXWindow": self = .window
            case "AXGroup", "AXScrollArea", "AXSplitGroup", "AXWebArea": self = .subtree
            default: return nil
            }
        }
    }

    /// A structural object can stand in for a focused editor inside it.
    static func acceptsContainerFallback(subrole: String?, isEnabled: Bool?, isEditable: Bool?) -> Bool {
        guard isEnabled != false, isEditable != true else { return false }
        return !TextInputControlEligibility.isProtectedRole(subrole)
    }

    /// Classifies an already focused control using the same metadata as ordinary focus.
    static func focusedState(role: String?, subrole: String?, isEnabled: Bool?, isEditable: Bool?) -> FocusState {
        let access = TextInputControlEligibility.classify(
            role: role, subrole: subrole, isEnabled: isEnabled, isEditable: isEditable
        )
        if access != .blocked { return .eligible }
        if ContainerKind(role: role) != nil,
           acceptsContainerFallback(subrole: subrole, isEnabled: isEnabled, isEditable: isEditable) {
            return .unfocused
        }
        return .blocked
    }

    struct Resolution<Node> {
        let element: Node?
        var diagnostics: Diagnostics
    }

    /// Finds a focused editor on the pointed element's path, without searching siblings.
    static func focusedAncestor<Node>(
        from element: Node, maximumDepth: Int,
        inspect: (Node) -> Result<FocusState, Failure>, parent: (Node) -> Node?
    ) -> Node? {
        guard maximumDepth >= 0 else { return nil }
        var current = element
        for depth in 0...maximumDepth {
            switch inspect(current) {
            case .success(.eligible):
                return current
            case .success(.unfocused):
                guard depth < maximumDepth, let next = parent(current) else { return nil }
                current = next
            case .success(.blocked), .failure:
                return nil
            }
        }
        return nil
    }

    /// Requests application accessibility only after a missing exact focus read.
    ///
    /// Args:
    ///   readApplication: Fresh application-level focused-element query.
    ///   activate: Bounded application accessibility request, never a focus-changing action.
    ///   recoverWindow: Bounded exact-focus recovery within the still-current window.
    ///   recoverContainer: Resolves a structural focus report inside its current window.
    /// Returns:
    ///   A concrete focused element or a content-free reason that recovery stopped.
    static func recover<Node>(
        readApplication: () -> Result<Node, Failure>,
        activate: () -> FocusAccessibilityActivation.Outcome,
        recoverWindow: () -> Resolution<Node>,
        recoverContainer: (Node) -> Resolution<Node>? = { _ in nil }
    ) -> Resolution<Node> {
        switch readApplication() {
        case .success(let element):
            return recoverContainer(element)
                ?? .init(element: element, diagnostics: .init(source: .application, hasElement: true))
        case .failure(let failure) where !failure.isAbsent:
            return .init(element: nil, diagnostics: .init(source: .application, failure: failure))
        case .failure: break
        }
        let activation = activate()
        switch readApplication() {
        case .success(let element):
            var resolution = recoverContainer(element)
                ?? .init(element: element, diagnostics: .init(source: .application, hasElement: true))
            resolution.diagnostics.activation = activation
            return resolution
        case .failure(let failure) where !failure.isAbsent:
            return .init(element: nil, diagnostics: .init(source: .application, failure: failure, activation: activation))
        case .failure: break
        }
        var resolution = recoverWindow()
        resolution.diagnostics.activation = activation
        return resolution
    }

    /// Searches metadata for a unique explicitly focused editor, never the first editable node.
    ///
    /// Args:
    ///   root: Current focused window or another proven search boundary.
    ///   maximumNodes: Maximum distinct nodes, including queued nodes.
    ///   maximumDepth: Maximum child depth; incomplete subtrees fail closed.
    ///   isExpired: Common deadline shared with every external read.
    ///   inspect: Focus and safe editing metadata, without values, titles or descriptions.
    ///   children: Bounded child query; the supplied count includes one overflow sentinel.
    ///   revalidate: Rechecks the exact candidate, its owner and the current window.
    /// Returns:
    ///   One freshly confirmed control or a fixed failure category.
    static func search<Node: Hashable>(
        root: Node, maximumNodes: Int, maximumDepth: Int,
        isExpired: () -> Bool,
        inspect: (Node) -> Result<FocusState, Failure>,
        children: (Node, Int) -> Result<[Node], Failure>,
        revalidate: (Node) -> Result<Bool, Failure>
    ) -> Result<Node, Failure> {
        guard maximumNodes > 0, maximumDepth >= 0 else { return .failure(.budgetExceeded) }
        var queue: [(Node, Int)] = [(root, 0)]
        var visited: Set<Node> = [root]
        var index = 0
        var candidate: Node?
        while index < queue.count {
            guard !isExpired() else { return .failure(.deadlineExceeded) }
            let (node, depth) = queue[index]
            index += 1
            switch inspect(node) {
            case .success(.eligible):
                guard candidate == nil else { return .failure(.ambiguous) }
                candidate = node
            case .success(.blocked): return .failure(.unsupported)
            case .success(.unfocused): break
            case .failure(let error): return .failure(error)
            }
            let remaining = maximumNodes - visited.count
            switch children(node, remaining + 1) {
            case .failure(let error): return .failure(error)
            case .success(let children):
                guard children.allSatisfy({ visited.contains($0) }) || depth < maximumDepth else {
                    return .failure(.budgetExceeded)
                }
                for child in children where !visited.contains(child) {
                    guard visited.count < maximumNodes else { return .failure(.budgetExceeded) }
                    visited.insert(child)
                    queue.append((child, depth + 1))
                }
            }
        }
        guard !isExpired() else { return .failure(.deadlineExceeded) }
        guard let candidate else { return .failure(.noValue) }
        switch revalidate(candidate) {
        case .success(true): return isExpired() ? .failure(.deadlineExceeded) : .success(candidate)
        case .success(false): return .failure(.targetChanged)
        case .failure(let error): return .failure(error)
        }
    }
}
