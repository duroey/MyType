import SwiftUI

struct AboutTab: View {

    var showsHeader = true

    @Environment(AppState.self) private var appState
    @Environment(AppUpdater.self) private var appUpdater
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var showIssueReporter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                SettingsSectionHeader(
                    label: L("关于", "ABOUT"),
                    title: L("关于 MyType", "About MyType"),
                    description: L("语音，流畅输入。基于火山引擎大模型语音识别的 macOS 原生输入工具。", "Voice to text, seamlessly. A native macOS input tool powered by large-model ASR.")
                )
            }

            Spacer().frame(height: 8)

            // App info rows
            SettingsRow(label: L("版本", "Version"), value: AppBuildInfo.current.version)
            SettingsDivider()
            SettingsRow(label: L("构建", "Build"), value: AppBuildInfo.current.buildNumber)
            SettingsDivider()
            SettingsRow(label: L("平台", "Platform"), value: "macOS 14+")
            SettingsDivider()
            SettingsRow(
                label: L("许可证", "License"),
                value: L("专有商业授权 · 含开源组件", "Proprietary · Includes open-source components")
            )

            Spacer().frame(height: 24)

            // Update check
            updateSection

            Spacer().frame(height: 24)

            // Links
            HStack(spacing: 12) {
                linkButton("GitHub", icon: "chevron.left.forwardslash.chevron.right") {
                    if let url = URL(string: "https://github.com/duroey/MyType") {
                        NSWorkspace.shared.open(url)
                    }
                }
                linkButton(L("反馈", "Feedback"), icon: "envelope") {
                    if let url = URL(string: "https://github.com/duroey/MyType/issues") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }

            Spacer()

            // Footer
            Text(L("用爱和 Claude Code 打造", "Made with ♥ and Claude Code"))
                .font(.system(size: 10))
                .foregroundStyle(TF.settingsTextTertiary)
        }
        .sheet(isPresented: $showIssueReporter) {
            IssueReportSheet()
        }
    }

    // MARK: - Update Section

    private var updateSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("软件更新", "Software Update")).font(.system(size: 13, weight: .medium))
                Spacer()
                if appUpdater.canCheck {
                    Button(L("检查更新", "Check for Updates")) { appUpdater.checkNow() }
                }
                linkButton(L("版本记录", "Release History"), icon: "arrow.up.right") {
                    NSWorkspace.shared.open(MyTypeUpdatePolicy.releases)
                }
            }
            if let release = appUpdater.release {
                VStack(alignment: .leading, spacing: 6) {
                    Text("MyType \(release.version) (\(release.build))").font(.system(size: 12, weight: .semibold))
                    ReleaseNotesMarkupView(markup: release.releaseNotes(language: AppLanguage(rawValue: language) ?? .en))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsBg))
            }
            updateActionArea
        }
        .font(.system(size: 12))
        .foregroundStyle(TF.settingsText)
        .onAppear { appState.hasUnseenUpdate = false }
        .onChange(of: appUpdater.release?.build) { _, _ in appState.hasUnseenUpdate = false }
    }

    @ViewBuilder
    private var updateActionArea: some View {
        switch appUpdater.state {
        case .unavailable:
            Text(L("此构建未启用应用内更新。", "In-app updates are unavailable in this build."))
        case .idle:
            Text(L("每天自动检查。下载前会先询问你。", "Checks daily and asks before downloading."))
        case .current:
            Label(L("已是最新版本", "You’re up to date"), systemImage: "checkmark.circle")
        case .checking:
            HStack {
                ProgressView().controlSize(.small)
                Text(L("正在检查更新…", "Checking for updates…"))
                Button(L("取消", "Cancel")) { appUpdater.cancelDownload() }
            }
        case .offered:
            if let release = appUpdater.release {
                HStack {
                    Button(release.downloadTitle(language: AppLanguage(rawValue: language) ?? .en)) {
                        appUpdater.download()
                    }
                    .buttonStyle(.borderedProminent)
                    Button(L("稍后提醒", "Remind Me Later")) { appUpdater.dismissOffer() }
                }
            }
        case .downloading(let progress):
            HStack {
                Text(appUpdater.release?.isDelta == true ? L("增量更新", "Delta Update") : L("完整更新", "Full Update"))
                ProgressView(value: progress)
                Text("\(Int(progress * 100))%").monospacedDigit()
                Button(L("取消", "Cancel")) { appUpdater.cancelDownload() }
            }
        case .verifying:
            Label(L("正在验证并解包更新…", "Verifying and extracting update…"), systemImage: "checkmark.shield")
        case .readyToInstall:
            Button(L("安装并重启", "Install and Restart")) { appUpdater.installAndRestart() }
                .buttonStyle(.borderedProminent)
            Text(L("录音和文字投递结束后才会重启。", "Restart waits for recording and text delivery to finish."))
        case .waitingForIdle:
            HStack {
                Text(L("正在等待听写和投递结束…", "Waiting for dictation and delivery to finish…"))
                Button(L("取消重启", "Cancel Restart")) { appUpdater.stopWaiting() }
            }
        case .installing:
            Text(L("正在安装更新…", "Installing update…"))
            if appUpdater.canRetryRelaunch {
                Button(L("重试重启", "Retry Restart")) { appUpdater.retryRelaunch() }
            }
        case .failed(let code):
            Label(L("更新失败（\(code)），请稍后重试。", "Update failed (\(code)). Please try again later."),
                  systemImage: "exclamationmark.triangle")
        }
    }

    // MARK: - Helpers

    private func linkButton(_ text: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TF.settingsText)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6).fill(TF.settingsBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(TF.settingsTextTertiary.opacity(0.2), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}
