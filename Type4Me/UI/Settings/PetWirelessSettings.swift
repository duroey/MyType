import AVFoundation
import SwiftUI

extension PetWirelessLink.Status {
    /// Keeps settings feedback bound to the selected app language while the panel remains open.
    func caption(in language: String) -> String {
        let text: (String, String)
        switch self {
        case .off, .unpaired: text = ("第一次使用时，请通过 USB 配网。", "Use USB to pair your Pet for the first time.")
        case .waiting: text = ("等待小狗连接。请给小狗供电，并让两端连到同一个局域网。", "Waiting for Pet. Power it on and connect both devices to the same network.")
        case .connected: text = ("小狗已通过 Wi-Fi 连接", "Pet connected over Wi-Fi")
        case .unavailable: text = ("无线连接暂不可用，正在重试。请检查 Mac 的本地网络权限。", "Wireless connection unavailable. Retrying. Check local network access on your Mac.")
        }
        return language == AppLanguage.zh.rawValue ? text.0 : text.1
    }
}

/// Pairs the Pet over its physical USB connection without storing the network password on the Mac.
struct PetWirelessPairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var ssid = ""
    @State private var password = ""
    @State private var host = PetWirelessPairing.suggestedHost
    @State private var saving = false
    @State private var error: PetPairingError?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("通过 USB 配对小狗", "Pair Pet over USB")).font(.headline)
            Text(L("用数据线连接小狗，输入它要加入的 2.4 GHz Wi-Fi 或手机热点。Mac 也需要连到同一个局域网。",
                   "Connect the Pet with a USB data cable. Enter a 2.4 GHz Wi-Fi network or phone hotspot that your Mac can also reach."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(L("Wi-Fi 名称", "Wi-Fi network name"), text: $ssid)
            SecureField(L("Wi-Fi 密码", "Wi-Fi password"), text: $password)
            DisclosureGroup(L("Mac 地址", "Mac address")) {
                TextField(L("Mac 的 .local 名称或局域网 IP", "Mac .local name or LAN IP"), text: $host)
                Text(L("如果热点无法解析 Mac 名称，可填 Mac 在该网络上的 IPv4 地址。",
                       "If the hotspot cannot resolve the Mac’s name, use its IPv4 address on that network."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error.message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button(L("取消", "Cancel")) { dismiss() }.disabled(saving)
                Button(saving ? L("正在配对…", "Pairing…") : L("配对", "Pair")) {
                    saving = true
                    error = nil
                    Task { @MainActor in
                        do {
                            let device = try await PetWirelessPairing.configure(ssid: ssid, password: password, host: host)
                            password = ""
                            UserDefaults.standard.set(device, forKey: PetWirelessPairing.deviceIDKey)
                            UserDefaults.standard.set(true, forKey: PetWirelessLink.selectionKey)
                            PetWirelessLink.shared.pairingDidComplete(for: device)
                            saving = false
                            dismiss()
                        } catch {
                            saving = false
                            self.error = error as? PetPairingError ?? .transfer
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || ssid.isEmpty || host.isEmpty)
            }
        }
        .padding(20).frame(width: 400).interactiveDismissDisabled(saving)
        .accessibilityElement(children: .contain)
        .environment(\.locale, Locale(identifier: language))
    }
}

/// Holds at most one JPEG and a peak measurement while the user explicitly checks the hardware.
private final class PetInspectionBuffer: ObservableObject, @unchecked Sendable {
    private let lock = NSLock()
    private var jpeg: Data?
    private var peak: Double?
    private var lastVideo: TimeInterval = 0
    private var lastAudio: TimeInterval = 0
    private var camera: UUID?
    private var microphone: UUID?
    private var ended = false

    /// Starts two independent subscriptions. A disconnected input ends the inspection.
    func start() {
        let link = PetWirelessLink.shared
        lock.withLock { ended = false }
        camera = link.subscribeCamera({ [weak self] data, _ in
            guard let self else { return }
            self.lock.withLock {
                guard !self.ended else { return }
                self.jpeg = data
                self.lastVideo = ProcessInfo.processInfo.systemUptime
            }
        }, disconnected: { [weak self] in self?.finish() })
        microphone = link.subscribeMicrophone({ [weak self] data, _ in
            guard let self else { return }
            let level = data.withUnsafeBytes { bytes in
                stride(from: 0, to: bytes.count - 1, by: 2).reduce(0) { peak, i in
                    max(peak, abs(Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))))
                }
            }
            self.lock.withLock {
                guard !self.ended else { return }
                self.peak = Double(level) / 32768
                self.lastAudio = ProcessInfo.processInfo.systemUptime
            }
        }, disconnected: { [weak self] in self?.finish() })
        if camera == nil || microphone == nil { finish() }
    }

    private func finish() { lock.withLock { ended = true; jpeg = nil; peak = nil } }

    /// Copies a snapshot under the lock; decoding happens after releasing the network producer.
    func sample() -> (CGImage?, Double?, Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let value = lock.withLock { (now - lastVideo < 1 ? jpeg : nil, now - lastAudio < 1 ? peak : nil, ended) }
        return (value.0.flatMap(PetWirelessCameraDecoder.decodeImage), value.1, value.2)
    }

    func stop() {
        if let camera { PetWirelessLink.shared.unsubscribe(camera) }
        if let microphone { PetWirelessLink.shared.unsubscribe(microphone) }
        camera = nil
        microphone = nil
        finish()
    }
}

struct PetWirelessInspectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @StateObject private var buffer = PetInspectionBuffer()
    @State private var permissionDenied = false

    /// Requests only on the user's explicit inspection action, before creating subscriptions.
    private func allowed(_ media: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: media)
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("小狗的画面与声音", "Pet camera and microphone")).font(.headline)
            TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                let (image, peak, ended) = buffer.sample()
                VStack(alignment: .leading, spacing: 8) {
                    ZStack {
                        Color.black
                        if permissionDenied {
                            Text(L("请在系统设置中允许 MyType 使用摄像头和麦克风。", "Allow MyType to use the camera and microphone in System Settings."))
                                .foregroundStyle(.white).padding()
                        } else if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
                        else { Text(ended ? L("连接已断开", "Disconnected") : L("等待画面…", "Waiting for video…")).foregroundStyle(.white) }
                    }
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    ProgressView(value: peak ?? 0) {
                        Text(peak == nil ? L("等待小狗的声音…", "Waiting for Pet audio…") : L("麦克风音量", "Microphone level"))
                    }
                }
            }
            HStack {
                Text(L("15 秒后自动结束", "Ends automatically after 15 seconds")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("结束检查", "End check")) { dismiss() }
            }
        }
        .padding(16).frame(width: 360)
        .environment(\.locale, Locale(identifier: language))
        .onDisappear { buffer.stop() }
        .task {
            guard await allowed(.video), !Task.isCancelled, await allowed(.audio) else {
                permissionDenied = true
                return
            }
            guard !Task.isCancelled else { return }
            buffer.start()
            do { try await Task.sleep(for: .seconds(15)); dismiss() } catch {}
        }
    }
}
