import SwiftUI

/// Opts into the physical puppy and explicitly binds both capture sources to it.
struct HardwareCompanionSettingsSection: View, SettingsCardHelpers {
    @AppStorage(HardwareCompanionConfiguration.preferenceKey) private var enabled = false
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @ObservedObject private var bridge = HardwareCompanionBridge.shared
    @AppStorage(PetWirelessLink.selectionKey) private var wireless = false
    @State private var pairing = false
    @State private var inspection = false
    @State private var wirelessStatus = PetWirelessLink.shared.connectionStatus

    var body: some View {
        settingsGroupCard(L("硬件伴侣", "Hardware Companion"), icon: "dog.fill") {
            settingsToggleRow(
                L("使用 MyType 伴侣", "Use MyType Companion"),
                subtitle: L(
                    "将小狗显示在设备上，并使用设备的摄像头和麦克风。",
                    "Show the puppy on your device and use its camera and microphone."
                ),
                isOn: $enabled
            )
            if enabled {
                SettingsDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Picker(L("连接方式", "Connection"), selection: $wireless) {
                        Text("USB").tag(false)
                        Text("Wi-Fi").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Text(connectionDescription)
                        .font(.system(size: 12, weight: .medium))
                    if wireless {
                        HStack {
                            Button(L("通过 USB 配网", "Set up Wi-Fi over USB")) { pairing = true }
                            if wirelessStatus == .connected {
                                Button(L("检查画面和声音", "Check camera and mic")) { inspection = true }
                            }
                        }
                    } else {
                        Text(L(
                        "连接 USB 后使用。设备断开时暂停采集；识别仍在 Mac 上完成。首次连接后，请重新进行视线和环境校准。",
                        "Connect over USB. Capture pauses if the device disconnects; recognition runs on your Mac. Recalibrate gaze and room noise after the first connection."
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
            }
        }
        .onAppear { bridge.start(); wirelessStatus = PetWirelessLink.shared.connectionStatus }
        .environment(\.locale, Locale(identifier: language))
        .onReceive(NotificationCenter.default.publisher(for: .petWirelessConnectionChanged)) { _ in
            wirelessStatus = PetWirelessLink.shared.connectionStatus
        }
        .sheet(isPresented: $pairing) { PetWirelessPairingSheet() }
        .sheet(isPresented: $inspection) { PetWirelessInspectionSheet() }
    }

    /// Describes the display link without claiming audio/video capture was tested.
    /// Returns: A localized status for the current HID connection.
    private var connectionDescription: String {
        if wireless { return wirelessStatus.caption(in: language) }
        switch bridge.connectionState {
        case .disabled: return L("已关闭", "Disabled")
        case .waitingForDevice: return L("等待伴侣连接", "Waiting for companion")
        case .connected: return L("小狗显示已连接", "Puppy display connected")
        case .unavailable: return L("显示连接不可用，请重新连接 USB", "Display unavailable. Reconnect USB.")
        }
    }
}
