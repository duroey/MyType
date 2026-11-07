import SwiftUI

/// Keeps the microphone entry independent of the companion's Agent states and badges.
struct MenuBarStatusLabel: View {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let currentLanguage = AppLanguage(rawValue: language) ?? .en
        Image(systemName: "mic")
            .renderingMode(.template)
            .accessibilityLabel(currentLanguage == .zh ? "MyType 菜单" : "MyType menu")
            .help(currentLanguage == .zh ? "MyType 菜单" : "MyType menu")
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
}
