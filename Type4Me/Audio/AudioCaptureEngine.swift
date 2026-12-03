@preconcurrency import AVFoundation
import AudioToolbox

enum AudioCaptureError: Error, LocalizedError, Sendable {
    case converterCreationFailed
    case microphonePermissionDenied
    case noInputDevice
    case preferredInputDeviceUnavailable
    case hardwareCompanionUnavailable

    var errorDescription: String? {
        switch self {
        case .converterCreationFailed:
            return L("录音启动失败", "Failed to start recording")
        case .microphonePermissionDenied:
            return L("未授予麦克风权限", "Microphone permission not granted")
        case .noInputDevice:
            return L("找不到麦克风", "No microphone found")
        case .preferredInputDeviceUnavailable:
            if HardwareCompanionInputConfiguration.isEnabled() {
                return AudioCaptureError.hardwareCompanionUnavailable.errorDescription
            }
            return L(
                "首选麦克风不可用，未自动切换至蓝牙麦克风。请重新连接或在设置中指定麦克风",
                "Preferred microphone unavailable and will not fall back to Bluetooth. Reconnect it or choose another microphone in Settings"
            )
        case .hardwareCompanionUnavailable:
            return L(
                "伴侣麦克风不可用，录音已暂停。请连接 MyType Companion 后重试",
                "Companion microphone unavailable; recording is paused. Connect MyType Companion and retry"
            )
        }
    }
}

struct PCM16FrameStats: Equatable, Sendable {
    let sampleCount: Int
    let rms: Float
    let minSample: Int
    let maxSample: Int
    let zeroRatio: Float
}

final class AudioCaptureEngine: NSObject, @unchecked Sendable, AVCaptureAudioDataOutputSampleBufferDelegate {

    // MARK: - Static properties

    static let sampleRate: Double = 16000
    static let channels: AVAudioChannelCount = 1
    static let chunkDurationMs: Int = 200
    static let samplesPerChunk: Int = 3200
    static let chunkByteSize: Int = 6400
    static let frameDurationMs: Int = 20
    static let samplesPerFrame: Int = 320
    static let frameByteSize: Int = 640
    /// Bounds draining of one finite PCM input, including converter-owned residual output.
    private static let maximumConverterDrainPasses = 8
    private static let conversionFailureDiagnosticInterval: TimeInterval = 5
    static let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    static func makePCMBuffer(from pcmData: Data) -> AVAudioPCMBuffer? {
        guard pcmData.count.isMultiple(of: MemoryLayout<Int16>.size) else { return nil }

        let frameCount = AVAudioFrameCount(pcmData.count / MemoryLayout<Int16>.size)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCount) else {
            return nil
        }

        buffer.frameLength = frameCount
        guard let mData = buffer.mutableAudioBufferList.pointee.mBuffers.mData else {
            return nil
        }

        pcmData.copyBytes(to: mData.assumingMemoryBound(to: UInt8.self), count: pcmData.count)
        buffer.mutableAudioBufferList.pointee.mBuffers.mDataByteSize = UInt32(pcmData.count)
        return buffer
    }

    /// Calculates lightweight diagnostics for PCM16 audio bytes.
    ///
    /// Args:
    ///   data: PCM16 little-endian audio bytes.
    ///
    /// Returns:
    ///   Sample count, RMS, min/max sample, and zero-sample ratio.
    nonisolated static func pcm16FrameStats(from data: Data) -> PCM16FrameStats {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else {
            return PCM16FrameStats(sampleCount: 0, rms: 0, minSample: 0, maxSample: 0, zeroRatio: 0)
        }

        var sum: Float = 0
        var minSample = Int(Int16.max)
        var maxSample = Int(Int16.min)
        var zeroSamples = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for index in 0..<sampleCount {
                let sample = Int(base[index])
                let value = Float(sample)
                sum += value * value
                minSample = min(minSample, sample)
                maxSample = max(maxSample, sample)
                if sample == 0 {
                    zeroSamples += 1
                }
            }
        }
        return PCM16FrameStats(
            sampleCount: sampleCount,
            rms: sqrt(sum / Float(sampleCount)),
            minSample: minSample,
            maxSample: maxSample,
            zeroRatio: Float(zeroSamples) / Float(sampleCount)
        )
    }

    // MARK: - Device Selection

    /// Set before `start()`. Nil uses the ordinary default only outside companion mode.
    var selectedDeviceUID: String?

    /// Returns rich metadata for available audio input devices.
    static func availableAudioInputDevices() -> [AudioInputDevice] {
        AudioInputDeviceDiscovery.availableInputDevices()
    }

    /// Returns a list of available audio input devices (UID + display name).
    static func availableAudioDevices() -> [(uid: String, name: String)] {
        availableAudioInputDevices().map { (uid: $0.uid, name: $0.name) }
    }

    /// Resolves the frozen input policy without falling back from a missing companion.
    ///
    /// Args:
    ///   companionRequired: Whether this capture attempt requires companion hardware.
    /// Returns:
    ///   A connected companion input, the explicit ordinary input, or the system default.
    private func resolveDevice(companionRequired: Bool) -> AVCaptureDevice? {
        if companionRequired {
            guard let selected = HardwareCompanionInputConfiguration.microphone(
                devices: Self.availableAudioInputDevices()
            ), let device = AVCaptureDevice(uniqueID: selected.uid),
               device.isConnected, device.hasMediaType(.audio) else { return nil }
            return device
        }
        if let uid = selectedDeviceUID, !uid.isEmpty {
            return AVCaptureDevice(uniqueID: uid)
        }
        return AVCaptureDevice.default(for: .audio)
    }

    // MARK: - Public

    var onAudioChunk: ((Data) -> Void)?
    var onAudioFrame: ((Data) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    /// Frozen source identity while this engine owns a capture graph.
    var capturedDeviceUID: String? { stateLock.withLock { activeInputUID } }

    /// Receives a terminal companion stream failure; install before start and stop on the owner queue.
    var onCaptureFailure: (@Sendable (AudioCaptureError) -> Void)? {
        get { stateLock.withLock { captureFailureHandler } }
        set { stateLock.withLock { captureFailureHandler = newValue } }
    }

    /// Optional 20ms callback preserving source PTS and a value-only clock correlation.
    /// Install before start(). Invalid or discontinuous capture timing produces nil.
    var onTimestampedAudioFrame: ((Data, CapturedAudioFrameTiming?) -> Void)? {
        get { bufferLock.withLock { timestampedAudioFrameHandler } }
        set {
            bufferLock.withLock {
                timestampedAudioFrameHandler = newValue
                // A consumer attached mid-stream cannot infer the converter's old input.
                frameTimestampTimeline.reset(
                    bufferedByteCount: frameBuffer.count,
                    suppressUntilConverterReset: converter != nil
                )
            }
        }
    }

    // MARK: - Private

    private var captureSession: AVCaptureSession?
    private let wirelessSource: PetWirelessMicrophoneSource
    private let microphonePermission: () -> AVAuthorizationStatus
    private let stateLock = NSLock()
    private var captureTimestampMapper = CaptureClockTimestampMapper()
    private var captureSourceClock: CMClock?
    private var captureClockID = AudioCaptureClockID(capture: UUID(), epoch: 0)
    private let bufferLock = NSLock()
    private var buffer = Data()
    private var frameBuffer = Data()
    private var timestampedAudioFrameHandler: ((Data, CapturedAudioFrameTiming?) -> Void)?
    private var frameTimestampTimeline = AudioFrameTimestampTimeline()
    /// Survives converter/timeline replacement until a delivered frame revokes old evidence.
    private var conversionDiscontinuityPending = false
    private var accumulatedAudio = Data()
    /// Disable before starting when a bounded external queue owns the complete audio.
    var retainsRecordedAudio = true
    private var converter: MicrophonePCMConverter?
    private let outputQueue = DispatchQueue(label: "com.mytype.audiocapture")
    private let outputQueueKey = DispatchSpecificKey<UInt8>()
    private let outputQueueTag: UInt8 = 1
    private var activeOutput: AVCaptureAudioDataOutput?
    private var activeInputUID: String?
    private var companionCapture = false
    private var captureStopping = false
    private var captureFailureReported = false
    private var captureFailureHandler: (@Sendable (AudioCaptureError) -> Void)?
    private var wirelessSubscription: UUID?
    private var wirelessGeneration: UUID?
    private var wirelessPending = PetWirelessPCMQueue()
    private var wirelessDrainScheduled = false
    private var wirelessOverrun = false
    /// Only the current lease may synchronously hand off its held packet during normal release.
    private var wirelessReleasing = false
    private var levelCounter = 0
    private var sessionNotificationTokens: [NSObjectProtocol] = []
    private var lastConversionFailureDiagnosticAt: TimeInterval = 0

    // MARK: - Warm-up

    private var isWarmedUp = false
    override convenience init() {
        self.init(wirelessSource: .live, microphonePermission: { AVCaptureDevice.authorizationStatus(for: .audio) })
    }

    /// Supplies a device-free capture boundary for deterministic media lifecycle checks.
    /// Args: wirelessSource: Current subscription owner; microphonePermission: Existing permission policy.
    init(wirelessSource: PetWirelessMicrophoneSource, microphonePermission: @escaping () -> AVAuthorizationStatus) {
        self.wirelessSource = wirelessSource
        self.microphonePermission = microphonePermission
        super.init()
        outputQueue.setSpecific(key: outputQueueKey, value: outputQueueTag)
    }

    deinit {
        if let wirelessSubscription { wirelessSource.unsubscribe(wirelessSubscription) }
    }

    /// Pre-initialize the audio capture pipeline so the first real recording starts instantly.
    func warmUp() {
        guard !isWarmedUp else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            NSLog("[Audio] Warm-up skipped: microphone permission not granted")
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Loading AVAudioEngine and its input node primes the framework without
            // opening the microphone. Starting a warm-up capture here would push a
            // Bluetooth headset into call mode while the app is merely launching.
            let engine = AVAudioEngine()
            _ = engine.inputNode
            self?.isWarmedUp = true
            NSLog("[Audio] Warm-up complete (AVAudioEngine graph initialized)")
        }
    }

    // MARK: - Start / Stop

    func start() throws {
        let authStatus = microphonePermission()
        guard authStatus == .authorized else {
            throw AudioCaptureError.microphonePermissionDenied
        }

        // Reset state
        bufferLock.lock()
        buffer = Data()
        frameBuffer = Data()
        frameTimestampTimeline.reset()
        conversionDiscontinuityPending = false
        accumulatedAudio = Data()
        converter = nil
        bufferLock.unlock()

        if wirelessSource.isSelected() { try startWithWirelessPet() }
        else { try startWithAVCapture() }
    }

    /// Subscribes only after the ordinary microphone permission and source policy have passed.
    /// Throws: Companion-unavailable when the chosen network source has no current connection.
    private func startWithWirelessPet() throws {
        let generation = UUID()
        guard let identity = wirelessSource.identity() else { throw AudioCaptureError.hardwareCompanionUnavailable }
        stateLock.withLock {
            wirelessGeneration = generation
            wirelessPending = PetWirelessPCMQueue()
            wirelessDrainScheduled = false
            wirelessOverrun = false
            wirelessReleasing = false
            activeInputUID = identity
            companionCapture = true
            captureStopping = false
            captureFailureReported = false
        }
        let subscription = wirelessSource.subscribe({ [weak self] data, timing in
            self?.enqueueWirelessPCM(data, timing: timing, generation: generation)
        }, { [weak self] in
            self?.reportWirelessFailure(generation: generation)
        })
        let accepted = stateLock.withLock { () -> Bool in
            guard let subscription, wirelessGeneration == generation,
                  !captureStopping, !captureFailureReported, wirelessSource.isSelected() else { return false }
            wirelessSubscription = subscription
            return true
        }
        guard accepted else {
            if let subscription { wirelessSource.unsubscribe(subscription) }
            stateLock.withLock {
                if wirelessGeneration == generation {
                    wirelessGeneration = nil
                    activeInputUID = nil
                    companionCapture = false
                }
            }
            throw AudioCaptureError.hardwareCompanionUnavailable
        }
    }

    /// Hands off ordered PCM with one scheduled drain and a finite memory budget.
    /// Args: data: Valid PCM packet; timing: Optional first-sample time; generation: Capture owner.
    private func enqueueWirelessPCM(_ data: Data, timing: CapturedAudioFrameTiming?, generation: UUID) {
        let result = stateLock.withLock { () -> (schedule: Bool, failed: Bool) in
            guard wirelessGeneration == generation, (!captureStopping || wirelessReleasing),
                  !captureFailureReported, !wirelessOverrun,
                  wirelessSource.isSelected() else { return (false, false) }
            guard wirelessPending.append(.init(data: data, timing: timing)) else {
                wirelessOverrun = true
                return (false, true)
            }
            guard !wirelessDrainScheduled else { return (false, false) }
            wirelessDrainScheduled = true
            return (true, false)
        }
        if result.failed {
            reportWirelessFailure(generation: generation)
        } else if result.schedule {
            outputQueue.async { [weak self] in self?.drainWirelessPCM(generation: generation) }
        }
    }

    /// Delivers current-lease PCM on the same serial queue as USB audio callbacks.
    /// Args: generation: Queue owner; finishing: Drain already accepted data after ingress is closed.
    private func drainWirelessPCM(generation: UUID, finishing: Bool = false) {
        while let packet = stateLock.withLock({ () -> PetWirelessPCMPacket? in
            guard wirelessGeneration == generation, (!captureStopping || (finishing && !wirelessReleasing)),
                  !captureFailureReported, !wirelessOverrun,
                  wirelessSource.isSelected() else { return nil }
            guard let packet = wirelessPending.take() else {
                wirelessDrainScheduled = false
                return nil
            }
            return packet
        }) {
            guard appendWirelessPCM(packet.data, timing: packet.timing) else {
                reportWirelessFailure(generation: generation)
                return
            }
        }
    }

    /// Revokes a wireless lease once and uses the existing companion capture-failure path.
    /// Args: generation: Failed connection owner; delayed callbacks from earlier owners are ignored.
    private func reportWirelessFailure(generation: UUID) {
        let result = stateLock.withLock { () -> (Bool, UUID?, (@Sendable (AudioCaptureError) -> Void)?) in
            guard wirelessGeneration == generation, (!captureStopping || wirelessReleasing),
                  !captureFailureReported else {
                return (false, nil, nil)
            }
            captureFailureReported = true
            wirelessReleasing = false
            wirelessPending = PetWirelessPCMQueue()
            wirelessDrainScheduled = false
            let subscription = wirelessSubscription
            wirelessSubscription = nil
            return (!captureStopping, subscription, captureFailureHandler)
        }
        if let subscription = result.1 { wirelessSource.unsubscribe(subscription) }
        guard result.0 else { return }
        outputQueue.async { [weak self] in
            guard let self, self.stateLock.withLock({
                self.wirelessGeneration == generation && !self.captureStopping
            }) else { return }
            result.2?(.hardwareCompanionUnavailable)
            NotificationCenter.default.post(name: .hardwareCompanionInputUnavailable, object: self,
                userInfo: [HardwareCompanionInputConfiguration.inputKindUserInfoKey:
                            HardwareCompanionInputConfiguration.microphoneInputKind])
        }
    }

    /// Starts an explicitly selected input and freezes companion ownership for this graph.
    ///
    /// Throws:
    ///   AudioCaptureError when the required input or capture graph is unavailable.
    private func startWithAVCapture() throws {
        let session = AVCaptureSession()
        let companionRequired = HardwareCompanionInputConfiguration.isEnabled()

        guard let device = resolveDevice(companionRequired: companionRequired) else {
            throw companionRequired ? AudioCaptureError.hardwareCompanionUnavailable : .noInputDevice
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw AudioCaptureError.converterCreationFailed
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: outputQueue)
        guard session.canAddOutput(output) else {
            throw AudioCaptureError.converterCreationFailed
        }
        session.addOutput(output)
        stateLock.withLock {
            captureTimestampMapper.reset()
            captureSourceClock = nil
            captureClockID = AudioCaptureClockID(capture: UUID(), epoch: 0)
            activeOutput = output
            activeInputUID = device.uniqueID
            captureSession = session
            companionCapture = companionRequired
            captureStopping = false
            captureFailureReported = false
        }
        installSessionDiagnostics(for: session, device: device)

        session.startRunning()
        if companionRequired, !session.isRunning || stateLock.withLock({ captureFailureReported }) {
            stop()
            throw AudioCaptureError.hardwareCompanionUnavailable
        }
        isWarmedUp = true
        NSLog("[Audio] Capture session started (AVCapture), device: %@", device.localizedName)
        DebugFileLogger.log(
            "audio capture started device=\(device.localizedName) uid=\(device.uniqueID) running=\(session.isRunning)"
        )
    }

    /// Stops the owned graph without classifying intentional cleanup as hardware loss.
    func stop() {
        let wireless = stateLock.withLock { () -> (generation: UUID?, subscription: UUID?, begin: Bool) in
            if let generation = wirelessGeneration {
                guard !captureStopping else { return (generation, nil, false) }
                captureStopping = true
                wirelessReleasing = !captureFailureReported && !wirelessOverrun && wirelessSource.isSelected()
                let subscription = wirelessSubscription
                wirelessSubscription = nil
                return (generation, subscription, true)
            }
            captureStopping = true
            return (nil, nil, false)
        }
        if let generation = wireless.generation {
            guard wireless.begin else { return }
            if let subscription = wireless.subscription { wirelessSource.unsubscribe(subscription) }
            stateLock.withLock {
                if wirelessGeneration == generation { wirelessReleasing = false }
            }
            let finish: @Sendable () -> Void = { [self] in finishWirelessStop(generation: generation) }
            if DispatchQueue.getSpecific(key: outputQueueKey) == outputQueueTag {
                // Frame callbacks can still hold bufferLock. Finish after that callback returns.
                outputQueue.async(execute: finish)
            } else {
                outputQueue.sync(execute: finish)
            }
            return
        }
        guard let session = stateLock.withLock({ () -> AVCaptureSession? in
            captureStopping = true
            return captureSession
        }) else {
            removeSessionDiagnostics()
            clearCaptureState()
            return
        }

        DebugFileLogger.log("audio capture stop requested running=\(session.isRunning)")
        session.stopRunning()
        drainOutputQueue()

        let output = stateLock.withLock { () -> AVCaptureAudioDataOutput? in
            let current = activeOutput
            activeOutput = nil
            captureTimestampMapper.reset()
            captureSourceClock = nil
            return current
        }
        output?.setSampleBufferDelegate(nil, queue: nil)
        removeSessionDiagnostics()

        // stopRunning() stops delivery, but explicitly detaching every graph node
        // releases the AVCaptureDeviceInput immediately. This is important for a
        // Bluetooth headset: CoreAudio can leave the HFP input route alive while
        // a stopped session still owns its device input.
        session.beginConfiguration()
        for captureOutput in session.outputs {
            session.removeOutput(captureOutput)
        }
        for captureInput in session.inputs {
            session.removeInput(captureInput)
        }
        session.commitConfiguration()
        stateLock.withLock {
            captureSession = nil
            activeInputUID = nil
        }

        flushRemaining()
        clearCaptureState()
        NSLog("[Audio] Capture session stopped and graph detached")
        DebugFileLogger.log("audio capture stopped; AVCapture graph detached")
    }

    /// Drains the bounded, closed wireless queue before flushing the final partial ASR chunk.
    /// Args: generation: Released lease whose callbacks can no longer enqueue audio.
    private func finishWirelessStop(generation: UUID) {
        guard stateLock.withLock({ wirelessGeneration == generation && captureStopping }) else { return }
        drainWirelessPCM(generation: generation, finishing: true)
        flushRemaining()
        let finished = stateLock.withLock { () -> Bool in
            guard wirelessGeneration == generation else { return false }
            wirelessGeneration = nil
            wirelessPending = PetWirelessPCMQueue()
            wirelessDrainScheduled = false
            return true
        }
        if finished { clearCaptureState() }
    }

    private func clearCaptureState() {
        stateLock.withLock {
            captureFailureHandler = nil
            companionCapture = false
            activeInputUID = nil
        }
        bufferLock.lock()
        converter = nil
        onAudioChunk = nil
        onAudioFrame = nil
        timestampedAudioFrameHandler = nil
        frameTimestampTimeline.reset()
        conversionDiscontinuityPending = false
        onAudioLevel = nil
        bufferLock.unlock()
        levelCounter = 0
    }

    /// Installs AVCaptureSession lifecycle diagnostics for the active session.
    ///
    /// Args:
    ///   session: Capture session whose runtime notifications should be logged.
    ///   device: Input device attached to the capture session.
    private func installSessionDiagnostics(for session: AVCaptureSession, device: AVCaptureDevice) {
        removeSessionDiagnostics()
        let center = NotificationCenter.default
        let deviceDescription = "\(device.localizedName) uid=\(device.uniqueID)"
        sessionNotificationTokens = [
            center.addObserver(
                forName: .AVCaptureSessionRuntimeError,
                object: session,
                queue: nil
            ) { [weak self, weak session] notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
                DebugFileLogger.log(
                    "audio capture runtime error device=\(deviceDescription) error=\(String(describing: error))"
                )
                if let session { self?.reportCompanionFailure(for: session) }
            },
            center.addObserver(
                forName: .AVCaptureSessionWasInterrupted,
                object: session,
                queue: nil
            ) { [weak self, weak session] notification in
                DebugFileLogger.log(
                    "audio capture interrupted device=\(deviceDescription) userInfo=\(String(describing: notification.userInfo))"
                )
                if let session { self?.reportCompanionFailure(for: session) }
            },
            center.addObserver(
                forName: .AVCaptureSessionInterruptionEnded,
                object: session,
                queue: nil
            ) { _ in
                DebugFileLogger.log("audio capture interruption ended device=\(deviceDescription)")
            },
            center.addObserver(
                forName: .AVCaptureSessionDidStartRunning,
                object: session,
                queue: nil
            ) { _ in
                DebugFileLogger.log("audio capture session did start running device=\(deviceDescription)")
            },
            center.addObserver(
                forName: .AVCaptureSessionDidStopRunning,
                object: session,
                queue: nil
            ) { [weak self, weak session] _ in
                DebugFileLogger.log("audio capture session did stop running device=\(deviceDescription)")
                if let session { self?.reportCompanionFailure(for: session) }
            },
            center.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: device,
                queue: nil
            ) { [weak self, weak session] _ in
                if let session { self?.reportCompanionFailure(for: session) }
            },
        ]
    }

    /// Revokes a failed companion stream once, without stopping a driver from its callback.
    ///
    /// Args:
    ///   session: Graph that emitted an unexpected loss or runtime failure.
    private func reportCompanionFailure(for session: AVCaptureSession) {
        let result = stateLock.withLock { () -> (Bool, (@Sendable (AudioCaptureError) -> Void)?) in
            guard captureSession === session, companionCapture,
                  !captureStopping, !captureFailureReported else { return (false, nil) }
            captureFailureReported = true
            return (true, captureFailureHandler)
        }
        guard result.0 else { return }
        result.1?(.hardwareCompanionUnavailable)
        NotificationCenter.default.post(
            name: .hardwareCompanionInputUnavailable,
            object: self,
            userInfo: [HardwareCompanionInputConfiguration.inputKindUserInfoKey:
                HardwareCompanionInputConfiguration.microphoneInputKind]
        )
    }

    /// Removes AVCaptureSession diagnostic observers for the previous session.
    private func removeSessionDiagnostics() {
        let center = NotificationCenter.default
        for token in sessionNotificationTokens {
            center.removeObserver(token)
        }
        sessionNotificationTokens = []
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let companionRequired = HardwareCompanionInputConfiguration.isEnabled()
        let isActiveOutput = stateLock.withLock {
            activeOutput === output && !captureStopping && !captureFailureReported
                && companionCapture == companionRequired && !wirelessSource.isSelected()
        }
        guard isActiveOutput else { return }
        let needsTimestamps = bufferLock.withLock { timestampedAudioFrameHandler != nil }
        let timing = needsTimestamps ? captureTiming(sampleBuffer, output: output) : nil
        appendMicrophoneAudio(sampleBuffer, timing: timing)
    }

    /// Converts the selected microphone's channels into the mono stream shared by ASR and silence detection.
    func appendMicrophoneAudio(_ sampleBuffer: CMSampleBuffer, timing: CapturedAudioFrameTiming?) {
        guard let pcmBuffer = sampleBuffer.toPCMBuffer() else { return }

        // Create or recreate converter when source format changes
        bufferLock.lock()
        let sourceFormat = pcmBuffer.format
        if converter == nil || converter?.inputFormat != sourceFormat {
            if converter != nil {
                NSLog("[Audio] Input format changed, rebuilding converter: %@", sourceFormat.description)
            }
            converter = MicrophonePCMConverter(from: sourceFormat, to: Self.targetFormat)
            frameTimestampTimeline.reset(bufferedByteCount: frameBuffer.count)
            NSLog("[Audio] Input format: %@", sourceFormat.description)
            DebugFileLogger.log(
                "audio input format rate=\(sourceFormat.sampleRate) channels=\(sourceFormat.channelCount) interleaved=\(sourceFormat.isInterleaved)"
            )
        }
        guard let conv = converter else {
            bufferLock.unlock()
            return
        }
        bufferLock.unlock()
        let converted: Bool
        if let mono = conv.monoBuffer(from: pcmBuffer) {
            converted = convertCapturedAudio(mono, using: conv.resampler, sourceTimestamp: timing?.sourceStartedAt,
                                             sourceClock: timing?.clock ?? .uptime)
        } else {
            converted = failConversion(reason: "channelMix")
        }
        if !converted {
            bufferLock.withLock {
                if converter === conv { converter = nil }
            }
        }
    }

    // MARK: - Internal

    /// Feeds native wireless PCM through the existing frame/chunk consumers without resampling.
    /// Args: data: Mono PCM16 at 16 kHz; timing: True first-sample capture time, or nil when unknown.
    /// Returns: False for malformed or oversized packets; no samples are appended on failure.
    @discardableResult
    func appendWirelessPCM(_ data: Data, timing: CapturedAudioFrameTiming?) -> Bool {
        guard !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size),
              data.count <= PetWirelessProtocol.maxPCM else { return false }
        let clock = timing?.clock ?? .uptime
        bufferLock.lock()
        if timestampedAudioFrameHandler != nil {
            frameTimestampTimeline.appendInput(sampleCount: data.count / MemoryLayout<Int16>.size,
                sampleRate: Self.sampleRate, capturedAt: timing?.sourceStartedAt,
                historyDuration: 0, clockID: clock.id)
            frameTimestampTimeline.appendOutput(sampleCount: data.count / MemoryLayout<Int16>.size)
        }
        if retainsRecordedAudio { accumulatedAudio.append(data) }
        frameBuffer.append(data)
        let timestampedFrames = emitFullFrames(clock: clock)
        emitFullChunks(appending: data)
        let timestampedHandler = timestampedAudioFrameHandler
        bufferLock.unlock()
        for frame in timestampedFrames { timestampedHandler?(frame.data, frame.timing) }
        publishAudioLevel(from: data)
        return true
    }

    /// Converts one captured PCM buffer and drains residual output before returning.
    ///
    /// Args:
    ///   pcmBuffer: Capture-rate PCM with the source packet's original frame count.
    ///   converter: Existing streaming converter, retaining its normal priming behavior.
    ///   sourceTimestamp: Original first-sample source PTS, or nil for unknown timing.
    ///   sourceClock: Frozen source-to-uptime correlation; synthetic conversion defaults to uptime.
    /// Returns:
    ///   True only after the converter consumed this input and exhausted available output.
    ///   False invalidates timing; the capture owner must replace the failed converter.
    @discardableResult
    func convertCapturedAudio(_ pcmBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter,
                              sourceTimestamp: TimeInterval?,
                              sourceClock: AudioCaptureClockSnapshot = .uptime) -> Bool {
        let outputFrames = ceil(Double(pcmBuffer.frameLength) * Self.sampleRate / pcmBuffer.format.sampleRate)
        guard outputFrames.isFinite, outputFrames > 0, outputFrames <= Double(AVAudioFrameCount.max) else {
            return failConversion(reason: "invalidCapacity")
        }
        let frameCapacity = AVAudioFrameCount(outputFrames)
        guard let convertedBuffer = AVAudioPCMBuffer(
            pcmFormat: Self.targetFormat,
            frameCapacity: frameCapacity
        ) else { return failConversion(reason: "outputAllocation") }

        nonisolated(unsafe) var hasData = true
        let tracksTimestamps = bufferLock.withLock { timestampedAudioFrameHandler != nil }
        // PCM format-only conversion has no resampling history; its priming properties do not apply.
        let needsResamplingPriming = tracksTimestamps
            && converter.inputFormat.sampleRate != converter.outputFormat.sampleRate
        let normalPriming = !needsResamplingPriming || converter.primeMethod == .normal
        let primeInfo = needsResamplingPriming
            ? converter.primeInfo : AVAudioConverterPrimeInfo(leadingFrames: 0, trailingFrames: 0)
        let historyDuration = (Double(primeInfo.leadingFrames) + Double(primeInfo.trailingFrames))
            / pcmBuffer.format.sampleRate

        // A full output buffer can contain only older input. Keep this input alive
        // across drain passes until the converter actually asks for it once.
        for _ in 0..<Self.maximumConverterDrainPasses {
            convertedBuffer.frameLength = 0
            var error: NSError?
            let inputPendingBeforePass = hasData
            let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
                if hasData {
                    hasData = false
                    self.bufferLock.withLock {
                        if self.timestampedAudioFrameHandler != nil {
                            if normalPriming {
                                self.frameTimestampTimeline.appendInput(
                                    sampleCount: Int(pcmBuffer.frameLength),
                                    sampleRate: pcmBuffer.format.sampleRate,
                                    capturedAt: sourceTimestamp,
                                    historyDuration: historyDuration,
                                    clockID: sourceClock.id
                                )
                            } else {
                                self.frameTimestampTimeline.reset(
                                    bufferedByteCount: self.frameBuffer.count,
                                    suppressUntilConverterReset: true
                                )
                            }
                        }
                    }
                    outStatus.pointee = .haveData
                    return pcmBuffer
                }
                outStatus.pointee = .noDataNow
                return nil
            }

            guard status != .error, error == nil else {
                return failConversion(reason: "converterError")
            }

            let byteCount = Int(convertedBuffer.frameLength) * MemoryLayout<Int16>.size
            if byteCount > 0 {
                guard let mData = convertedBuffer.audioBufferList.pointee.mBuffers.mData else {
                    return failConversion(reason: "missingOutput")
                }
                let chunk = Data(bytes: mData, count: byteCount)

                bufferLock.lock()
                if timestampedAudioFrameHandler != nil {
                    frameTimestampTimeline.appendOutput(sampleCount: Int(convertedBuffer.frameLength))
                }
                if retainsRecordedAudio { accumulatedAudio.append(chunk) }
                frameBuffer.append(chunk)
                let timestampedFrames = emitFullFrames(clock: sourceClock)
                emitFullChunks(appending: chunk)
                let timestampedHandler = timestampedAudioFrameHandler
                bufferLock.unlock()
                for frame in timestampedFrames {
                    timestampedHandler?(frame.data, frame.timing)
                }
                publishAudioLevel(from: chunk)
            }
            if status == .inputRanDry, !hasData { return true }
            guard status == .haveData,
                  byteCount > 0 || inputPendingBeforePass != hasData else {
                return failConversion(reason: "noProgress")
            }
        }
        return failConversion(reason: "drainBudgetExceeded")
    }

    /// Revokes converter timing and emits bounded, non-identifying failure diagnostics.
    ///
    /// Args:
    ///   reason: Fixed internal category describing why the converter must be rebuilt.
    /// Returns:
    ///   False so the capture owner replaces this converter before the next input.
    private func failConversion(reason: String) -> Bool {
        bufferLock.withLock {
            conversionDiscontinuityPending = true
            frameTimestampTimeline.reset(
                bufferedByteCount: frameBuffer.count,
                suppressUntilConverterReset: true
            )
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastConversionFailureDiagnosticAt >= Self.conversionFailureDiagnosticInterval {
            lastConversionFailureDiagnosticAt = now
            DebugFileLogger.log("audio conversion: rebuilding converter reason=\(reason)")
        }
        return false
    }

    /// Captures one source-clock correlation without confusing clock drift with missing PCM.
    ///
    /// Args:
    ///   sampleBuffer: Input whose PTS belongs to the active session clock.
    ///   output: Output used to reject an earlier capture graph.
    /// Returns:
    ///   Original PTS plus one measured source/host correlation, or nil for invalid timing.
    private func captureTiming(_ sampleBuffer: CMSampleBuffer, output: AVCaptureOutput)
        -> CapturedAudioFrameTiming? {
        let clock = stateLock.withLock { () -> CMClock? in
            guard activeOutput === output else { return nil }
            return captureSession?.synchronizationClock
        }
        guard let clock else { return nil }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentation.isNumeric else { return nil }
        let hostClock = CMClockGetHostTimeClock()
        var relativeRate = 0.0
        var sourceAnchor = CMTime.invalid
        var hostAnchor = CMTime.invalid
        let status = CMSyncGetRelativeRateAndAnchorTime(
            clock, relativeTo: hostClock, relativeRateOut: &relativeRate,
            anchorTimeOut: &sourceAnchor, relativeToAnchorTimeOut: &hostAnchor
        )
        guard status == noErr, sourceAnchor.isNumeric, hostAnchor.isNumeric,
              relativeRate.isFinite, relativeRate > 0 else { return nil }
        let sourceTime = CMTimeGetSeconds(presentation)
        let hostPresentation = CMTimeGetSeconds(hostAnchor)
            + (sourceTime - CMTimeGetSeconds(sourceAnchor)) / relativeRate
        let uptime = ProcessInfo.processInfo.systemUptime
        let hostNow = CMClockGetTime(hostClock)
        let uptimeAfterHostRead = ProcessInfo.processInfo.systemUptime
        guard hostNow.isNumeric else { return nil }
        return stateLock.withLock {
            guard activeOutput === output else { return nil }
            if captureSourceClock.map({ !CFEqual($0, clock) }) ?? true {
                captureSourceClock = clock
                captureClockID = AudioCaptureClockID(capture: captureClockID.capture,
                                                     epoch: captureClockID.epoch &+ 1)
                captureTimestampMapper.reset()
            }
            guard let capturedAt = captureTimestampMapper.map(
                hostPresentation: hostPresentation, uptime: uptime,
                hostNow: CMTimeGetSeconds(hostNow), uptimeAfterHostRead: uptimeAfterHostRead
            ) else { return nil }
            return CapturedAudioFrameTiming(sourceStartedAt: sourceTime, clock: AudioCaptureClockSnapshot(
                id: captureClockID, sourceAnchor: sourceTime, uptimeAnchor: capturedAt,
                relativeRate: relativeRate
            ))
        }
    }

    /// Returns the full recorded PCM audio since the last start().
    func getRecordedAudio() -> Data {
        bufferLock.lock()
        let data = accumulatedAudio
        bufferLock.unlock()
        return data
    }

    /// Emit all complete chunks from the buffer. Must be called with bufferLock held.
    private func emitFullChunks(appending data: Data) {
        guard retainsRecordedAudio || onAudioChunk != nil else { return }
        buffer.append(data)
        while buffer.count >= Self.chunkByteSize {
            let chunk = buffer.prefix(Self.chunkByteSize)
            buffer.removeFirst(Self.chunkByteSize)
            onAudioChunk?(Data(chunk))
        }
    }

    /// Emits all complete 20ms PCM frames from the frame buffer.
    ///
    /// The callback mirrors Python MyType's `block_ms=20` capture path so wakeup
    /// and silence detection use the same temporal resolution as the old app.
    ///
    /// Args:
    ///   clock: One correlation used for all source positions emitted in this conversion pass.
    /// Returns:
    ///   Optional timestamped deliveries, invoked after releasing bufferLock.
    private func emitFullFrames(clock: AudioCaptureClockSnapshot) -> [(data: Data, timing: CapturedAudioFrameTiming?)] {
        var timestampedFrames: [(data: Data, timing: CapturedAudioFrameTiming?)] = []
        while frameBuffer.count >= Self.frameByteSize {
            let frame = Data(frameBuffer.prefix(Self.frameByteSize))
            frameBuffer.removeFirst(Self.frameByteSize)
            if timestampedAudioFrameHandler != nil {
                let source = frameTimestampTimeline.takeFrame(byteCount: Self.frameByteSize)
                let timing = source.flatMap { stamp -> CapturedAudioFrameTiming? in
                    guard !conversionDiscontinuityPending, stamp.clockID == clock.id, clock.isValid else { return nil }
                    return CapturedAudioFrameTiming(sourceStartedAt: stamp.time, clock: clock)
                }
                timestampedFrames.append((data: frame, timing: timing))
                conversionDiscontinuityPending = false
            }
            onAudioFrame?(frame)
        }
        return timestampedFrames
    }

    /// Meters the PCM delivered to recognition, including speech on secondary microphone channels.
    private func publishAudioLevel(from pcm: Data) {
        guard retainsRecordedAudio || onAudioLevel != nil else { return }
        levelCounter += 1
        guard levelCounter.isMultiple(of: 3) else { return }
        let heartbeat = levelCounter.isMultiple(of: 300)
        guard onAudioLevel != nil || heartbeat else { return }

        let rms = Self.pcm16FrameStats(from: pcm).rms
        let decibels = 20 * log10(max(rms / Float(Int16.max), 1e-7))
        let level = max(0, min(1, (decibels + 50) / 50))
        onAudioLevel?(level)
        if heartbeat {
            DebugFileLogger.log("audio heartbeat callback=\(levelCounter) bufferSize=\(bufferSize()) rms=\(Int(rms)) level=\(String(format: "%.3f", level))")
        }
    }

    private func bufferSize() -> Int {
        bufferLock.lock()
        let size = buffer.count
        bufferLock.unlock()
        return size
    }

    private func drainOutputQueue() {
        if DispatchQueue.getSpecific(key: outputQueueKey) == outputQueueTag {
            return  // already on outputQueue, skip to avoid deadlock
        }
        outputQueue.sync {}
    }

    private func flushRemaining() {
        bufferLock.lock()
        let remaining = buffer
        buffer = Data()
        bufferLock.unlock()

        if !remaining.isEmpty {
            onAudioChunk?(remaining)
        }
    }
}

/// Averages microphone channels at the capture rate, then resamples a single stream for ASR.
private final class MicrophonePCMConverter {
    let inputFormat: AVAudioFormat
    let resampler: AVAudioConverter
    private let mixer: AudioConverterRef?

    init?(from input: AVAudioFormat, to output: AVAudioFormat) {
        let monoFormat = input.channelCount == 1 ? input
            : AVAudioFormat(standardFormatWithSampleRate: input.sampleRate, channels: 1)
        guard let monoFormat, let resampler = AVAudioConverter(from: monoFormat, to: output) else { return nil }
        self.inputFormat = input
        self.resampler = resampler
        guard input.channelCount > 1 else {
            mixer = nil
            return
        }

        var nativeMixer: AudioConverterRef?
        guard AudioConverterNew(input.streamDescription, monoFormat.streamDescription, &nativeMixer) == noErr,
              let nativeMixer else { return nil }
        // Each physical input contributes 1/N, including muted channels and labeled surround channels.
        let gains = [Float32](repeating: 1 / Float32(input.channelCount), count: Int(input.channelCount))
        var downmix: UInt32 = 1
        guard AudioConverterSetProperty(nativeMixer, kAudioConverterPropertyPerformDownmix,
                                        UInt32(MemoryLayout.size(ofValue: downmix)), &downmix) == noErr,
              AudioConverterSetProperty(nativeMixer, kAudioConverterPropertyChannelMixMap,
                                        UInt32(gains.count * MemoryLayout<Float32>.size), gains) == noErr else {
            AudioConverterDispose(nativeMixer)
            return nil
        }
        mixer = nativeMixer
    }

    deinit {
        if let mixer { AudioConverterDispose(mixer) }
    }

    func monoBuffer(from input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let mixer else { return input }
        guard let mono = AVAudioPCMBuffer(pcmFormat: resampler.inputFormat, frameCapacity: input.frameLength) else {
            return nil
        }
        mono.frameLength = input.frameLength
        guard AudioConverterConvertComplexBuffer(mixer, input.frameLength, input.audioBufferList,
                                                 mono.mutableAudioBufferList) == noErr else { return nil }
        return mono
    }
}

// MARK: - CMSampleBuffer → AVAudioPCMBuffer

private extension CMSampleBuffer {
    func toPCMBuffer() -> AVAudioPCMBuffer? {
        guard let description = formatDescription, description.mediaSubType == .linearPCM,
              let frameCount = AVAudioFrameCount(exactly: numSamples), frameCount > 0 else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        pcmBuffer.frameLength = frameCount
        do {
            try copyPCMData(fromRange: 0..<Int(frameCount), into: pcmBuffer.mutableAudioBufferList)
            return pcmBuffer
        } catch {
            return nil
        }
    }
}
