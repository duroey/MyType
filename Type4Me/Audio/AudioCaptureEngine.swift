@preconcurrency import AVFoundation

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

    /// Optional 20ms frame callback whose timestamp is the first captured sample's uptime.
    /// Install before start(). Invalid or discontinuous capture timing produces nil.
    var onTimestampedAudioFrame: ((Data, TimeInterval?) -> Void)? {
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
    private let stateLock = NSLock()
    private var captureTimestampMapper = CaptureClockTimestampMapper()
    private let bufferLock = NSLock()
    private var buffer = Data()
    private var frameBuffer = Data()
    private var timestampedAudioFrameHandler: ((Data, TimeInterval?) -> Void)?
    private var frameTimestampTimeline = AudioFrameTimestampTimeline()
    /// Survives converter/timeline replacement until a delivered frame revokes old evidence.
    private var conversionDiscontinuityPending = false
    private var accumulatedAudio = Data()
    /// Disable before starting when a bounded external queue owns the complete audio.
    var retainsRecordedAudio = true
    private var converter: AVAudioConverter?
    private let outputQueue = DispatchQueue(label: "com.mytype.audiocapture")
    private let outputQueueKey = DispatchSpecificKey<UInt8>()
    private let outputQueueTag: UInt8 = 1
    private var activeOutput: AVCaptureAudioDataOutput?
    private var activeInputUID: String?
    private var companionCapture = false
    private var captureStopping = false
    private var captureFailureReported = false
    private var captureFailureHandler: (@Sendable (AudioCaptureError) -> Void)?
    private var levelCounter = 0
    private var sessionNotificationTokens: [NSObjectProtocol] = []
    private var lastConversionFailureDiagnosticAt: TimeInterval = 0

    // MARK: - Warm-up

    private var isWarmedUp = false
    override init() {
        super.init()
        outputQueue.setSpecific(key: outputQueueKey, value: outputQueueTag)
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
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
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

        try startWithAVCapture()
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

    private func clearCaptureState() {
        stateLock.withLock {
            captureFailureHandler = nil
            companionCapture = false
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
            activeOutput === output && !captureFailureReported && companionCapture == companionRequired
        }
        guard isActiveOutput else { return }
        let needsTimestamps = bufferLock.withLock { timestampedAudioFrameHandler != nil }
        let sourceTimestamp = needsTimestamps ? captureTimestamp(sampleBuffer, output: output) : nil
        guard let pcmBuffer = sampleBuffer.toPCMBuffer() else { return }

        // Emit audio level ~20 times/sec (every 3rd callback at typical 60Hz buffer rate)
        levelCounter += 1
        if levelCounter % 3 == 0, let onAudioLevel {
            let level = Self.calculateLevel(from: pcmBuffer)
            onAudioLevel(level)
        }

        // Heartbeat log every ~5s (300 callbacks at ~60Hz)
        if levelCounter % 300 == 0 {
            let level = Self.calculateLevel(from: pcmBuffer)
            DebugFileLogger.log("audio heartbeat callback=\(levelCounter) bufferSize=\(buffer.count) level=\(String(format: "%.3f", level))")
        }

        // Create or recreate converter when source format changes
        bufferLock.lock()
        let sourceFormat = pcmBuffer.format
        if converter == nil || converter?.inputFormat != sourceFormat {
            if converter != nil {
                NSLog("[Audio] Input format changed, rebuilding converter: %@", sourceFormat.description)
            }
            converter = AVAudioConverter(from: sourceFormat, to: Self.targetFormat)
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
        if !convertCapturedAudio(pcmBuffer, using: conv, sourceTimestamp: sourceTimestamp) {
            bufferLock.withLock {
                if converter === conv { converter = nil }
            }
        }
    }

    // MARK: - Internal

    /// Converts one captured PCM buffer and drains residual output before returning.
    ///
    /// Args:
    ///   pcmBuffer: Unmodified source audio supplied by the existing capture path.
    ///   converter: Existing streaming converter, retaining its normal priming behavior.
    ///   sourceTimestamp: Actual first-sample capture uptime, or nil for unknown timing.
    /// Returns:
    ///   True only after the converter consumed this input and exhausted available output.
    ///   False invalidates timing; the capture owner must replace the failed converter.
    @discardableResult
    func convertCapturedAudio(_ pcmBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter,
                              sourceTimestamp: TimeInterval?) -> Bool {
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
                                    historyDuration: historyDuration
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
                buffer.append(chunk)
                let timestampedFrames = emitFullFrames()
                emitFullChunks()
                let timestampedHandler = timestampedAudioFrameHandler
                bufferLock.unlock()
                for frame in timestampedFrames {
                    timestampedHandler?(frame.data, frame.startedAt)
                }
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

    /// Maps capture PTS to uptime without turning an output-queue delay into freshness.
    ///
    /// Args:
    ///   sampleBuffer: Input whose PTS belongs to the active session clock.
    ///   output: Output used to reject an earlier capture graph.
    /// Returns:
    ///   Actual capture uptime, or nil if any clock value is unavailable or invalid.
    private func captureTimestamp(_ sampleBuffer: CMSampleBuffer, output: AVCaptureOutput) -> TimeInterval? {
        let clock = stateLock.withLock { () -> CMClock? in
            guard activeOutput === output else { return nil }
            return captureSession?.synchronizationClock
        }
        guard let clock else { return nil }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentation.isNumeric else { return nil }
        let hostClock = CMClockGetHostTimeClock()
        let hostPresentation = CMSyncConvertTime(presentation, from: clock, to: hostClock)
        guard hostPresentation.isNumeric else { return nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        let hostNow = CMClockGetTime(hostClock)
        let uptimeAfterHostRead = ProcessInfo.processInfo.systemUptime
        guard hostNow.isNumeric else { return nil }
        return stateLock.withLock {
            guard activeOutput === output else { return nil }
            return captureTimestampMapper.map(
                hostPresentation: CMTimeGetSeconds(hostPresentation), uptime: uptime,
                hostNow: CMTimeGetSeconds(hostNow), uptimeAfterHostRead: uptimeAfterHostRead
            )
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
    private func emitFullChunks() {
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
    /// Returns:
    ///   Optional timestamped deliveries, invoked after releasing bufferLock.
    private func emitFullFrames() -> [(data: Data, startedAt: TimeInterval?)] {
        var timestampedFrames: [(data: Data, startedAt: TimeInterval?)] = []
        while frameBuffer.count >= Self.frameByteSize {
            let frame = Data(frameBuffer.prefix(Self.frameByteSize))
            frameBuffer.removeFirst(Self.frameByteSize)
            if timestampedAudioFrameHandler != nil {
                let startedAt = frameTimestampTimeline.takeFrame(byteCount: Self.frameByteSize)
                timestampedFrames.append((data: frame,
                    startedAt: conversionDiscontinuityPending ? nil : startedAt))
                conversionDiscontinuityPending = false
            }
            onAudioFrame?(frame)
        }
        return timestampedFrames
    }

    /// RMS → normalized 0..1 level from float PCM buffer.
    private static func calculateLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }

        let ptr = channelData[0]
        var sum: Float = 0
        // Sample every 16th frame for efficiency (256 samples max)
        let stride = max(1, frames / 256)
        var count = 0
        var i = 0
        while i < frames {
            sum += ptr[i] * ptr[i]
            count += 1
            i += stride
        }
        let rms = sqrt(sum / Float(count))
        let db = 20 * log10(max(rms, 1e-7))
        // Map -50dB..0dB → 0..1
        return max(0, min(1, (db + 50) / 50))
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

/// Maps streaming converter output to capture time without altering any PCM bytes.
/// All access is serialized by AudioCaptureEngine.bufferLock.
private struct AudioFrameTimestampTimeline {
    private struct SourceSpan {
        let startOffset: TimeInterval
        let endOffset: TimeInterval
        let capturedAt: TimeInterval?
        let continuity: Int
    }

    private struct FrameSpan {
        var byteCount: Int
        var startedAt: TimeInterval?
        let continuity: Int
    }

    /// Allows clock-conversion rounding within two target samples, not a new frame.
    private static let continuityTolerance = 2 / AudioCaptureEngine.sampleRate
    private static let discontinuityGuard = Double(AudioCaptureEngine.frameDurationMs) / 1_000
    private static let maximumSourceSpans = 128
    private static let bytesPerSample = MemoryLayout<Int16>.size

    private var sourceSpans: [SourceSpan] = []
    private var frameSpans: [FrameSpan] = []
    private var inputOffset: TimeInterval = 0
    private var outputSampleCount: Int64 = 0
    private var previousInputEnd: TimeInterval?
    private var untrustedUntilOffset: TimeInterval = 0
    private var continuity = 0
    private var suppressed = false

    /// Resets metadata at start/stop/format changes, preserving unknown partial bytes.
    ///
    /// Args:
    ///   bufferedByteCount: Existing PCM partial frame whose old timing is discarded.
    ///   suppressUntilConverterReset: Whether converter state has become untraceable.
    mutating func reset(bufferedByteCount: Int = 0, suppressUntilConverterReset: Bool = false) {
        sourceSpans.removeAll(keepingCapacity: true)
        frameSpans.removeAll(keepingCapacity: true)
        inputOffset = 0
        outputSampleCount = 0
        previousInputEnd = nil
        untrustedUntilOffset = 0
        continuity &+= 1
        suppressed = suppressUntilConverterReset
        if bufferedByteCount > 0 {
            frameSpans.append(FrameSpan(byteCount: bufferedByteCount, startedAt: nil, continuity: continuity))
        }
    }

    /// Records only audio actually handed to the converter's input callback.
    ///
    /// Args:
    ///   sampleCount: Input samples in this source buffer.
    ///   sampleRate: Actual input format rate, before resampling.
    ///   capturedAt: Uptime corresponding to its first captured sample, if known.
    ///   historyDuration: Converter filter context that can cross a source discontinuity.
    mutating func appendInput(sampleCount: Int, sampleRate: Double, capturedAt: TimeInterval?,
                              historyDuration: TimeInterval) {
        guard !suppressed else { return }
        guard sampleCount > 0, sampleRate.isFinite, sampleRate > 0,
              historyDuration.isFinite, historyDuration >= 0 else {
            suppressed = true
            sourceSpans.removeAll(keepingCapacity: true)
            return
        }
        let duration = Double(sampleCount) / sampleRate
        let timestamp = capturedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let followsPrevious = timestamp.flatMap { time in
            previousInputEnd.map { abs(time - $0) <= Self.continuityTolerance }
        } ?? false
        if inputOffset > 0, !followsPrevious {
            continuity &+= 1
            untrustedUntilOffset = inputOffset + max(historyDuration, Self.discontinuityGuard)
        }
        let endOffset = inputOffset + duration
        guard endOffset.isFinite else {
            suppressed = true
            sourceSpans.removeAll(keepingCapacity: true)
            return
        }
        sourceSpans.append(SourceSpan(startOffset: inputOffset, endOffset: endOffset,
                                      capturedAt: timestamp, continuity: continuity))
        inputOffset = endOffset
        previousInputEnd = timestamp.map { $0 + duration }
        if sourceSpans.count > Self.maximumSourceSpans {
            // A converter that keeps accepting input without output cannot grow metadata forever.
            sourceSpans.removeAll(keepingCapacity: true)
            suppressed = true
        }
    }

    /// Associates converted samples with their original source interval, including backlog.
    ///
    /// Args:
    ///   sampleCount: Actual samples emitted by this conversion, after resampling.
    mutating func appendOutput(sampleCount: Int) {
        guard sampleCount > 0 else { return }
        let startOffset = Double(outputSampleCount) / AudioCaptureEngine.sampleRate
        let addition = outputSampleCount.addingReportingOverflow(Int64(sampleCount))
        if addition.overflow { suppressed = true }
        let endOffset = addition.overflow
            ? startOffset : Double(addition.partialValue) / AudioCaptureEngine.sampleRate
        let stamp = suppressed ? nil : timestamp(startOffset: startOffset, endOffset: endOffset)
        frameSpans.append(FrameSpan(byteCount: sampleCount * Self.bytesPerSample,
                                   startedAt: stamp?.time, continuity: stamp?.continuity ?? continuity))
        if !addition.overflow { outputSampleCount = addition.partialValue }
        sourceSpans.removeAll { $0.endOffset <= endOffset }
    }

    /// Consumes the exact same bytes as a complete PCM frame without joining time gaps.
    ///
    /// Args:
    ///   byteCount: Complete 20ms frame size consumed from the existing audio buffer.
    /// Returns:
    ///   Its first-sample uptime only when every part belongs to one continuous interval.
    mutating func takeFrame(byteCount: Int) -> TimeInterval? {
        var remaining = byteCount
        var firstTime: TimeInterval?
        var expectedTime: TimeInterval?
        var expectedContinuity: Int?
        var valid = true
        while remaining > 0 {
            guard !frameSpans.isEmpty else {
                suppressed = true
                return nil
            }
            var span = frameSpans[0]
            let consumed = min(remaining, span.byteCount)
            let duration = Double(consumed / Self.bytesPerSample) / AudioCaptureEngine.sampleRate
            if let time = span.startedAt {
                if remaining == byteCount { firstTime = time }
                if let expectedTime, abs(time - expectedTime) > Self.continuityTolerance { valid = false }
                expectedTime = time + duration
                span.startedAt = time + duration
            } else {
                valid = false
            }
            if let expectedContinuity, expectedContinuity != span.continuity { valid = false }
            expectedContinuity = span.continuity
            span.byteCount -= consumed
            remaining -= consumed
            if span.byteCount == 0 { frameSpans.removeFirst() }
            else { frameSpans[0] = span }
        }
        return valid ? firstTime : nil
    }

    /// Looks up output positions in the bounded source timeline rather than callback time.
    ///
    /// Args:
    ///   startOffset: Cumulative output start, in seconds from converter initialization.
    ///   endOffset: Cumulative output end on that same virtual sample timeline.
    /// Returns:
    ///   Capture start and continuity marker, or nil across unknown/gapped input.
    private func timestamp(startOffset: TimeInterval, endOffset: TimeInterval)
        -> (time: TimeInterval, continuity: Int)? {
        guard startOffset >= untrustedUntilOffset, endOffset > startOffset,
              endOffset <= inputOffset + Self.continuityTolerance else { return nil }
        var firstTime: TimeInterval?
        var intervalContinuity: Int?
        var coveredUntil = startOffset
        for span in sourceSpans where span.endOffset > startOffset && span.startOffset < endOffset {
            guard span.startOffset <= coveredUntil + Self.continuityTolerance,
                  let capturedAt = span.capturedAt else { return nil }
            let overlapStart = max(startOffset, span.startOffset)
            let captureTime = capturedAt + overlapStart - span.startOffset
            if firstTime == nil { firstTime = captureTime - (overlapStart - startOffset) }
            if let intervalContinuity, intervalContinuity != span.continuity { return nil }
            if let firstTime,
               abs(captureTime - (firstTime + overlapStart - startOffset)) > Self.continuityTolerance { return nil }
            intervalContinuity = span.continuity
            coveredUntil = min(span.endOffset, endOffset)
        }
        guard coveredUntil >= endOffset - Self.continuityTolerance,
              let firstTime, let intervalContinuity else { return nil }
        return (time: firstTime, continuity: intervalContinuity)
    }
}

// MARK: - CMSampleBuffer → AVAudioPCMBuffer

private extension CMSampleBuffer {
    func toPCMBuffer() -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(self),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return nil }

        guard let avFormat = AVAudioFormat(streamDescription: asbd) else { return nil }

        let frameCount = CMSampleBufferGetNumSamples(self)
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: AVAudioFrameCount(frameCount))
        else { return nil }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        guard let blockBuffer = CMSampleBufferGetDataBuffer(self) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)

        if let floatData = pcmBuffer.floatChannelData {
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: floatData[0])
        } else if let int16Data = pcmBuffer.int16ChannelData {
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: int16Data[0])
        } else {
            return nil
        }

        return pcmBuffer
    }
}
