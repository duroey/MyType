import SwiftUI

/// One persistent settings surface for every application's private-data authorization request.
struct PrivateVaultSettingsSection: View, SettingsCardHelpers {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var controller = PrivateVaultController.shared

    private var english: Bool { language == AppLanguage.en.rawValue }

    var body: some View {
        settingsGroupCard(L("私密信息保护", "Private Data Protection"), icon: "lock.shield") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if controller.state == .checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: controller.state == .unlocked ? "checkmark.shield.fill" : "lock.shield")
                            .foregroundStyle(controller.state == .unlocked ? Color.green : TF.settingsTextSecondary)
                    }
                    Text(controller.state.title(english: english))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TF.settingsText)
                    Spacer()
                    Button(controller.state.actionTitle(english: english)) {
                        Task {
                            if controller.state == .unlocked { await controller.prepareSilently() }
                            else { await controller.unlock() }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.state == .checking)
                    .accessibilityIdentifier("privateVaultAuthorize")
                }
                Text(controller.state.help(english: english))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            .accessibilityIdentifier("privateVaultStatus")
        }
    }
}
