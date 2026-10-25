import AppKit
import Foundation

final class CmuxDefaultReplyController: @unchecked Sendable {
    private static let defaultReply = "Go"
    private static let f20KeyCode: CGKeyCode = 0x5A

    private let defaultReplySender: (String) -> Void

    /// Creates a controller that submits existing input, using `Go` only for an empty field.
    ///
    /// Args:
    ///   replyInjector: Injector used by the default sender.
    ///   defaultReplySender: Optional sender override for a plain F20 action.
    init(
        replyInjector: CmuxDefaultReplyInjecting = BoyaButtonShortcutInjector(),
        defaultReplySender: ((String) -> Void)? = nil
    ) {
        self.defaultReplySender = defaultReplySender ?? { text in
            replyInjector.submit(reply: text)
            DebugFileLogger.log("CmuxDefaultReplyController: F20 smart submission requested")
        }
    }

    /// Keeps the voice-insertion callback compatible with the old controller API.
    ///
    /// Input contents are inspected at each press, not inferred from previous voice input.
    func markFocusedSurfaceUserInput() {}

    /// Handles a keyboard event from the global event tap.
    ///
    /// Args:
    ///   type: CoreGraphics event type.
    ///   event: Keyboard event to inspect.
    ///
    /// Returns:
    ///   `true` when MyType handled the event and it should be swallowed.
    func handleKeyboardEvent(type: CGEventType, event: CGEvent) -> Bool {
        guard type == .keyDown else { return false }
        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        guard Self.isF20Key(keyCode),
              Self.isPlainEvent(event) else {
            return false
        }

        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return true }
        defaultReplySender(Self.defaultReply)
        DebugFileLogger.log("CmuxDefaultReplyController: F20 queued smart submission")
        return true
    }

    /// Returns whether a key is F20.
    ///
    /// Args:
    ///   keyCode: CoreGraphics virtual key code.
    ///
    /// Returns:
    ///   `true` for F20.
    static func isF20Key(_ keyCode: CGKeyCode) -> Bool {
        keyCode == f20KeyCode
    }

    /// Returns whether a keyboard event has no user-facing modifiers.
    ///
    /// Args:
    ///   event: Keyboard event to inspect.
    ///
    /// Returns:
    ///   `true` when command/control/option/shift are all absent.
    static func isPlainEvent(_ event: CGEvent) -> Bool {
        event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }
}
