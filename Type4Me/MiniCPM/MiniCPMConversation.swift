@preconcurrency import AVFoundation
import Combine
import Foundation

enum MiniCPMPhase: Equatable {
    case opening, pairing, ready, connecting, talking, unavailable

    func title(_ language: AppLanguage) -> String {
        let labels: (String, String)
        switch self {
        case .opening: labels = ("正在打开本机连接", "Opening local connection")
        case .pairing: labels = ("等待 Colab 配对", "Waiting for Colab")
        case .ready: labels = ("已配对", "Paired")
        case .connecting: labels = ("正在连接模型", "Connecting to the model")
        case .talking: labels = ("通话中", "In a call")
        case .unavailable: labels = ("连接不可用", "Connection unavailable")
        }
        return language == .zh ? labels.0 : labels.1
    }
}

enum MiniCPMFailure {
    case local, connection, slow, microphone, sound, image, notebook

    var description: String {
        switch self {
        case .local: return L("未能打开本机端口。请关闭窗口再打开。", "Could not open the local port. Reopen this window.")
        case .connection: return L("未能连上模型。请检查 Colab 运行时和启动单元的输出。", "Could not reach the model. Check the Colab runtime and its startup cell.")
        case .slow: return L("推理或音频播放已积压，通话已停止。", "The call stopped because inference or playback fell behind.")
        case .microphone: return L("请在系统设置中允许 MyType 使用麦克风。", "Allow MyType microphone access in System Settings.")
        case .sound: return L("无法使用当前系统音频设备。请检查输入和输出设备。", "Check your system input and output devices.")
        case .image: return L("无法读取这张图片。", "Could not read this image.")
        case .notebook: return L("无法导出笔记本。", "Could not export the notebook.")
        }
    }
}

@MainActor
final class MiniCPMConversation: ObservableObject {
    @Published private(set) var phase: MiniCPMPhase = .opening
    @Published private(set) var pairingCode = ""
    @Published private(set) var reply = ""
    @Published var failure: MiniCPMFailure?
    @Published private(set) var imageName: String?
    private let link = MiniCPMLocalLink()
    private let makeAudio: () -> MiniCPMSoundIO
    private let requestMicrophone: () async -> Bool
    private var audio: MiniCPMSoundIO?
    private var call: UUID?
    private var paired = false
    private var sent = 0
    private var processed = 0
    private var playback = MiniCPMPlaybackGate()
    private var remoteID: String?
    private var pendingJPEG: Data?
    private var timeout: Task<Void, Never>?

    init(makeAudio: @escaping () -> MiniCPMSoundIO = { MiniCPMAudio() },
         requestMicrophone: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }) {
        self.makeAudio = makeAudio
        self.requestMicrophone = requestMicrophone
    }

    func open() {
        link.onListening = { [weak self] code in self?.pairingCode = code; self?.phase = .pairing }
        link.onPaired = { [weak self] in self?.paired = true; self?.failure = nil; self?.phase = .ready }
        link.onMessage = { [weak self] packet in self?.receive(packet) }
        link.onDisconnect = { [weak self] in
            guard let self else { return }
            self.paired = false
            self.end(self.call == nil ? nil : .connection)
        }
        link.onFailure = { [weak self] in
            guard let self else { return }
            self.paired = false
            self.end(.local)
            self.pairingCode = ""
            self.phase = .unavailable
        }
        do { try link.start() } catch { phase = .unavailable; failure = .local }
    }

    func start() {
        guard phase == .ready else { return }
        let generation = UUID()
        call = generation
        phase = .connecting
        failure = nil
        reply = ""
        sent = 0
        processed = 0
        playback = MiniCPMPlaybackGate()
        Task { [weak self] in
            guard let self else { return }
            let granted = await self.requestMicrophone()
            guard self.call == generation else { return }
            guard granted else { self.end(.microphone); return }
            self.send(["type": "session.init", "payload": ["mode": "full_duplex", "use_tts": true]])
            self.timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled, self?.call == generation, self?.phase == .connecting else { return }
                self?.end(.connection)
            }
        }
    }

    private func beginCapture(_ generation: UUID) {
        timeout?.cancel()
        let graph = makeAudio()
        audio = graph
        do {
            try graph.start { [weak self] frame in
                DispatchQueue.main.async {
                    guard let self, self.call == generation, self.phase == .talking else { return }
                    self.sendFrame(frame)
                }
            } onFailure: { [weak self] in
                DispatchQueue.main.async { if self?.call == generation { self?.end(.sound) } }
            }
            phase = .talking
        } catch {
            let audioError = error as NSError
            DebugFileLogger.log("MiniCPM audio start failed: \(audioError.domain) (\(audioError.code))")
            end(.sound)
        }
    }

    private func sendFrame(_ frame: Data) {
        guard sent - processed < 12 else { end(.slow); return }
        var input: [String: Any] = ["audio": frame.base64EncodedString()]
        if let pendingJPEG {
            input["video_frames"] = [pendingJPEG.base64EncodedString()]
            self.pendingJPEG = nil
            imageName = nil
        }
        sent += 1
        playback.sent(frame, number: sent, duringPlayback: audio?.hasQueuedSpeech == true)
        send(["type": "input.append", "input": input])
    }

    func attach(jpeg: Data, named: String) {
        guard phase == .talking else { return }
        pendingJPEG = jpeg
        imageName = named
    }

    private func send(_ event: [String: Any]) {
        guard let call else { return }
        link.send(["call": call.uuidString, "event": event])
    }

    private func receive(_ packet: [String: Any]) {
        guard let call, packet["call"] as? String == call.uuidString,
              let event = packet["event"] as? [String: Any], let type = event["type"] as? String else { return }
        if type == "session.closed" || type == "mytype.error" { end(.connection); return }
        if type == "session.created", phase == .connecting,
           let id = event["session_id"] as? String {
            remoteID = id
            beginCapture(call)
            return
        }
        guard phase == .talking, let remoteID, event["session_id"] as? String == remoteID else { return }
        let prefix = remoteID + "_resp_"
        guard let id = event["response_id"] as? String, id.hasPrefix(prefix),
              let number = Int(id.dropFirst(prefix.count)), number > 0, number <= sent else { return }
        processed = max(processed, number)
        let kind = event["kind"] as? String
        if playback.received(response: number, listening: type == "response.output.delta" && kind == "listen") {
            audio?.silence()
        }
        guard type == "response.output.delta" else { return }
        switch kind {
        case "text":
            if let text = event["text"] as? String { reply = String((reply + text).suffix(4_000)) }
        case "audio":
            guard playback.acceptsAudio(response: number) else { return }
            if let value = event["audio"] as? String, let pcm = Data(base64Encoded: value), !pcm.isEmpty,
               audio?.play(pcm) != true { end(.slow) }
        default: break
        }
    }

    func end(_ reason: MiniCPMFailure? = nil) {
        if call != nil { send(["type": "mytype.end"]) }
        call = nil
        remoteID = nil
        timeout?.cancel()
        timeout = nil
        audio?.stop()
        audio = nil
        pendingJPEG = nil
        imageName = nil
        phase = paired ? .ready : .pairing
        failure = reason
    }

    func close() {
        end()
        link.stop()
        paired = false
        pairingCode = ""
        phase = .opening
    }
}
