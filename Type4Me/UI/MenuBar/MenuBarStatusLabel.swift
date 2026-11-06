import SwiftUI

/// Shows active and actionable Agent sessions together in a compact menu bar label.
struct MenuBarStatusLabel: View {
    let appState: AppState
    @ObservedObject var inbox: AgentInboxStore
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let summary = AgentInboxSummary(items: inbox.items)
        let currentLanguage = AppLanguage(rawValue: language) ?? .en
        let fallbackBadge = CameraCompanionBadge.resolve(
            calibrationSeconds: appState.quietCalibrationSecondsRemaining,
            sessionCount: summary.count,
            agentEngaged: PersonalAgentEngagement.resolve(phase: appState.barPhase, modeID: appState.currentMode.id)
        )
        Group {
            if CameraCompanionControlState.shared.isVisible && CameraCompanionControlState.shared.displaysStatus {
                Image(systemName: "mic")
                    .accessibilityLabel(L("MyType 菜单", "MyType menu"))
                    .help(L("也可以点击 Personal Agent 查看消息，右键打开菜单",
                            "Click Personal Agent for messages, or right-click it for this menu."))
            } else if case .agent = fallbackBadge {
                Label(fallbackBadge.text(language: currentLanguage),
                      systemImage: "bubble.left.and.bubble.right")
                    .help(fallbackBadge.accessibilityLabel(language: currentLanguage))
            } else if appState.quietCalibrationSecondsRemaining > 0 {
                Label {
                    Text(L("安静 \(appState.quietCalibrationSecondsRemaining)秒",
                           "Quiet \(appState.quietCalibrationSecondsRemaining)s"))
                } icon: {
                    statusIcon
                }
                .labelStyle(.titleAndIcon)
            } else if summary.count > 0 {
                Label {
                    Text(summary.countText).monospacedDigit()
                } icon: {
                    statusIcon
                }
                .labelStyle(.titleAndIcon)
                .font(.system(.callout, weight: .medium))
                .accessibilityLabel(summary.accessibilityLabel(language: currentLanguage))
                .help(summary.accessibilityLabel(language: currentLanguage))
            } else {
                statusIcon
                    .accessibilityLabel("MyType")
            }
        }
        .onAppear(perform: registerWindowActions)
    }

    /// Registers scene-backed destinations before the companion opens its native menu.
    ///
    /// The separate NSHostingView has no SwiftUI scene environment, so it must not
    /// replace these actions with the default, scene-less openWindow action.
    private func registerWindowActions() {
        AppDelegate.openSettingsAction = { [openWindow] in openWindow(id: "settings") }
        AppDelegate.openPermissionGuideAction = { [openWindow] in openWindow(id: "permission-guide") }
        AppDelegate.openSetupAction = { [openWindow] in openWindow(id: "setup") }
    }

    /// Preserves the microphone and replaces only the former inbox robot with the companion.
    private var statusIcon: Image {
        if inbox.items.isEmpty { return Image(systemName: "mic").renderingMode(.template) }
        return Image(nsImage: PersonalAgentStatusIcon.image(dark: colorScheme == .dark))
            .renderingMode(.original)
    }
}
