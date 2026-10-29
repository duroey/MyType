import AVFoundation
import CoreVideo
import Foundation
import Vision

/// Owns optional camera attention sensing across waiting and automatic recording.
@MainActor
final class LookToSpeakMonitor {
    var onStateChange: ((LookToSpeakState) -> Void)?
    var onGazeStateChange: ((GazeAgentStatus) -> Void)?
    private(set) var state: LookToSpeakState = .disabled
    private(set) var gazeStatus: GazeAgentStatus = .off
    var authorizationEpoch: Int { gate.authorizationEpoch }
    var gazeAuthorizationEpoch: Int { gazeGate.authorizationEpoch }
    var hasGazeCalibration: Bool { gazeGate.hasModel }
    var isGazeCalibrationActive: Bool { gazeCalibration.isActive }

    private var configuration: LookToSpeakSettings.Configuration
    private var gate: LookToSpeakGate
    private var camera: LookToSpeakCameraWorker?
    private var timer: Timer?
    private var generation = 0
    private var requested = false
    private var cameraDeviceID: String?
    private var gazeGate = GazeAgentGate()
    private let gazeCalibration = GazeAgentCalibrationController()
    private var gazeLayoutGeneration: Int?
    private var gazeVisibilityGeneration = GazeAgentCompanionLocation.visibilityGeneration
    private let activeSpeaker = ActiveSpeakerMonitor()
    private struct AttentionReading {
        let timestamp: TimeInterval
        let attentive: Bool
        let gazeRecipient: GazeAgentRecipient
    }
    private var attentionHistory: [AttentionReading] = []
    private var speechNotBefore: TimeInterval = 0
    var speakerSourceGeneration: Int { activeSpeaker.sourceGeneration }
    var latestSpeakerAt: TimeInterval? { activeSpeaker.latestSpeechAt }

    /// Creates a dormant monitor without requesting camera access or starting capture.
    init() {
        let configuration = LookToSpeakSettings.Configuration.load()
        self.configuration = configuration
        gate = LookToSpeakGate(configuration: configuration)
        gazeCalibration.onCompletion = { [weak self] result in
            self?.completeGazeCalibration(result)
        }
        activeSpeaker.onAvailabilityChange = { [weak self] available in
            guard let self, self.requested else { return }
            self.publish(available ? self.gate.state : .speakerUnavailable)
        }
    }

    deinit {
        timer?.invalidate()
        camera?.stop()
    }

    /// Starts visual admission after explicit opt-in, with cancellable permission work.
    func start() {
        guard LookToSpeakSettings.isEnabled() else {
            stop()
            gate.stop(clearReference: true)
            cameraDeviceID = nil
            return
        }
        guard !requested else { return }
        requested = true
        speechNotBefore = ProcessInfo.processInfo.systemUptime
        attentionHistory.removeAll(keepingCapacity: true)
        activeSpeaker.start()
        gazeGate.resetLive()
        gazeVisibilityGeneration = GazeAgentCompanionLocation.visibilityGeneration
        generation &+= 1
        let currentGeneration = generation
        let newConfiguration = LookToSpeakSettings.Configuration.load()
        if configuration != newConfiguration {
            configuration = newConfiguration
            gate = LookToSpeakGate(configuration: newConfiguration, authorizationEpoch: gate.authorizationEpoch)
            cameraDeviceID = nil
        }
        gate.start(now: ProcessInfo.processInfo.systemUptime)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCamera(generation: currentGeneration)
        case .notDetermined:
            publish(.requestingPermission)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.requested, self.generation == currentGeneration,
                          LookToSpeakSettings.isEnabled() else { return }
                    if granted {
                        self.startCamera(generation: currentGeneration)
                    } else {
                        self.gate.invalidate(.permissionDenied)
                        self.publish(.permissionDenied)
                    }
                }
            }
        case .denied, .restricted:
            gate.invalidate(.permissionDenied)
            publish(.permissionDenied)
        @unknown default:
            gate.invalidate(.permissionDenied)
            publish(.permissionDenied)
        }
    }

    /// Requires fresh speech for the next segment while preserving live visual attention.
    func prepareForNextUtterance() {
        guard requested, !gazeCalibration.isActive else { return }
        gate.prepareForNextUtterance(now: ProcessInfo.processInfo.systemUptime)
        gazeGate.resetLive()
        speechNotBefore = ProcessInfo.processInfo.systemUptime
        activeSpeaker.prepareForNextUtterance()
        publish(gate.state)
    }

    /// Stops the camera and all live evidence while retaining the same-device pose.
    func stop() {
        requested = false
        generation &+= 1
        timer?.invalidate()
        timer = nil
        camera?.stop()
        activeSpeaker.stop()
        attentionHistory.removeAll(keepingCapacity: true)
        if gazeCalibration.isActive {
            if gazeExperimentEnabled {
                gazeCalibration.interrupt(reason: "camera monitor stopped")
            } else {
                gazeCalibration.dismiss()
            }
        }
        gazeGate.resetLive()
        let optedOut = !LookToSpeakSettings.isEnabled()
        gate.stop(clearReference: optedOut)
        if optedOut { cameraDeviceID = nil }
        if optedOut || !GazeAgentSettings.isEnabled() { gazeGate.clearModel() }
        publishGaze(gazeExperimentEnabled ? (gazeGate.hasModel ? .ready : .needsCalibration) : .off)
        publish(.disabled)
    }

    /// Presents explicit calibration without requiring editable text focus.
    ///
    /// Returns:
    ///   True when a new or existing guide was brought into view.
    @discardableResult
    func beginGazeCalibration() -> Bool {
        if gazeCalibration.isActive {
            guard gazeCalibration.bringToFront() else {
                reportGazeCalibrationLaunchIssue(.windowUnavailable)
                return false
            }
            publishGaze(.calibrating)
            return true
        }
        guard gazeExperimentEnabled,
              let frame = GazeAgentCompanionLocation.frame,
              let screen = GazeAgentCompanionLocation.screen else {
            reportGazeCalibrationLaunchIssue(
                gazeExperimentEnabled ? .companionUnavailable : .gazeAgentDisabled
            )
            return false
        }
        gazeGate.clearModel()
        gazeLayoutGeneration = GazeAgentCompanionLocation.generation
        gazeVisibilityGeneration = GazeAgentCompanionLocation.visibilityGeneration
        DebugFileLogger.log(
            "gaze-agent: calibration anchor bound frame=\(frame) "
                + "layoutVersion=\(gazeLayoutGeneration ?? -1) visibilityVersion=\(gazeVisibilityGeneration)"
        )
        guard gazeCalibration.show(companionFrame: frame, screen: screen) else {
            reportGazeCalibrationLaunchIssue(.windowUnavailable)
            return false
        }
        publishGaze(.calibrating)
        return true
    }

    /// Keeps an explicit launch failure visible instead of silently returning.
    ///
    /// Args:
    ///   issue: Semantic reason rendered by the existing bilingual settings surface.
    func reportGazeCalibrationLaunchIssue(_ issue: GazeAgentCalibrationLaunchIssue) {
        DebugFileLogger.log("gaze-agent: calibration launch blocked reason=\(issue.rawValue)")
        publishGaze(.launchBlocked(issue))
    }

    /// Discards recipient calibration when its opt-in, camera, or anchor changes.
    ///
    /// Args:
    ///   reason: Bounded lifecycle cause without camera measurements or user content.
    func invalidateGazeCalibration(reason: String = "gaze settings changed") {
        if gazeCalibration.isActive {
            if gazeExperimentEnabled {
                gazeCalibration.interrupt(reason: reason)
            } else {
                gazeCalibration.dismiss()
            }
        }
        gazeGate.clearModel()
        gazeLayoutGeneration = nil
        publishGaze(gazeExperimentEnabled ? .needsCalibration : .off)
    }

    /// Returns a fresh recipient without degrading missing eye evidence to dictation.
    ///
    /// Args:
    ///   now: Monotonic uptime used for every visual and audio frame.
    /// Returns:
    ///   A stable recipient, or uncertain until distinct valid frames agree.
    func gazeRecipient(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GazeAgentRecipient {
        guard requested, gazeExperimentEnabled, !isGazeCalibrationActive else { return .uncertain }
        refresh(now: now)
        guard gazeAnchorIsCurrent else { return .uncertain }
        return gazeGate.recipient
    }

    /// Checks continuity for the recipient frozen before an automatic start claim.
    ///
    /// Args:
    ///   recipient: Destination selected at the beginning of the utterance.
    ///   now: Monotonic uptime for stale-evidence rejection.
    /// Returns:
    ///   Whether live calibrated eye evidence still authorizes that destination.
    func isGazeAttentive(recipient: GazeAgentRecipient, now: TimeInterval) -> Bool {
        guard requested, gazeExperimentEnabled, !isGazeCalibrationActive,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return false }
        refresh(now: now)
        guard gazeAnchorIsCurrent else { return false }
        return gazeGate.isAttentive(recipient: recipient, now: now)
    }

    /// Requires a local audiovisual speaking decision for the calibrated destination.
    ///
    /// Args:
    ///   now: Monotonic uptime shared with the waiting audio buffer.
    /// Returns:
    ///   Whether an automatic utterance can begin in the current recipient interval.
    func allowsGazeAutomaticStart(now: TimeInterval) -> Bool {
        guard requested, gazeExperimentEnabled, !isGazeCalibrationActive,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return false }
        refresh(now: now)
        guard gazeAnchorIsCurrent else { return false }
        return gazeSpeechEvidenceStart(now: now) != nil
    }

    /// Supplies the model-confirmed speaking onset for the measured gaze destination.
    ///
    /// Args:
    ///   now: Monotonic uptime on the capture clock.
    /// Returns:
    ///   A confirmed audiovisual onset, or nil without a matching recipient history.
    func gazeSpeechEvidenceStart(now: TimeInterval) -> TimeInterval? {
        guard requested, gazeExperimentEnabled, !isGazeCalibrationActive,
              isGazeAttentive(recipient: gazeGate.recipient, now: now),
              let start = activeSpeaker.speechEvidenceStart(now: now),
              let historical = attention(at: start),
              historical.gazeRecipient == gazeGate.recipient else { return nil }
        return max(speechNotBefore, start - ActiveSpeakerTiming.audioLeadIn)
    }

    /// Feeds the existing microphone stream to the local audiovisual matcher.
    ///
    /// Args:
    ///   data: PCM16 from the already owned focus monitor.
    ///   startedAt: Actual first-sample uptime, never actor delivery time.
    func consumeSpeakerAudio(_ data: Data, startedAt: TimeInterval) {
        guard requested, !gazeCalibration.isActive else { return }
        activeSpeaker.consumeAudio(data, startedAt: startedAt)
    }

    /// Freezes admission after claim while leaving warm capture owned by the caller.
    func didClaimUtterance() { activeSpeaker.didClaimUtterance() }

    /// Validates a proven utterance's capture ownership without requiring continued speech.
    ///
    /// Args:
    ///   generation: Source token frozen with the pending automatic start.
    ///   now: Current monotonic uptime.
    /// Returns:
    ///   Whether camera and audio still belong to that same current source.
    func isSpeakerSourceCurrent(generation: Int, now: TimeInterval) -> Bool {
        requested && activeSpeaker.isSourceCurrent(generation: generation, now: now)
    }

    /// Finds attention at the actual speaking onset so model delay cannot reroute a phrase.
    ///
    /// Args:
    ///   timestamp: Model-confirmed onset time inside its synchronized capture window.
    /// Returns:
    ///   A nearby earlier attention reading, or nil without measured recipient evidence.
    private func attention(at timestamp: TimeInterval) -> AttentionReading? {
        let reading = attentionHistory.last { $0.timestamp <= timestamp + ActiveSpeakerTiming.attentionLookupLead }
        guard let reading, abs(reading.timestamp - timestamp) <= ActiveSpeakerTiming.attentionMaximumOffset else { return nil }
        return reading
    }

    private var gazeExperimentEnabled: Bool { GazeAgentSettings.isEnabled() && LookToSpeakSettings.isEnabled() }
    private var gazeAnchorIsCurrent: Bool {
        GazeAgentCompanionLocation.frame != nil && gazeLayoutGeneration == GazeAgentCompanionLocation.generation
    }

    /// Installs only the model accepted by a separately captured validation round.
    ///
    /// Args:
    ///   result: Validated in-memory model, explicit failure, or user cancellation.
    private func completeGazeCalibration(_ result: Result<GazeAgentModel, GazeAgentCalibrationError>?) {
        guard gazeExperimentEnabled else {
            gazeGate.clearModel()
            publishGaze(.off)
            return
        }
        guard gazeLayoutGeneration == GazeAgentCompanionLocation.generation,
              gazeVisibilityGeneration == GazeAgentCompanionLocation.visibilityGeneration,
              GazeAgentCompanionLocation.frame != nil,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            gazeGate.clearModel()
            publishGaze(.needsCalibration)
            return
        }
        switch result {
        case .success(let model):
            gazeGate.install(model)
            DebugFileLogger.log("gaze-agent: calibration validated; model retained in memory only")
            publishGaze(.ready)
        case .failure(let error):
            gazeGate.clearModel()
            DebugFileLogger.log("gaze-agent: calibration rejected reason=\(error)")
            publishGaze(.failed(error))
        case nil:
            gazeGate.clearModel()
            DebugFileLogger.log("gaze-agent: calibration cancelled")
            publishGaze(.needsCalibration)
        }
    }

    /// Publishes semantic state without exposing gaze measurements in logs or UI.
    ///
    /// Args:
    ///   status: Current recipient or calibration availability.
    private func publishGaze(_ status: GazeAgentStatus) {
        guard gazeStatus != status else { return }
        gazeStatus = status
        onGazeStateChange?(status)
    }

    /// Maps fresh eye classification to visible readiness after every frame or expiry.
    private func updateGazeStatus() {
        guard gazeExperimentEnabled else { publishGaze(.off); return }
        if gazeCalibration.isActive { publishGaze(.calibrating); return }
        if activeSpeaker.availability == false { publishGaze(.unavailable); return }
        guard gazeGate.hasModel else {
            if case .failed = gazeStatus { return }
            if case .launchBlocked = gazeStatus { return }
            publishGaze(.needsCalibration)
            return
        }
        guard gazeAnchorIsCurrent else { publishGaze(.unavailable); return }
        switch gazeGate.recipient {
        case .agent: publishGaze(.agent)
        case .dictation: publishGaze(.dictation)
        case .uncertain: publishGaze(.uncertain)
        }
    }

    /// Requests a fresh neutral direction without any audio or environmental gate.
    func recalibrate() {
        gate.recalibrate(now: ProcessInfo.processInfo.systemUptime)
        let needsCameraRecovery = state == .cameraUnavailable || state == .analysisUnavailable
            || state == .permissionDenied
        if requested, LookToSpeakSettings.isEnabled(),
           AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
           needsCameraRecovery {
            generation &+= 1
            gate.start(now: ProcessInfo.processInfo.systemUptime)
            startCamera(generation: generation)
            return
        }
        if requested, state != .requestingPermission,
           state != .permissionDenied, state != .cameraUnavailable {
            publish(gate.state)
        }
    }

    /// Checks fresh continuous attention without requiring ongoing mouth movement.
    ///
    /// Args:
    ///   now: Current monotonic uptime on the same clock as existing audio frames.
    /// Returns:
    ///   Whether the current attention interval still authorizes a pending start.
    func isAttentive(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard requested else { return false }
        refresh(now: now)
        return LookToSpeakSettings.isEnabled()
            && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            && gate.isAttentive(now: now)
    }

    /// Checks whether a new automatic recording has current visual speech evidence.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    /// Returns:
    ///   True only for measured attention and a synchronized local speaker decision.
    func allowsAutomaticStart(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        speechEvidenceStart(now: now) != nil
    }

    /// Returns the model-confirmed onset for trimming the original audio pre-roll.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    /// Returns:
    ///   A recent visual speech onset, or nil for stale, unavailable or old evidence.
    func speechEvidenceStart(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard isAttentive(now: now), !gazeCalibration.isActive,
              let start = activeSpeaker.speechEvidenceStart(now: now),
              attention(at: start)?.attentive == true else { return nil }
        return max(speechNotBefore, start - ActiveSpeakerTiming.audioLeadIn)
    }

    /// Enqueues camera configuration and Vision on their shared serial worker.
    private func startCamera(generation currentGeneration: Int) {
        guard requested, generation == currentGeneration, LookToSpeakSettings.isEnabled() else { return }
        if camera == nil {
            camera = LookToSpeakCameraWorker { [weak self] event, eventGeneration in
                Task { @MainActor [weak self] in
                    self?.receive(event, generation: eventGeneration)
                }
            }
        }
        publish(gate.hasReference ? .waitingForAttention : .calibrating)
        camera?.start(generation: currentGeneration, configuration: configuration)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: configuration.statusPollInterval, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    /// Rejects frames and startup results belonging to an earlier waiting period.
    private func receive(_ event: LookToSpeakCameraEvent, generation eventGeneration: Int) {
        guard requested, eventGeneration == generation else { return }
        guard LookToSpeakSettings.isEnabled() else {
            stop()
            return
        }
        switch event {
        case .started(let deviceID):
            if let cameraDeviceID, cameraDeviceID != deviceID {
                gate.recalibrate(now: ProcessInfo.processInfo.systemUptime)
                invalidateGazeCalibration(reason: "camera source changed")
            }
            cameraDeviceID = deviceID
            publish(gate.hasReference ? .waitingForAttention : .calibrating)
        case .observation(let observation):
            gate.consume(observation, now: ProcessInfo.processInfo.systemUptime)
            if gazeExperimentEnabled {
                if gazeCalibration.isActive {
                    gazeCalibration.receive(observation)
                } else if gazeAnchorIsCurrent {
                    gazeGate.consume(observation, now: ProcessInfo.processInfo.systemUptime)
                } else {
                    gazeGate.resetLive()
                }
                updateGazeStatus()
            }
            attentionHistory.append(AttentionReading(
                timestamp: observation.timestamp,
                attentive: gate.isAttentive(now: observation.timestamp),
                gazeRecipient: gazeGate.recipient
            ))
            attentionHistory.removeAll { observation.timestamp - $0.timestamp > ActiveSpeakerTiming.contextDuration }
            if attentionHistory.count > LookToSpeakSettings.Configuration.maximumBufferedSamples {
                attentionHistory.removeFirst()
            }
            publish(gate.state)
        case .speakerFrame(let frame):
            activeSpeaker.consumeVideo(frame)
        case .speakerUnavailable:
            activeSpeaker.invalidateSource()
        case .unavailable(let unavailableState):
            activeSpeaker.invalidateSource()
            gate.invalidate(unavailableState)
            gazeGate.resetLive()
            if gazeExperimentEnabled { publishGaze(.unavailable) }
            publish(unavailableState)
        }
    }

    /// Revokes stale frames promptly, including when no further callbacks arrive.
    private func refresh(now: TimeInterval) {
        guard requested else { return }
        if gazeVisibilityGeneration != GazeAgentCompanionLocation.visibilityGeneration {
            gazeVisibilityGeneration = GazeAgentCompanionLocation.visibilityGeneration
            gazeGate.resetLive()
            if gazeCalibration.isActive { invalidateGazeCalibration(reason: "companion visibility changed") }
        }
        if GazeAgentCompanionLocation.frame == nil { gazeGate.resetLive() }
        if gazeCalibration.isActive, GazeAgentCompanionLocation.frame == nil {
            invalidateGazeCalibration(reason: "companion target unavailable")
        }
        if gazeExperimentEnabled,
           (gazeGate.hasModel || gazeCalibration.isActive),
           gazeLayoutGeneration != GazeAgentCompanionLocation.generation {
            invalidateGazeCalibration(reason: "companion geometry changed")
        }
        guard LookToSpeakSettings.isEnabled() else {
            stop()
            return
        }
        guard state != .requestingPermission, state != .permissionDenied,
              state != .cameraUnavailable else { return }
        if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            gate.invalidate(.permissionDenied)
            gazeGate.resetLive()
            if gazeExperimentEnabled { publishGaze(.unavailable) }
            camera?.stop()
            publish(.permissionDenied)
            return
        }
        gate.expire(now: now)
        gazeGate.expire(now: now)
        updateGazeStatus()
        publish(gate.state)
    }

    /// Publishes semantic state so every visible surface can localize it on demand.
    private func publish(_ newState: LookToSpeakState) {
        let visibleState: LookToSpeakState = newState == .attentive && activeSpeaker.availability == false
            ? .speakerUnavailable : newState
        guard state != visibleState else { return }
        state = visibleState
        onStateChange?(visibleState)
    }
}

/// Queue messages carry bounded in-memory crops and scalar evidence, never file references.
private enum LookToSpeakCameraEvent: Sendable {
    case started(deviceID: String)
    case observation(LookToSpeakObservation)
    case speakerFrame(ActiveSpeakerVideoFrame)
    case speakerUnavailable
    case unavailable(LookToSpeakState)
}

/// Serial camera/Vision owner; it never creates an audio input or stores images.
private final class LookToSpeakCameraWorker: NSObject, @unchecked Sendable,
    AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "com.mytype.look-to-speak.camera", qos: .userInitiated)
    private let requestLock = NSLock()
    private var requestedGeneration: Int?
    private let receive: @Sendable (LookToSpeakCameraEvent, Int) -> Void
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var sessionObservers: [NSObjectProtocol] = []
    private var activeGeneration: Int?
    private var configuration = LookToSpeakSettings.Configuration()
    private var lastAnalysisAt: TimeInterval?
    private var trackedFace: CGRect?
    private var trackedFaceAt: TimeInterval?
    private var speakerSourceEpoch = 0
    private var reportedAnalysisFailure = false

    /// Creates a worker without opening capture resources.
    ///
    /// Args:
    ///   receive: Callback receiving scalar evidence and its session generation.
    init(receive: @escaping @Sendable (LookToSpeakCameraEvent, Int) -> Void) {
        self.receive = receive
    }

    /// Requests startup, cancellable before any queued configuration begins.
    ///
    /// Args:
    ///   generation: Current waiting-period generation owned by the main actor.
    ///   configuration: Capture rate and visual policy thresholds.
    func start(generation: Int, configuration: LookToSpeakSettings.Configuration) {
        requestLock.withLock { requestedGeneration = generation }
        queue.async { [self] in
            tearDown()
            guard isCurrent(generation), configuration.isValid else { return }
            self.configuration = configuration
            configure(generation: generation)
        }
    }

    /// Cancels pending startup immediately and releases capture on its owning queue.
    func stop() {
        requestLock.withLock { requestedGeneration = nil }
        queue.async { [self] in tearDown() }
    }

    /// Configures a video-only graph and keeps blocking capture startup off the UI.
    private func configure(generation: Int) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            receive(.unavailable(.permissionDenied), generation)
            return
        }
        guard let device = AVCaptureDevice.default(for: .video) else {
            receive(.unavailable(.cameraUnavailable), generation)
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let session = AVCaptureSession()
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            session.beginConfiguration()
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                receive(.unavailable(.cameraUnavailable), generation)
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            session.commitConfiguration()
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= ActiveSpeakerTiming.framesPerSecond
                    && ActiveSpeakerTiming.framesPerSecond <= $0.maxFrameRate
            }) {
                try device.lockForConfiguration()
                let interval = CMTime(seconds: 1 / ActiveSpeakerTiming.framesPerSecond,
                                      preferredTimescale: CMTimeScale(NSEC_PER_SEC))
                device.activeVideoMinFrameDuration = interval
                device.activeVideoMaxFrameDuration = interval
                device.unlockForConfiguration()
            }
            guard isCurrent(generation) else {
                output.setSampleBufferDelegate(nil, queue: nil)
                return
            }
            self.session = session
            self.output = output
            activeGeneration = generation
            lastAnalysisAt = nil
            installObservers(session: session, generation: generation)
            session.startRunning()
            guard isCurrent(generation), session.isRunning else {
                if isCurrent(generation) { receive(.unavailable(.cameraUnavailable), generation) }
                tearDown()
                return
            }
            receive(.started(deviceID: device.uniqueID), generation)
        } catch {
            tearDown()
            DebugFileLogger.log("look-to-speak camera configuration failed: \(error.localizedDescription)")
            receive(.unavailable(.cameraUnavailable), generation)
        }
    }

    /// Analyzes head landmarks at their configured rate and crops real speaker frames.
    ///
    /// Args:
    ///   output: Video output delivering this in-memory frame.
    ///   sampleBuffer: Frame retained only during this synchronous analysis.
    ///   connection: Camera connection supplying the sample.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let generation = activeGeneration, isCurrent(generation),
              self.output === output else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let timestamp = captureTimestamp(sampleBuffer, now: now),
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            receive(.unavailable(.analysisUnavailable), generation)
            return
        }
        autoreleasepool {
            do {
                if lastAnalysisAt.map({ timestamp >= $0 }) ?? true {
                    let observation = try analyze(image, timestamp: timestamp)
                    lastAnalysisAt = max(lastAnalysisAt ?? timestamp, timestamp - 1 / configuration.cameraFramesPerSecond)
                        + 1 / configuration.cameraFramesPerSecond
                    guard isCurrent(generation) else { return }
                    reportedAnalysisFailure = false
                    receive(.observation(observation), generation)
                }
                if let face = trackedFace, let trackedFaceAt,
                   timestamp - trackedFaceAt <= ActiveSpeakerTiming.maximumVideoGap,
                   let pixels = speakerCrop(image, face: face) {
                    receive(.speakerFrame(ActiveSpeakerVideoFrame(
                        timestamp: timestamp, grayscale: pixels, sourceEpoch: speakerSourceEpoch
                    )), generation)
                } else {
                    receive(.speakerUnavailable, generation)
                }
            } catch {
                if !reportedAnalysisFailure {
                    DebugFileLogger.log("look-to-speak visual analysis failed: \(error.localizedDescription)")
                    reportedAnalysisFailure = true
                }
                receive(.unavailable(.analysisUnavailable), generation)
            }
        }
    }

    /// Converts actual capture time into uptime, rejecting delayed or invalid frames.
    ///
    /// Args:
    ///   sampleBuffer: Camera frame whose PTS uses the session synchronization clock.
    ///   now: Process uptime measured immediately before this conversion.
    /// Returns:
    ///   Capture uptime, or nil if clock conversion fails or this frame is too old.
    private func captureTimestamp(_ sampleBuffer: CMSampleBuffer, now: TimeInterval) -> TimeInterval? {
        guard let clock = session?.synchronizationClock else { return nil }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentation.isNumeric else { return nil }
        let hostClock = CMClockGetHostTimeClock()
        let hostPresentation = CMSyncConvertTime(presentation, from: clock, to: hostClock)
        guard hostPresentation.isNumeric else { return nil }
        let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(hostClock), hostPresentation))
        guard age.isFinite, age >= 0, age <= configuration.visualMaximumAge else { return nil }
        let timestamp = now - age
        return timestamp.isFinite && timestamp >= 0 ? timestamp : nil
    }

    /// Uses the current face detector before landmark analysis so pitch is available.
    ///
    /// Args:
    ///   image: Upright camera frame that remains in memory only for this call.
    ///   timestamp: Monotonic timestamp captured before analysis begins.
    /// Returns:
    ///   Scalar visual evidence without choosing an identity among multiple faces.
    /// Throws:
    ///   A Vision error when the frame cannot be analyzed.
    private func analyze(_ image: CVPixelBuffer, timestamp: TimeInterval) throws -> LookToSpeakObservation {
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
        let rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        // Landmarks' implicit older detector can omit pitch; always detect explicitly first.
        try handler.perform([rectangles])
        let faces = rectangles.results ?? []
        guard faces.count == 1, let face = faces.first else {
            clearSpeakerTrack()
            return LookToSpeakObservation(timestamp: timestamp, faceCount: faces.count)
        }
        if Double(face.confidence) >= configuration.confidenceFloor,
           Double(face.boundingBox.height) >= configuration.minimumFaceHeight {
            if let trackedFace {
                let intersection = trackedFace.intersection(face.boundingBox)
                let unionArea = trackedFace.width * trackedFace.height
                    + face.boundingBox.width * face.boundingBox.height - intersection.width * intersection.height
                if intersection.isNull || unionArea <= 0
                    || intersection.width * intersection.height / unionArea < ActiveSpeakerTiming.minimumTrackOverlap {
                    speakerSourceEpoch &+= 1
                }
            }
            trackedFace = face.boundingBox
            trackedFaceAt = timestamp
        } else { clearSpeakerTrack() }
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        request.inputFaceObservations = [face]
        try handler.perform([request])
        let landmarks = request.results?.first?.landmarks
        let left = pupilPosition(eye: landmarks?.leftEye, pupil: landmarks?.leftPupil)
        let right = pupilPosition(eye: landmarks?.rightEye, pupil: landmarks?.rightPupil)
        let eyeX = left.flatMap { a in right.map { b in Double((a.x + b.x) / 2) } }
        let eyeY = left.flatMap { a in right.map { b in Double((a.y + b.y) / 2) } }
        var mouth: Double?
        if let lips = bounds(of: landmarks?.innerLips), lips.width > CGFloat.ulpOfOne {
            let width = lips.width * face.boundingBox.width * CGFloat(CVPixelBufferGetWidth(image))
            let height = lips.height * face.boundingBox.height * CGFloat(CVPixelBufferGetHeight(image))
            if width > CGFloat.ulpOfOne { mouth = Double(height / width) }
        }
        return LookToSpeakObservation(
            timestamp: timestamp, faceCount: 1,
            confidence: Double(face.confidence), faceHeight: Double(face.boundingBox.height),
            faceCenterX: Double(face.boundingBox.midX), faceCenterY: Double(face.boundingBox.midY),
            yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue,
            eyeX: eyeX, eyeY: eyeY, mouth: mouth
        )
    }

    /// Removes the old face source instead of reusing its crop after missing or ambiguous faces.
    private func clearSpeakerTrack() {
        if trackedFace != nil { speakerSourceEpoch &+= 1 }
        trackedFace = nil
        trackedFaceAt = nil
    }

    /// Reproduces LR-ASD's lower-central face crop without saving a camera image.
    ///
    /// Args:
    ///   image: Unmirrored BGRA camera buffer whose coordinate orientation is upright.
    ///   face: Vision face rectangle, normalized from the image's lower-left origin.
    /// Returns:
    ///   A bilinearly resized 112-square grayscale crop in upstream 0-to-255 units.
    private func speakerCrop(_ image: CVPixelBuffer, face: CGRect) -> [UInt8]? {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              face.minX.isFinite, face.minY.isFinite, face.width.isFinite, face.height.isFinite,
              face.width > 0, face.height > 0,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(image) else { return nil }
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let rowBytes = CVPixelBufferGetBytesPerRow(image)
        guard width > 0, height > 0, rowBytes >= width * 4 else { return nil }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        let scale = max(face.width * CGFloat(width), face.height * CGFloat(height))
        let centerX = face.midX * CGFloat(width)
        let centerY = (1 - face.midY) * CGFloat(height) + ActiveSpeakerTiming.faceCropDownwardFraction * scale
        let cropSide = ActiveSpeakerTiming.faceCropSideFraction * scale
        let side = ActiveSpeakerVideoFrame.side
        var crop = [UInt8](repeating: ActiveSpeakerTiming.paddingGray, count: side * side)
        func gray(_ x: Int, _ y: Int) -> Double {
            guard x >= 0, y >= 0, x < width, y < height else { return Double(ActiveSpeakerTiming.paddingGray) }
            let index = y * rowBytes + x * 4
            return 0.114 * Double(bytes[index]) + 0.587 * Double(bytes[index + 1])
                + 0.299 * Double(bytes[index + 2])
        }
        for y in 0..<side {
            let sourceY = Double(centerY - cropSide / 2 + (CGFloat(y) + 0.5) * cropSide / CGFloat(side) - 0.5)
            let y0 = Int(floor(sourceY)), fy = sourceY - Double(y0)
            for x in 0..<side {
                let sourceX = Double(centerX - cropSide / 2 + (CGFloat(x) + 0.5) * cropSide / CGFloat(side) - 0.5)
                let x0 = Int(floor(sourceX)), fx = sourceX - Double(x0)
                let top = gray(x0, y0) * (1 - fx) + gray(x0 + 1, y0) * fx
                let bottom = gray(x0, y0 + 1) * (1 - fx) + gray(x0 + 1, y0 + 1) * fx
                crop[y * side + x] = UInt8(max(0, min(255, (top * (1 - fy) + bottom * fy).rounded())))
            }
        }
        return crop
    }

    /// Computes normalized landmark bounds without allocating image copies.
    private func bounds(of region: VNFaceLandmarkRegion2D?) -> CGRect? {
        guard let region, region.pointCount > 0 else { return nil }
        let points = region.normalizedPoints
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Normalizes a pupil inside its eye, preserving missing or invalid evidence.
    private func pupilPosition(eye: VNFaceLandmarkRegion2D?, pupil: VNFaceLandmarkRegion2D?) -> CGPoint? {
        guard let eye = bounds(of: eye), eye.width > CGFloat.ulpOfOne, eye.height > CGFloat.ulpOfOne,
              let pupil, pupil.pointCount > 0 else { return nil }
        let point = pupil.normalizedPoints[0]
        let result = CGPoint(x: (point.x - eye.minX) / eye.width, y: (point.y - eye.minY) / eye.height)
        return result.x.isFinite && result.y.isFinite ? result : nil
    }

    /// Watches resource loss on the same serial queue as capture and Vision.
    private func installObservers(session: AVCaptureSession, generation: Int) {
        let names: [Notification.Name] = [
            .AVCaptureSessionRuntimeError, .AVCaptureSessionWasInterrupted, .AVCaptureSessionDidStopRunning,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) {
                [weak self, weak session] _ in
                guard let self else { return }
                self.queue.async { [self, weak session] in
                    guard self.isCurrent(generation), let session, self.session === session else { return }
                    self.receive(.unavailable(.cameraUnavailable), generation)
                    self.tearDown()
                }
            }
            sessionObservers.append(token)
        }
    }

    /// Checks cancellation metadata without touching camera state across queues.
    private func isCurrent(_ generation: Int) -> Bool {
        requestLock.withLock { requestedGeneration == generation }
    }

    /// Detaches the graph and immediately discards all image-producing resources.
    private func tearDown() {
        for token in sessionObservers { NotificationCenter.default.removeObserver(token) }
        sessionObservers.removeAll()
        output?.setSampleBufferDelegate(nil, queue: nil)
        if let session {
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            session.commitConfiguration()
        }
        session = nil
        output = nil
        activeGeneration = nil
        lastAnalysisAt = nil
        clearSpeakerTrack()
        reportedAnalysisFailure = false
    }
}
