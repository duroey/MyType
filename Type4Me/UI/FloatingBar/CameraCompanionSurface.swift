import AppKit
import Observation
import SwiftUI

/// A small, explicit count beside the puppy; its meaning never depends on color.
enum CameraCompanionBadge: Equatable {
    case none
    case quietCalibration(Int)
    case sessions(Int)

    /// Selects the same countdown or active-session total formerly shown in the status item.
    ///
    /// Args:
    ///   calibrationSeconds: Remaining seconds of the user's quiet calibration.
    ///   sessionCount: Number of working or actionable Agent conversations.
    /// Returns:
    ///   A countdown first, otherwise a positive session count or no badge.
    static func resolve(calibrationSeconds: Int, sessionCount: Int) -> Self {
        if calibrationSeconds > 0 { return .quietCalibration(calibrationSeconds) }
        if sessionCount > 0 { return .sessions(sessionCount) }
        return .none
    }

    var isVisible: Bool { self != .none }

    /// Formats the visible countdown or count without persisting translated text.
    ///
    /// Args:
    ///   language: Language currently selected in the application.
    /// Returns:
    ///   A compact localized label suitable for the adjacent count slot.
    func text(language: AppLanguage) -> String {
        switch self {
        case .none: return ""
        case .quietCalibration(let seconds): return language == .zh ? "\(seconds)秒" : "\(seconds)s"
        case .sessions(let count):
            let maximum = CameraCompanionSurfaceLayout.maximumDisplayedCount
            return count > maximum ? "\(maximum)+" : String(count)
        }
    }

    /// Describes the count using the language currently displayed by the application.
    ///
    /// Args:
    ///   language: Current product language.
    /// Returns:
    ///   A complete explanation without treating active work as unread messages.
    func accessibilityLabel(language: AppLanguage) -> String {
        switch self {
        case .none: return ""
        case .quietCalibration(let seconds):
            let unit = seconds == 1 ? "second" : "seconds"
            return language == .zh ? "安静校准，还剩 \(seconds) 秒" : "Quiet calibration: \(seconds) \(unit) remaining"
        case .sessions(let count):
            let noun = count == 1 ? "conversation" : "conversations"
            return language == .zh ? "\(count) 个 Agent 会话正在工作或待处理"
                : "\(count) Agent \(noun) working or needing attention"
        }
    }
}

/// Shares actual companion visibility so the original status item can remain a fallback.
@MainActor
@Observable
final class CameraCompanionControlState {
    static let shared = CameraCompanionControlState()
    private(set) var visibleFrame: NSRect?

    var isVisible: Bool { visibleFrame != nil }

    /// Publishes only changed on-screen puppy bounds, excluding its adjacent count.
    ///
    /// Args:
    ///   frame: Actual puppy bounds, or nil when no safe placement exists.
    func publish(frame: NSRect?) {
        if visibleFrame != frame { visibleFrame = frame }
    }
}

/// Keeps the gaze target stationary when an adjacent count appears or disappears.
enum CameraCompanionSurfaceLayout {
    static let maximumDisplayedCount = 99
    static let badgeSlotWidth: CGFloat = 24
    static let badgeFontSize: CGFloat = 9
    static let badgeHorizontalPadding: CGFloat = 3
    static let badgeVerticalPadding: CGFloat = 1

    /// Adds count space on the left while preserving the puppy's normal height.
    ///
    /// Args:
    ///   puppySize: Full or space-constrained character dimensions.
    ///   badge: Current semantic count.
    /// Returns:
    ///   The complete interactive panel's dimensions.
    static func panelSize(puppySize: NSSize, badge: CameraCompanionBadge) -> NSSize {
        NSSize(width: puppySize.width + (badge.isVisible ? badgeSlotWidth : 0), height: puppySize.height)
    }

    /// Removes the leading badge slot from the physical gaze and queue anchor.
    ///
    /// Args:
    ///   panelFrame: Complete panel bounds in screen coordinates.
    ///   badge: Count rendered in the panel.
    /// Returns:
    ///   Only the puppy's on-screen rectangle.
    static func puppyFrame(panelFrame: NSRect, badge: CameraCompanionBadge) -> NSRect {
        let leading = badge.isVisible ? badgeSlotWidth : 0
        return NSRect(x: panelFrame.minX + leading, y: panelFrame.minY,
                      width: max(0, panelFrame.width - leading), height: panelFrame.height)
    }
}

/// Hosts the existing native character and reuses the application's native menu.
struct CameraCompanionSurface: View {
    let puppy: CameraCompanionPuppyView
    let badge: CameraCompanionBadge
    let puppySize: NSSize
    let menu: AnyView
    let onBadgePress: () -> Void
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault

    var body: some View {
        let language = AppLanguage(rawValue: languageRaw) ?? .en
        HStack(spacing: 0) {
            if badge.isVisible {
                Text(badge.text(language: language))
                    .font(.system(size: CameraCompanionSurfaceLayout.badgeFontSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(.black)
                    .padding(.horizontal, CameraCompanionSurfaceLayout.badgeHorizontalPadding)
                    .padding(.vertical, CameraCompanionSurfaceLayout.badgeVerticalPadding)
                    .background(.white, in: Capsule())
                    .frame(width: CameraCompanionSurfaceLayout.badgeSlotWidth)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onBadgePress)
                    .help(badge.accessibilityLabel(language: language))
                    .accessibilityHidden(true)
            }
            NativePuppy(puppy: puppy)
                .frame(width: puppySize.width, height: puppySize.height)
        }
        .contextMenu { menu }
    }

    private struct NativePuppy: NSViewRepresentable {
        let puppy: CameraCompanionPuppyView

        /// Reuses the original layer-backed view without acquiring any devices.
        func makeNSView(context: Context) -> CameraCompanionPuppyView { puppy }

        /// Leaves semantic poses and animation ownership with the native controller.
        func updateNSView(_ nsView: CameraCompanionPuppyView, context: Context) {}
    }
}
