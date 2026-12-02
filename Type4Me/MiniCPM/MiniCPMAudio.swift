@preconcurrency import AVFoundation
import Accelerate
import Foundation

/// The native duplex endpoint consumes one second of mono Float32 at 16 kHz.
struct MiniCPMAudioFrames {
    static let bytesPerFrame = 16_000 * MemoryLayout<Float>.size
    private var pending = Data()

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var frames: [Data] = []
        while pending.count >= Self.bytesPerFrame {
            frames.append(Data(pending.prefix(Self.bytesPerFrame)))
            pending.removeFirst(Self.bytesPerFrame)
        }
        return frames
    }
}

protocol MiniCPMSoundIO: AnyObject {
    var hasQueuedSpeech: Bool { get }
    func start(onFrame: @escaping (Data) -> Void, onFailure: @escaping () -> Void) throws
    func play(_ data: Data) -> Bool
    func silence()
    func stop()
}

/// A LISTEN is emitted for ordinary silence too. Match it to recent microphone
/// activity overlapping playback before discarding any sound already on the Mac.
struct MiniCPMPlaybackGate {
    private var activeInput = Set<Int>()
    private var discardThrough = 0

    mutating func sent(_ frame: Data, number: Int, duringPlayback: Bool) {
        guard duringPlayback else { return }
        let active = frame.withUnsafeBytes { raw -> Bool in
            let samples = raw.bindMemory(to: Float.self)
            guard let start = samples.baseAddress else { return false }
            let window = 320 // 20 ms of echo-cancelled 16 kHz mono
            var consecutive = 0
            for index in 0..<(samples.count / window) {
                var rms: Float = 0
                vDSP_rmsqv(start + index * window, 1, &rms, vDSP_Length(window))
                consecutive = rms >= 0.008 ? consecutive + 1 : 0
                if consecutive == 4 { return true }
            }
            return false
        }
        if active { activeInput.insert(number) }
    }

    mutating func received(response: Int, listening: Bool) -> Bool {
        // The model may yield on the input after the one where the user began talking.
        activeInput = activeInput.filter { $0 >= response - 1 }
        guard listening, response > discardThrough,
              activeInput.contains(response) || activeInput.contains(response - 1) else { return false }
        activeInput = activeInput.filter { $0 > response }
        discardThrough = response
        return true
    }

    func acceptsAudio(response: Int) -> Bool { response > discardThrough }
}

/// A single voice-processing graph lets macOS cancel the assistant's speaker echo.
final class MiniCPMAudio: MiniCPMSoundIO {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let output = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var routeObserver: NSObjectProtocol?
    private var hasTap = false
    private var scheduledSamples = 0
    private var playbackGeneration = UUID()
    private var lastOutputAt: TimeInterval = -.infinity
    var hasQueuedSpeech: Bool { scheduledSamples > 0 }

    func start(onFrame: @escaping (Data) -> Void, onFailure: @escaping () -> Void) throws {
        let mic = engine.inputNode
        try mic.setVoiceProcessingEnabled(true)
        engine.attach(player)
        let mixer = engine.mainMixerNode
        let deviceFormat = mic.outputFormat(forBus: 0)
        guard deviceFormat.sampleRate > 0, deviceFormat.channelCount > 0,
              let voiceFormat = AVAudioFormat(standardFormatWithSampleRate: deviceFormat.sampleRate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: voiceFormat, to: target) else {
            throw CocoaError(.coderInvalidValue)
        }
        // VoiceProcessingIO requires the microphone tap and the speaker input to use the same format.
        engine.connect(player, to: mixer, format: output)
        engine.connect(mixer, to: engine.outputNode, format: voiceFormat)
        var frames = MiniCPMAudioFrames()
        mic.installTap(onBus: 0, bufferSize: 2048, format: voiceFormat) { input, _ in
            let size = ceil(Double(input.frameLength) * target.sampleRate / voiceFormat.sampleRate) + 32
            guard let result = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(size)) else { return }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: result, error: &error) { _, flag in
                if supplied { flag.pointee = .noDataNow; return nil }
                supplied = true
                flag.pointee = .haveData
                return input
            }
            guard status != .error else { onFailure(); return }
            guard let floats = result.floatChannelData?[0], result.frameLength > 0 else { return }
            let bytes = Data(bytes: floats, count: Int(result.frameLength) * MemoryLayout<Float>.size)
            frames.append(bytes).forEach(onFrame)
        }
        hasTap = true
        try engine.start()
        player.play()
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
            if self?.engine.isRunning == false { onFailure() }
        }
    }

    /// Bounds queued speech if the audio route stalls or the runtime falls far behind.
    func play(_ data: Data) -> Bool {
        let count = data.count / MemoryLayout<Float>.size
        let now = ProcessInfo.processInfo.systemUptime
        // Reserve 400 ms at the start of a reply so uneven Colab arrivals can play continuously.
        let lead = scheduledSamples == 0 && now - lastOutputAt > 2 ? 9_600 : 0
        let total = lead + count
        guard count > 0, data.count.isMultiple(of: MemoryLayout<Float>.size),
              scheduledSamples + total <= 24_000 * 12,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(total)),
              let samples = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(total)
        if lead > 0 { samples.update(repeating: 0, count: lead) }
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples + lead, count: data.count))
        lastOutputAt = now
        scheduledSamples += total
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == generation else { return }
                self.scheduledSamples -= total
            }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    func silence() {
        lastOutputAt = -.infinity
        guard scheduledSamples > 0 else { return }
        playbackGeneration = UUID()
        player.stop()
        scheduledSamples = 0
    }

    func stop() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        if hasTap { engine.inputNode.removeTap(onBus: 0); hasTap = false }
        silence()
        engine.stop()
    }
}
