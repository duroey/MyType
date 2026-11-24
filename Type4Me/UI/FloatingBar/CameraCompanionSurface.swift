import AppKit
import Observation
import SwiftUI

/// A small, explicit count beside the puppy; its meaning never depends on color.
enum CameraCompanionBadge: Equatable {
    case none
    case quietCalibration(TimeInterval)
    case quietCalibrationPaused(NoiseFloorCalibrationPauseReason)
    case sessions(Int)
    case agent(Int)

    /// Selects the same countdown or active-session total formerly shown in the status item.
    ///
    /// Args:
    ///   calibrationSeconds: Remaining seconds of the user's quiet calibration.
    ///   sessionCount: Number of working or actionable Agent conversations.
    ///   agentEngaged: Whether the current captured sentence uses an Agent mode.
    ///   calibrationPauseReason: Why an unfinished calibration is waiting for usable audio.
    /// Returns:
    ///   Calibration guidance first, then Agent mode, otherwise a positive session count or no badge.
    static func resolve(calibrationSeconds: TimeInterval, sessionCount: Int, agentEngaged: Bool = false,
                        calibrationPauseReason: NoiseFloorCalibrationPauseReason? = nil) -> Self {
        if calibrationSeconds > 0 {
            if let calibrationPauseReason { return .quietCalibrationPaused(calibrationPauseReason) }
            return .quietCalibration(calibrationSeconds)
        }
        if agentEngaged { return .agent(max(0, sessionCount)) }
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
        case .quietCalibration(let seconds):
            let text = NoiseFloorCalibrationConfiguration.formattedSeconds(seconds)
            return language == .zh ? "\(text)秒" : "\(text)s"
        case .quietCalibrationPaused(.speech): return language == .zh ? "安静" : "Quiet"
        case .quietCalibrationPaused(.audioUnavailable): return language == .zh ? "等待" : "Wait"
        case .sessions(let count):
            let maximum = CameraCompanionSurfaceLayout.maximumDisplayedCount
            return count > maximum ? "\(maximum)+" : String(count)
        case .agent(let count):
            guard count > 0 else { return "Agent" }
            return "Agent · \(CameraCompanionBadge.sessions(count).text(language: language))"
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
            let text = NoiseFloorCalibrationConfiguration.formattedSeconds(seconds)
            return language == .zh ? "安静校准，还剩 \(text) 秒" : "Quiet calibration: \(text) \(unit) remaining"
        case .quietCalibrationPaused(let reason):
            return reason.message(english: language == .en)
        case .sessions(let count):
            let noun = count == 1 ? "conversation" : "conversations"
            return language == .zh ? "\(count) 个 Agent 会话正在工作或待处理"
                : "\(count) Agent \(noun) working or needing attention"
        case .agent(let count):
            let mode = language == .zh ? "Agent 模式" : "Agent mode"
            guard count > 0 else { return mode }
            return "\(mode). \(CameraCompanionBadge.sessions(count).accessibilityLabel(language: language))"
        }
    }
}

/// Shares actual companion visibility so the original status item can remain a fallback.
@MainActor
@Observable
final class CameraCompanionControlState {
    static let shared = CameraCompanionControlState()
    private(set) var visibleFrame: NSRect?
    private(set) var statusBadge = CameraCompanionBadge.none
    private(set) var displaysStatus = true

    var isVisible: Bool { visibleFrame != nil }

    /// Publishes only changed on-screen puppy bounds, excluding its adjacent count.
    ///
    /// Args:
    ///   frame: Actual puppy bounds, or nil when no safe placement exists.
    ///   statusBadge: Desired mode or count, retained for the original status-item fallback.
    ///   displayedBadge: Status that fits beside the character without moving it.
    func publish(frame: NSRect?, statusBadge: CameraCompanionBadge = .none,
                 displayedBadge: CameraCompanionBadge = .none) {
        if visibleFrame != frame { visibleFrame = frame }
        if self.statusBadge != statusBadge { self.statusBadge = statusBadge }
        let represented = statusBadge == displayedBadge
        if displaysStatus != represented { displaysStatus = represented }
    }
}

/// Keeps the character stationary when an adjacent count appears or disappears.
enum CameraCompanionSurfaceLayout {
    static let maximumDisplayedCount = 99
    static let badgeSlotWidth: CGFloat = 24
    static let calibrationBadgeSlotWidth: CGFloat = 32
    static let calibrationPauseBadgeSlotWidth: CGFloat = 36
    static let agentBadgeSlotWidth: CGFloat = 52
    static let badgeFontSize: CGFloat = 9
    static let badgeHorizontalPadding: CGFloat = 3
    static let badgeVerticalPadding: CGFloat = 1
    static let badgeMinimumScale = 0.75

    /// Reserves readable status words without changing the character's bounds.
    ///
    /// Args:
    ///   badge: Visible mode, count or countdown.
    /// Returns:
    ///   The leading status width, or zero when no status is shown.
    static func statusWidth(for badge: CameraCompanionBadge) -> CGFloat {
        if case .agent = badge { return agentBadgeSlotWidth }
        if case .quietCalibration = badge { return calibrationBadgeSlotWidth }
        if case .quietCalibrationPaused = badge { return calibrationPauseBadgeSlotWidth }
        return badge.isVisible ? badgeSlotWidth : 0
    }

    /// Adds count space on the left while preserving the puppy's normal height.
    ///
    /// Args:
    ///   puppySize: Full or space-constrained character dimensions.
    ///   badge: Current semantic count.
    /// Returns:
    ///   The complete interactive panel's dimensions.
    static func panelSize(puppySize: NSSize, badge: CameraCompanionBadge) -> NSSize {
        NSSize(width: puppySize.width + statusWidth(for: badge), height: puppySize.height)
    }

    /// Removes the leading badge slot from the physical character's bounds.
    ///
    /// Args:
    ///   panelFrame: Complete panel bounds in screen coordinates.
    ///   badge: Count rendered in the panel.
    /// Returns:
    ///   Only the puppy's on-screen rectangle.
    static func puppyFrame(panelFrame: NSRect, badge: CameraCompanionBadge) -> NSRect {
        let leading = statusWidth(for: badge)
        return NSRect(x: panelFrame.minX + leading, y: panelFrame.minY,
                      width: max(0, panelFrame.width - leading), height: panelFrame.height)
    }

    /// Adds status only when it can fit without moving or shrinking the character.
    ///
    /// Args:
    ///   badge: Desired mode or count, allowed to fall back to the original status item.
    ///   resolve: Existing safe-menu placement calculation for two requested sizes.
    /// Returns:
    ///   A stationary character with an optional adjacent status, or no safe placement.
    static func placement(
        badge: CameraCompanionBadge,
        resolve: (NSSize, NSSize) -> CameraCompanionLayout?
    ) -> (layout: CameraCompanionLayout, badge: CameraCompanionBadge)? {
        guard let base = resolve(CameraCompanionPuppyStyle.preferredSize,
                                 CameraCompanionPuppyStyle.compactSize) else { return nil }
        if badge.isVisible,
           let extended = resolve(panelSize(puppySize: CameraCompanionPuppyStyle.preferredSize, badge: badge),
                                  panelSize(puppySize: CameraCompanionPuppyStyle.compactSize, badge: badge)),
           extended.compact == base.compact,
           puppyFrame(panelFrame: extended.frame, badge: badge) == base.frame {
            return (extended, badge)
        }
        return (base, .none)
    }
}

/// Reports Agent engagement only while an active sentence owns its captured mode.
enum PersonalAgentEngagement {
    /// Identifies phases whose displayed destination belongs to a specific utterance.
    ///
    /// Args:
    ///   phase: Current recording lifecycle phase.
    /// Returns:
    ///   True while preparation, capture or processing owns the mode display.
    static func isUtteranceActive(_ phase: FloatingBarPhase) -> Bool {
        switch phase {
        case .preparing, .recording, .processing, .recovering: return true
        default: return false
        }
    }

    /// Uses the current recording's captured mode without inferring idle engagement.
    ///
    /// Args:
    ///   phase: Current recording or result-processing phase.
    ///   modeID: Mode captured by the current recording, or the user's idle selection.
    /// Returns:
    ///   True only when an active sentence uses one of the Agent modes.
    static func resolve(phase: FloatingBarPhase, modeID: UUID) -> Bool {
        isUtteranceActive(phase)
            && (modeID == ProcessingMode.agentRouterModeId || modeID == ProcessingMode.agentModeId)
    }
}

/// Describes the captured destination during preparation, recording and processing.
struct PersonalAgentFeedback: Equatable {
    let title: String
    let help: String

    /// Renders the captured destination only while an utterance is active.
    ///
    /// Args:
    ///   phase: Current utterance lifecycle phase.
    ///   modeName: Display-time localized name, preserving a user's custom name verbatim.
    ///   language: Current interface language.
    /// Returns:
    ///   Locked-sentence feedback, or nil so ordinary camera feedback remains visible.
    static func resolve(phase: FloatingBarPhase, modeName: String, language: AppLanguage) -> Self? {
        guard PersonalAgentEngagement.isUtteranceActive(phase) else { return nil }
        let title = language == .zh ? "本句去向：\(modeName)" : "This utterance: \(modeName)"
        let help: String
        if phase == .preparing {
            help = language == .zh ? "本句将使用此去向，录音开始后可移开视线。"
                : "This destination is selected. You can look away once recording starts."
        } else {
            help = language == .zh ? "本句去向已锁定，移开视线不会改变这句话的去向。"
                : "This utterance keeps its destination when you look away."
        }
        return Self(title: title, help: help)
    }
}

/// Hosts the existing native character and reuses the application's native menu.
struct CameraCompanionSurface: View {
    let puppy: CameraCompanionPuppyView
    let badge: CameraCompanionBadge
    let puppySize: NSSize
    let menuRowHeight: CGFloat
    let menu: AnyView
    let onBadgePress: () -> Void
    @AppStorage("tf_language") private var languageRaw = AppLanguage.systemDefault

    var body: some View {
        let language = AppLanguage(rawValue: languageRaw) ?? .en
        HStack(alignment: .top, spacing: 0) {
            if badge.isVisible {
                Text(badge.text(language: language))
                    .font(.system(size: CameraCompanionSurfaceLayout.badgeFontSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(CameraCompanionSurfaceLayout.badgeMinimumScale)
                    .foregroundStyle(.black)
                    .padding(.horizontal, CameraCompanionSurfaceLayout.badgeHorizontalPadding)
                    .padding(.vertical, CameraCompanionSurfaceLayout.badgeVerticalPadding)
                    .background(.white, in: Capsule())
                    .frame(width: CameraCompanionSurfaceLayout.statusWidth(for: badge), height: menuRowHeight)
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
