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

/// Injectable ownership boundary for the user's short, explicit hardware inspection.
struct PetInspectionSource {
    let connectionGeneration: () -> UInt64?
    let subscribeCamera: (@escaping PetWirelessLink.Receiver, @escaping () -> Void) -> UUID?
    let subscribeMicrophoneLevels: (@escaping PetWirelessLink.Receiver, @escaping () -> Void) -> UUID?
    let unsubscribe: (UUID) -> Void

    static var live: Self {
        let link = PetWirelessLink.shared
        return Self(connectionGeneration: { link.isConnected ? link.connectionGeneration : nil },
            subscribeCamera: { link.subscribeCamera($0, disconnected: $1) },
            subscribeMicrophoneLevels: { link.subscribeMicrophoneLevels($0, disconnected: $1) },
            unsubscribe: { link.unsubscribe($0) })
    }
}

enum PetInspectionMedia { case video, audio }

/// Per-input freshness is distinct from the shared connection's actual availability.
enum PetInspectionState {
    case waiting, ready, reconnecting, ended

    /// Renders semantic state in the currently selected language.
    /// Args: media: Input being described; language: Current application language.
    func caption(for media: PetInspectionMedia, language: String) -> String {
        let text: (String, String)
        switch self {
        case .waiting:
            text = media == .video ? ("等待画面…", "Waiting for video…")
                : ("等待小狗的声音…", "Waiting for Pet audio…")
        case .ready:
            text = media == .video ? ("小狗的画面", "Pet video") : ("麦克风音量", "Microphone level")
        case .reconnecting: text = ("连接已断开，正在重连…", "Connection lost. Reconnecting…")
        case .ended: text = ("检查已结束", "Check ended")
        }
        return language == AppLanguage.zh.rawValue ? text.0 : text.1
    }
}

/// Holds one picture and one level; short audio gaps never end the independent picture stream.
final class PetInspectionBuffer: ObservableObject, @unchecked Sendable {
    static let duration: TimeInterval = 15
    private static let freshness: TimeInterval = 1

    struct Snapshot {
        let image: CGImage?
        let peak: Double?
        let videoState: PetInspectionState
        let audioState: PetInspectionState
    }

    private let lock = NSLock()
    private let source: PetInspectionSource
    private let now: () -> TimeInterval
    private let decodeImage: (Data) -> CGImage?
    private var running = false
    private var deadline: TimeInterval = 0
    private var generation: UUID?
    private var connectionGeneration: UInt64?
    private var jpeg: Data?
    private var peak: Double?
    private var lastVideo: TimeInterval = 0
    private var lastAudio: TimeInterval = 0
    private var camera: UUID?
    private var microphone: UUID?
    private var videoPackets = 0
    private var audioPackets = 0
    private var videoBytes = 0
    private var audioBytes = 0

    /// Supplies a bounded media source and monotonic clock without opening hardware at construction.
    /// Args: source: Lease provider; now: Monotonic time; decodeImage: Validated JPEG decoder.
    init(source: PetInspectionSource = .live,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         decodeImage: @escaping (Data) -> CGImage? = PetWirelessCameraDecoder.decodeImage) {
        self.source = source
        self.now = now
        self.decodeImage = decodeImage
    }

    deinit { stop() }

    /// Starts one fixed-duration inspection; duplicate calls never extend its capture permission.
    func start() {
        let started = lock.withLock { () -> Bool in
            guard !running else { return false }
            running = true
            videoPackets = 0
            audioPackets = 0
            videoBytes = 0
            audioBytes = 0
            deadline = now() + Self.duration
            return true
        }
        if started { refreshConnection() }
    }

    /// Reacquires both inputs only for a changed live connection within the original time window.
    func refreshConnection() {
        let connection = source.connectionGeneration()
        let change = lock.withLock { () -> ([UUID], UUID?) in
            guard running else { return ([], nil) }
            guard now() < deadline else {
                finishLocked()
                return (detachLocked(), nil)
            }
            if connectionGeneration == connection, connection == nil || generation != nil { return ([], nil) }
            let old = detachLocked()
            guard let connection else { return (old, nil) }
            let token = UUID()
            connectionGeneration = connection
            generation = token
            return (old, token)
        }
        change.0.forEach(source.unsubscribe)
        guard let token = change.1 else { return }
        let video = source.subscribeCamera({ [weak self] data, _ in
            self?.receiveVideo(data, token: token)
        }, { [weak self] in self?.disconnected(token: token) })
        install(video, media: .video, token: token)
        guard lock.withLock({ running && generation == token && now() < deadline }) else { return }
        let audio = source.subscribeMicrophoneLevels({ [weak self] data, _ in
            self?.receiveAudio(data, token: token)
        }, { [weak self] in self?.disconnected(token: token) })
        install(audio, media: .audio, token: token)
    }

    /// Installs a returned lease or releases it if stop/disconnect raced its creation.
    /// Args: identifier: New lease; media: Its input; token: Inspection connection owner.
    private func install(_ identifier: UUID?, media: PetInspectionMedia, token: UUID) {
        guard let identifier else { return }
        let accepted = lock.withLock { () -> Bool in
            guard running, generation == token, now() < deadline else { return false }
            if media == .video { camera = identifier } else { microphone = identifier }
            return true
        }
        if !accepted { source.unsubscribe(identifier) }
    }

    /// Replaces the single picture mailbox only for the current inspection connection.
    /// Args: data: Complete bounded JPEG; token: Callback ownership token.
    private func receiveVideo(_ data: Data, token: UUID) {
        guard !data.isEmpty, data.count <= PetWirelessCameraDecoder.maximumJPEGBytes else { return }
        lock.withLock {
            guard running, generation == token, now() < deadline else { return }
            jpeg = data
            lastVideo = now()
            videoPackets += 1
            videoBytes += data.count
        }
    }

    /// Measures real PCM independently of recording continuity; silence is a valid zero level.
    /// Args: data: Mono PCM16 little-endian samples; token: Callback ownership token.
    private func receiveAudio(_ data: Data, token: UUID) {
        guard !data.isEmpty, data.count.isMultiple(of: 2), data.count <= PetWirelessProtocol.maxPCM else { return }
        let level = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).reduce(0) { peak, offset in
                max(peak, abs(Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))))
            }
        }
        lock.withLock {
            guard running, generation == token, now() < deadline else { return }
            peak = Double(level) / 32768
            lastAudio = now()
            audioPackets += 1
            audioBytes += data.count
        }
    }

    /// Revokes the lost connection while retaining permission to reconnect until the deadline.
    /// Args: token: Connection which actually ended; obsolete callbacks have no effect.
    private func disconnected(token: UUID) {
        let old = lock.withLock { () -> [UUID] in
            guard running, generation == token else { return [] }
            return detachLocked()
        }
        old.forEach(source.unsubscribe)
    }

    /// Detaches state while holding the lock; the caller releases network leases outside it.
    /// Returns: Leases whose ownership has been revoked.
    private func detachLocked() -> [UUID] {
        let old = [camera, microphone].compactMap { $0 }
        camera = nil
        microphone = nil
        generation = nil
        connectionGeneration = nil
        jpeg = nil
        peak = nil
        return old
    }

    /// Copies independent freshness states; JPEG decoding never blocks the producer's lock.
    /// Returns: Current picture, level, and localized-at-display-time semantic states.
    func sample() -> Snapshot {
        let instant = now()
        let value = lock.withLock { () -> (Data?, Double?, PetInspectionState?) in
            guard running, instant < deadline else { return (nil, nil, .ended) }
            guard generation != nil else { return (nil, nil, .reconnecting) }
            return (instant - lastVideo < Self.freshness ? jpeg : nil,
                    instant - lastAudio < Self.freshness ? peak : nil, nil)
        }
        let image = value.0.flatMap(decodeImage)
        return Snapshot(image: image, peak: value.1,
            videoState: value.2 ?? (image == nil ? .waiting : .ready),
            audioState: value.2 ?? (value.1 == nil ? .waiting : .ready))
    }

    /// Records application payload totals once per inspection without saving any images or sound.
    private func finishLocked() {
        guard running else { return }
        running = false
        let elapsed = min(Self.duration, max(0, now() - (deadline - Self.duration)))
        DebugFileLogger.log("pet wireless inspection ended videoPackets=\(videoPackets) audioPackets=\(audioPackets) " +
            "videoBytes=\(videoBytes) audioBytes=\(audioBytes) durationMS=\(Int(elapsed * 1_000))")
    }

    /// Ends this inspection and releases both inputs exactly once, including cancellation paths.
    func stop() {
        let leases = lock.withLock {
            finishLocked()
            return detachLocked()
        }
        leases.forEach(source.unsubscribe)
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
                let snapshot = buffer.sample()
                VStack(alignment: .leading, spacing: 8) {
                    ZStack {
                        Color.black
                        if permissionDenied {
                            Text(L("请在系统设置中允许 MyType 使用摄像头和麦克风。", "Allow MyType to use the camera and microphone in System Settings."))
                                .foregroundStyle(.white).padding()
                        } else if let image = snapshot.image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
                        else { Text(snapshot.videoState.caption(for: .video, language: language)).foregroundStyle(.white) }
                    }
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    ProgressView(value: snapshot.peak ?? 0) {
                        Text(snapshot.audioState.caption(for: .audio, language: language))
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
        .onReceive(NotificationCenter.default.publisher(for: .petWirelessConnectionChanged)) { _ in
            buffer.refreshConnection()
        }
        .task {
            guard await allowed(.video), !Task.isCancelled, await allowed(.audio) else {
                permissionDenied = true
                return
            }
            guard !Task.isCancelled else { return }
            buffer.start()
            defer { buffer.stop() }
            do { try await Task.sleep(for: .seconds(PetInspectionBuffer.duration)); dismiss() } catch {}
        }
    }
}
