import AppKit
import ApplicationServices

/// Resolves a safe frame budget for the focus-to-session ownership handoff.
enum FocusExternalAudioHandoffCapacityPolicy {
    /// Mirrors the longest shared-session idle wait before a queued start is rejected.
    static let sharedRecordingStartWaitSeconds: TimeInterval = 3

    /// Calculates how many monitor frames cover shared-start wait plus safety margin.
    ///
    /// Args:
    ///   preRollFrames: Existing configured frame budget reused as claim-scheduling margin.
    ///   startWaitSeconds: Maximum time the shared recording start may remain queued.
    ///   frameDurationMs: Duration of one monitor frame in milliseconds.
    ///
    /// Returns:
    ///   A frame count covering the full wait plus the configured pre-roll margin.
    static func frameCapacity(
        preRollFrames: Int,
        startWaitSeconds: TimeInterval = sharedRecordingStartWaitSeconds,
        frameDurationMs: Int = AudioCaptureEngine.frameDurationMs
    ) -> Int {
        let normalizedPreRollFrames = max(0, preRollFrames)
        guard startWaitSeconds > 0, frameDurationMs > 0 else {
            return normalizedPreRollFrames
        }
        let waitMilliseconds = startWaitSeconds * 1_000
        let waitFrames = Int(ceil(waitMilliseconds / Double(frameDurationMs)))
        return waitFrames + normalizedPreRollFrames
    }
}

/// Buffers focus-triggered audio until the shared recognition session owns input.
struct FocusExternalAudioHandoffBuffer {
    enum Phase: Equatable {
        case inactive
        case buffering
        case direct
    }

    enum RouteResult: Equatable {
        case ignored
        case buffered
        case queuedForDirectDelivery
    }

    enum Delivery: Equatable {
        case audio(Data)
        case facePresence(Bool?, capturedAt: TimeInterval, maximumAge: TimeInterval)
        case end(String)
    }

    private(set) var phase: Phase = .inactive
    private(set) var generation = 0
    private(set) var bufferedFrames: [Data] = []
    private var maxBufferedFrames = 0
    private var deliveryFrames: [Delivery] = []
    private var deliveryReadIndex = 0
    private var tail: (decision: TimeInterval, reason: String)?
    private(set) var sealed = false
    private(set) var lastPacketEnd: TimeInterval?
    private var sealedReason: String?
    private var lastRoutedPacket: Int?
    private var retainUntilClaim = false
    var endRequested: Bool { tail != nil }

    /// Pin the packet crossing the decision uptime. Already queued older callbacks must drain first.
    mutating func requestEnd(at time: TimeInterval, reason: String) {
        guard phase != .inactive, tail == nil, !sealed else { return }
        tail = (time, reason)
        if let lastPacketEnd, lastPacketEnd > time { seal() }
    }

    mutating func seal() {
        guard let tail, !sealed else { return }
        sealed = true
        sealedReason = tail.reason
        if phase == .direct { deliveryFrames.append(.end(tail.reason)) }
    }

    var hasPendingDelivery: Bool {
        deliveryReadIndex < deliveryFrames.count
    }

    /// Starts a new bounded handoff window.
    ///
    /// Args:
    ///   maxBufferedFrames: Maximum number of post-trigger frames retained before claim.
    mutating func beginBuffering(maxBufferedFrames: Int, afterPacket: Int? = nil) {
        lastRoutedPacket = afterPacket
        retainUntilClaim = afterPacket != nil
        generation &+= 1
        self.maxBufferedFrames = max(0, maxBufferedFrames)
        tail = nil
        lastPacketEnd = nil
        sealedReason = nil
        sealed = false
        bufferedFrames.removeAll(keepingCapacity: true)
        deliveryFrames.removeAll(keepingCapacity: true)
        deliveryReadIndex = 0
        phase = .buffering
    }

    /// Routes one monitor frame according to current handoff ownership.
    ///
    /// Args:
    ///   frame: PCM frame received from the long-lived focus monitor.
    ///
    /// Returns:
    ///   How the frame was retained or queued for ordered delivery.
    mutating func route(_ frame: Data, packetNumber: Int? = nil, capturedEnd: TimeInterval? = nil) -> RouteResult {
        guard phase != .inactive, !sealed else { return .ignored }
        if let packetNumber {
            if let lastRoutedPacket, packetNumber <= lastRoutedPacket { return .ignored }
            lastRoutedPacket = packetNumber
        }
        lastPacketEnd = capturedEnd
        defer {
            if let tail, capturedEnd.map({ $0 > tail.decision }) ?? true { seal() }
        }
        switch phase {
        case .buffering:
            guard maxBufferedFrames > 0 else { return .ignored }
            bufferedFrames.append(frame)
            if !retainUntilClaim, bufferedFrames.count > maxBufferedFrames {
                bufferedFrames.removeFirst(bufferedFrames.count - maxBufferedFrames)
            }
            return .buffered

        case .direct:
            deliveryFrames.append(.audio(frame))
            return .queuedForDirectDelivery

        case .inactive:
            return .ignored
        }
    }

    /// Queue visual observations behind any audio already captured for this recording.
    mutating func routeFacePresence(_ present: Bool?, at time: TimeInterval, maximumAge: TimeInterval) -> Bool {
        guard phase == .direct, !sealed else { return false }
        deliveryFrames.append(.facePresence(present, capturedAt: time, maximumAge: maximumAge))
        return true
    }

    /// Atomically moves every retained claim frame into the ordered delivery queue.
    ///
    /// Returns:
    ///   The generation that now owns direct delivery, or `nil` without a pending claim.
    mutating func claimDirectDelivery() -> Int? {
        guard phase == .buffering else { return nil }
        deliveryFrames.append(contentsOf: bufferedFrames.map(Delivery.audio))
        bufferedFrames.removeAll(keepingCapacity: true)
        phase = .direct
        if let reason = sealedReason { deliveryFrames.append(.end(reason)) }
        return generation
    }

    /// Takes one frame for a serial delivery pump owned by the same focus generation.
    ///
    /// Args:
    ///   ownerGeneration: Focus generation that created the delivery pump.
    ///
    /// Returns:
    ///   The next ordered frame, or `nil` when ownership changed or the queue drained.
    mutating func takeNextDelivery(ownerGeneration: Int) -> Delivery? {
        guard phase == .direct,
              generation == ownerGeneration,
              deliveryReadIndex < deliveryFrames.count else {
            return nil
        }
        let frame = deliveryFrames[deliveryReadIndex]
        deliveryReadIndex += 1
        if deliveryReadIndex == deliveryFrames.count {
            deliveryFrames.removeAll(keepingCapacity: true)
            deliveryReadIndex = 0
        }
        return frame
    }

    /// Clears all queued frames and returns to inactive monitoring state.
    mutating func reset() {
        generation &+= 1
        phase = .inactive
        tail = nil
        sealed = false
        sealedReason = nil
        lastPacketEnd = nil
        bufferedFrames.removeAll(keepingCapacity: true)
        deliveryFrames.removeAll(keepingCapacity: true)
        deliveryReadIndex = 0
        maxBufferedFrames = 0
    }
}

/// Commits one automatic utterance before handing its audio to the shared session.
final class FocusAutomaticStartClaim: @unchecked Sendable {
    private enum State { case pending, claimed, cancelled }
    private let lock = NSLock()
    private var state = State.pending

    var isClaimed: Bool { lock.withLock { state == .claimed } }
    var isCancelled: Bool { lock.withLock { state == .cancelled } }

    /// Commits admission once, without reviving a cancelled pending utterance.
    ///
    /// Returns:
    ///   True after admission owns the utterance; false when cancellation won.
    @discardableResult
    func claim() -> Bool {
        lock.withLock {
            guard state != .cancelled else { return false }
            state = .claimed
            return true
        }
    }

    /// Revokes an unclaimed request atomically, preserving a completed claim.
    ///
    /// Returns:
    ///   True when cancellation owns the boundary; false after admission committed.
    func cancelUnlessClaimed() -> Bool {
        lock.withLock {
            guard state != .claimed else { return false }
            state = .cancelled
            return true
        }
    }
}

/// Retries only a transport-reported wireless failure, without competing with its stall deadline.
struct FocusWirelessMonitoringRecovery {
    private enum Configuration {
        static let initialDelay: TimeInterval = 1
        static let maximumDelay: TimeInterval = 4
    }
    private var nextDelay = Configuration.initialDelay
    private var retryAt: TimeInterval?

    /// Schedules one bounded-backoff retry after the current wireless lease actually fails.
    /// Args: error: Current capture failure; usesWirelessPet: Frozen source choice; now: Monotonic time.
    mutating func captureFailed(_ error: Error, usesWirelessPet: Bool, now: TimeInterval) {
        guard usesWirelessPet, let error = error as? AudioCaptureError,
              case .hardwareCompanionUnavailable = error, now.isFinite, retryAt == nil else { return }
        retryAt = now + nextDelay
        nextDelay = min(Configuration.maximumDelay, nextDelay * 2)
    }

    /// Grants one retry when the source is connected and automatic monitoring may own capture.
    /// Args: now: Monotonic time; canRetry: Connected, enabled, focused, and not recording manually.
    /// Returns: True once per failure; ineligible polls leave the pending retry intact.
    mutating func takeRetry(now: TimeInterval, canRetry: Bool) -> Bool {
        guard canRetry, now.isFinite, let retryAt, now >= retryAt else { return false }
        self.retryAt = nil
        return true
    }

    /// Cancels deferred recovery and restores the initial delay after actual audio or explicit stop.
    mutating func reset() {
        retryAt = nil
        nextDelay = Configuration.initialDelay
    }
}

@MainActor
final class FocusWakeupController {
    private struct FocusSignature: Equatable {
        let pid: pid_t
        let role: String
        let controlIdentity: CFTypeRef

        /// Compares exact control identities instead of potentially empty or duplicated labels.
        ///
        /// Args:
        ///   lhs: Previously admitted process and accessibility control.
        ///   rhs: Freshly resolved control, or a local opaque identity in a hardware-free fixture.
        /// Returns:
        ///   True only when the process, role, and actual control all agree.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.pid == rhs.pid && lhs.role == rhs.role && CFEqual(lhs.controlIdentity, rhs.controlIdentity)
        }
    }

    private struct PreRollFrame {
        let data: Data
        let startedAt: TimeInterval
        let timing: CapturedAudioFrameTiming?
        let speakerSourceGeneration: Int?
    }

    private struct AutomaticAdmission {
        let focus: FocusSignature
        let attentionEpoch: Int?
        let speechEvidenceStart: TimeInterval?
        let speakerSourceGeneration: Int?
    }

    private struct PendingAutomaticStart {
        let focus: FocusSignature
        let attentionEpoch: Int?
        let speakerSourceGeneration: Int?
    }

    private typealias FocusProbe = FocusWakeupRetentionPolicy<FocusSignature>.Probe

    private enum FocusProbeReason: String {
        case editable, permissionUnavailable, ownApplication, resolverUnavailable
        case focusedElementUnavailable, roleUnavailable, knownNonEditable
    }

    private struct Config {
        let enabled: Bool
        let minStartRMSThreshold: Float
        let startThresholdFloor: Float
        let fallbackStartThreshold: Float
        let rmsWindowFrames: Int
        let speechFrames: Int
        let preRollFrames: Int
        let rearmDelay: TimeInterval
        let pollInterval: TimeInterval
        let noFrameReopen: TimeInterval
        let falseStartCooldown: TimeInterval
        let speechProfileMinGap: Float
        let speechProfileBlend: Float
        let falseStartNoiseMargin: Float
        let falseStartSpeechCapBlend: Float
        let falseStartColdStartCapMultiplier: Float
        let focusRetentionConfig: FocusWakeupRetentionPolicy<FocusSignature>.Config

        /// Loads focus wakeup settings from UserDefaults.
        ///
        /// Returns:
        ///   Focus wakeup configuration with Python MyType-compatible defaults.
        static func load() -> Config {
            let defaults = UserDefaults.standard
            let enabled = FocusWakeupSettings.isEnabled(userDefaults: defaults)
            return Config(
                enabled: enabled,
                minStartRMSThreshold: Float(defaults.object(forKey: "tf_focusMinStartRMSThreshold") as? Double ?? 160),
                startThresholdFloor: Float(defaults.object(forKey: "tf_focusStartThresholdFloor") as? Double ?? 300),
                fallbackStartThreshold: Float(
                    defaults.object(forKey: "tf_focusStartThreshold") as? Double
                        ?? defaults.object(forKey: "tf_focusAutoStopRMSThreshold") as? Double
                        ?? 500
                ),
                rmsWindowFrames: max(1, defaults.integerOrDefault("tf_focusRMSWindowFrames", defaultValue: 10)),
                speechFrames: max(6, defaults.integerOrDefault("tf_focusSpeechFrames", defaultValue: 6)),
                preRollFrames: max(0, defaults.integerOrDefault("tf_focusPreRollFrames", defaultValue: 25)),
                rearmDelay: defaults.doubleOrDefault("tf_focusRearmDelay", defaultValue: 0.8),
                pollInterval: defaults.doubleOrDefault("tf_focusPollInterval", defaultValue: 0.35),
                noFrameReopen: defaults.doubleOrDefault("tf_focusNoFrameReopen", defaultValue: 1.0),
                falseStartCooldown: defaults.doubleOrDefault("tf_focusFalseStartCooldown", defaultValue: 2.5),
                speechProfileMinGap: Float(
                    defaults.object(forKey: "tf_focusSpeechProfileMinGap") as? Double ?? 200
                ),
                speechProfileBlend: Float(
                    defaults.object(forKey: "tf_focusSpeechProfileBlend") as? Double ?? 0.25
                ),
                falseStartNoiseMargin: Float(
                    defaults.object(forKey: "tf_focusFalseStartNoiseMargin") as? Double ?? 120
                ),
                falseStartSpeechCapBlend: Float(
                    defaults.object(forKey: "tf_focusFalseStartSpeechCapBlend") as? Double ?? 0.9
                ),
                falseStartColdStartCapMultiplier: Float(
                    defaults.object(forKey: "tf_focusFalseStartColdStartCapMultiplier") as? Double ?? 2
                ),
                focusRetentionConfig: FocusWakeupRetentionPolicy<FocusSignature>.Config(
                    maxUnknownPolls: max(0, defaults.integerOrDefault("tf_focusUnknownGracePolls", defaultValue: 4)),
                    maxUnknownDuration: max(0, defaults.doubleOrDefault("tf_focusUnknownGraceDuration", defaultValue: 1.5))
                )
            )
        }
    }

    private struct StartThresholdResolution {
        let noiseThreshold: Float
        let speechLowRMS: Float?
        let falseStartHighRMS: Float?
        let finalThreshold: Float
    }

    private weak var appState: AppState?
    private let session: RecognitionSession
    var onRecordingStartRequested: ((ProcessingMode, [Data], Float, Bool) -> Bool)?
    var onRecordingCancellationRequested: (() -> Void)?
    private let monitorAudio = FocusAudioMonitor()
    private var microphonePermissionGate = FocusMicrophonePermissionGate()
    private var monitoringRecovery = FocusMonitoringRecoveryPolicy()
    private var wirelessMonitoringRecovery = FocusWirelessMonitoringRecovery()
    private var monitoringDeviceUID: String?
    private var monitoringUsesWirelessPet = false
    private lazy var attentionMonitor = LookToSpeakMonitor(standbyAudio: monitorAudio.standbyAudio)
    private var isAttentionMonitoringRequested = false
    private var maximumAdmissionAudioAge = LookToSpeakSettings.Configuration().audioMaximumAge
    private var waitingAttentionEpoch: Int?
    private var pendingAutomaticStart: PendingAutomaticStart?
    private var automaticStartClaim: FocusAutomaticStartClaim?
    private var timer: Timer?
    private var systemSleeping = false
    private var focusClickMonitor: Any?
    private var currentFocus: FocusSignature?
    private var focusAudioNotBefore: TimeInterval = 0
    private var focusConfirmedAt: TimeInterval = 0
    private var audioStandby = false
    private var standbyClick: (at: TimeInterval, point: CGPoint)?
    private var pendingAudioCoverage: TimeInterval?
    private var lastFocusProbeReason: FocusProbeReason = .resolverUnavailable
    private var retainingUnavailableFocus = false
    private let focusAccessibilityConfiguration = (try? TextDeliveryConfiguration.bundled()) ?? .init()
    private var isMonitoringAudio: Bool { monitorAudio.state == .running }
    private var isFocusRecording = false
    private var isManualRecordingPaused = false
    private var rearmBlockedUntil = Date.distantPast
    private var rmsWindow: [Float] = []
    private var preRollFrames: [PreRollFrame] = []
    private var consecutiveSpeechFrames = 0
    private var monitorStartedAt: Date?
    private var lastFrameAt: Date?
    private var monitorFrameCount = 0
    private var config: Config
    private var focusRetentionPolicy: FocusWakeupRetentionPolicy<FocusSignature>
    private var lastFocusTriggerRMS: Float?
    private var acousticMode = FocusAcousticMode.noisy
    private var quietGate = QuietWakeupGate()
    private var quietCalibrationLastFrameAt: TimeInterval?
    private var quietCalibrationSpeechPaused = false
    private var quietDeviceUID: String?
    private var lastRecordingWasQuiet = false
    private var pendingInputDeviceChange = false

    /// Installs a successful calibration from the shared settings button.
    ///
    /// Args:
    ///   threshold: Quiet-mode threshold computed from that capture's ambient frames.
    func applyQuietCalibration(_ threshold: Float) {
        guard FocusWakeupSettings.isEnabled(), !isFocusRecording,
              FocusAcousticMode.resolve(UserDefaults.standard.string(forKey: FocusAcousticMode.storageKey)) == .quiet else { return }
        acousticMode = .quiet
        quietDeviceUID = AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
        quietGate = QuietWakeupGate(calibratedThreshold: threshold)
        appState?.quietCalibrationSecondsRemaining = 0
        appState?.quietCalibrationPauseReason = nil
        quietCalibrationSpeechPaused = false
    }

    /// Returns calibration only for the currently selected microphone and acoustic mode.
    ///
    /// Returns:
    ///   A frozen quiet threshold, or nil when calibration belongs to another device.
    func calibratedQuietThresholdForRecording() -> Float? {
        guard FocusWakeupSettings.isEnabled(), acousticMode == .quiet,
              FocusAcousticMode.resolve(UserDefaults.standard.string(forKey: FocusAcousticMode.storageKey)) == .quiet,
              quietDeviceUID == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid else { return nil }
        return quietGate.threshold
    }

    /// Rebinds the monitor after any effective device change, without cutting off a sentence.
    /// Active sessions retain their frozen gate and defer reopening until completion.
    func inputDeviceDidChange() {
        wirelessMonitoringRecovery.reset()
        pendingInputDeviceChange = true
        monitoringRecovery.request()
        performPendingMonitoringRecovery()
    }

    /// Revokes source-dependent calibration and schedules a fresh companion/ordinary capture.
    /// The app cancels active recognition before applying a mode switch or lost microphone.
    func hardwareCompanionInputDidChange() {
        cancelPendingAutomaticStart(reason: "hardware companion input changed")
        attentionMonitor.inputDeviceDidChange()
        isAttentionMonitoringRequested = false
        NoiseFloorCalibrator.cancel()
        NoiseFloorStore.invalidate()
        FocusWakeupLearningStore.resetForNoiseCalibration()
        resetQuietCalibration()
        inputDeviceDidChange()
    }

    /// Rechecks monitoring only after an explicit user action, preserving feature preferences.
    /// A busy driver or active sentence retains one request until capture is released.
    func retryMonitoring() {
        wirelessMonitoringRecovery.reset()
        config = Config.load()
        guard config.enabled else { return }
        monitoringRecovery.request()
        if timer == nil { start() }
        performPendingMonitoringRecovery()
        checkFocusedElement()
    }

    /// Reports only categorical state, without probing inputs or exposing captured content.
    var diagnosticStatus: FocusWakeupDiagnosticStatus {
        guard config.enabled, timer != nil else { return .disabled }
        if isFocusRecording { return .recording }
        if isManualRecordingPaused { return .manualPaused }
        if monitoringRecovery.isPending || monitorAudio.state == .stopping { return .releasingAudio }
        if !AXIsProcessTrusted() { return .waitingForAccessibility }
        if !PermissionManager.hasMicrophonePermission { return .waitingForMicrophone }
        if monitorAudio.state == .failed { return .audioFailed }
        guard currentFocus != nil else { return .noEditableFocus }
        guard isMonitoringAudio else { return .startingAudio }
        if quietCalibrationBlocksWakeup { return .calibratingAmbient }
        guard LookToSpeakSettings.isEnabled() else { return .ready }
        switch attentionMonitor.state {
        case .permissionDenied, .cameraUnavailable, .speakerUnavailable: return .cameraUnavailable
        case .attentive: return .waitingForSpeaker
        default: return .waitingForAttention
        }
    }

    /// Executes teardown once and waits for cleanup before granting one explicit retry.
    private func performPendingMonitoringRecovery() {
        let recordingOwnsAudio = isFocusRecording || isManualRecordingPaused
        if monitoringRecovery.beginIfPossible(recordingOwnsAudio: recordingOwnsAudio) {
            cancelAttentionCalibration()
            if pendingInputDeviceChange {
                pendingInputDeviceChange = false
                resetQuietCalibration()
            }
            stopAudioMonitoring(hideWaiting: true, resetAttention: true)
            rearmBlockedUntil = Date()
        }
        guard !recordingOwnsAudio else { return }
        let audioMonitor = monitorAudio
        if monitoringRecovery.completeIfReleased(resetFailure: { audioMonitor.resetFailure() }) {
            DebugFileLogger.log("focus wakeup: explicit monitoring recovery ready")
        }
    }
    private var closingSilence: FocusWindowSilence?
    private var stagingStandby = false
    private(set) var usesWindowEndpoint = false
    private var tailWatchdog: Task<Void, Never>?
    private var externalAudioHandoff = FocusExternalAudioHandoffBuffer()
    private var externalAudioDeliveryTask: Task<Void, Never>?
    private var externalAudioDeliveryTaskGeneration: Int?
    private var externalAudioSessionGeneration: Int?

    #if DEBUG
    /// Exposes only the re-arm deadline for hardware-free handoff tests.
    var rearmDeadlineForTesting: Date { rearmBlockedUntil }
    /// Exposes only whether an explicit recovery is deferred behind capture ownership.
    var hasPendingMonitoringRecoveryForTesting: Bool { monitoringRecovery.isPending }

    /// Exposes ambient collection without opening devices or changing preferences.
    var quietCalibrationRemainingForTesting: Int { quietGate.calibrationRemaining }
    /// Exposes only retained-frame count for device-free missing-timestamp admission checks.
    var preRollFrameCountForTesting: Int { preRollFrames.count }

    /// Selects a synthetic waiting source and focus window without opening capture or accessibility.
    /// Args: beganAt: Focus uptime; wireless: Frozen source kind; mode: Acoustic algorithm;
    ///   calibratedThreshold: Optional existing quiet-room calibration.
    func configureWaitingFocusForTesting(beganAt: TimeInterval, wireless: Bool,
                                        mode: FocusAcousticMode = .noisy, calibratedThreshold: Float? = nil) {
        monitoringUsesWirelessPet = wireless
        acousticMode = mode
        quietGate = QuietWakeupGate(calibratedThreshold: calibratedThreshold)
        beginFocusWindow(at: beganAt)
    }

    /// Passes one generated frame through the nonvisual production waiting path.
    /// Args: rms: Constant sample amplitude; startedAt: Capture uptime, or NaN; now: Delivery uptime.
    func consumeNonvisualWaitingAudioForTesting(rms: Int16, startedAt: TimeInterval, now: TimeInterval) {
        let samples = Array(repeating: rms, count: AudioCaptureEngine.samplesPerFrame)
        processWaitingMonitorAudio(samples.withUnsafeBytes { Data($0) }, startedAt: startedAt, now: now,
            requiresAttention: false, admission: { _ in nil }, confirmedSpeechStartedAt: { nil })
    }

    /// Exercises claimed-utterance routing without starting recognition or a physical source.
    /// Args: data: Synthetic PCM; timing: Original timing, which may be delayed or uncorrelated.
    /// Returns: The frame retained by the existing recording handoff.
    func receiveClaimedMonitorAudioForTesting(_ data: Data, timing: CapturedAudioFrameTiming?) -> Data? {
        isFocusRecording = true
        externalAudioHandoff.beginBuffering(maxBufferedFrames: 1)
        guard let owner = externalAudioHandoff.claimDirectDelivery() else { return nil }
        externalAudioDeliveryTask = Task {}
        defer {
            isFocusRecording = false
            resetExternalAudioHandoff()
        }
        handleMonitorAudio(data, timing: timing)
        guard case .audio(let frame) = externalAudioHandoff.takeNextDelivery(ownerGeneration: owner) else { return nil }
        return frame
    }

    /// Exercises interruption cleanup without starting or restarting physical capture.
    func interruptQuietCalibrationForTesting() {
        stopAudioMonitoring(awaitingAudioRecovery: true)
    }

    /// Sends synthetic waiting audio through the production admission and calibration ordering.
    ///
    /// Args:
    ///   rms: Constant PCM16 amplitude of one complete audio frame.
    ///   startedAt: Capture uptime of the synthetic frame.
    ///   now: Uptime at which the frame reaches the controller.
    ///   hasAttention: Whether visual attention admits this frame.
    ///   speechStartedAt: Optional confirmed speech onset for testing ambient exclusion.
    func consumeQuietWaitingAudioForTesting(
        rms: Int16, startedAt: TimeInterval, now: TimeInterval, hasAttention: Bool,
        speechStartedAt: TimeInterval? = nil
    ) {
        acousticMode = .quiet
        let samples = Array(repeating: rms, count: AudioCaptureEngine.samplesPerFrame)
        let data = samples.withUnsafeBytes { Data($0) }
        processWaitingMonitorAudio(data, startedAt: startedAt, now: now, requiresAttention: true,
            admission: { requiringSpeech in
                guard hasAttention, !requiringSpeech || speechStartedAt != nil else { return nil }
                return AutomaticAdmission(
                    focus: FocusSignature(pid: 42, role: "AXTextField", controlIdentity: NSObject()),
                    attentionEpoch: 1, speechEvidenceStart: requiringSpeech ? speechStartedAt : nil,
                    speakerSourceGeneration: nil
                )
            }, confirmedSpeechStartedAt: { speechStartedAt })
    }

    /// Exercises admission without enabling Look or touching an accessibility source.
    ///
    /// Args:
    ///   hasFocus: Whether an earlier probe established an editable control.
    ///   retainingUnknownFocus: Whether the latest probe only retained an unavailable control.
    /// Returns:
    ///   Whether the production admission path accepts this nonvisual start.
    func automaticAdmissionForTesting(hasFocus: Bool, retainingUnknownFocus: Bool) -> Bool {
        let previousFocus = currentFocus
        let previousRetention = retainingUnavailableFocus
        defer {
            currentFocus = previousFocus
            retainingUnavailableFocus = previousRetention
        }
        currentFocus = hasFocus ? FocusSignature(pid: 42, role: "AXTextField", controlIdentity: NSObject()) : nil
        retainingUnavailableFocus = retainingUnknownFocus
        return automaticAdmission(now: 0, requiringSpeech: false, lookToSpeakEnabled: false) != nil
    }

    /// Revalidates a queued claim using fake focus and authorization instead of devices.
    ///
    /// Args:
    ///   hasKnownFocus: Whether the fresh resolver probe identifies an editable input.
    ///   isSameControl: Whether both probes hold the same opaque identity, with identical process and role metadata.
    ///   alreadyClaimed: Whether recording already owns the utterance.
    /// Returns:
    ///   The production pending-start validation result.
    func pendingFocusValidationForTesting(
        hasKnownFocus: Bool, isSameControl: Bool, alreadyClaimed: Bool = false
    ) -> Bool {
        let previousRecording = isFocusRecording
        let previousPending = pendingAutomaticStart
        let previousClaim = automaticStartClaim
        let previousHandoff = externalAudioHandoff
        defer {
            isFocusRecording = previousRecording
            pendingAutomaticStart = previousPending
            automaticStartClaim = previousClaim
            externalAudioHandoff = previousHandoff
        }
        let identity = NSObject()
        let focus = FocusSignature(pid: 42, role: "AXGroup", controlIdentity: identity)
        isFocusRecording = true
        pendingAutomaticStart = PendingAutomaticStart(
            focus: focus, attentionEpoch: nil, speakerSourceGeneration: nil
        )
        let claim = FocusAutomaticStartClaim()
        automaticStartClaim = claim
        if alreadyClaimed { _ = claim.claim() }
        externalAudioHandoff.beginBuffering(maxBufferedFrames: 1)
        return validatePendingAutomaticStart(
            focusProbe: {
                guard hasKnownFocus else { return .unknown(pid: focus.pid) }
                let fresh = FocusSignature(
                    pid: focus.pid, role: focus.role, controlIdentity: isSameControl ? identity : NSObject()
                )
                return .editable(fresh, pid: fresh.pid)
            },
            attentionAuthorizationIsCurrent: { true }
        )
    }

    /// Attaches a suspended delivery worker without opening a microphone.
    ///
    /// Args:
    ///   task: Worker whose cancellation must match the capture lifecycle.
    func attachExternalAudioDeliveryForTesting(_ task: Task<Void, Never>) {
        isFocusRecording = true
        externalAudioDeliveryTask = task
    }
    #endif

    nonisolated static let focusWakeupModeIdKey = "tf_focusWakeupModeId"

    /// Creates a controller for focus-based automatic dictation.
    ///
    /// Args:
    ///   appState: Shared UI state used to start the floating bar.
    ///   session: Recognition session that performs ASR, LLM, and text injection.
    init(appState: AppState, session: RecognitionSession) {
        let config = Config.load()
        self.config = config
        self.focusRetentionPolicy = FocusWakeupRetentionPolicy(config: config.focusRetentionConfig)
        self.appState = appState
        self.session = session
        monitorAudio.onStopped = { [weak self] in
            guard let self, self.timer != nil, self.currentFocus != nil,
                  self.isAttentionMonitoringRequested, LookToSpeakSettings.isStandbyEnabled() else { return }
            // A click can land while the previous input field's microphone is draining.
            self.checkFocusedElement()
        }
        attentionMonitor.openingThreshold = { [weak self] start in
            guard let self else { return nil }
            if self.acousticMode == .quiet {
                return self.quietGate.confirmedSpeakerThreshold(before: start)
            }
            return self.effectiveStartThreshold()
        }
        attentionMonitor.onCloseWindow = { [weak self] reason in self?.requestWindowEnd(reason) }
        attentionMonitor.onOpeningWindow = { [weak self] in self?.openingWindowDidQualify() }
        attentionMonitor.onFacePresence = { [weak self] present, capturedAt, maximumAge in
            guard let self, self.isFocusRecording, !self.usesWindowEndpoint,
                  self.externalAudioHandoff.routeFacePresence(present, at: capturedAt, maximumAge: maximumAge)
            else { return }
            self.startExternalAudioDeliveryIfNeeded()
        }
        attentionMonitor.onStateChange = { [weak self] state in
            self?.attentionStateDidChange(state)
        }
        attentionMonitor.onPresentationChange = { [weak self] state in
            self?.attentionPresentationDidChange(state)
        }
        attentionMonitor.onCalibrationChange = { [weak self] state in
            self?.appState?.lookToSpeakCalibration = state
        }
        attentionMonitor.onOwnerProfileChange = { [weak self] state in
            self?.appState?.lookToSpeakOwnerProfile = state
        }
    }

    /// Applies the optional attention preference without interrupting claimed audio.
    func lookToSpeakSettingDidChange() {
        updateFocusClickMonitor()
        cancelAttentionCalibration()
        cancelPendingAutomaticStart(reason: "attention setting changed")
        let needsDormantOptOut = !isAttentionMonitoringRequested && !LookToSpeakSettings.isEnabled()
        stopAttentionMonitoring()
        if needsDormantOptOut { attentionMonitor.stop() }
        resetWaitingAudioState()
        startAttentionMonitoringIfNeeded()
        if audioStandby && !LookToSpeakSettings.isStandbyEnabled() { stopAudioMonitoring(hideWaiting: true) }
    }

    func standbySettingDidChange() {
        if attentionMonitor.isInStandby, !LookToSpeakSettings.isStandbyEnabled() {
            stopAttentionMonitoring()
        }
        checkFocusedElement()
    }

    func systemSleepDidChange(_ sleeping: Bool) {
        systemSleeping = sleeping
        if timer != nil, LookToSpeakSettings.isStandbyEnabled() { checkFocusedElement() }
    }

    /// Starts camera-only calibration even when Settings owns the keyboard focus.
    func recalibrateAttention() {
        guard LookToSpeakSettings.isEnabled() else {
            cancelAttentionCalibration()
            stopAttentionMonitoring(force: true)
            return
        }
        guard !attentionMonitor.isCalibrating else { return }
        // Claimed/manual recording retains its audio and destination unchanged.
        guard !isFocusRecording, !isManualRecordingPaused else {
            appState?.lookToSpeakCalibration = .failed(.recordingInProgress)
            return
        }
        stopAudioMonitoring(hideWaiting: true)
        currentFocus = nil
        focusRetentionPolicy.reset()
        retainingUnavailableFocus = false
        resetWaitingAudioState()
        attentionMonitor.recalibrate()
    }

    /// Cancels the explicit camera lease without affecting an existing recording.
    func cancelAttentionCalibration() {
        attentionMonitor.cancelCalibration()
    }

    /// Reads saved-template status for Settings without taking ownership of a camera or microphone.
    func refreshAttentionOwnerStatus() { attentionMonitor.refreshOwnerProfileStatus() }

    /// Forgets the explicitly enrolled owner after the settings confirmation.
    func forgetAttentionOwner() {
        guard !isFocusRecording, !isManualRecordingPaused else {
            appState?.lookToSpeakCalibration = .failed(.recordingInProgress)
            return
        }
        cancelPendingAutomaticStart(reason: "owner template removed")
        stopAudioMonitoring(hideWaiting: true)
        currentFocus = nil
        focusRetentionPolicy.reset()
        retainingUnavailableFocus = false
        resetWaitingAudioState()
        attentionMonitor.forgetOwner()
    }

    /// Rechecks focused input and optional visual authorization until the utterance is claimed.
    ///
    /// Returns:
    ///   True for an existing claim or a still-authorized pending text request.
    func validatePendingAutomaticStart() -> Bool {
        guard automaticStartClaim?.isClaimed == true || FocusWakeupSettings.isEnabled() else {
            _ = automaticStartClaim?.cancelUnlessClaimed()
            return false
        }
        return validatePendingAutomaticStart(
            focusProbe: currentFocusProbe,
            attentionAuthorizationIsCurrent: { self.pendingAttentionAuthorizationIsCurrent() }
        )
    }

    /// Rechecks a queued receiver while leaving an already claimed sentence unconstrained.
    ///
    /// Args:
    ///   focusProbe: Fresh, shared-resolver focus evidence or a hardware-free test probe.
    ///   attentionAuthorizationIsCurrent: Existing visual authorization for this pending claim.
    /// Returns:
    ///   True only for a claimed sentence or the same freshly confirmed editable receiver.
    private func validatePendingAutomaticStart(
        focusProbe: () -> FocusProbe, attentionAuthorizationIsCurrent: () -> Bool
    ) -> Bool {
        guard isFocusRecording,
              externalAudioHandoff.phase == .buffering,
              let pendingAutomaticStart, let automaticStartClaim else { return false }
        if automaticStartClaim.isClaimed { return true }
        guard !automaticStartClaim.isCancelled else { return false }
        let valid: Bool
        if case .editable(let focus, _) = focusProbe() {
            valid = focus == pendingAutomaticStart.focus && attentionAuthorizationIsCurrent()
        } else {
            valid = false
        }
        return valid || !automaticStartClaim.cancelUnlessClaimed()
    }

    /// Starts accepting this utterance after a final synchronous admission check.
    ///
    /// Returns:
    ///   True once complete audio is owned by the handoff and attention no longer
    ///   constrains this utterance. Session claim subsequently transfers that audio.
    func commitPendingAutomaticStart() -> Bool {
        guard validatePendingAutomaticStart(),
              let automaticStartClaim, automaticStartClaim.claim() else { return false }
        appState?.isLookToSpeakStartPending = false
        return true
    }

    /// Opens the camera once for an eligible waiting or queued automatic start.
    private func startAttentionMonitoringIfNeeded(clickAt: TimeInterval? = nil, bufferedEvidenceFrom: TimeInterval? = nil) {
        guard !attentionMonitor.isCalibrating,
              LookToSpeakSettings.isEnabled(), config.enabled, timer != nil,
              PermissionManager.hasMicrophonePermission,
              automaticStartClaim?.isClaimed != true,
              currentFocus != nil,
              !isManualRecordingPaused,
              monitorAudio.state != .failed,
              monitorAudio.state != .stopping || attentionMonitor.isInStandby,
              Date() >= rearmBlockedUntil,
              !isFocusRecording || externalAudioHandoff.phase == .buffering else { return }
        guard !isAttentionMonitoringRequested else { return }
        maximumAdmissionAudioAge = LookToSpeakSettings.Configuration.load().audioMaximumAge
        isAttentionMonitoringRequested = true
        waitingAttentionEpoch = nil
        resetWaitingAudioState()
        attentionMonitor.start(focusAt: focusConfirmedAt, clickAt: clickAt, bufferedEvidenceFrom: bufferedEvidenceFrom)
        // A warm camera can keep the same presentation across the focus change.
        attentionPresentationDidChange(attentionMonitor.presentationState)
    }

    /// Releases camera ownership without affecting a claimed recognition stream.
    ///
    /// Args:
    ///   force: Invalidates even a dormant request after an explicit recovery action.
    private func stopAttentionMonitoring(force: Bool = false, keepCameraReady: Bool = false) {
        let wasRequested = isAttentionMonitoringRequested
        isAttentionMonitoringRequested = false
        waitingAttentionEpoch = nil
        if keepCameraReady {
            attentionMonitor.start(inStandby: true)
        } else if wasRequested || force || attentionMonitor.isInStandby, !attentionMonitor.isCalibrating {
            attentionMonitor.stop()
        }
        if !attentionMonitor.isCalibrating { appState?.lookToSpeakState = .disabled }
    }

    /// Publishes camera state and invalidates audio from interrupted attention windows.
    ///
    /// Args:
    ///   state: Latest semantic state from the local attention monitor.
    private func attentionStateDidChange(_ state: LookToSpeakState) {
        guard !attentionMonitor.isCalibrating, isAttentionMonitoringRequested else { return }
        // Sensor getters may publish a stale-state transition synchronously. Leave
        // queued cancellation to the frame/poll paths so final validation only returns.
        guard !isFocusRecording else { return }
        guard state == .attentive else {
            let lostAttention = waitingAttentionEpoch != nil
            resetWaitingAudioState(keepingPreRoll: true)
            waitingAttentionEpoch = nil
            if lostAttention { attentionMonitor.prepareForNextUtterance() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let isAttentive = attentionMonitor.isAttentive(now: now)
        if !isAttentive || waitingAttentionEpoch != attentionMonitor.authorizationEpoch {
            resetWaitingAudioState(keepingPreRoll: true)
            waitingAttentionEpoch = isAttentive ? attentionMonitor.authorizationEpoch : nil
        }
    }

    /// Updates feedback without clearing the independent audio or recording-admission state.
    ///
    /// Args:
    ///   state: Current visual attention or a camera or model status.
    private func attentionPresentationDidChange(_ state: LookToSpeakState) {
        guard let appState else { return }
        appState.lookToSpeakState = attentionMonitor.isCalibrating || isAttentionMonitoringRequested ? state : .disabled
        if state == .attentive, isAttentionMonitoringRequested, currentFocus != nil, !retainingUnavailableFocus,
           !isFocusRecording, !isManualRecordingPaused, appState.barPhase == .hidden {
            appState.showFocusWaiting()
        }
        if isAttentionMonitoringRequested { publishQuietCalibrationProgress() }
    }

    /// Checks continuity while a short utterance waits for the shared pipeline.
    ///
    /// Args:
    ///   now: Monotonic time used to reject stale visual evidence.
    ///
    /// Returns:
    ///   True while the frozen focus and attention epoch remain valid. Recent mouth
    ///   motion is deliberately not required again after the initial trigger.
    private func pendingAttentionAuthorizationIsCurrent(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard let pendingAutomaticStart else { return false }
        if automaticStartClaim?.isClaimed == true { return true }
        guard automaticStartClaim?.isCancelled != true else { return false }
        guard let epoch = pendingAutomaticStart.attentionEpoch else {
            return !LookToSpeakSettings.isEnabled()
        }
        guard let speakerSource = pendingAutomaticStart.speakerSourceGeneration,
              attentionMonitor.isSpeakerSourceCurrent(generation: speakerSource, now: now) else { return false }
        return LookToSpeakSettings.isEnabled()
            && isAttentionMonitoringRequested
            && currentFocus == pendingAutomaticStart.focus
            && attentionMonitor.authorizationEpoch == epoch
            && attentionMonitor.isAttentive(now: now)
    }

    /// Resolves an automatic dictation start for the current editable text field.
    ///
    /// Args:
    ///   now: Monotonic process uptime shared by the audio and camera evidence.
    ///   requiringSpeech: Whether synchronized local speaker evidence is required.
    ///   lookToSpeakEnabled: Optional nonvisual override for hardware-free admission tests.
    /// Returns:
    ///   A frozen text-focus candidate, or nil without the required fresh evidence.
    private func automaticAdmission(
        now: TimeInterval, requiringSpeech: Bool, lookToSpeakEnabled: Bool? = nil
    ) -> AutomaticAdmission? {
        guard !attentionMonitor.isCalibrating else { return nil }
        // Unknown focus can keep devices warm, but cannot authorize a new utterance in either mode.
        guard let focus = currentFocus, !retainingUnavailableFocus else { return nil }
        guard lookToSpeakEnabled ?? LookToSpeakSettings.isEnabled() else {
            return AutomaticAdmission(
                focus: focus, attentionEpoch: nil, speechEvidenceStart: nil, speakerSourceGeneration: nil
            )
        }
        guard isAttentionMonitoringRequested, attentionMonitor.isAttentive(now: now) else { return nil }
        let evidenceStart: TimeInterval?
        if requiringSpeech {
            guard !stagingStandby, let start = attentionMonitor.speechEvidenceStart(
                now: now, notBefore: focusAudioNotBefore
            ) else { return nil }
            evidenceStart = start
        } else { evidenceStart = nil }
        return AutomaticAdmission(
            focus: focus, attentionEpoch: attentionMonitor.authorizationEpoch, speechEvidenceStart: evidenceStart,
            speakerSourceGeneration: evidenceStart == nil ? nil : attentionMonitor.speakerSourceGeneration
        )
    }

    /// Discards a queued utterance permanently after its start authorization is lost.
    ///
    /// Args:
    ///   reason: Bounded diagnostic reason without audio or image contents.
    private func cancelPendingAutomaticStart(reason: String) {
        guard isFocusRecording, externalAudioHandoff.phase == .buffering,
              automaticStartClaim?.cancelUnlessClaimed() != false else { return }
        isFocusRecording = false
        lastFocusTriggerRMS = nil
        resetExternalAudioHandoff()
        resetWaitingAudioState()
        stopAttentionMonitoring()
        rearmBlockedUntil = Date().addingTimeInterval(config.rearmDelay)
        DebugFileLogger.log("focus wakeup: queued automatic start cancelled reason=\(reason)")
        onRecordingCancellationRequested?()
    }

    /// Clears speech-onset history while preserving a valid quiet-mode calibration.
    ///
    /// Args:
    ///   keepingPreRoll: Retains bounded original PCM while attention and speaker
    ///     evidence select its authorized interval. Retaining does not admit it.
    private func resetWaitingAudioState(keepingPreRoll: Bool = false) {
        rmsWindow.removeAll(keepingCapacity: true)
        if !keepingPreRoll { preRollFrames.removeAll(keepingCapacity: true) }
        consecutiveSpeechFrames = 0
        quietGate.rearm()
    }

    private var quietCalibrationBlocksWakeup: Bool {
        acousticMode == .quiet && quietGate.threshold == nil
            && !(isAttentionMonitoringRequested && attentionMonitor.presentationState == .attentive)
    }

    /// Clears samples and interruption state when their microphone generation is no longer valid.
    private func resetQuietCalibration() {
        quietGate = QuietWakeupGate()
        quietCalibrationLastFrameAt = nil
        quietCalibrationSpeechPaused = false
    }

    /// Resolves interruptions without pretending missing audio has completed calibration.
    ///
    /// Args:
    ///   remainingFrames: Number of ambient frames still required.
    ///   lastFrameAt: Delivery uptime of the last valid microphone frame.
    ///   now: Current monotonic uptime, including polls without an audio callback.
    ///   speechDetected: Whether confirmed speech is currently excluded from ambient samples.
    /// Returns:
    ///   A reason to replace the countdown, or nil while collecting or after completion.
    nonisolated static func quietCalibrationPauseReason(
        remainingFrames: Int, lastFrameAt: TimeInterval?, now: TimeInterval, speechDetected: Bool
    ) -> NoiseFloorCalibrationPauseReason? {
        guard remainingFrames > 0 else { return nil }
        guard let lastFrameAt, now - lastFrameAt < NoiseFloorCalibrationConfiguration.audioInterruptionDelay else {
            return .audioUnavailable
        }
        return speechDetected ? .speech : nil
    }

    /// Publishes remaining ambient audio and any interruption, including late speech exclusions.
    ///
    /// Args:
    ///   now: Current monotonic uptime for identifying a stopped microphone stream.
    private func publishQuietCalibrationProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let remaining = FocusWakeupSettings.isEnabled() && quietCalibrationBlocksWakeup
            ? NoiseFloorCalibrationConfiguration.remainingSeconds(frameCount: quietGate.calibrationRemaining) : 0
        if appState?.quietCalibrationSecondsRemaining != remaining {
            appState?.quietCalibrationSecondsRemaining = remaining
        }
        let reason = Self.quietCalibrationPauseReason(
            remainingFrames: remaining > 0 ? quietGate.calibrationRemaining : 0,
            lastFrameAt: quietCalibrationLastFrameAt, now: now, speechDetected: quietCalibrationSpeechPaused
        )
        if appState?.quietCalibrationPauseReason != reason { appState?.quietCalibrationPauseReason = reason }
    }

    /// Returns whether a mode can be used by focus-triggered dictation.
    ///
    /// Args:
    ///   mode: Processing mode loaded from storage.
    ///
    /// Returns:
    ///   True for text-producing modes. Agent Router is excluded because it
    ///   launches or switches agents instead of typing into the focused field.
    nonisolated static func isTextProducingFocusMode(_ mode: ProcessingMode) -> Bool {
        mode.id != ProcessingMode.agentRouterModeId
    }

    /// Resolves the processing mode used by focus-triggered dictation.
    ///
    /// Args:
    ///   modes: Available modes loaded from `ModeStorage`.
    ///   storedModeId: UserDefaults value for the focus wakeup mode preference.
    ///   provider: Currently selected ASR provider.
    ///
    /// Returns:
    ///   The selected provider-compatible text mode, defaulting to Voice Polish
    ///   when available and falling back to direct dictation otherwise.
    nonisolated static func resolvedFocusWakeupMode(
        modes: [ProcessingMode],
        storedModeId: String?,
        provider: ASRProvider
    ) -> ProcessingMode {
        let textModes = modes.filter(isTextProducingFocusMode)
        let preferredMode = storedModeId.flatMap(UUID.init(uuidString:)).flatMap { id in
            textModes.first { $0.id == id }
        }
        let defaultMode = textModes.first { $0.id == ProcessingMode.formalWritingId }
            ?? textModes.first { $0.id == ProcessingMode.directId }
            ?? ProcessingMode.direct
        let selectedMode = preferredMode ?? defaultMode
        let resolvedMode = ASRProviderRegistry.resolvedMode(for: selectedMode, provider: provider)
        return textModes.first { $0.id == resolvedMode.id } ?? resolvedMode
    }

    /// Starts watching focused editable elements.
    func start() {
        config = Config.load()
        timer?.invalidate()
        timer = nil
        if monitorAudio.state == .failed || monitorAudio.state == .stopping {
            monitoringRecovery.request()
        }
        focusRetentionPolicy.updateConfig(config.focusRetentionConfig)
        guard config.enabled else {
            updateFocusClickMonitor()
            monitoringRecovery.cancel()
            if audioStandby { stopAudioMonitoring(hideWaiting: true) } else { stopAttentionMonitoring() }
            DebugFileLogger.log("focus wakeup disabled")
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: config.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkFocusedElement()
            }
        }
        updateFocusClickMonitor()
        checkFocusedElement()
        DebugFileLogger.log("focus wakeup started")
    }

    /// Stops focus watching and releases the local monitor microphone stream.
    ///
    /// Args:
    ///   cancelActiveRecording: Requests ordinary app cancellation unless an input-switch
    ///     coordinator already owns generation-checked live-capture cancellation.
    func stop(cancelActiveRecording: Bool = true) {
        wirelessMonitoringRecovery.reset()
        cancelAttentionCalibration()
        monitoringRecovery.cancel()
        pendingInputDeviceChange = false
        let shouldCancelRecording = isFocusRecording && cancelActiveRecording
        timer?.invalidate()
        timer = nil
        updateFocusClickMonitor()
        stopAudioMonitoring(hideWaiting: true)
        currentFocus = nil
        focusRetentionPolicy.reset()
        isFocusRecording = false
        lastFocusTriggerRMS = nil
        resetExternalAudioHandoff()
        if shouldCancelRecording {
            onRecordingCancellationRequested?()
        }
    }

    /// Pauses focus wakeup while a manual hotkey recording owns the microphone.
    func pauseForManualRecording() {
        cancelAttentionCalibration()
        isManualRecordingPaused = true
        stopAudioMonitoring()
    }

    /// Waits for the background monitor to release the device before manual capture.
    ///
    /// Returns:
    ///   True only after actual teardown; false when cancelled or the driver is stuck.
    func waitForAudioRelease() async -> Bool {
        await monitorAudio.waitUntilStopped()
    }

    /// Marks a recording as finished and allows focus wakeup to re-arm.
    func sessionDidFinish() {
        // Capture release may precede polishing completion. A second completion must not
        // reset an already rearmed gate or keep extending its cooldown.
        guard isFocusRecording || isManualRecordingPaused else { return }
        let wasAutomaticRecording = isFocusRecording
        isFocusRecording = false
        isManualRecordingPaused = false
        lastFocusTriggerRMS = nil
        if wasAutomaticRecording {
            let cutoff = externalAudioHandoff.sealed ? externalAudioHandoff.lastPacketEnd : nil
            attentionMonitor.prepareForNextUtterance(notBefore: cutoff)
        } else {
            stopAttentionMonitoring()
        }
        resetWaitingAudioState()
        // The delivery pump may be awaiting stopRecording, which also finishes ASR and
        // polishing. Retire its audio ownership without cancelling that ongoing work.
        resetExternalAudioHandoff(cancelDelivery: false)
        performPendingMonitoringRecovery()
        if wasAutomaticRecording {
            rearmBlockedUntil = Date()
            startAttentionMonitoringIfNeeded()
            attentionMonitor.reevaluate()
            DebugFileLogger.log("focus wakeup: capture released; next automatic utterance armed without cooldown")
        } else {
            rearmBlockedUntil = Date().addingTimeInterval(config.rearmDelay)
        }
    }

    /// Marks an RMS-triggered recording as a false start and briefly delays re-arming.
    func sessionDidFalseStart() {
        isFocusRecording = false
        isManualRecordingPaused = false
        stopAttentionMonitoring()
        resetWaitingAudioState()
        if !lastRecordingWasQuiet, let triggerRMS = lastFocusTriggerRMS {
            _ = FalseStartRMSProfileStore.record(triggerRMS, source: "focus")
        }
        lastFocusTriggerRMS = nil
        resetExternalAudioHandoff()
        rearmBlockedUntil = Date().addingTimeInterval(config.falseStartCooldown)
        performPendingMonitoringRecovery()
        DebugFileLogger.log(
            "focus wakeup: false-start cooldown=\(String(format: "%.1f", config.falseStartCooldown))s stableThreshold=true"
        )
    }

    /// Probe focus as soon as a click has landed in another app. Polling also covers keyboard navigation.
    private func updateFocusClickMonitor() {
        guard timer != nil, LookToSpeakSettings.isEnabled() else {
            if let focusClickMonitor { NSEvent.removeMonitor(focusClickMonitor) }
            focusClickMonitor = nil
            return
        }
        guard focusClickMonitor == nil else { return }
        let standbyBuffer = monitorAudio.standbyAudio
        focusClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            let clickAt = event.timestamp
            standbyBuffer.pinClick(at: clickAt)
            let point = event.cgEvent?.location
            Task { @MainActor in self?.checkFocusedElement(clickAt: clickAt, point: point) }
        }
    }

    /// Checks whether the frontmost app has an editable focused element.
    ///
    /// Starts or stops the local RMS monitor according to the current focus state.
    private func checkFocusedElement(clickAt: TimeInterval? = nil, point: CGPoint? = nil) {
        guard config.enabled, FocusWakeupSettings.isEnabled() else { return }
        if clickAt != nil, focusClickMonitor == nil || isFocusRecording { return }
        retryWirelessMonitoringIfNeeded()
        performPendingMonitoringRecovery()
        guard !monitoringRecovery.isPending else { return }
        guard !attentionMonitor.isCalibrating else { return }
        guard !isManualRecordingPaused else { return }
        if isMonitoringAudio, !isFocusRecording, currentFocus != nil { publishQuietCalibrationProgress() }
        if isFocusRecording {
            if externalAudioHandoff.phase == .buffering,
               pendingAutomaticStart?.attentionEpoch != nil,
               !validatePendingAutomaticStart() {
                cancelPendingAutomaticStart(reason: "queued focus or attention changed")
            }
            return
        }
        let standby = LookToSpeakSettings.isStandbyEnabled()
        if standby, systemSleeping || !Self.isInteractiveDesktop {
            currentFocus = nil
            focusRetentionPolicy.reset()
            retainingUnavailableFocus = false
            stopAudioMonitoring(hideWaiting: true)
            return
        }
        guard Date() >= rearmBlockedUntil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let clickAt {
            standbyClick = nil
            if audioStandby, let point, (0...FocusStandbyAudio.clickLifetime).contains(now - clickAt) {
                standbyClick = (clickAt, point)
            }
        } else if let click = standbyClick, now - click.at > FocusStandbyAudio.clickLifetime {
            standbyClick = nil
        }
        let probe = currentFocusProbe()
        if clickAt != nil {
            // Only accelerate a newly verified destination. Ordinary polling owns focus-loss grace.
            guard case .editable(let focus, _) = probe, focus != currentFocus else { return }
        }
        if case .unknown = probe {
            if !retainingUnavailableFocus, currentFocus != nil {
                DebugFileLogger.log("focus wakeup: lookup temporarily unavailable reason=\(lastFocusProbeReason.rawValue)")
            }
            retainingUnavailableFocus = true
        } else {
            if retainingUnavailableFocus, case .editable = probe {
                DebugFileLogger.log("focus wakeup: editable lookup recovered within bounded grace")
            }
            retainingUnavailableFocus = false
        }
        let decision = focusRetentionPolicy.update(probe, at: Date())
        switch decision {
        case .arm(let focus):
            armFocusedInput(focus, clickAt: clickAt, standby: standby)

        case .keep(let focus):
            currentFocus = focus
            startAttentionMonitoringIfNeeded()
            if !isMonitoringAudio {
                DebugFileLogger.log("focus wakeup: editable focus retained pid=\(focus.pid) role=\(focus.role)")
                startAudioMonitoring()
            } else {
                restoreFocusWaitingIfNeeded()
                recoverStaleAudioMonitoringIfNeeded()
            }

        case .clear, .none:
            if currentFocus != nil {
                let reason = retainingUnavailableFocus ? "unknownGraceExpired" : lastFocusProbeReason.rawValue
                DebugFileLogger.log("focus wakeup: editable focus lost reason=\(reason)")
            }
            retainingUnavailableFocus = false
            currentFocus = nil
            waitWithoutFocus(standby: standby)
        }
    }

    /// Transfers the clicked interval from standby to the verified editable receiver.
    private func armFocusedInput(_ focus: FocusSignature, clickAt: TimeInterval?, standby: Bool) {
        currentFocus = focus
        let confirmedAt = ProcessInfo.processInfo.systemUptime
        var matchedClick = clickAt
        if matchedClick == nil, let click = standbyClick,
           (0...FocusStandbyAudio.clickLifetime).contains(confirmedAt - click.at),
           Self.click(at: click.point, hit: focus, timeout: focusAccessibilityConfiguration.accessibilityTimeoutSeconds) {
            matchedClick = click.at
        }
        standbyClick = nil
        stagingStandby = true
        defer {
            stagingStandby = false
            attentionMonitor.reevaluate()
        }
        let wasInStandby = audioStandby
        let warm = standby && (isMonitoringAudio || monitorAudio.state == .starting)
        let boundary: TimeInterval
        if warm, let matchedClick, (0...FocusStandbyAudio.clickLifetime).contains(confirmedAt - matchedClick) {
            boundary = matchedClick
        } else {
            boundary = confirmedAt
        }
        let contextStart = attentionMonitor.speakerContextStart
        if wasInStandby, let last = monitorAudio.standbyAudio.lastFrameAt { lastFrameAt = last }
        // AX hit testing can run while new PCM arrives. The focus boundary stays fixed,
        // but freshness must be evaluated when we actually take the captured packets.
        let buffered = monitorAudio.standbyAudio.resume(clickAt: matchedClick, now: ProcessInfo.processInfo.systemUptime)
        audioStandby = false
        let clickAudioStart = wasInStandby && warm ? buffered.clickAudioStart : nil
        let audioStart = clickAudioStart ?? boundary
        beginFocusWindow(at: audioStart, confirmedAt: confirmedAt, keepPreRoll: warm && !wasInStandby)
        pendingAudioCoverage = warm ? audioStart : nil
        let focusOrigin = matchedClick.map { "focusSource=click clickUptime=\($0)" } ?? "focusSource=probe"
        DebugFileLogger.log(
            "focus wakeup: editable focus armed pid=\(focus.pid) role=\(focus.role) wasMonitoring=\(isMonitoringAudio)"
                + " focusUptime=\(confirmedAt) \(focusOrigin)"
        )
        // The same verified owner can supply model evidence across the click. PCM delivery
        // starts at the first packet of the successful window on this receiver.
        let evidenceFrom = clickAudioStart != nil ? contextStart : boundary
        startAudioMonitoring(clickAt: matchedClick, bufferedEvidenceFrom: wasInStandby && warm ? evidenceFrom : nil)
        if warm, !wasInStandby, isAttentionMonitoringRequested {
            for frame in preRollFrames where pendingAudioCoverage != nil
                && frame.speakerSourceGeneration == attentionMonitor.speakerSourceGeneration {
                if let timing = frame.timing { recordAudioCoverage(data: frame.data, timing: timing) }
            }
        }
        if wasInStandby, warm, let last = buffered.frames.last,
           let lastTime = last.timing.capturedAt, lastTime >= contextStart {
            let clock = last.timing.clock
            let context = buffered.frames.drop(while: { ($0.timing.capturedAt(using: clock) ?? -.infinity) < contextStart })
            DebugFileLogger.log("focus wakeup: standby audio promoted frames=\(context.count) clickLeadIn=\(clickAudioStart != nil)")
            attentionMonitor.consumeSpeakerAudio(last.data, timing: last.timing, quietThreshold: speakerQuietThreshold,
                                                 precedingStandbyFrames: context.dropLast(), focusEventAt: matchedClick)
            let now = ProcessInfo.processInfo.systemUptime
            let freshness = min(maximumAdmissionAudioAge, ActiveSpeakerTiming.maximumCaptureAge)
            for frame in buffered.earlierUtteranceFrames + context {
                let timing = CapturedAudioFrameTiming(sourceStartedAt: frame.timing.sourceStartedAt, clock: clock)
                guard let time = timing.capturedAt, time >= contextStart else { continue }
                if now - time > freshness {
                    if recordAudioCoverage(data: frame.data, timing: timing) {
                        retainWaitingFrame(frame.data, startedAt: time, timing: timing, requiresAttention: true)
                    }
                } else {
                    routeMonitorAudio(frame.data, timing: timing, now: now)
                }
            }
        }
    }

    private func waitWithoutFocus(standby: Bool) {
        let keepCameraReady = standby && AXIsProcessTrusted() && PermissionManager.hasMicrophonePermission
        if keepCameraReady {
            stopAttentionMonitoring(keepCameraReady: true)
        }
        if keepCameraReady && attentionMonitor.acceptsStandbyAudio {
            if !audioStandby {
                audioStandby = true
                monitorAudio.enterStandby()
                resetWaitingAudioState()
                if quietGate.threshold == nil { resetQuietCalibration() }
                appState?.quietCalibrationSecondsRemaining = 0
                appState?.quietCalibrationPauseReason = nil
                if appState?.barPhase == .focusWaiting { appState?.cancel() }
                DebugFileLogger.log("focus wakeup: standby audio armed maximumMs=\(FocusStandbyAudio.frameCount * AudioCaptureEngine.frameDurationMs)")
            }
            if isMonitoringAudio { recoverStaleAudioMonitoringIfNeeded() }
            else { startAudioMonitoring() }
        } else {
            stopAudioMonitoring(hideWaiting: true)
        }
    }

    private static var isInteractiveDesktop: Bool {
        guard CGDisplayIsActive(CGMainDisplayID()) != 0,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["kCGSSessionOnConsoleKey"] as? Bool == true && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    /// A later focus poll may adopt a mouse-up only for the control under that click.
    private static func click(at point: CGPoint, hit focus: FocusSignature, timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Float(timeout))
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success else {
            return false
        }
        for _ in 0..<6 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard let hit = element, remaining > 0 else { break }
            if CFEqual(hit, focus.controlIdentity) { return true }
            var pid: pid_t = 0
            guard AXUIElementGetPid(hit, &pid) == .success, pid == focus.pid else { break }
            AXUIElementSetMessagingTimeout(hit, Float(remaining))
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(hit, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = (parent as! AXUIElement)
        }
        return false
    }

    /// Opens a receiver's PCM interval, optionally extending it to a verified standby click prefix.
    private func beginFocusWindow(at now: TimeInterval, confirmedAt: TimeInterval? = nil, keepPreRoll: Bool = false) {
        if monitoringUsesWirelessPet || LookToSpeakSettings.isEnabled() { resetWaitingAudioState(keepingPreRoll: keepPreRoll) }
        focusAudioNotBefore = now
        focusConfirmedAt = confirmedAt ?? now
        if isAttentionMonitoringRequested, !attentionMonitor.isInStandby {
            attentionMonitor.prepareForNextUtterance(notBefore: now)
        }
    }

    /// Starts a low-cost local microphone monitor for RMS wakeup detection.
    private func startAudioMonitoring(clickAt: TimeInterval? = nil, bufferedEvidenceFrom: TimeInterval? = nil) {
        guard config.enabled, FocusWakeupSettings.isEnabled() else { return }
        guard !attentionMonitor.isCalibrating else { return }
        guard currentFocus != nil || audioStandby,
              !isManualRecordingPaused, !isFocusRecording else { return }
        let audioMonitor = monitorAudio
        guard microphonePermissionGate.prepareForCapture(
            hasPermission: PermissionManager.hasMicrophonePermission,
            resetFailure: { audioMonitor.resetFailure() }
        ) else {
            stopAudioMonitoring(hideWaiting: true)
            return
        }
        // Queue microphone startup before publishing the gaze indicator. Both proceed
        // in the same focus event; audio callbacks are delivered later on the main actor.
        defer { startAttentionMonitoringIfNeeded(clickAt: clickAt, bufferedEvidenceFrom: bufferedEvidenceFrom) }
        guard !isMonitoringAudio else {
            restoreFocusWaitingIfNeeded()
            DebugFileLogger.log(
                "focus wakeup: local RMS monitor start skipped alreadyMonitoring=true focus=\(Self.focusLogDescription(currentFocus)) deviceUID=\(Self.selectedMicrophoneUIDDescription())"
            )
            return
        }
        // Polls may continue while hardware is starting, stopping, or failed.
        // Coalesce them instead of repeatedly opening the same audio device.
        guard monitorAudio.state == .idle else { return }
        resetWaitingAudioState()
        monitorStartedAt = nil
        lastFrameAt = nil
        monitorFrameCount = 0
        let deviceUID = AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
        let requestedMode = FocusAcousticMode.resolve(UserDefaults.standard.string(forKey: FocusAcousticMode.storageKey))
        if requestedMode != acousticMode || deviceUID != quietDeviceUID {
            acousticMode = requestedMode
            quietDeviceUID = deviceUID
            resetQuietCalibration()
        }
        monitoringDeviceUID = deviceUID
        monitoringUsesWirelessPet = PetWirelessLink.isSelected
        monitorAudio.start(
            deviceUID: AudioInputDevicePreferenceStore.resolvedCachedDeviceUID(),
            inStandby: audioStandby,
            onTimestampedFrame: { [weak self] data, timing in
                self?.handleMonitorAudio(data, timing: timing)
            },
            onReady: { [weak self] in self?.audioMonitorDidStart() },
            onFailure: { [weak self] error in
                DebugFileLogger.log("focus wakeup: local RMS monitor suspended error=\(error)")
                guard let self else { return }
                self.wirelessMonitoringRecovery.captureFailed(error,
                    usesWirelessPet: self.monitoringUsesWirelessPet, now: ProcessInfo.processInfo.systemUptime)
                self.microphonePermissionGate.recordCaptureFailure(error)
                if self.externalAudioHandoff.endRequested {
                    self.externalAudioHandoff.seal()
                    self.startExternalAudioDeliveryIfNeeded()
                } else if let captureError = error as? AudioCaptureError,
                   let owner = self.externalAudioSessionGeneration {
                    let session = self.session
                    self.resetExternalAudioHandoff()
                    Task { await session.externalAudioInputDidFail(captureError, expectedGeneration: owner) }
                } else {
                    self.cancelPendingAutomaticStart(reason: "microphone capture failed")
                }
                self.stopAttentionMonitoring()
                self.resetWaitingAudioState()
                guard !self.isManualRecordingPaused, self.currentFocus != nil else { return }
                if self.appState?.barPhase == .hidden || self.appState?.barPhase == .focusWaiting {
                    let message: String
                    if let captureError = error as? AudioCaptureError,
                       case .hardwareCompanionUnavailable = captureError {
                        message = captureError.localizedDescription
                    } else if self.microphonePermissionGate.hasPendingPermissionFailure {
                        message = AudioCaptureError.microphonePermissionDenied.localizedDescription
                    } else {
                        message = AudioCaptureError.converterCreationFailed.localizedDescription
                    }
                    self.appState?.showError(message)
                }
            }
        )
    }

    /// Publishes microphone readiness and opens the waiting surface if gaze has not already opened it.
    private func audioMonitorDidStart() {
        guard config.enabled, FocusWakeupSettings.isEnabled(), currentFocus != nil || audioStandby,
              !isManualRecordingPaused else {
            stopAttentionMonitoring()
            monitorAudio.stop()
            return
        }
        monitorStartedAt = Date()
        if audioStandby { return }
        publishQuietCalibrationProgress()
        if let appState, appState.barPhase != .processing, appState.barPhase != .focusWaiting { appState.showFocusWaiting() }
        let threshold = resolveStartThreshold()
        let speechLow = threshold.speechLowRMS.map { String(Int($0)) } ?? "nil"
        let falseStartHigh = threshold.falseStartHighRMS.map { String(Int($0)) } ?? "nil"
        DebugFileLogger.log(
            "focus wakeup: local RMS monitor started threshold=\(Int(threshold.finalThreshold)) noise=\(Int(threshold.noiseThreshold)) speechLow=\(speechLow) falseStartHigh=\(falseStartHigh) deviceUID=\(Self.selectedMicrophoneUIDDescription())"
        )
    }

    /// Restores the blue focus-waiting UI when the monitor stayed alive across sessions.
    private func restoreFocusWaitingIfNeeded(now: Date = Date()) {
        guard let appState else { return }
        guard Self.shouldRestoreFocusWaitingUI(
            isMonitoringAudio: isMonitoringAudio,
            isFocusRecording: isFocusRecording,
            isManualRecordingPaused: isManualRecordingPaused,
            hasCurrentFocus: currentFocus != nil,
            rearmBlockedUntil: rearmBlockedUntil,
            now: now,
            barPhase: appState.barPhase
        ) else {
            return
        }
        appState.showFocusWaiting()
        DebugFileLogger.log("focus wakeup: focusWaiting restored while monitor remains active")
    }

    /// Determines whether focus waiting UI should be restored without reopening audio.
    ///
    /// Args:
    ///   isMonitoringAudio: Whether the local RMS monitor is already running.
    ///   isFocusRecording: Whether a focus-triggered recognition session is active.
    ///   isManualRecordingPaused: Whether manual hotkey recording owns the microphone.
    ///   hasCurrentFocus: Whether an editable element is currently retained.
    ///   rearmBlockedUntil: Timestamp before which the next focus wakeup is blocked.
    ///   now: Current timestamp.
    ///   barPhase: Current floating bar phase.
    ///
    /// Returns:
    ///   True when the monitor is alive and ready, but the waiting UI is hidden.
    nonisolated static func shouldRestoreFocusWaitingUI(
        isMonitoringAudio: Bool,
        isFocusRecording: Bool,
        isManualRecordingPaused: Bool,
        hasCurrentFocus: Bool,
        rearmBlockedUntil: Date,
        now: Date,
        barPhase: FloatingBarPhase
    ) -> Bool {
        guard isMonitoringAudio,
              !isFocusRecording,
              !isManualRecordingPaused,
              hasCurrentFocus,
              now >= rearmBlockedUntil else {
            return false
        }
        return barPhase == .hidden
    }

    /// Detaches live monitor callbacks while retaining a completed same-device ambient baseline.
    ///
    /// Args:
    ///   hideWaiting: Whether the previous waiting UI should also be dismissed.
    ///   resetAttention: Whether an explicit recovery must invalidate all camera request generations.
    ///   awaitingAudioRecovery: Keeps explicit ambient guidance while a stopped stream is reopening.
    private func stopAudioMonitoring(
        hideWaiting: Bool = false, resetAttention: Bool = false, awaitingAudioRecovery: Bool = false
    ) {
        audioStandby = false
        standbyClick = nil
        pendingAudioCoverage = nil
        stopAttentionMonitoring(force: resetAttention)
        if quietGate.threshold == nil { resetQuietCalibration() }
        if awaitingAudioRecovery {
            publishQuietCalibrationProgress()
        } else {
            appState?.quietCalibrationSecondsRemaining = 0
            appState?.quietCalibrationPauseReason = nil
        }
        let wasActive = monitorAudio.state == .starting || isMonitoringAudio
        monitorAudio.stop()
        resetWaitingAudioState()
        monitorStartedAt = nil
        lastFrameAt = nil
        monitorFrameCount = 0
        monitoringDeviceUID = nil
        monitoringUsesWirelessPet = false
        if hideWaiting, appState?.barPhase == .focusWaiting {
            appState?.cancel()
        }
        if wasActive {
            DebugFileLogger.log("focus wakeup: local RMS monitor stop queued; callbacks detached")
        }
    }

    private var speakerQuietThreshold: Float? {
        acousticMode == .quiet ? (quietGate.threshold ?? QuietWakeupConfiguration.minimumThreshold) : nil
    }

    /// Handles one audio chunk from the local monitor.
    ///
    /// Args:
    ///   data: PCM16 little-endian audio bytes captured from the selected microphone.
    ///   timing: Source PTS and capture-time clock snapshot, frozen before main-actor delivery.
    private func handleMonitorAudio(_ data: Data, timing: CapturedAudioFrameTiming?) {
        attentionMonitor.consumeSpeakerAudio(data, timing: timing, quietThreshold: speakerQuietThreshold)
        routeMonitorAudio(data, timing: timing, now: ProcessInfo.processInfo.systemUptime)
    }

    private func routeMonitorAudio(_ data: Data, timing: CapturedAudioFrameTiming?, now: TimeInterval) {
        wirelessMonitoringRecovery.reset()
        let startedAt = timing?.capturedAt ?? .nan
        lastFrameAt = Date()
        monitorFrameCount += 1
        if isFocusRecording {
            if externalAudioHandoff.phase == .buffering,
               !pendingAttentionAuthorizationIsCurrent(now: now) {
                cancelPendingAutomaticStart(reason: "queued attention expired")
                return
            }
            let end = timing.flatMap { $0.clock.uptime(for: $0.sourceStartedAt + ActiveSpeakerTiming.packetDuration) }
            let packet = usesWindowEndpoint ? attentionMonitor.latestPacket(for: timing) : nil
            let routed = externalAudioHandoff.route(data, packetNumber: packet?.number, capturedEnd: end)
            guard routed != .ignored else { return }
            if routed == .queuedForDirectDelivery {
                startExternalAudioDeliveryIfNeeded()
            }
            if closingSilence != nil, !externalAudioHandoff.endRequested {
                let level = packet?.rms ?? AudioCaptureEngine.pcm16FrameStats(from: data).rms
                if closingSilence?.consume(level) == true { requestWindowEnd("quiet") }
            }
            return
        }
        guard FocusWakeupSettings.isEnabled(), currentFocus != nil,
              !isManualRecordingPaused else { return }
        guard Date() >= rearmBlockedUntil else { return }
        let requiresAttention = LookToSpeakSettings.isEnabled()
        if requiresAttention, let timing {
            if recordAudioCoverage(data: data, timing: timing) == false { return }
        }

        let requestedMode = FocusAcousticMode.resolve(UserDefaults.standard.string(forKey: FocusAcousticMode.storageKey))
        let deviceUID = AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid
        guard deviceUID == monitoringDeviceUID else {
            inputDeviceDidChange()
            return
        }
        if requestedMode != acousticMode || deviceUID != quietDeviceUID {
            acousticMode = requestedMode
            quietDeviceUID = deviceUID
            resetQuietCalibration()
            resetWaitingAudioState()
        }
        publishQuietCalibrationProgress()

        processWaitingMonitorAudio(
            data, startedAt: startedAt, now: now, requiresAttention: requiresAttention, timing: timing,
            admission: { self.automaticAdmission(now: now, requiringSpeech: $0) },
            confirmedSpeechStartedAt: { self.attentionMonitor.confirmedSpeechStartedAt }
        )
    }

    /// Processes waiting audio independently of hardware ownership and focus polling.
    ///
    /// Args:
    ///   data: One complete frame from the current microphone generation.
    ///   startedAt: Original capture uptime, before main-actor delivery.
    ///   timing: Original source PTS retained for projection with later audiovisual evidence.
    ///   now: Current monotonic uptime for rejecting delayed audio.
    ///   requiresAttention: Whether automatic recording needs visual authorization.
    ///   admission: Live resolver for attention-only or confirmed-speech admission.
    ///   confirmedSpeechStartedAt: Raw speech onset for removing contaminated ambient samples.
    private func processWaitingMonitorAudio(
        _ data: Data, startedAt: TimeInterval, now: TimeInterval, requiresAttention: Bool,
        timing: CapturedAudioFrameTiming? = nil,
        admission: (Bool) -> AutomaticAdmission?, confirmedSpeechStartedAt: () -> TimeInterval?
    ) {
        if monitoringUsesWirelessPet || requiresAttention || (acousticMode == .quiet && quietGate.threshold == nil) {
            guard startedAt.isFinite, startedAt >= 0, now >= startedAt,
                  now - startedAt <= maximumAdmissionAudioAge,
                  !monitoringUsesWirelessPet || requiresAttention || startedAt >= focusAudioNotBefore else {
                resetWaitingAudioState()
                publishQuietCalibrationProgress(now: now)
                return
            }
        }

        // Retain original PCM while calibration or visual evidence is pending.
        // Retention alone never authorizes replay or automatic recording.
        retainWaitingFrame(data, startedAt: startedAt, timing: timing, requiresAttention: requiresAttention)

        let stats = AudioCaptureEngine.pcm16FrameStats(from: data)
        let rms = stats.rms
        if requiresAttention {
            attentionMonitor.observeWaitingAudioLevel(rms, capturedAt: startedAt, now: now)
        }
        let attentionAdmission = requiresAttention ? admission(false) : nil
        let speechAdmission = attentionAdmission == nil ? nil : admission(true)
        if acousticMode == .quiet {
            guard data.count == AudioCaptureEngine.samplesPerFrame * MemoryLayout<Int16>.size,
                  rms.isFinite, rms >= 0 else {
                publishQuietCalibrationProgress(now: now)
                return
            }
            quietCalibrationLastFrameAt = now
            quietCalibrationSpeechPaused = false
            if speechAdmission?.speechEvidenceStart != nil, let speakingStartedAt = confirmedSpeechStartedAt() {
                excludeConfirmedSpeechFromAmbient(startedAt: speakingStartedAt, now: now)
            }
            if quietGate.threshold == nil, !quietCalibrationSpeechPaused {
                _ = quietGate.consume(rms, startedAt: startedAt)
                if let threshold = quietGate.threshold {
                    DebugFileLogger.log("quiet wakeup: calibrated threshold=\(threshold)")
                }
                resetWaitingAudioState(keepingPreRoll: true)
                publishQuietCalibrationProgress(now: now)
                return
            }
            publishQuietCalibrationProgress(now: now)
        }

        if requiresAttention {
            guard let admission = attentionAdmission else {
                resetWaitingAudioState(keepingPreRoll: true)
                waitingAttentionEpoch = nil
                return
            }
            if waitingAttentionEpoch != admission.attentionEpoch {
                resetWaitingAudioState(keepingPreRoll: true)
                waitingAttentionEpoch = admission.attentionEpoch
            }
        }

        if requiresAttention {
            if let evidenceStart = speechAdmission?.speechEvidenceStart {
                beginWindowRecording(evidenceStart: evidenceStart, now: now)
            } else {
                resetWaitingAudioState(keepingPreRoll: true)
            }
            return
        }
        if acousticMode == .quiet {
            let triggered = quietGate.consume(rms, startedAt: startedAt)
            if triggered, let threshold = quietGate.threshold {
                DebugFileLogger.log("quiet wakeup: triggered rms=\(rms) threshold=\(threshold)")
                lastFocusTriggerRMS = rms
                startFocusRecording(initialFrames: preRollFrames, triggerThreshold: threshold)
            }
            return
        }
        appState?.quietCalibrationSecondsRemaining = 0
        appState?.quietCalibrationPauseReason = nil
        rmsWindow.append(rms)
        if rmsWindow.count > config.rmsWindowFrames {
            rmsWindow.removeFirst(rmsWindow.count - config.rmsWindowFrames)
        }
        if monitorFrameCount.isMultiple(of: 300) {
            DebugFileLogger.log(
                "focus wakeup: monitor audio health frame=\(monitorFrameCount) rms=\(Int(stats.rms)) min=\(stats.minSample) max=\(stats.maxSample) zeroRatio=\(String(format: "%.3f", stats.zeroRatio)) threshold=\(Int(effectiveStartThreshold())) focus=\(Self.focusLogDescription(currentFocus)) deviceUID=\(Self.selectedMicrophoneUIDDescription())"
            )
        }
        guard rmsWindow.count >= min(config.rmsWindowFrames, 2) else { return }

        let avg = rmsWindow.reduce(0, +) / Float(rmsWindow.count)
        let threshold = effectiveStartThreshold()
        if avg >= threshold {
            consecutiveSpeechFrames += 1
        } else {
            consecutiveSpeechFrames = 0
        }

        guard consecutiveSpeechFrames >= config.speechFrames else { return }
        let initialFrames = preRollFrames
        lastFocusTriggerRMS = avg
        DebugFileLogger.log(
            "focus wakeup: RMS triggered avg=\(Int(avg)) threshold=\(Int(threshold)) preRollFrames=\(initialFrames.count)"
        )
        startFocusRecording(initialFrames: initialFrames, triggerThreshold: threshold)
    }

    /// Pre-click packets supply model context. Log whether original PCM covers the actual eligible start.
    @discardableResult
    private func recordAudioCoverage(data: Data, timing: CapturedAudioFrameTiming) -> Bool {
        let duration = Double(data.count / MemoryLayout<Int16>.size) / Double(ActiveSpeakerMFCC.sampleRate)
        guard let start = timing.capturedAt, let end = timing.clock.uptime(for: timing.sourceStartedAt + duration),
              end > focusAudioNotBefore else { return false }
        if let boundary = pendingAudioCoverage {
            pendingAudioCoverage = nil
            let gap = Int((max(0, start - boundary) * 1000).rounded())
            DebugFileLogger.log("focus wakeup: warm audio coverage missingMs=\(gap) covered=\(start <= boundary)")
        }
        return true
    }

    private func retainWaitingFrame(_ data: Data, startedAt: TimeInterval,
                                    timing: CapturedAudioFrameTiming?, requiresAttention: Bool) {
        preRollFrames.append(PreRollFrame(
            data: data, startedAt: startedAt, timing: timing,
            speakerSourceGeneration: requiresAttention ? attentionMonitor.speakerSourceGeneration : nil
        ))
        if preRollFrames.count > effectivePreRollFrames {
            preRollFrames.removeFirst(preRollFrames.count - effectivePreRollFrames)
        }
    }

    /// Keeps original utterance PCM while focus and the speaker decision are pending.
    private var effectivePreRollFrames: Int {
        LookToSpeakSettings.isEnabled()
            ? max(config.preRollFrames, ActiveSpeakerTiming.minimumPreRollFrames) : config.preRollFrames
    }

    private func excludeConfirmedSpeechFromAmbient(startedAt: TimeInterval, now: TimeInterval) {
        quietGate.excludeSpeech(startedAt: startedAt, endedAt: now)
        quietCalibrationSpeechPaused = quietGate.threshold == nil
    }

    /// A camera or audio update can complete the window. Recheck the current field and owner before handoff.
    private func openingWindowDidQualify() {
        let now = ProcessInfo.processInfo.systemUptime
        guard config.enabled, timer != nil, isAttentionMonitoringRequested,
              !isFocusRecording, !isManualRecordingPaused, Date() >= rearmBlockedUntil,
              monitoringDeviceUID == AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid,
              acousticMode == FocusAcousticMode.resolve(UserDefaults.standard.string(forKey: FocusAcousticMode.storageKey)),
              let start = automaticAdmission(now: now, requiringSpeech: true)?.speechEvidenceStart else { return }
        if acousticMode == .quiet, let onset = attentionMonitor.confirmedSpeechStartedAt {
            excludeConfirmedSpeechFromAmbient(startedAt: onset, now: now)
        }
        beginWindowRecording(evidenceStart: start, now: now)
    }

    private func beginWindowRecording(evidenceStart: TimeInterval, now: TimeInterval) {
        guard acousticMode != .quiet || quietGate.threshold != nil,
              let window = attentionMonitor.winningWindow, window.start == evidenceStart else { return }
        lastFocusTriggerRMS = window.packets.map(\.rms).max()
        startFocusRecording(initialFrames: preRollFrames, triggerThreshold: window.threshold)
    }

    /// Captures the one pending packet including any earlier callbacks still in transit.
    /// A stalled input can finish with the last complete packet already in the FIFO.
    private func requestWindowEnd(_ reason: String) {
        guard usesWindowEndpoint, isFocusRecording, !externalAudioHandoff.endRequested else { return }
        attentionMonitor.endWindowEvaluation()
        externalAudioHandoff.requestEnd(at: ProcessInfo.processInfo.systemUptime, reason: reason)
        startExternalAudioDeliveryIfNeeded()
        let generation = externalAudioHandoff.generation
        tailWatchdog?.cancel()
        tailWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(ActiveSpeakerTiming.maximumCaptureAge))
            guard !Task.isCancelled, let self, self.externalAudioHandoff.generation == generation,
                  !self.externalAudioHandoff.sealed else { return }
            self.externalAudioHandoff.seal()
            self.startExternalAudioDeliveryIfNeeded()
        }
    }

    /// Freezes this utterance's receiver before entering the shared recording pipeline.
    ///
    /// Args:
    ///   initialFrames: Timestamped PCM16 frames captured immediately before RMS trigger.
    ///   triggerThreshold: RMS threshold that caused this focus recording to start.
    private func startFocusRecording(initialFrames: [PreRollFrame], triggerThreshold: Float) {
        guard !isFocusRecording, FocusWakeupSettings.isEnabled() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let admission = automaticAdmission(
            now: now, requiringSpeech: LookToSpeakSettings.isEnabled()
        ) else {
            resetWaitingAudioState()
            lastFocusTriggerRMS = nil
            return
        }
        let initialAudio: [Data]
        let visual = admission.speakerSourceGeneration != nil
        let admitted = visual ? attentionMonitor.admittedPackets() : nil
        if visual {
            guard let admitted, !admitted.isEmpty else { return }
            initialAudio = admitted.map(\.data)
        } else {
            initialAudio = initialFrames.map(\.data)
        }
        let initialChunks = visual ? initialAudio : Self.chunkAudioFrames(initialAudio)
        resetWaitingAudioState()
        isFocusRecording = true
        lastRecordingWasQuiet = acousticMode == .quiet
        resetExternalAudioHandoff()
        usesWindowEndpoint = visual
        var initiallyQuiet = false
        if let admitted, let window = attentionMonitor.winningWindow {
            let release = acousticMode == .quiet ? triggerThreshold * QuietWakeupConfiguration.releaseRatio
                : RecognitionSession.autoStopEffectiveThreshold(triggerThreshold: triggerThreshold)
            closingSilence = FocusWindowSilence(threshold: release)
            for packet in admitted.suffix(FocusSpeechWindow.packetCount) {
                initiallyQuiet = closingSilence?.consume(packet.rms) == true
            }
            DebugFileLogger.log("focus wakeup: owner and volume window admitted packets=\(window.packets.count) pictures=\(window.pictures.count) backlog=\(admitted.count - window.packets.count)")
        }
        pendingAutomaticStart = PendingAutomaticStart(
            focus: admission.focus, attentionEpoch: admission.attentionEpoch,
            speakerSourceGeneration: admission.speakerSourceGeneration
        )
        automaticStartClaim = FocusAutomaticStartClaim()
        let handoffCapacity = FocusExternalAudioHandoffCapacityPolicy.frameCapacity(
            preRollFrames: effectivePreRollFrames
        )
        externalAudioHandoff.beginBuffering(maxBufferedFrames: handoffCapacity, afterPacket: admitted?.last?.number)

        let modes = ModeStorage().load()
        let mode = Self.resolvedFocusWakeupMode(
            modes: modes,
            storedModeId: UserDefaults.standard.string(forKey: Self.focusWakeupModeIdKey),
            provider: KeychainService.selectedASRProvider
        )
        guard onRecordingStartRequested?(mode, initialChunks, triggerThreshold, lastRecordingWasQuiet) == true else {
            DebugFileLogger.log("focus wakeup: shared recording start gate rejected request")
            sessionDidFinish()
            return
        }
        if initiallyQuiet { requestWindowEnd("quiet") }
        else if visual { attentionMonitor.didClaimUtterance() }
        DebugFileLogger.log(
            "focus wakeup: external audio awaiting claim capacity=\(handoffCapacity) frames"
        )
    }

    /// Claims post-trigger audio and starts one generation-owned serial delivery pump.
    ///
    /// This method performs the buffer-to-direct transition without suspending on the
    /// main actor. Frames arriving afterward append behind the retained claim frames,
    /// so one pump delivers the complete sequence without duplication or reordering.
    ///
    /// Args:
    ///   sessionGeneration: Recognition session generation that owns delivered frames.
    func sessionDidClaimExternalAudioInput(sessionGeneration: Int) {
        guard isFocusRecording else {
            resetExternalAudioHandoff()
            return
        }
        guard externalAudioHandoff.claimDirectDelivery() != nil else { return }
        pendingAutomaticStart = nil
        externalAudioSessionGeneration = sessionGeneration
        startExternalAudioDeliveryIfNeeded()
    }

    /// Starts the serial external-audio pump when direct frames are waiting.
    private func startExternalAudioDeliveryIfNeeded() {
        guard externalAudioDeliveryTask == nil,
              isFocusRecording,
              externalAudioHandoff.phase == .direct,
              externalAudioHandoff.hasPendingDelivery else {
            return
        }
        let ownerGeneration = externalAudioHandoff.generation
        externalAudioDeliveryTaskGeneration = ownerGeneration
        externalAudioDeliveryTask = Task { @MainActor [weak self] in
            await self?.deliverExternalAudioFrames(ownerGeneration: ownerGeneration)
        }
    }

    /// Delivers claimed and live monitor frames in FIFO order for one generation.
    ///
    /// Args:
    ///   ownerGeneration: Focus generation that owns this delivery pump.
    private func deliverExternalAudioFrames(ownerGeneration: Int) async {
        guard let sessionGeneration = externalAudioSessionGeneration else { return }
        while !Task.isCancelled,
              isFocusRecording,
              externalAudioHandoff.generation == ownerGeneration,
              let delivery = externalAudioHandoff.takeNextDelivery(ownerGeneration: ownerGeneration) {
            switch delivery {
            case .audio(let frame):
                await session.acceptExternalAudioFrame(frame, expectedGeneration: sessionGeneration)
            case .end(let reason):
                await session.finishFocusWindow(expectedGeneration: sessionGeneration, reason: reason)
            case .facePresence(let present, let time, let maximumAge):
                await session.acceptFocusFacePresence(present, capturedAt: time, maximumAge: maximumAge,
                                                      expectedGeneration: sessionGeneration)
            }
        }

        guard externalAudioDeliveryTaskGeneration == ownerGeneration else { return }
        externalAudioDeliveryTask = nil
        externalAudioDeliveryTaskGeneration = nil
        if isFocusRecording,
           externalAudioHandoff.generation == ownerGeneration,
           externalAudioHandoff.hasPendingDelivery {
            startExternalAudioDeliveryIfNeeded()
        }
    }

    /// Invalidates audio ownership, optionally cancelling the task that delivered it.
    ///
    /// Args:
    ///   cancelDelivery: False on normal capture release, because the delivery task may
    ///     still be finishing recognition and polishing. Owner checks stop it taking new frames.
    private func resetExternalAudioHandoff(cancelDelivery: Bool = true) {
        tailWatchdog?.cancel()
        tailWatchdog = nil
        closingSilence = nil
        usesWindowEndpoint = false
        pendingAutomaticStart = nil
        _ = automaticStartClaim?.cancelUnlessClaimed()
        automaticStartClaim = nil
        if cancelDelivery { externalAudioDeliveryTask?.cancel() }
        externalAudioDeliveryTask = nil
        externalAudioDeliveryTaskGeneration = nil
        externalAudioSessionGeneration = nil
        externalAudioHandoff.reset()
    }

    /// Re-arms a failed wireless monitor through the existing cleanup gate after bounded backoff.
    private func retryWirelessMonitoringIfNeeded() {
        let canRetry = monitorAudio.state == .failed && (currentFocus != nil || audioStandby) && timer != nil
            && !isFocusRecording && !isManualRecordingPaused && !attentionMonitor.isCalibrating
            && PetWirelessLink.isSelected && PetWirelessLink.shared.isConnected
        if wirelessMonitoringRecovery.takeRetry(now: ProcessInfo.processInfo.systemUptime, canRetry: canRetry) {
            DebugFileLogger.log("focus wakeup: retrying wireless capture after transport failure")
            monitoringRecovery.request()
        }
    }

    /// Restarts only AVCapture stalls; wireless owns its bounded no-sample failure callback.
    private func recoverStaleAudioMonitoringIfNeeded() {
        let now = Date()
        let lastInput = audioStandby ? (monitorAudio.standbyAudio.lastFrameAt ?? lastFrameAt) : lastFrameAt
        guard Self.shouldReopenAudioMonitor(
            isMonitoringAudio: isMonitoringAudio,
            noFrameReopen: config.noFrameReopen,
            lastFrameAt: lastInput,
            monitorStartedAt: monitorStartedAt,
            now: now,
            usesWirelessPet: monitoringUsesWirelessPet
        ) else {
            return
        }
        let reference = lastInput ?? monitorStartedAt ?? now
        let idle = now.timeIntervalSince(reference)
        let reason = lastFrameAt == nil ? "no first frame" : "stale frames"
        DebugFileLogger.log("focus wakeup: monitor \(reason) for \(String(format: "%.2f", idle))s, reopening")
        stopAudioMonitoring(awaitingAudioRecovery: true)
        startAudioMonitoring()
    }

    /// Determines whether the RMS monitor should be reopened.
    ///
    /// Args:
    ///   isMonitoringAudio: Whether the monitor is believed to be running.
    ///   noFrameReopen: Timeout in seconds before a silent monitor is considered stale.
    ///   lastFrameAt: Time when the most recent frame arrived.
    ///   monitorStartedAt: Time when the monitor was started.
    ///   now: Current timestamp.
    ///   usesWirelessPet: Whether transport supervision already owns the capture stall deadline.
    ///
    /// Returns:
    ///   `true` when the monitor has produced no frames or stale frames past the timeout.
    nonisolated static func shouldReopenAudioMonitor(
        isMonitoringAudio: Bool,
        noFrameReopen: TimeInterval,
        lastFrameAt: Date?,
        monitorStartedAt: Date?,
        now: Date,
        usesWirelessPet: Bool = false
    ) -> Bool {
        guard !usesWirelessPet, isMonitoringAudio, noFrameReopen > 0 else { return false }
        guard let reference = lastFrameAt ?? monitorStartedAt else { return false }
        return now.timeIntervalSince(reference) >= noFrameReopen
    }

    /// Resolves the RMS threshold used to enter a focus-triggered recording.
    ///
    /// Returns:
    ///   A bottom-noise-derived threshold when calibrated, otherwise the
    ///   configured fallback threshold.
    private func effectiveStartThreshold() -> Float {
        resolveStartThreshold().finalThreshold
    }

    /// Resolves the start threshold and the profile values that shaped it.
    ///
    /// Returns:
    ///   Threshold components used by the local RMS wakeup monitor.
    private func resolveStartThreshold() -> StartThresholdResolution {
        let noiseThreshold: Float
        if let snapshot = NoiseFloorStore.snapshot() {
            noiseThreshold = max(snapshot.threshold, config.minStartRMSThreshold, config.startThresholdFloor)
        } else {
            noiseThreshold = max(config.fallbackStartThreshold, config.minStartRMSThreshold)
        }
        let speechLowRMS = SpeechRMSProfileStore.snapshot()?.lowSpeechRMS
        let falseStartHighRMS = FalseStartRMSProfileStore.snapshot()?.highFalseStartRMS
        let finalThreshold = Self.learnedStartThreshold(
            noiseThreshold: noiseThreshold,
            speechLowRMS: speechLowRMS,
            falseStartHighRMS: falseStartHighRMS,
            minGap: config.speechProfileMinGap,
            blend: config.speechProfileBlend,
            falseStartMargin: config.falseStartNoiseMargin,
            falseStartCapBlend: config.falseStartSpeechCapBlend,
            coldStartCapMultiplier: config.falseStartColdStartCapMultiplier
        )
        return StartThresholdResolution(
            noiseThreshold: noiseThreshold,
            speechLowRMS: speechLowRMS,
            falseStartHighRMS: falseStartHighRMS,
            finalThreshold: finalThreshold
        )
    }

    /// Places the start threshold between stable ambient noise and learned speech RMS.
    ///
    /// Args:
    ///   noiseThreshold: Threshold derived from bottom-noise calibration.
    ///   speechLowRMS: Lower percentile of ASR-confirmed user speech RMS.
    ///   minGap: Minimum separation needed before speech profile can affect wakeup.
    ///   blend: Fraction of the noise-to-speech gap used for the lift.
    ///
    /// Returns:
    ///   Noise threshold, or a stable in-between threshold when speech is well separated.
    nonisolated static func speechProfileStartThreshold(
        noiseThreshold: Float,
        speechLowRMS: Float?,
        minGap: Float,
        blend: Float
    ) -> Float {
        learnedStartThreshold(
            noiseThreshold: noiseThreshold,
            speechLowRMS: speechLowRMS,
            falseStartHighRMS: nil,
            minGap: minGap,
            blend: blend,
            falseStartMargin: 0,
            falseStartCapBlend: 0,
            coldStartCapMultiplier: 1
        )
    }

    /// Places the start threshold between noise, false-start noise, and learned speech RMS.
    ///
    /// Args:
    ///   noiseThreshold: Threshold derived from bottom-noise calibration.
    ///   speechLowRMS: Lower percentile of ASR-confirmed user speech RMS.
    ///   falseStartHighRMS: High percentile of recent ASR-empty false-start triggers.
    ///   minGap: Minimum separation needed before speech profile can affect wakeup.
    ///   blend: Fraction of the noise-to-speech gap used for the base threshold.
    ///   falseStartMargin: RMS margin added above learned false-start noise.
    ///   falseStartCapBlend: Maximum fraction of the noise-to-speech gap allowed for false-start learning.
    ///   coldStartCapMultiplier: Maximum multiplier over noise threshold before speech RMS is known.
    ///
    /// Returns:
    ///   Stable threshold that can move above learned false-start noise without crossing the speech-side cap.
    nonisolated static func learnedStartThreshold(
        noiseThreshold: Float,
        speechLowRMS: Float?,
        falseStartHighRMS: Float?,
        minGap: Float,
        blend: Float,
        falseStartMargin: Float,
        falseStartCapBlend: Float,
        coldStartCapMultiplier: Float
    ) -> Float {
        guard let speechLowRMS, speechLowRMS > noiseThreshold + max(minGap, 0) else {
            let baseThreshold = noiseThreshold
            guard let falseStartHighRMS, falseStartHighRMS.isFinite, falseStartHighRMS > baseThreshold else {
                return baseThreshold
            }
            let learnedThreshold = max(baseThreshold, falseStartHighRMS + max(falseStartMargin, 0))
            let coldStartCap = max(baseThreshold, noiseThreshold * max(coldStartCapMultiplier, 1))
            return min(learnedThreshold, coldStartCap)
        }
        let clampedBlend = min(max(blend, 0), 1)
        let baseThreshold = noiseThreshold + (speechLowRMS - noiseThreshold) * clampedBlend
        guard let falseStartHighRMS, falseStartHighRMS.isFinite, falseStartHighRMS > baseThreshold else {
            return baseThreshold
        }
        let learnedThreshold = max(baseThreshold, falseStartHighRMS + max(falseStartMargin, 0))
        let clampedCapBlend = min(max(falseStartCapBlend, 0), 1)
        let speechSideCap = max(
            baseThreshold,
            noiseThreshold + (speechLowRMS - noiseThreshold) * clampedCapBlend
        )
        return min(learnedThreshold, speechSideCap)
    }

    /// Coalesces 20ms pre-roll frames into ASR-sized chunks.
    ///
    /// Args:
    ///   frames: PCM16 20ms frames from the local RMS monitor.
    ///
    /// Returns:
    ///   PCM chunks no larger than the standard 200ms ASR chunk, with a final
    ///   partial chunk kept when the pre-roll length is not exactly divisible.
    private static func chunkAudioFrames(_ frames: [Data]) -> [Data] {
        var pending = Data()
        var chunks: [Data] = []
        for frame in frames {
            pending.append(frame)
            while pending.count >= AudioCaptureEngine.chunkByteSize {
                chunks.append(Data(pending.prefix(AudioCaptureEngine.chunkByteSize)))
                pending.removeFirst(AudioCaptureEngine.chunkByteSize)
            }
        }
        if !pending.isEmpty {
            chunks.append(pending)
        }
        return chunks
    }

    /// Probes the actual keyboard input, including non-activating floating panels.
    ///
    /// Returns:
    ///   Editable, unknown, or confirmed non-editable state for retention policy.
    private func currentFocusProbe() -> FocusProbe {
        guard AXIsProcessTrusted() else {
            lastFocusProbeReason = .permissionUnavailable
            return .confirmedNoEditableFocus
        }
        guard let snapshot = FocusedInputResolver.resolve() else {
            return unavailableFocusProbe(reason: .resolverUnavailable, resolvedOwnerPID: nil)
        }
        let frontmost = snapshot.application
        guard frontmost.bundleIdentifier != Bundle.main.bundleIdentifier else {
            lastFocusProbeReason = .ownApplication
            return .confirmedNoEditableFocus
        }

        guard let element = snapshot.element else {
            return unavailableFocusProbe(
                reason: .focusedElementUnavailable, resolvedOwnerPID: frontmost.processIdentifier
            )
        }
        return resolvedFocusProbe(for: element, snapshot: snapshot)
    }

    /// Classifies a proven element separately from an unavailable role query.
    ///
    /// Args:
    ///   element: Focused control supplied by the existing destination resolver.
    ///   snapshot: Existing focus proof and owner, including inactive floating panels.
    /// Returns:
    ///   An editable proof, confirmed non-editable focus, or a bounded unknown.
    private func resolvedFocusProbe(for element: AXUIElement, snapshot: FocusedInputResolver.Snapshot) -> FocusProbe {
        let pid = snapshot.application.processIdentifier
        AXUIElementSetMessagingTimeout(element, Float(focusAccessibilityConfiguration.accessibilityTimeoutSeconds))
        guard let role = stringAttribute(element, kAXRoleAttribute) else {
            return unavailableFocusProbe(reason: .roleUnavailable, resolvedOwnerPID: pid)
        }
        var subroleValue: CFTypeRef?
        let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
        let subrole = subroleValue as? String
        let isEnabled = boolAttribute(element, kAXEnabledAttribute)
        let isEditable = boolAttribute(element, "AXEditable")
        let metadataReadable = (subroleResult == .success && subrole != nil)
            || subroleResult == .attributeUnsupported || subroleResult == .noValue
        let access = TextInputControlEligibility.classify(
            role: role, subrole: subrole, isEnabled: isEnabled,
            isEditable: isEditable, metadataReadable: metadataReadable
        )
        let isSecure: Bool? = metadataReadable ? [role, subrole].compactMap { $0 }.contains {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        } : nil
        InputDeliveryDiagnostics.shared.recordExternalFocus(
            bundleIdentifier: snapshot.application.bundleIdentifier,
            proof: .init(snapshot.proof), role: .init(whitelisting: role),
            isEditable: access != .blocked, isSecure: isSecure
        )
        guard access != .blocked else {
            lastFocusProbeReason = .knownNonEditable
            return .confirmedNoEditableFocus
        }
        let focus = focusSignature(for: element, pid: pid, role: role, subrole: subrole)
        lastFocusProbeReason = .editable
        return .editable(focus, pid: pid)
    }

    /// Retains warm capture briefly without promoting an unknown query to input proof.
    ///
    /// Args:
    ///   reason: Fixed diagnostic category without control contents or identifiers.
    ///   resolvedOwnerPID: Existing snapshot owner, or nil when resolution failed.
    /// Returns:
    ///   Unknown only for the same existing foreground owner; otherwise clears focus.
    private func unavailableFocusProbe(reason: FocusProbeReason, resolvedOwnerPID: pid_t?) -> FocusProbe {
        lastFocusProbeReason = reason
        let foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard Self.shouldRetainUnavailableFocus(
            foregroundPID: foregroundPID, retainedPID: currentFocus?.pid, resolvedOwnerPID: resolvedOwnerPID
        ) else { return .confirmedNoEditableFocus }
        return .unknown(pid: foregroundPID)
    }

    /// Checks whether temporary lookup failure can preserve the existing owner.
    ///
    /// Args:
    ///   foregroundPID: Current foreground application, if known.
    ///   retainedPID: Owner of the previously verified editable target.
    ///   resolvedOwnerPID: Snapshot owner, or nil when resolution failed.
    /// Returns:
    ///   True only when bounded retention cannot introduce a different target owner.
    nonisolated static func shouldRetainUnavailableFocus(
        foregroundPID: pid_t?, retainedPID: pid_t?, resolvedOwnerPID: pid_t?
    ) -> Bool {
        guard let foregroundPID, foregroundPID > 0, retainedPID == foregroundPID else { return false }
        return resolvedOwnerPID == nil || resolvedOwnerPID == foregroundPID
    }

    /// Binds the exact focused control after the shared eligibility check accepts it.
    ///
    /// Args:
    ///   element: Exact focused element supplied by the shared resolver.
    ///   pid: Owning process identifier for the frontmost app.
    ///   role: Role already read during metadata classification.
    ///   subrole: Optional subrole already checked for protected input.
    ///
    /// Returns:
    ///   An in-memory AX identity for retention and pending-start comparison, without reading control labels.
    private func focusSignature(
        for element: AXUIElement, pid: pid_t, role: String, subrole: String?
    ) -> FocusSignature {
        let subrole = subrole ?? ""
        return FocusSignature(
            pid: pid, role: subrole.isEmpty ? role : "\(role):\(subrole)", controlIdentity: element
        )
    }

    /// Reads a string accessibility attribute.
    ///
    /// Args:
    ///   element: Accessibility element to read from.
    ///   attribute: Accessibility attribute name.
    ///
    /// Returns:
    ///   The string value when present.
    private func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    /// Reads only an optional boolean metadata attribute from the already resolved control.
    ///
    /// Args:
    ///   element: Exact focused accessibility control.
    ///   attribute: Boolean metadata key; never a text value or selection.
    ///
    /// Returns:
    ///   The explicit boolean, or nil when that metadata is unavailable.
    private func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    /// Formats focus state for bounded diagnostic logs.
    ///
    /// Args:
    ///   focus: Focus signature currently tracked by focus wakeup.
    ///
    /// Returns:
    ///   Stable, non-content focus description.
    private static func focusLogDescription(_ focus: FocusSignature?) -> String {
        guard let focus else { return "nil" }
        return "pid=\(focus.pid) role=\(focus.role)"
    }

    /// Reads the selected microphone UID for diagnostic logs.
    ///
    /// Returns:
    ///   Selected microphone UID, or "default" when the system default is used.
    private static func selectedMicrophoneUIDDescription() -> String {
        guard let uid = AudioInputDevicePreferenceStore.resolvedCachedDeviceUID() else {
            return "default"
        }
        return uid
    }
}

private extension UserDefaults {
    /// Reads an integer default while preserving an explicit zero value.
    ///
    /// Args:
    ///   key: UserDefaults key.
    ///   defaultValue: Fallback used when the key does not exist.
    ///
    /// Returns:
    ///   Stored integer or fallback value.
    func integerOrDefault(_ key: String, defaultValue: Int) -> Int {
        object(forKey: key) == nil ? defaultValue : integer(forKey: key)
    }

    /// Reads a floating-point default while preserving an explicit zero value.
    ///
    /// Args:
    ///   key: UserDefaults key.
    ///   defaultValue: Fallback used when the key does not exist.
    ///
    /// Returns:
    ///   Stored double or fallback value.
    func doubleOrDefault(_ key: String, defaultValue: Double) -> Double {
        object(forKey: key) == nil ? defaultValue : double(forKey: key)
    }
}
