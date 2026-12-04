import AVFoundation
import CoreVideo
import Foundation
import Vision

/// Bounded per-attempt counters; all mutable capture state belongs to the camera queue.
struct LookToSpeakCalibrationDiagnostics: Equatable, Sendable {
    struct IdentityFailures: Equatable, Sendable {
        var alignment = 0
        var encoding = 0
        var model = 0
    }

    let generation: Int?
    var analyzedFrames = 0
    var singleUsableFaceFrames = 0
    var identityRequests = 0
    var alignmentFailures = 0
    var encodingFailures = 0
    var modelFailures = 0
    var staleIdentityResults = 0
    var sourceRejections = 0
    var poseRejectedIdentityResults = 0
    var associationFailures = 0
    var acceptedIdentitySamples = 0
    var replacedFirstSamples = 0
    var identityMismatches = 0
    var identityInFlightAtStop = false

    /// Merges one completed worker batch only into the attempt that dispatched it.
    ///
    /// Args:
    ///   failures: Local counters produced on the identity queue without shared mutation.
    ///   generation: Camera lifecycle generation attached to that result.
    mutating func merge(_ failures: IdentityFailures, generation: Int) {
        guard self.generation == generation else { return }
        alignmentFailures += failures.alignment
        encodingFailures += failures.encoding
        modelFailures += failures.model
    }

    /// Renders only fixed counter fields, never face measurements, templates or device identifiers.
    ///
    /// Args:
    ///   generation: Attempt whose terminal snapshot owns this log line.
    /// Returns:
    ///   A compact counter summary, or an explicit unavailable marker for another generation.
    func logFields(for generation: Int) -> String {
        guard self.generation == generation else { return "captureSummaryAvailable=false" }
        return "captureSummaryAvailable=true frames=\(analyzedFrames) usableSingleFace=\(singleUsableFaceFrames)"
            + " identityRequests=\(identityRequests) alignmentFailures=\(alignmentFailures)"
            + " encodingFailures=\(encodingFailures) modelFailures=\(modelFailures)"
            + " staleIdentityResults=\(staleIdentityResults) sourceRejections=\(sourceRejections)"
            + " poseRejectedIdentityResults=\(poseRejectedIdentityResults) associationFailures=\(associationFailures)"
            + " acceptedIdentitySamples=\(acceptedIdentitySamples) replacedFirstSamples=\(replacedFirstSamples)"
            + " identityMismatches=\(identityMismatches)"
            + " identityInFlight=\(identityInFlightAtStop)"
    }
}

/// Owns optional camera attention sensing across waiting and automatic recording.
@MainActor
final class LookToSpeakMonitor {
    /// Presence of any face in an analyzed camera frame. A missing reading breaks visual coverage.
    var onFacePresence: ((_ present: Bool?, _ capturedAt: TimeInterval, _ maximumAge: TimeInterval) -> Void)?
    var onStateChange: ((LookToSpeakState) -> Void)?
    var onPresentationChange: ((LookToSpeakState) -> Void)?
    var onSpeakingPrediction: (() -> Void)?
    var onCalibrationChange: ((LookToSpeakCalibrationState) -> Void)?
    var onOwnerProfileChange: ((OwnerFaceProfileState) -> Void)?
    private(set) var state: LookToSpeakState = .disabled
    private(set) var presentationState: LookToSpeakState = .disabled
    var authorizationEpoch: Int { gate.authorizationEpoch }
    var isCalibrating: Bool { calibration.isRunning }

    private var configuration: LookToSpeakSettings.Configuration
    private var gate: LookToSpeakGate
    private var camera: LookToSpeakCameraWorker?
    private var timer: Timer?
    private var generation = 0
    private var requested = false
    private(set) var isInStandby = false
    private var calibration = LookToSpeakCalibrationSession()
    private var publishedCalibration: LookToSpeakCalibrationState = .notCalibrated
    private var calibrationDeadlineTask: Task<Void, Never>?
    private var calibrationCameraStarted = false
    private struct CalibrationAttemptDiagnostics: Sendable {
        let generation: Int
        let startedAt: TimeInterval
        var peakPoseProgress = 0.0
        var peakIdentityProgress = 0.0
    }
    private var calibrationAttemptDiagnostics: CalibrationAttemptDiagnostics?
    private var cameraPhase = LookToSpeakCameraPhase.responsive
    private var speechActivity = LookToSpeakSpeechActivity()
    private var cameraDeviceID: String?
    private var cameraSourceEpoch: Int?
    private let profileStore: any OwnerFaceProfileStoring
    private var ownerProfile: OwnerFaceProfile?
    private var enrollmentHandoff = OwnerFaceEnrollmentHandoff()
    private var identityAvailable: Bool?
    private let isEnabled: @Sendable () -> Bool
    private lazy var activeSpeaker = ActiveSpeakerMonitor { [weak self] now in
        self?.gate.mouthEvidence(now: now)
    }
    private struct SpeechAdmission {
        let attentionEpoch: Int
        let sourceGeneration: Int
        let speakerEpoch: Int
        let mouthBurstEpoch: Int
        let notBefore: TimeInterval
        let audioStartedAt: TimeInterval
        let speakingStartedAt: TimeInterval
        let positiveFrameTimes: [TimeInterval]
    }
    private var speechAdmission: SpeechAdmission?
    private var speechNotBefore: TimeInterval = 0
    private var readinessTiming: LookToSpeakStartupTiming?
    var speakerSourceGeneration: Int { activeSpeaker.sourceGeneration }
    var acceptsStandbyAudio: Bool { isInStandby && requested && !isCalibrating }
    /// Positive model-frame timestamps used independently from the longer first-audio lead.
    var speakerEvidenceFrameTimes: [TimeInterval] { speechAdmission?.positiveFrameTimes ?? [] }
    /// Raw speech onset for ambient exclusion, never the earlier first-phoneme audio lead.
    var confirmedSpeechStartedAt: TimeInterval? {
        guard requested, let speechAdmission,
              speechAdmission.sourceGeneration == activeSpeaker.sourceGeneration,
              speechAdmission.attentionEpoch == gate.authorizationEpoch,
              speechAdmission.speakerEpoch == activeSpeaker.authorizationEpoch else { return nil }
        return speechAdmission.speakingStartedAt
    }
    private enum AdmissionCheck: String, CaseIterable {
        case attentionUnavailable, mouthNotMeasured, mouthBeforeBoundary
        case speakerUnconfirmed, mouthModelMismatch, accepted
    }
    private var admissionChecks: [AdmissionCheck: Int] = [:]
    private var lastAdmissionDiagnosticAt: TimeInterval = 0
    private var visualVotes: [LookToSpeakGate.FrameVote: Int] = [:]
    private var lastVisualDiagnosticAt: TimeInterval = 0

    /// Creates a dormant monitor without requesting camera access or starting capture.
    ///
    /// Args:
    ///   isEnabled: Live effective preference probe; tests can disable capture without devices.
    ///   profileStore: Protected local template storage, injectable for hardware-free tests.
    init(isEnabled: @escaping @Sendable () -> Bool = { LookToSpeakSettings.isEnabled() },
         profileStore: any OwnerFaceProfileStoring = OwnerFaceProfileStore(),
         standbyAudio: FocusStandbyAudio? = nil) {
        self.isEnabled = isEnabled
        self.profileStore = profileStore
        let configuration = LookToSpeakSettings.Configuration.load()
        self.configuration = configuration
        gate = LookToSpeakGate(configuration: configuration)
        activeSpeaker.standbyAudio = standbyAudio
        activeSpeaker.onSpeakingPrediction = { [weak self] in self?.onSpeakingPrediction?() }
        activeSpeaker.onAvailabilityChange = { [weak self] available in
            guard let self, self.requested, !self.isCalibrating else { return }
            guard self.isEnabled() else { self.stop(); return }
            self.publish(available ? self.gate.state : .speakerUnavailable)
        }
    }

    deinit {
        timer?.invalidate()
        calibrationDeadlineTask?.cancel()
        if let attempt = calibrationAttemptDiagnostics {
            let prefix = "look calibration: finished success=false attempt=\(attempt.generation)"
                + " outcome=cancelled ownerReleased=true poseReady=\(gate.hasReference)"
                + " poseProgress=\(gate.calibrationProgress) peakPoseProgress=\(attempt.peakPoseProgress)"
                + " identityProgress=\(enrollmentHandoff.progress) peakIdentityProgress=\(attempt.peakIdentityProgress)"
                + " cameraStopRequested=true"
            if let camera {
                camera.stop { counters in
                    let line = prefix + " " + counters.logFields(for: attempt.generation)
                    DispatchQueue.main.async { DebugFileLogger.log(line) }
                }
            } else {
                DebugFileLogger.log(prefix + " captureSummaryAvailable=false")
            }
        } else {
            camera?.stop()
        }
    }

    /// Starts visual admission after explicit opt-in, with cancellable permission work.
    func start(focusAt: TimeInterval? = nil, clickAt: TimeInterval? = nil, inStandby: Bool = false,
               bufferedEvidenceFrom: TimeInterval? = nil) {
        guard isEnabled() else {
            stop()
            gate.stop(clearReference: true)
            cameraDeviceID = nil
            return
        }
        guard !isCalibrating else { return }
        let videoPermission = AVCaptureDevice.authorizationStatus(for: .video)
        if inStandby {
            guard LookToSpeakSettings.isStandbyEnabled(), videoPermission == .authorized else {
                if requested || isInStandby { stop() }
                return
            }
            guard !isInStandby else { return }
        } else if isInStandby, requested,
                  [.cameraUnavailable, .permissionDenied, .identityUnavailable, .speakerUnavailable].contains(state) {
            // A failed standby session gets a fresh device/model request at the next real focus.
            stopCapture(clearReference: false)
        }
        let wasInStandby = isInStandby
        isInStandby = inStandby
        if !requested || wasInStandby != inStandby {
            visualVotes.removeAll(keepingCapacity: true)
            lastVisualDiagnosticAt = ProcessInfo.processInfo.systemUptime
        }
        if requested {
            guard wasInStandby != inStandby else { return }
            let now = ProcessInfo.processInfo.systemUptime
            speechActivity = LookToSpeakSpeechActivity()
            updateCameraPhase(verifiedGaze: gate.hasVerifiedGaze(now: now), now: now, expedite: !inStandby)
            if inStandby {
                finishStartupTiming(now: now)
                activeSpeaker.enterCameraStandby()
                gate.prepareForNextUtterance(now: now)
                speechNotBefore = now
                speechAdmission = nil
            } else {
                readinessTiming = .init(
                    requestedAt: now, focusAt: focusAt, clickAt: clickAt, resumedStandby: true,
                    ownerReadyAtFocus: activeSpeaker.hasFreshOwnerCrop(now: now))
                if gate.hasVerifiedGaze(now: now) { readinessTiming?.record(.gazeVote, at: now) }
                if let bufferedEvidenceFrom {
                    // Keep the current owner’s real observations, including support for speech
                    // spanning a verified click. PCM delivery is bounded separately.
                    gate.expire(now: now)
                    speechNotBefore = max(speechNotBefore, min(bufferedEvidenceFrom, now))
                    speechAdmission = nil
                    activeSpeaker.prepareForNextUtterance(notBefore: speechNotBefore)
                    publish(gate.state)
                } else {
                    prepareForNextUtterance()
                }
            }
            return
        }
        guard loadOwnerProfile() else { return }
        identityAvailable = nil
        requested = true
        speechNotBefore = ProcessInfo.processInfo.systemUptime
        if !inStandby { readinessTiming = .init(requestedAt: speechNotBefore, focusAt: focusAt, clickAt: clickAt) }
        speechAdmission = nil
        activeSpeaker.start()
        if inStandby { activeSpeaker.enterCameraStandby() }
        generation &+= 1
        let currentGeneration = generation
        let newConfiguration = LookToSpeakSettings.Configuration.load()
        if configuration != newConfiguration {
            configuration = newConfiguration
            gate = LookToSpeakGate(configuration: newConfiguration, authorizationEpoch: gate.authorizationEpoch)
            cameraDeviceID = nil
        }
        gate.start(now: ProcessInfo.processInfo.systemUptime)
        switch videoPermission {
        case .authorized:
            startCamera(generation: currentGeneration)
        case .notDetermined:
            publish(.requestingPermission)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.requested, self.generation == currentGeneration else { return }
                    guard self.isEnabled() else { self.stop(); return }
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
        guard isEnabled() else { stop(); return }
        guard requested, !isInStandby, !isCalibrating else { return }
        gate.prepareForNextUtterance(now: ProcessInfo.processInfo.systemUptime)
        speechNotBefore = ProcessInfo.processInfo.systemUptime
        speechAdmission = nil
        activeSpeaker.prepareForNextUtterance()
        publish(gate.state)
    }

    /// Stops the camera and all live evidence while retaining the same-device pose.
    func stop() {
        let wasCalibrating = isCalibrating
        calibration.cancel()
        let optedOut = !isEnabled()
        stopCapture(clearReference: optedOut || wasCalibrating)
        if optedOut { calibration.reset() }
        publishCalibration()
    }

    /// Discards pose and live audiovisual evidence when the physical input policy changes.
    /// The separately enrolled owner identity remains in protected storage for revalidation.
    func inputDeviceDidChange() {
        calibration.cancel()
        stopCapture(clearReference: true)
        calibration.reset()
        publishCalibration()
    }

    /// Revokes live capture before publishing a terminal calibration result.
    ///
    /// Args:
    ///   clearReference: Whether partial or invalid calibration must also be discarded.
    private func stopCapture(clearReference: Bool) {
        speechActivity = LookToSpeakSpeechActivity()
        invalidateFacePresence()
        let diagnosticAttempt = calibrationAttemptDiagnostics
        calibrationAttemptDiagnostics = nil
        let diagnosticPrefix = diagnosticAttempt.map { attempt in
            "look calibration: finished success=\(calibration.state == .calibrated)"
                + " attempt=\(attempt.generation) outcome=\(calibrationOutcomeToken())"
                + " elapsedSeconds=\(max(0, ProcessInfo.processInfo.systemUptime - attempt.startedAt))"
                + " poseReady=\(gate.hasReference)"
                + " poseProgress=\(gate.calibrationProgress) peakPoseProgress=\(attempt.peakPoseProgress)"
                + " identityProgress=\(enrollmentHandoff.progress) peakIdentityProgress=\(attempt.peakIdentityProgress)"
                + " cameraStopRequested=true"
        }
        finishStartupTiming(now: ProcessInfo.processInfo.systemUptime)
        isInStandby = false
        requested = false
        generation &+= 1
        calibrationDeadlineTask?.cancel()
        calibrationDeadlineTask = nil
        timer?.invalidate()
        timer = nil
        if let diagnosticAttempt, let diagnosticPrefix {
            if let camera {
                camera.stop { counters in
                    let line = diagnosticPrefix + " " + counters.logFields(for: diagnosticAttempt.generation)
                    DispatchQueue.main.async { DebugFileLogger.log(line) }
                }
            } else {
                DebugFileLogger.log(diagnosticPrefix + " captureSummaryAvailable=false")
            }
        } else {
            camera?.stop()
        }
        activeSpeaker.stop()
        speechAdmission = nil
        enrollmentHandoff.reset()
        ownerProfile = nil
        cameraSourceEpoch = nil
        gate.stop(clearReference: clearReference)
        if clearReference { cameraDeviceID = nil }
        publish(.disabled)
    }

    private func finishStartupTiming(now: TimeInterval) {
        guard let timing = readinessTiming else { return }
        if let readyAt = timing.recordedAt(.visualReady) {
            DebugFileLogger.log("look-to-speak: focus ended before synchronized input " + timing.logFields(endedAt: readyAt))
        } else {
            DebugFileLogger.log("look-to-speak: stopped before ready state=\(presentationState) "
                + timing.logFields(endedAt: now, ready: false))
        }
        readinessTiming = nil
    }

    /// Classifies a terminal result without serializing errors or user data.
    ///
    /// Returns:
    ///   A fixed diagnostic token; interruption before a terminal state is cancellation.
    private func calibrationOutcomeToken() -> String {
        switch calibration.state {
        case .calibrated: return "calibrated"
        case .failed(let failure):
            switch failure {
            case .permissionRequired: return "permissionRequired"
            case .cameraUnavailable: return "cameraUnavailable"
            case .recordingInProgress: return "recordingInProgress"
            case .analysisUnavailable: return "analysisUnavailable"
            case .identityModelUnavailable: return "identityModelUnavailable"
            case .identityStorageUnavailable: return "identityStorageUnavailable"
            case .timedOut(let guidance): return "timedOut_\(guidance)"
            }
        case .notCalibrated, .calibrating, .cancelled: return "cancelled"
        }
    }

    /// Loads only an explicitly saved owner; a missing template never enrolls a passerby.
    ///
    /// Returns:
    ///   Whether a compatible protected template is available for automatic recording.
    private func loadOwnerProfile() -> Bool {
        do {
            ownerProfile = try profileStore.load()
            onOwnerProfileChange?(ownerProfile == nil ? .notEnrolled : .enrolled)
            guard ownerProfile != nil else { publish(.enrollmentRequired); return false }
            return true
        } catch OwnerFaceProfileStore.Failure.incompatibleModel {
            ownerProfile = nil
            onOwnerProfileChange?(.requiresReenrollment)
            publish(.enrollmentRequired)
            return false
        } catch {
            ownerProfile = nil
            onOwnerProfileChange?(.unavailable)
            publish(.identityUnavailable)
            return false
        }
    }

    /// Refreshes settings metadata without starting capture or changing live identity ownership.
    func refreshOwnerProfileStatus() {
        do {
            onOwnerProfileChange?(try profileStore.load() == nil ? .notEnrolled : .enrolled)
        } catch OwnerFaceProfileStore.Failure.incompatibleModel {
            onOwnerProfileChange?(.requiresReenrollment)
        } catch { onOwnerProfileChange?(.unavailable) }
    }

    /// Removes the protected template and immediately revokes all live owner evidence.
    func forgetOwner() {
        calibration.cancel()
        stopCapture(clearReference: true)
        do {
            try profileStore.delete()
            ownerProfile = nil
            calibration.reset()
            onOwnerProfileChange?(.notEnrolled)
            publish(isEnabled() ? .enrollmentRequired : .disabled)
        } catch {
            ownerProfile = nil
            calibration.fail(.identityStorageUnavailable)
            onOwnerProfileChange?(.unavailable)
            publish(.identityUnavailable)
        }
        publishCalibration()
    }

    /// Feeds the existing microphone stream to the local audiovisual matcher.
    ///
    /// Args:
    ///   data: PCM16 from the already owned focus monitor.
    ///   timing: Original source PTS and capture-time correlation, never actor delivery time.
    func consumeSpeakerAudio(_ data: Data, timing: CapturedAudioFrameTiming?, quietThreshold: Float?,
                             precedingStandbyFrames: ArraySlice<FocusStandbyAudio.Frame> = []) {
        guard requested, !isInStandby, !isCalibrating else { return }
        guard isEnabled() else { stop(); return }
        activeSpeaker.consumeAudio(data, timing: timing, quietThreshold: quietThreshold,
                                   precedingStandbyFrames: precedingStandbyFrames)
        if let capturedAt = timing?.capturedAt, !data.isEmpty {
            let now = ProcessInfo.processInfo.systemUptime
            guard capturedAt <= now, now - capturedAt <= ActiveSpeakerTiming.maximumCaptureAge else { return }
            readinessTiming?.record(.microphoneCapture, at: capturedAt)
            readinessTiming?.record(.microphone, at: now)
            recordSynchronizedInputIfNeeded(now: now)
        }
    }

    /// The waiting microphone already computed this RMS. It may speed up landmark checks only.
    func observeWaitingAudioLevel(_ rms: Float, capturedAt: TimeInterval, now: TimeInterval) {
        guard requested, !isInStandby, !isCalibrating else { return }
        speechActivity.observe(rms: rms, floor: activeSpeaker.inferenceRMS, capturedAt: capturedAt, now: now)
        if cameraPhase == .verifiedQuiet {
            updateCameraPhase(verifiedGaze: true, now: now)
        }
    }

    /// Frozen clock correlation used by the latest audiovisual evidence and its PCM pre-roll.
    var speakerClockSnapshot: AudioCaptureClockSnapshot? { activeSpeaker.evidenceClockSnapshot }
    var speakerContextStart: TimeInterval { activeSpeaker.evidenceNotBefore }
    var speakerInputTiming: ActiveSpeakerInputTiming? { activeSpeaker.evidenceInputTiming }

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
        isEnabled() && requested && activeSpeaker.isSourceCurrent(generation: generation, now: now)
    }

    /// Starts an explicit camera-only calibration independently of text-input focus.
    func recalibrate() {
        guard isEnabled() else { stop(); return }
        guard !isCalibrating else { return }
        stopCapture(clearReference: true)
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            calibration.fail(.permissionRequired)
            publishCalibration()
            return
        }
        let updated = LookToSpeakSettings.Configuration.load()
        if configuration != updated {
            configuration = updated
            gate = LookToSpeakGate(configuration: updated, authorizationEpoch: gate.authorizationEpoch)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let timeout = min(configuration.calibrationTimeout,
                          LookToSpeakSettings.Configuration.maximumManualCalibrationDuration)
        calibration.begin(now: now, timeout: timeout)
        guard isCalibrating else { publishCalibration(); return }
        requested = true
        identityAvailable = nil
        enrollmentHandoff.reset()
        speechNotBefore = now
        speechAdmission = nil
        calibrationCameraStarted = false
        gate.recalibrate(now: now)
        gate.start(now: now, enrollingOwner: true)
        generation &+= 1
        let requestGeneration = generation
        calibrationAttemptDiagnostics = CalibrationAttemptDiagnostics(generation: requestGeneration, startedAt: now)
        DebugFileLogger.log("look calibration: started cameraOnly=true attempt=\(requestGeneration)")
        startCamera(generation: requestGeneration)
        calibrationDeadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) }
            catch { return }
            guard let self, !Task.isCancelled, self.generation == requestGeneration,
                  self.isCalibrating else { return }
            guard self.isEnabled() else { self.stop(); return }
            self.advanceCalibration(now: ProcessInfo.processInfo.systemUptime)
        }
        publishCalibration()
    }

    /// Cancels only an explicit calibration, leaving ordinary attention ownership intact.
    func cancelCalibration() {
        guard isCalibrating else { return }
        calibration.cancel()
        finishCalibration()
    }

    /// Checks fresh continuous attention without requiring ongoing mouth movement.
    ///
    /// Args:
    ///   now: Current monotonic uptime on the same clock as existing audio frames.
    /// Returns:
    ///   Whether the current attention interval still authorizes a pending start.
    func isAttentive(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard requested, !isInStandby, !isCalibrating else { return false }
        refresh(now: now)
        return isEnabled()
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

    /// Aligns current speaker evidence with the continuous, verified attention interval.
    ///
    /// Args:
    ///   now: Current monotonic process uptime.
    ///   notBefore: Capture boundary of the current editable destination.
    /// Returns:
    ///   A recent visual speech onset, or nil for stale, unavailable or old evidence.
    func speechEvidenceStart(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime, notBefore: TimeInterval = 0,
        includesStandbyClick: Bool = false
    ) -> TimeInterval? {
        guard notBefore.isFinite, notBefore >= 0, isAttentive(now: now),
              let attentionStart = gate.attentionIntervalStart(now: now) else {
            speechAdmission = nil
            recordAdmissionCheck(.attentionUnavailable, now: now)
            return nil
        }
        guard let mouth = gate.mouthEvidence(now: now) else {
            speechAdmission = nil
            recordAdmissionCheck(.mouthNotMeasured, now: now)
            return nil
        }
        let ownerBoundary = max(speechNotBefore, activeSpeaker.evidenceNotBefore, attentionStart)
        let boundary = max(ownerBoundary, notBefore)
        // Clip raw lip timestamps before applying registration at model-frame matching.
        guard let matching = mouth.matchingInterval(
            now: now, notBefore: boundary, tolerance: 0
        ) else {
            speechAdmission = nil
            recordAdmissionCheck(.mouthBeforeBoundary, now: now)
            return nil
        }
        guard let frames = activeSpeaker.speechEvidenceFrameTimes(
            now: now, notBefore: boundary, matchingMouth: matching,
            supportNotBefore: includesStandbyClick ? ownerBoundary : nil
        ), let first = frames.first else {
            speechAdmission = nil
            let modelReady = activeSpeaker.speechEvidenceStart(now: now, notBefore: boundary) != nil
            recordAdmissionCheck(modelReady ? .mouthModelMismatch : .speakerUnconfirmed, now: now)
            return nil
        }
        let audioStartedAt: TimeInterval
        let speakingStartedAt: TimeInterval
        if let speechAdmission, speechAdmission.attentionEpoch == gate.authorizationEpoch,
           speechAdmission.sourceGeneration == activeSpeaker.sourceGeneration,
           speechAdmission.speakerEpoch == activeSpeaker.authorizationEpoch,
           speechAdmission.mouthBurstEpoch == mouth.burstEpoch,
           speechAdmission.notBefore == boundary {
            audioStartedAt = speechAdmission.audioStartedAt
            speakingStartedAt = speechAdmission.speakingStartedAt
        } else {
            // Audio lead preserves the first phoneme; it never expands visual/model matching.
            audioStartedAt = max(boundary, min(mouth.startedAt, first) - ActiveSpeakerTiming.audioLeadIn)
            speakingStartedAt = Self.confirmedSpeechOnset(
                mouthStartedAt: mouth.startedAt, firstPositiveAt: first, notBefore: boundary
            )
        }
        // Freeze both onset boundaries while refreshing this burst's positive PCM intervals.
        speechAdmission = SpeechAdmission(
            attentionEpoch: gate.authorizationEpoch, sourceGeneration: activeSpeaker.sourceGeneration,
            speakerEpoch: activeSpeaker.authorizationEpoch, mouthBurstEpoch: mouth.burstEpoch,
            notBefore: boundary, audioStartedAt: audioStartedAt,
            speakingStartedAt: speakingStartedAt, positiveFrameTimes: frames
        )
        recordAdmissionCheck(.accepted, now: now)
        return audioStartedAt
    }

    /// Separates confirmed speaking time from the earlier recording pre-roll boundary.
    ///
    /// Args:
    ///   mouthStartedAt: Already validated onset of the matched lip burst.
    ///   firstPositiveAt: Already validated first positive model-frame time.
    ///   notBefore: Hard boundary of the current attention, source and focus generation.
    /// Returns:
    ///   The raw confirmed onset, without adding any audio lead-in.
    nonisolated static func confirmedSpeechOnset(
        mouthStartedAt: TimeInterval, firstPositiveAt: TimeInterval, notBefore: TimeInterval
    ) -> TimeInterval {
        max(notBefore, min(mouthStartedAt, firstPositiveAt))
    }

    /// Records only aggregate rejection categories, never face values, images or audio.
    ///
    /// Args:
    ///   check: Fixed result of this authorization query, rather than a recording claim.
    ///   now: Monotonic time used to bound diagnostic writes.
    private func recordAdmissionCheck(_ check: AdmissionCheck, now: TimeInterval) {
        admissionChecks[check, default: 0] += 1
        guard now.isFinite, now - lastAdmissionDiagnosticAt >= ActiveSpeakerTiming.diagnosticInterval else { return }
        lastAdmissionDiagnosticAt = now
        let summary = AdmissionCheck.allCases.compactMap { item -> String? in
            guard let count = admissionChecks[item], count > 0 else { return nil }
            return "\(item.rawValue):\(count)"
        }.joined(separator: ",")
        DebugFileLogger.log("look-to-speak: admission checks=[\(summary)]")
        admissionChecks.removeAll(keepingCapacity: true)
    }

    /// Reports capture cadence in standby and vote counts during focused use.
    private func recordVisualVote(now: TimeInterval) {
        guard !isCalibrating else { return }
        visualVotes[gate.lastFrameVote, default: 0] += 1
        let elapsed = now - lastVisualDiagnosticAt
        guard elapsed >= ActiveSpeakerTiming.diagnosticInterval else { return }
        let count = visualVotes.values.reduce(0, +)
        let rate = String(format: "%.2f", Double(count) / elapsed)
        if isInStandby {
            DebugFileLogger.log("look-to-speak: standby face checks=\(count) measuredHz=\(rate)")
        } else {
            let summary = LookToSpeakGate.FrameVote.allCases.compactMap { vote in
                visualVotes[vote].map { "\(vote.rawValue):\($0)" }
            }.joined(separator: ",")
            DebugFileLogger.log("look-to-speak: visual votes=[\(summary)] state=\(gate.state) measuredHz=\(rate) analysis=\(cameraPhase.rawValue)")
        }
        lastVisualDiagnosticAt = now
        visualVotes.removeAll(keepingCapacity: true)
    }

    /// Enqueues camera configuration and Vision on their shared serial worker.
    private func startCamera(generation currentGeneration: Int) {
        guard requested, generation == currentGeneration else { return }
        guard isEnabled() else { stop(); return }
        if camera == nil {
            camera = LookToSpeakCameraWorker(isEnabled: isEnabled) { [weak self] event, eventGeneration in
                DispatchQueue.main.async { [weak self] in
                    self?.receive(event, generation: eventGeneration)
                }
            }
        }
        publish(gate.hasReference ? .waitingForAttention : .calibrating)
        camera?.start(generation: currentGeneration, configuration: configuration,
                      profile: ownerProfile, enrolling: isCalibrating, phase: cameraPhase)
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
        guard isEnabled() else {
            stop()
            return
        }
        switch event {
        case .startup(let stage, let time):
            readinessTiming?.record(stage, at: time)
        case .started(let deviceID, let inputTiming, let captureFrameInterval, let startedAt):
            readinessTiming?.record(.streamStarted, at: startedAt)
            invalidateFacePresence()
            activeSpeaker.configureInput(deviceID: deviceID, inputTiming: inputTiming, captureFrameInterval: captureFrameInterval)
            if let cameraDeviceID, cameraDeviceID != deviceID {
                gate.recalibrate(now: ProcessInfo.processInfo.systemUptime)
                if !isCalibrating {
                    calibration.reset()
                    publishCalibration()
                }
            }
            cameraDeviceID = deviceID
            if isCalibrating {
                calibrationCameraStarted = true
                advanceCalibration(now: ProcessInfo.processInfo.systemUptime)
                guard requested else { return }
            }
            publish(gate.hasReference ? .waitingForAttention : .calibrating)
        case .observation(let observation, let frame):
            if let startedAt = calibration.startedAt, observation.timestamp < startedAt { return }
            let hadReference = gate.hasReference
            let now = ProcessInfo.processInfo.systemUptime
            if !isCalibrating {
                onFacePresence?(observation.faceCount > 0, observation.timestamp, configuration.visualMaximumAge)
            }
            if isCalibrating {
                enrollmentHandoff.observeSource(epoch: observation.sourceEpoch, hasSingleUsableFace:
                    observation.isUsableForOwnerEnrollment(configuration: configuration))
            }
            if let cameraSourceEpoch, cameraSourceEpoch != observation.sourceEpoch {
                activeSpeaker.invalidateSource(reason: .videoTrack)
                speechAdmission = nil
            }
            cameraSourceEpoch = observation.sourceEpoch
            gate.consume(observation, now: now, hasOwnerCrop: frame != nil)
            if !isCalibrating, let frame {
                activeSpeaker.consumeVideo(frame)
                recordSynchronizedInputIfNeeded(now: now)
                if observation.ownerMatched { readinessTiming?.record(.ownerFrame, at: observation.timestamp) }
            }
            recordVisualVote(now: now)
            if gate.hasVerifiedGaze(now: now) { readinessTiming?.record(.gazeVote, at: now) }
            if !isCalibrating, frame == nil { invalidateSpeakerFrame() }
            if isCalibrating {
                if !hadReference, gate.hasReference {
                    camera?.beginIdentityEnrollment(after: observation.timestamp, sourceEpoch: observation.sourceEpoch,
                                                    generation: eventGeneration)
                }
                advanceCalibration(now: now)
                guard requested else { return }
            } else if !hadReference, gate.hasReference {
                calibration.recordAutomaticCalibration()
                publishCalibration()
            }
            publish(gate.state)
        case .speakerFrame(let frame):
            if !isCalibrating {
                activeSpeaker.consumeVideo(frame)
                recordSynchronizedInputIfNeeded(now: ProcessInfo.processInfo.systemUptime)
            }
        case .identityAvailability(let available):
            identityAvailable = available
            if !available, isCalibrating {
                calibration.fail(.identityModelUnavailable)
                finishCalibration()
            } else if !available {
                activeSpeaker.invalidateSource(reason: .visualAnalysis)
                gate.invalidate(.identityUnavailable)
                publish(.identityUnavailable)
            }
        case .enrollmentProgress(let progress, let sourceEpoch):
            guard isCalibrating else { return }
            enrollmentHandoff.updateProgress(progress, epoch: sourceEpoch)
            advanceCalibration(now: ProcessInfo.processInfo.systemUptime)
        case .enrollmentCandidate(let profile, let sourceEpoch):
            guard isCalibrating, cameraSourceEpoch == sourceEpoch else { return }
            enrollmentHandoff.accept(profile, epoch: sourceEpoch)
            advanceCalibration(now: ProcessInfo.processInfo.systemUptime)
        case .speakerUnavailable:
            if !isCalibrating { invalidateSpeakerFrame() }
        case .ownerLost:
            guard !isCalibrating else { return }
            activeSpeaker.invalidateSource(reason: .videoTrack)
            gate.invalidate(.waitingForOwner)
            speechAdmission = nil
            publish(.waitingForOwner)
        case .facePresenceInterrupted:
            invalidateFacePresence()
        case .unavailable(let unavailableState):
            invalidateFacePresence()
            cameraSourceEpoch = nil
            enrollmentHandoff.reset()
            if isCalibrating,
               unavailableState == .cameraUnavailable || unavailableState == .permissionDenied {
                calibration.fail(unavailableState == .permissionDenied ? .permissionRequired : .cameraUnavailable)
                finishCalibration()
                return
            }
            activeSpeaker.invalidateSource(reason: unavailableState == .analysisUnavailable
                ? .visualAnalysis : .cameraUnavailable)
            gate.invalidate(unavailableState)
            publish(unavailableState)
        }
    }

    /// Revokes stale frames promptly, including when no further callbacks arrive.
    private func refresh(now: TimeInterval) {
        guard requested else { return }
        guard isEnabled() else {
            stop()
            return
        }
        if isCalibrating {
            if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
                calibration.fail(.permissionRequired)
                finishCalibration()
            } else {
                gate.expire(now: now)
                advanceCalibration(now: now)
            }
            return
        }
        guard state != .requestingPermission, state != .permissionDenied,
              state != .cameraUnavailable else { return }
        if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            invalidateFacePresence()
            gate.invalidate(.permissionDenied)
            camera?.stop()
            publish(.permissionDenied)
            return
        }
        gate.expire(now: now)
        publish(gate.state)
    }

    /// Captures the audio setup cost even when visual attention was confirmed before focus.
    private func recordSynchronizedInputIfNeeded(now: TimeInterval) {
        guard var timing = readinessTiming, timing.recordedAt(.synchronizedInput) == nil,
              activeSpeaker.hasUsableVideoInput(now: now) else { return }
        timing.record(.synchronizedInput, at: now)
        if let readyAt = timing.recordedAt(.visualReady) {
            DebugFileLogger.log("look-to-speak: speech inputs ready " + timing.logFields(endedAt: readyAt))
            readinessTiming = nil
        } else { readinessTiming = timing }
    }

    private func invalidateSpeakerFrame() {
        activeSpeaker.invalidateSource(reason: .faceFrameUnavailable)
        gate.clearSpeechEvidence()
        speechAdmission = nil
    }

    private func invalidateFacePresence() {
        onFacePresence?(nil, ProcessInfo.processInfo.systemUptime, configuration.visualMaximumAge)
    }

    private func updateCameraPhase(verifiedGaze: Bool, now: TimeInterval, expedite: Bool = false) {
        let phase = speechActivity.phase(verifiedGaze: verifiedGaze, now: now)
        guard phase != cameraPhase || expedite else { return }
        cameraPhase = phase
        camera?.setPhase(phase, generation: generation, expedite: expedite)
    }

    /// Publishes semantic state so every visible surface can localize it on demand.
    private func publish(_ newState: LookToSpeakState) {
        let controlState: LookToSpeakState
        if requested, !isCalibrating, identityAvailable == false {
            controlState = .identityUnavailable
        } else if !isCalibrating, newState == .attentive, activeSpeaker.availability == false {
            controlState = .speakerUnavailable
        } else { controlState = newState }
        let now = ProcessInfo.processInfo.systemUptime
        let verifiedGaze = gate.hasVerifiedGaze(now: now)
        updateCameraPhase(verifiedGaze: verifiedGaze, now: now)
        let visibleState = LookToSpeakReadinessPresentation.resolve(
            state: controlState, monitoring: requested, calibrating: isCalibrating,
            identityAvailable: identityAvailable, speakerAvailable: activeSpeaker.availability,
            hasVerifiedGaze: verifiedGaze
        )
        if visibleState == .attentive, var timing = readinessTiming, timing.recordedAt(.visualReady) == nil {
            timing.record(.visualReady, at: now)
            DebugFileLogger.log("look-to-speak: first ready " + timing.logFields(endedAt: now))
            readinessTiming = timing.recordedAt(.synchronizedInput) == nil ? timing : nil
        }
        let controlChanged = state != controlState
        let presentationChanged = presentationState != visibleState
        state = controlState
        presentationState = visibleState
        if controlChanged { onStateChange?(controlState) }
        // A control callback may synchronously expire or stop the source. Do not
        // publish its older display state after that nested state transition.
        if presentationChanged, presentationState == visibleState { onPresentationChange?(visibleState) }
    }

    #if DEBUG
    /// Exercises publication with no camera, microphone, model load, or recording start.
    func publishUnbufferedStateForTesting(_ newState: LookToSpeakState) {
        requested = true
        publish(newState)
    }
    #endif

    /// Advances real sample progress and the independent bounded request deadline.
    ///
    /// Args:
    ///   now: Current monotonic time, also used when the camera produces no frames.
    private func advanceCalibration(now: TimeInterval) {
        guard isCalibrating else { return }
        let guidance: LookToSpeakCalibrationGuidance
        if !calibrationCameraStarted { guidance = .startingCamera }
        else if gate.state == .waitingForFace { guidance = .oneFace }
        else if gate.state == .analysisUnavailable { guidance = .betterLighting }
        else if gate.hasReference, enrollmentHandoff.profile(for: cameraSourceEpoch) == nil {
            guidance = .rememberingFace
        } else { guidance = .holdStill }
        if let attempt = calibrationAttemptDiagnostics {
            calibrationAttemptDiagnostics?.peakPoseProgress = max(attempt.peakPoseProgress, gate.calibrationProgress)
            calibrationAttemptDiagnostics?.peakIdentityProgress = max(attempt.peakIdentityProgress, enrollmentHandoff.progress)
        }
        calibration.update(progress: min(gate.calibrationProgress, enrollmentHandoff.progress), guidance: guidance,
                           hasReference: false, now: now)
        if isCalibrating, gate.hasReference, let pendingOwnerProfile = enrollmentHandoff.profile(for: cameraSourceEpoch) {
            do {
                try profileStore.save(pendingOwnerProfile)
                ownerProfile = pendingOwnerProfile
                onOwnerProfileChange?(.enrolled)
                calibration.update(progress: 1, guidance: guidance, hasReference: true, now: now)
            } catch {
                calibration.fail(.identityStorageUnavailable)
            }
        }
        if isCalibrating { publishCalibration() }
        else { finishCalibration() }
    }

    /// Releases all live authorization before delivering success, failure or cancellation.
    private func finishCalibration() {
        let result = calibration.state
        stopCapture(clearReference: result != .calibrated)
        publishCalibration()
    }

    /// Publishes semantic results once, retaining them across ordinary standby transitions.
    private func publishCalibration() {
        guard publishedCalibration != calibration.state else { return }
        publishedCalibration = calibration.state
        onCalibrationChange?(calibration.state)
    }
}

/// Queue messages carry bounded in-memory crops and scalar evidence, never file references.
private enum LookToSpeakCameraEvent: Sendable {
    case startup(LookToSpeakStartupTiming.Stage, TimeInterval)
    case started(deviceID: String, inputTiming: ActiveSpeakerInputTiming, captureFrameInterval: TimeInterval? = nil, at: TimeInterval)
    case observation(LookToSpeakObservation, ActiveSpeakerVideoFrame?)
    case facePresenceInterrupted
    case speakerFrame(ActiveSpeakerVideoFrame)
    case speakerUnavailable
    case ownerLost
    case identityAvailability(Bool)
    case enrollmentProgress(Double, sourceEpoch: Int)
    case enrollmentCandidate(OwnerFaceProfile, sourceEpoch: Int)
    case unavailable(LookToSpeakState)
}

/// Serial camera/Vision owner; it never creates an audio input or stores images.
private final class LookToSpeakCameraWorker: NSObject, @unchecked Sendable,
    AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "com.mytype.look-to-speak.camera", qos: .userInitiated)
    private let requestLock = NSLock()
    private var requestedGeneration: Int?
    private var requestedCompanionMode = false
    private var requestedWirelessMode = false
    private let receive: @Sendable (LookToSpeakCameraEvent, Int) -> Void
    private let isEnabled: @Sendable () -> Bool
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var wirelessSubscription: UUID?
    private struct WirelessPacket: Sendable {
        let data: Data
        let timing: CapturedAudioFrameTiming?
        let receivedAt: TimeInterval
        let generation: Int
    }
    private var wirelessPending: WirelessPacket?
    private var wirelessDrainScheduled = false
    private var wirelessClockID: AudioCaptureClockID?
    private var sessionObservers: [NSObjectProtocol] = []
    private var activeGeneration: Int?
    private var configuration = LookToSpeakSettings.Configuration()
    private var analysisCadence = LookToSpeakAnalysisCadence()
    private var phase = LookToSpeakCameraPhase.responsive
    private var reportedFirstImage = false
    private var initialFrameCount = 0
    private var firstFrameTime: TimeInterval = 0
    private var trackedFace: CGRect?
    private var speakerSourceEpoch = 0
    private var reportedAnalysisFailure = false
    private var captureClockMapper = CaptureClockTimestampMapper()
    private let identityQueue = DispatchQueue(label: "com.mytype.look-to-speak.identity", qos: .userInitiated)
    private let identityEncoder = OwnerFaceEncoder()
    private var ownerProfile: OwnerFaceProfile?
    private var enrollingOwner = false
    private var enrollmentPoseReadyAt: (timestamp: TimeInterval, sourceEpoch: Int)?
    private var ownerEnrollment = OwnerFaceEnrollment()
    private var ownerTracker = OwnerFaceTracker()
    private var latestFaces: [VNFaceObservation] = []
    private var latestFacesAt: TimeInterval = 0
    private var identityRequestPending = false
    private var identityRequestGeneration: Int?
    private var lastIdentityRequestAt: TimeInterval = 0
    private var reportedIdentityAvailability: Bool?
    private var enrollmentFinished = false
    private var calibrationDiagnostics = LookToSpeakCalibrationDiagnostics(generation: nil)

    /// Creates a worker without opening capture resources.
    ///
    /// Args:
    ///   isEnabled: Live parent-and-child preference probe before queued camera work.
    ///   receive: Callback receiving scalar evidence and its session generation.
    init(isEnabled: @escaping @Sendable () -> Bool,
         receive: @escaping @Sendable (LookToSpeakCameraEvent, Int) -> Void) {
        self.isEnabled = isEnabled
        self.receive = receive
    }

    deinit {
        if let wirelessSubscription { PetWirelessLink.shared.unsubscribe(wirelessSubscription) }
    }

    /// Requests startup, cancellable before any queued configuration begins.
    ///
    /// Args:
    ///   generation: Current waiting-period generation owned by the main actor.
    ///   configuration: Capture rate and visual policy thresholds.
    ///   profile: Explicitly saved identity used only outside an enrollment attempt.
    ///   enrolling: Whether this user-requested camera lease may collect a new template.
    func start(generation: Int, configuration: LookToSpeakSettings.Configuration,
               profile: OwnerFaceProfile?, enrolling: Bool, phase: LookToSpeakCameraPhase) {
        requestLock.withLock {
            requestedGeneration = generation
            requestedCompanionMode = HardwareCompanionInputConfiguration.isEnabled()
            requestedWirelessMode = PetWirelessLink.isSelected
        }
        queue.async { [self] in
            tearDown()
            guard isCurrent(generation), configuration.isValid else { return }
            self.configuration = configuration
            self.phase = phase
            self.ownerProfile = profile
            self.enrollingOwner = enrolling
            self.ownerEnrollment = OwnerFaceEnrollment()
            self.ownerTracker = OwnerFaceTracker()
            self.enrollmentFinished = false
            self.lastIdentityRequestAt = 0
            self.reportedIdentityAvailability = nil
            self.calibrationDiagnostics = LookToSpeakCalibrationDiagnostics(generation: enrolling ? generation : nil)
            // Load once on the identity queue while the camera starts. The first recognition
            // request uses the cached model and reports any load failure through its normal path.
            identityQueue.async { [self] in
                guard isCurrent(generation) else { return }
                try? identityEncoder.prepare()
            }
            configure(generation: generation)
        }
    }

    func setPhase(_ newPhase: LookToSpeakCameraPhase, generation: Int, expedite: Bool) {
        queue.async { [self] in
            guard isCurrent(generation), activeGeneration == generation else { return }
            phase = newPhase
            if expedite || newPhase == .responsive { analysisCadence.analyzeNextFrame() }
        }
    }

    /// Apply both negotiated limits even when this format currently advertises the same default.
    private func applyFrameDuration(_ duration: CMTime, to device: AVCaptureDevice) {
        if duration > device.activeVideoMaxFrameDuration {
            device.activeVideoMaxFrameDuration = duration
            device.activeVideoMinFrameDuration = duration
        } else {
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
    }

    private func logCaptureRate(_ device: AVCaptureDevice, requested: CMTime?) -> TimeInterval? {
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let interval = device.activeVideoMinFrameDuration
        let fixed = interval.isNumeric && interval > .zero && interval == device.activeVideoMaxFrameDuration
            ? interval.seconds : nil
        let fps = fixed.map { String(format: "%.2f", 1 / $0) } ?? "variable"
        let requestedFPS = requested.map { String(format: "%.2f", 1 / $0.seconds) } ?? "negotiated"
        DebugFileLogger.log("look-to-speak: camera configured width=\(size.width) height=\(size.height) fps=\(fps) requestedFPS=\(requestedFPS)")
        return fixed
    }

    /// Only frames captured after a stable frontal pose may seed this attempt's identity.
    func beginIdentityEnrollment(after timestamp: TimeInterval, sourceEpoch: Int, generation: Int) {
        queue.async { [self] in
            guard isCurrent(generation), activeGeneration == generation, enrollingOwner,
                  speakerSourceEpoch == sourceEpoch else { return }
            enrollmentPoseReadyAt = (timestamp, sourceEpoch)
        }
    }

    /// Cancels startup immediately and returns a final counter snapshot without waiting for inference.
    ///
    /// Args:
    ///   completion: Optional one-shot diagnostic consumer; called after capture teardown on its queue.
    func stop(completion: (@Sendable (LookToSpeakCalibrationDiagnostics) -> Void)? = nil) {
        requestLock.withLock { requestedGeneration = nil }
        queue.async { [self] in
            var snapshot = calibrationDiagnostics
            snapshot.identityInFlightAtStop = snapshot.generation != nil
                && identityRequestGeneration == snapshot.generation
            tearDown()
            completion?(snapshot)
        }
    }

    /// Configures a video-only graph and keeps blocking capture startup off the UI.
    private func configure(generation: Int) {
        guard isCurrent(generation) else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            receive(.unavailable(.permissionDenied), generation)
            return
        }
        if PetWirelessLink.isSelected {
            configureWireless(generation: generation)
            return
        }
        guard let device = HardwareCompanionInputConfiguration.camera(), device.isConnected else {
            receive(.unavailable(.cameraUnavailable), generation)
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let inputTiming: ActiveSpeakerInputTiming =
                HardwareCompanionInputConfiguration.matchesProductName(device.localizedName) ? .companion20 : .standard25
            let selection = LookToSpeakCameraFormat.preferred(for: device, inputTiming: inputTiming)
            let session = AVCaptureSession()
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            session.beginConfiguration()
            if (selection == nil || (selection?.mode.width == 640 && selection?.mode.height == 480)),
               session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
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
            // Complete negotiation before releasing the configuration lock. Another
            // app may later share this camera, so do not hold it throughout standby.
            var locked = false
            defer { if locked { device.unlockForConfiguration() } }
            if let selection {
                do {
                    try device.lockForConfiguration()
                    locked = true
                    device.activeFormat = selection.format
                    applyFrameDuration(selection.mode.frameDuration, to: device)
                } catch {
                    DebugFileLogger.log("look-to-speak: camera format lock unavailable; using negotiated format")
                }
            }
            session.commitConfiguration()
            guard isCurrent(generation) else {
                output.setSampleBufferDelegate(nil, queue: nil)
                return
            }
            self.session = session
            self.output = output
            activeGeneration = generation
            captureClockMapper.reset()
            installObservers(session: session, device: device, generation: generation)
            receive(.startup(.streamRequest, ProcessInfo.processInfo.systemUptime), generation)
            session.startRunning()
            guard isCurrent(generation), session.isRunning else {
                if isCurrent(generation) { receive(.unavailable(.cameraUnavailable), generation) }
                tearDown()
                return
            }
            let fixedInterval = logCaptureRate(device, requested: locked ? selection?.mode.frameDuration : nil)
            receive(.started(deviceID: device.uniqueID, inputTiming: inputTiming,
                             captureFrameInterval: inputTiming == .standard25 ? fixedInterval : nil,
                             at: ProcessInfo.processInfo.systemUptime), generation)
        } catch {
            tearDown()
            DebugFileLogger.log("look-to-speak camera configuration failed: \(error.localizedDescription)")
            receive(.unavailable(.cameraUnavailable), generation)
        }
    }

    /// Acquires a camera-only network lease under the existing permission and gaze lifecycle.
    /// Args: generation: The current visual owner; no microphone subscription is created here.
    private func configureWireless(generation: Int) {
        guard let identity = HardwareCompanionInputConfiguration.cameraIdentity() else {
            receive(.unavailable(.cameraUnavailable), generation)
            return
        }
        activeGeneration = generation
        receive(.startup(.streamRequest, ProcessInfo.processInfo.systemUptime), generation)
        wirelessSubscription = PetWirelessLink.shared.subscribeCamera({ [weak self] data, timing in
            self?.enqueueWirelessImage(data, timing: timing, generation: generation)
        }, disconnected: { [weak self] in
            guard let self else { return }
            self.requestLock.withLock {
                if self.requestedGeneration == generation {
                    self.requestedGeneration = nil
                    self.wirelessPending = nil
                }
            }
            self.queue.async { [weak self] in
                guard let self, self.activeGeneration == generation else { return }
                self.tearDown()
                self.receive(.unavailable(.cameraUnavailable), generation)
            }
        })
        guard wirelessSubscription != nil, isCurrent(generation) else {
            tearDown()
            receive(.unavailable(.cameraUnavailable), generation)
            return
        }
        receive(.started(deviceID: identity, inputTiming: .companion20, at: ProcessInfo.processInfo.systemUptime), generation)
    }

    /// Coalesces network pictures before expensive decoding; only one waiting JPEG is retained.
    /// Args: data: Complete JPEG; timing: Optional actual capture clock; generation: Current lease.
    private func enqueueWirelessImage(_ data: Data, timing: CapturedAudioFrameTiming?, generation: Int) {
        guard data.count <= PetWirelessCameraDecoder.maximumJPEGBytes, isCurrent(generation) else { return }
        let schedule = requestLock.withLock { () -> Bool in
            guard requestedGeneration == generation else { return false }
            wirelessPending = WirelessPacket(data: data, timing: timing,
                receivedAt: ProcessInfo.processInfo.systemUptime, generation: generation)
            guard !wirelessDrainScheduled else { return false }
            wirelessDrainScheduled = true
            return true
        }
        if schedule { queue.async { [weak self] in self?.consumeWirelessImage() } }
    }

    /// Decodes the latest picture and rejects expired, old-lease or unreliable synchronized evidence.
    private func consumeWirelessImage() {
        let packet = requestLock.withLock { () -> WirelessPacket? in
            defer { wirelessPending = nil; wirelessDrainScheduled = false }
            return wirelessPending
        }
        guard let packet, isCurrent(packet.generation), activeGeneration == packet.generation,
              wirelessSubscription != nil else { return }
        reportFirstImage(at: packet.receivedAt, generation: packet.generation)
        let now = ProcessInfo.processInfo.systemUptime
        guard let timestamp = PetWirelessVideoTimestamp.resolve(timing: packet.timing,
            receivedAt: packet.receivedAt, now: now, maximumAge: configuration.visualMaximumAge),
              let image = PetWirelessCameraDecoder.decodeJPEG(packet.data) else {
            invalidateVisualSource(now: now)
            receive(.unavailable(.analysisUnavailable), packet.generation)
            return
        }
        let clockID = packet.timing?.clock.id
        if wirelessClockID != clockID {
            invalidateVisualSource(now: now)
            receive(.facePresenceInterrupted, packet.generation)
            analysisCadence = LookToSpeakAnalysisCadence()
            wirelessClockID = clockID
        }
        consumeImage(image, timestamp: timestamp, generation: packet.generation,
                     allowsSpeakerFrames: packet.timing != nil)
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
        reportFirstImage(at: now, generation: generation)
        guard let timestamp = captureTimestamp(sampleBuffer, now: now),
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            invalidateVisualSource(now: now)
            receive(.unavailable(.analysisUnavailable), generation)
            return
        }
        if initialFrameCount < 16 {
            if initialFrameCount == 0 { firstFrameTime = timestamp }
            initialFrameCount += 1
            if initialFrameCount == 16, timestamp > firstFrameTime {
                let fps = String(format: "%.2f", Double(initialFrameCount - 1) / (timestamp - firstFrameTime))
                DebugFileLogger.log("look-to-speak: first 16 camera frames width=\(CVPixelBufferGetWidth(image))"
                    + " height=\(CVPixelBufferGetHeight(image)) deliveredFPS=\(fps)")
            }
        }
        consumeImage(image, timestamp: timestamp, generation: generation, allowsSpeakerFrames: true)
    }

    private func reportFirstImage(at time: TimeInterval, generation: Int) {
        guard !reportedFirstImage, !enrollingOwner else { return }
        reportedFirstImage = true
        receive(.startup(.firstImage, time), generation)
    }

    /// Shares the actual decoded image between gaze, owner identity and valid speaker crops.
    /// Args: image: Unmirrored BGRA pixels; timestamp: Analysis time; generation: Current lease;
    ///   allowsSpeakerFrames: False when the network has no trustworthy capture-clock mapping.
    private func consumeImage(_ image: CVPixelBuffer, timestamp: TimeInterval, generation: Int,
                              allowsSpeakerFrames: Bool) {
        autoreleasepool {
            do {
                var observation: LookToSpeakObservation?
                if analysisCadence.shouldAnalyze(at: timestamp, framesPerSecond: phase.analysisRate(for: configuration)) {
                    observation = try analyze(image, timestamp: timestamp)
                    guard isCurrent(generation) else { return }
                    reportedAnalysisFailure = false
                }
                var frame: ActiveSpeakerVideoFrame?
                if !enrollingOwner, allowsSpeakerFrames, let face = trackedFace, ownerTracker.isCurrent(at: timestamp),
                   let pixels = speakerCrop(image, face: face) {
                    frame = .init(timestamp: timestamp, grayscale: pixels, sourceEpoch: speakerSourceEpoch)
                }
                if let observation {
                    receive(.observation(observation, frame), generation)
                } else if let frame {
                    receive(.speakerFrame(frame), generation)
                } else if !enrollingOwner {
                    receive(.speakerUnavailable, generation)
                }
            } catch {
                invalidateVisualSource(now: ProcessInfo.processInfo.systemUptime)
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
        let hostNow = CMTimeGetSeconds(CMClockGetTime(hostClock))
        let uptimeAfterHostRead = ProcessInfo.processInfo.systemUptime
        guard let timestamp = captureClockMapper.map(
            hostPresentation: CMTimeGetSeconds(hostPresentation), uptime: now,
            hostNow: hostNow, uptimeAfterHostRead: uptimeAfterHostRead
        ), now - timestamp <= configuration.visualMaximumAge else { return nil }
        return timestamp
    }

    /// Uses the current face detector before landmark analysis so pitch is available.
    ///
    /// Args:
    ///   image: Upright camera frame that remains in memory only for this call.
    ///   timestamp: Monotonic timestamp captured before analysis begins.
    /// Returns:
    ///   Scalar visual evidence for the enrolled owner, or an explicit unmatched observation.
    /// Throws:
    ///   A Vision error when the frame cannot be analyzed.
    private func analyze(_ image: CVPixelBuffer, timestamp: TimeInterval) throws -> LookToSpeakObservation {
        if enrollingOwner { calibrationDiagnostics.analyzedFrames += 1 }
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
        let rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        // Landmarks' implicit older detector can omit pitch; always detect explicitly first.
        try handler.perform([rectangles])
        let faces = rectangles.results ?? []
        latestFaces = faces
        latestFacesAt = timestamp
        let selectedIndex: Int?
        if enrollingOwner {
            selectedIndex = faces.count == 1 ? 0 : nil
            if selectedIndex == nil {
                ownerEnrollment.interrupt()
                enrollmentFinished = false
                if let generation = activeGeneration {
                    receive(.enrollmentProgress(0, sourceEpoch: speakerSourceEpoch), generation)
                }
            }
        } else {
            selectedIndex = ownerTracker.observe(faces.map(\.boundingBox), timestamp: timestamp)
            if faces.isEmpty || faces.count > OwnerFaceSettings.maximumFaces {
                ownerTracker.invalidate(now: timestamp)
            }
        }
        let identitySourceEpoch = speakerSourceEpoch
        let canScheduleIdentity = !enrollmentFinished
        var landmarks: VNFaceLandmarks2D?
        defer {
            if canScheduleIdentity {
                scheduleIdentity(image, faces: faces, timestamp: timestamp, sourceEpoch: identitySourceEpoch,
                                 selectedFaceIndex: selectedIndex, selectedFaceLandmarks: landmarks)
            }
        }
        guard let selectedIndex, faces.indices.contains(selectedIndex) else {
            clearSpeakerTrack()
            return LookToSpeakObservation(timestamp: timestamp, faceCount: faces.count,
                                           sourceEpoch: speakerSourceEpoch)
        }
        let face = faces[selectedIndex]
        let enrollmentObservation = LookToSpeakObservation(
            timestamp: timestamp, faceCount: faces.count, confidence: Double(face.confidence),
            faceHeight: Double(face.boundingBox.height), yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue)
        if enrollingOwner {
            if enrollmentObservation.isUsableForOwnerEnrollment(configuration: configuration) {
                calibrationDiagnostics.singleUsableFaceFrames += 1
            } else {
                ownerEnrollment.interrupt()
                enrollmentFinished = false
            }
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
                    if enrollingOwner {
                        ownerEnrollment.interrupt()
                        enrollmentFinished = false
                    }
                }
            }
            trackedFace = face.boundingBox
        } else {
            clearSpeakerTrack()
            if enrollingOwner {
                ownerEnrollment.interrupt()
                enrollmentFinished = false
            }
        }
        landmarks = try Self.detectLandmarks(for: face, using: handler)
        let faceSize = CGSize(width: face.boundingBox.width * CGFloat(CVPixelBufferGetWidth(image)),
                              height: face.boundingBox.height * CGFloat(CVPixelBufferGetHeight(image)))
        let left = LookToSpeakLandmarkGeometry.pupilPosition(
            eye: landmarkPoints(landmarks?.leftEye), pupil: landmarkPoints(landmarks?.leftPupil).first,
            faceSize: faceSize, configuration: configuration)
        let right = LookToSpeakLandmarkGeometry.pupilPosition(
            eye: landmarkPoints(landmarks?.rightEye), pupil: landmarkPoints(landmarks?.rightPupil).first,
            faceSize: faceSize, configuration: configuration)
        let eyeX = left.flatMap { a in right.map { b in Double((a.x + b.x) / 2) } }
        let eyeY = left.flatMap { a in right.map { b in Double((a.y + b.y) / 2) } }
        let mouth = LookToSpeakLandmarkGeometry.mouthOpenness(
            innerLips: landmarkPoints(landmarks?.innerLips), faceSize: faceSize, configuration: configuration)
        return LookToSpeakObservation(
            timestamp: timestamp, faceCount: faces.count,
            confidence: Double(face.confidence), faceHeight: Double(face.boundingBox.height),
            faceCenterX: Double(face.boundingBox.midX), faceCenterY: Double(face.boundingBox.midY),
            yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue,
            eyeX: eyeX, eyeY: eyeY, mouth: mouth, sourceEpoch: speakerSourceEpoch,
            ownerMatched: !enrollingOwner
        )
    }

    private static func detectLandmarks(
        for face: VNFaceObservation, using handler: VNImageRequestHandler
    ) throws -> VNFaceLandmarks2D? {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        request.inputFaceObservations = [face]
        try handler.perform([request])
        return request.results?.first?.landmarks
    }

    /// Encodes at most one bounded batch off the camera queue, without retaining bystander profiles.
    ///
    /// Args:
    ///   image: Immutable capture buffer retained only until this one analysis finishes.
    ///   faces: Detections from that exact frame.
    ///   timestamp: Original capture uptime used to reject delayed results.
    ///   sourceEpoch: Face track epoch at the start of frame analysis.
    ///   selectedFaceIndex: Face whose landmarks were already computed for pose and mouth analysis.
    ///   selectedFaceLandmarks: Landmarks available for reuse on that face alone.
    private func scheduleIdentity(
        _ image: CVPixelBuffer, faces: [VNFaceObservation], timestamp: TimeInterval, sourceEpoch: Int,
        selectedFaceIndex: Int?, selectedFaceLandmarks: VNFaceLandmarks2D?
    ) {
        guard let generation = activeGeneration, isCurrent(generation), !identityRequestPending,
              reportedIdentityAvailability != false,
              !faces.isEmpty, faces.count <= OwnerFaceSettings.maximumFaces,
              timestamp - lastIdentityRequestAt >= OwnerFaceSettings.recognitionInterval else { return }
        if enrollingOwner {
            guard faces.count == 1, let pose = enrollmentPoseReadyAt,
                  pose.sourceEpoch == sourceEpoch, sourceEpoch == speakerSourceEpoch,
                  timestamp > pose.timestamp else { return }
        }
        identityRequestPending = true
        identityRequestGeneration = generation
        if enrollingOwner { calibrationDiagnostics.identityRequests += 1 }
        lastIdentityRequestAt = timestamp
        let capturedSingleTrackedOwner = !enrollingOwner && faces.count == 1 && selectedFaceIndex != nil
        let configuration = self.configuration
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        let reusablePoints: [CGPoint]?
        if let selectedFaceIndex, faces.indices.contains(selectedFaceIndex), let selectedFaceLandmarks {
            reusablePoints = OwnerFaceAlignment.imagePoints(
                face: faces[selectedFaceIndex].boundingBox, landmarks: selectedFaceLandmarks, imageSize: size
            )
        } else {
            reusablePoints = nil
        }
        identityQueue.async { [self] in
            var candidates: [(CGRect, [Float])] = []
            var available = true
            var failures = LookToSpeakCalibrationDiagnostics.IdentityFailures()
            autoreleasepool {
                do {
                    guard isCurrent(generation) else { return }
                    try identityEncoder.prepare()
                    let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
                    for (index, face) in faces.enumerated() {
                        guard isCurrent(generation) else { break }
                        guard Double(face.confidence) >= configuration.confidenceFloor,
                              Double(face.boundingBox.height) >= configuration.minimumFaceHeight else { continue }
                        do {
                            let vector: [Float]
                            if index == selectedFaceIndex, let reusablePoints {
                                vector = try identityEncoder.encode(cvPixelBuffer: image, facePoints: reusablePoints)
                            } else {
                                guard let landmarks = try? Self.detectLandmarks(for: face, using: handler) else {
                                    throw OwnerFaceEncoder.Failure.invalidLandmarks
                                }
                                vector = try identityEncoder.encode(cvPixelBuffer: image, face: face, landmarks: landmarks)
                            }
                            candidates.append((face.boundingBox, vector))
                        } catch OwnerFaceEncoder.Failure.invalidLandmarks {
                            failures.alignment += 1
                        } catch {
                            failures.encoding += 1
                        }
                    }
                } catch {
                    available = false
                    failures.model += 1
                }
            }
            let result = candidates
            let modelAvailable = available
            let completedFailures = failures
            queue.async { [self] in
                if identityRequestGeneration == generation {
                    identityRequestPending = false
                    identityRequestGeneration = nil
                }
                guard isCurrent(generation), activeGeneration == generation else { return }
                calibrationDiagnostics.merge(completedFailures, generation: generation)
                if reportedIdentityAvailability != modelAvailable {
                    reportedIdentityAvailability = modelAvailable
                    receive(.identityAvailability(modelAvailable), generation)
                }
                guard modelAvailable else {
                    ownerTracker.invalidate(now: ProcessInfo.processInfo.systemUptime)
                    clearSpeakerTrack()
                    return
                }
                receiveIdentity(result, faceCount: faces.count, capturedSingleTrackedOwner: capturedSingleTrackedOwner,
                                timestamp: timestamp, sourceEpoch: sourceEpoch, generation: generation)
            }
        }
    }

    /// Binds model evidence to the current face track or the explicit enrollment attempt.
    ///
    /// Args:
    ///   candidates: Temporary face bounds and embeddings from one analyzed frame.
    ///   faceCount: Full scene population when that frame was captured.
    ///   capturedSingleTrackedOwner: Whether the only face was already on the verified track.
    ///   timestamp: Model input capture time.
    ///   sourceEpoch: Camera crop generation at dispatch, used for enrollment interruption.
    ///   generation: Current camera lifecycle generation.
    private func receiveIdentity(_ candidates: [(CGRect, [Float])], faceCount: Int, capturedSingleTrackedOwner: Bool,
                                 timestamp: TimeInterval, sourceEpoch: Int, generation: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= timestamp, now - timestamp <= OwnerFaceSettings.maximumResultAge,
              now >= latestFacesAt, now - latestFacesAt <= configuration.visualMaximumAge else {
            if enrollingOwner { calibrationDiagnostics.staleIdentityResults += 1 }
            return
        }
        if enrollingOwner {
            if faceCount != 1 || latestFaces.count != 1 || sourceEpoch != speakerSourceEpoch {
                calibrationDiagnostics.sourceRejections += 1
            } else if let face = latestFaces.first,
                      let yaw = face.yaw?.doubleValue, let pitch = face.pitch?.doubleValue,
                      yaw.isFinite, pitch.isFinite,
                      abs(yaw) > configuration.calibrationFrontalYaw
                        || abs(pitch) > configuration.calibrationFrontalPitch {
                calibrationDiagnostics.poseRejectedIdentityResults += 1
            }
            guard !enrollmentFinished, faceCount == 1, latestFaces.count == 1,
                  sourceEpoch == speakerSourceEpoch, let candidate = candidates.first,
                  let face = latestFaces.first,
                  let yaw = face.yaw?.doubleValue, yaw.isFinite,
                  let pitch = face.pitch?.doubleValue, pitch.isFinite,
                  abs(yaw) <= configuration.calibrationFrontalYaw,
                  abs(pitch) <= configuration.calibrationFrontalPitch else {
                ownerEnrollment.interrupt()
                receive(.enrollmentProgress(0, sourceEpoch: speakerSourceEpoch), generation)
                return
            }
            var association = OwnerFaceTracker()
            guard association.confirm(candidate.0, candidates: latestFaces.map(\.boundingBox),
                                      capturedAt: timestamp, observedAt: latestFacesAt, now: now) != nil else {
                calibrationDiagnostics.associationFailures += 1
                return
            }
            switch ownerEnrollment.consume(candidate.1, timestamp: timestamp, faceCount: faceCount,
                                           sourceEpoch: sourceEpoch) {
            case .accepted: calibrationDiagnostics.acceptedIdentitySamples += 1
            case .replacedFirstSample: calibrationDiagnostics.replacedFirstSamples += 1
            case .rejectedIdentity: calibrationDiagnostics.identityMismatches += 1
            case .ignored: break
            }
            receive(.enrollmentProgress(ownerEnrollment.progress, sourceEpoch: speakerSourceEpoch), generation)
            if let profile = ownerEnrollment.profile {
                enrollmentFinished = true
                receive(.enrollmentCandidate(profile, sourceEpoch: speakerSourceEpoch), generation)
            }
        } else if let ownerProfile, sourceEpoch == speakerSourceEpoch {
            let before = ownerTracker.epoch
            ownerTracker.applyRecognition(candidates, profile: ownerProfile,
                capturedSingleTrackedOwner: capturedSingleTrackedOwner, currentFaces: latestFaces.map(\.boundingBox),
                capturedAt: timestamp, observedAt: latestFacesAt, now: now)
            if before != ownerTracker.epoch {
                clearSpeakerTrack()
                receive(.ownerLost, generation)
            }
            if ownerTracker.isCurrent(at: now), analysisCadence.recognizedOwner() {
                receive(.startup(.ownerMatched, now), generation)
            }
        }
    }

    /// Revokes worker-side identity as well as crops after a camera-analysis discontinuity.
    ///
    /// Args:
    ///   now: Failure uptime; every earlier in-flight identity result becomes ineligible.
    private func invalidateVisualSource(now: TimeInterval) {
        latestFaces.removeAll(keepingCapacity: true)
        latestFacesAt = 0
        ownerTracker.invalidate(now: now)
        ownerEnrollment.interrupt()
        enrollmentFinished = false
        clearSpeakerTrack()
    }

    /// Removes the old face source instead of reusing its crop after missing or ambiguous faces.
    private func clearSpeakerTrack() {
        if trackedFace != nil { speakerSourceEpoch &+= 1 }
        trackedFace = nil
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

    /// Copies only the small landmark region while the Vision observation is alive.
    ///
    /// Args:
    ///   region: Optional Vision region belonging to the selected face.
    /// Returns:
    ///   Transient face-local points, or an empty array when unavailable.
    private func landmarkPoints(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
        guard let region, region.pointCount > 0 else { return [] }
        return region.normalizedPoints
    }

    /// Watches resource loss on the same serial queue as capture and Vision.
    ///
    /// Args:
    ///   session: Owned video capture graph.
    ///   device: Explicit camera whose disconnection also invalidates visual evidence.
    ///   generation: Owner of this capture attempt.
    private func installObservers(session: AVCaptureSession, device: AVCaptureDevice, generation: Int) {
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
        let disconnected = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil
        ) { [weak self, weak session] _ in
            guard let self else { return }
            self.queue.async { [self, weak session] in
                guard self.isCurrent(generation), let session, self.session === session else { return }
                self.receive(.unavailable(.cameraUnavailable), generation)
                self.tearDown()
            }
        }
        sessionObservers.append(disconnected)
    }

    /// Checks cancellation and the frozen source mode without reading worker-owned camera state.
    ///
    /// Args:
    ///   generation: Capture request that owns the queued operation.
    /// Returns:
    ///   False immediately after opt-out, cancellation, or a companion-mode change.
    private func isCurrent(_ generation: Int) -> Bool {
        isEnabled() && requestLock.withLock {
            requestedGeneration == generation
                && requestedCompanionMode == HardwareCompanionInputConfiguration.isEnabled()
                && requestedWirelessMode == PetWirelessLink.isSelected
        }
    }

    /// Detaches the graph and immediately discards all image-producing resources.
    private func tearDown() {
        if let wirelessSubscription { PetWirelessLink.shared.unsubscribe(wirelessSubscription) }
        wirelessSubscription = nil
        wirelessClockID = nil
        requestLock.withLock {
            wirelessPending = nil
            wirelessDrainScheduled = false
        }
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
        enrollmentPoseReadyAt = nil
        analysisCadence = LookToSpeakAnalysisCadence()
        reportedFirstImage = false
        initialFrameCount = 0
        latestFaces.removeAll(keepingCapacity: false)
        latestFacesAt = 0
        ownerTracker.invalidate(now: ProcessInfo.processInfo.systemUptime)
        ownerEnrollment = OwnerFaceEnrollment()
        ownerProfile = nil
        clearSpeakerTrack()
        reportedAnalysisFailure = false
    }
}
