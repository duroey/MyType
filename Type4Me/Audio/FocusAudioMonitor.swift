import Foundation

/// Serializes blocking microphone operations away from the UI and bounds UI waits.
@MainActor
final class FocusAudioMonitor {
    enum State: Equatable {
        case idle, starting, running, stopping, failed
    }

    enum Failure: Error, Equatable {
        case startTimedOut, stopTimedOut
    }

    struct Configuration {
        var operationTimeout: TimeInterval
        var releasePollInterval: Duration = .milliseconds(20)

        /// Loads the bounded audio lifecycle deadline without changing preferences.
        ///
        /// Args:
        ///   defaults: Store containing optional diagnostic tuning.
        ///
        /// Returns:
        ///   A finite positive deadline, defaulting to five and capped at thirty seconds.
        static func load(defaults: UserDefaults = .standard) -> Configuration {
            let defaultTimeout: TimeInterval = 5
            let maximumTimeout: TimeInterval = 30
            let value = defaults.object(forKey: "tf_focusAudioOperationTimeout") as? Double ?? defaultTimeout
            return Configuration(
                operationTimeout: value.isFinite && value > 0 ? min(value, maximumTimeout) : defaultTimeout
            )
        }
    }

    typealias FrameHandler = @Sendable (Data) -> Void
    typealias StartCapture = @Sendable (String?, @escaping FrameHandler) throws -> Void
    typealias TimestampedFrameHandler = @Sendable (Data, CapturedAudioFrameTiming?) -> Void
    typealias TimestampedStartCapture = @Sendable (String?, @escaping TimestampedFrameHandler) throws -> Void
    typealias CaptureFailureHandler = @Sendable (AudioCaptureError) -> Void
    typealias SetCaptureFailureHandler = @Sendable (@escaping CaptureFailureHandler) -> Void

    private(set) var state: State = .idle
    var onStopped: (() -> Void)?
    private let configuration: Configuration
    private let queue = DispatchQueue(label: "com.mytype.focus-audio-lifecycle", qos: .userInitiated)
    private let startCapture: TimestampedStartCapture
    private let stopCapture: @Sendable () -> Void
    private let setCaptureFailureHandler: SetCaptureFailureHandler?
    private var generation = 0
    let standbyAudio = FocusStandbyAudio()
    private var cleanupPending = false
    private var watchdog: Task<Void, Never>?
    private var frameHandler: ((Data) -> Void)?
    private var timestampedFrameHandler: ((Data, CapturedAudioFrameTiming?) -> Void)?
    private var readyHandler: (() -> Void)?
    private var failureHandler: ((Error) -> Void)?

    /// Creates a monitor whose real capture engine is accessed only on its worker queue.
    convenience init() {
        let engine = AudioCaptureEngine()
        // Waiting audio is bounded by the controller's pre-roll, not a full recording.
        engine.retainsRecordedAudio = false
        self.init(
            configuration: .load(),
            startTimestampedCapture: { deviceUID, onFrame in
                engine.selectedDeviceUID = deviceUID
                engine.onTimestampedAudioFrame = onFrame
                try engine.start()
            },
            stopCapture: { engine.stop() },
            setCaptureFailureHandler: { engine.onCaptureFailure = $0 }
        )
    }

    /// Creates a monitor with injectable, synchronous hardware operations.
    ///
    /// Args:
    ///   configuration: Lifecycle deadlines and release polling cadence.
    ///   startCapture: Blocking startup implementation, executed off the main thread.
    ///   stopCapture: Blocking cleanup implementation, serialized after startup.
    convenience init(
        configuration: Configuration,
        startCapture: @escaping StartCapture,
        stopCapture: @escaping @Sendable () -> Void
    ) {
        self.init(
            configuration: configuration,
            startTimestampedCapture: { deviceUID, handler in
                try startCapture(deviceUID) { frame in handler(frame, nil) }
            },
            stopCapture: stopCapture
        )
    }

    /// Creates a monitor preserving hardware capture timestamps across actor delivery.
    ///
    /// Args:
    ///   configuration: Lifecycle deadlines and release polling cadence.
    ///   startTimestampedCapture: Capture returning original PTS and its immutable clock correlation.
    ///   stopCapture: Hardware cleanup serialized after startup.
    ///   setCaptureFailureHandler: Optional driver failure subscription installed per generation.
    init(
        configuration: Configuration,
        startTimestampedCapture: @escaping TimestampedStartCapture,
        stopCapture: @escaping @Sendable () -> Void,
        setCaptureFailureHandler: SetCaptureFailureHandler? = nil
    ) {
        self.configuration = configuration
        self.startCapture = startTimestampedCapture
        self.stopCapture = stopCapture
        self.setCaptureFailureHandler = setCaptureFailureHandler
    }

    /// Starts at most one capture and delivers callbacks only for its active generation.
    ///
    /// Args:
    ///   deviceUID: Frozen microphone selection for this attempt.
    ///   onFrame: Main-actor consumer of frames from a ready, uncancelled capture.
    ///   onTimestampedFrame: Optional consumer receiving source PTS and a clock snapshot
    ///     frozen before main-actor delivery. Unknown timing remains nil. Replaces onFrame.
    ///   onReady: Notification after synchronous hardware startup actually returns.
    ///   onFailure: Notification of startup, stream failures, or lifecycle timeouts.
    ///
    /// Returns:
    ///   True when accepted; false while busy or suspended after a failure.
    @discardableResult
    func start(
        deviceUID: String?,
        inStandby: Bool = false,
        onFrame: @escaping (Data) -> Void = { _ in },
        onTimestampedFrame: ((Data, CapturedAudioFrameTiming?) -> Void)? = nil,
        onReady: @escaping () -> Void,
        onFailure: @escaping (Error) -> Void
    ) -> Bool {
        guard state == .idle else { return false }
        generation &+= 1
        let owner = generation
        let standbyAudio = self.standbyAudio
        standbyAudio.configure(owner: owner, standby: inStandby)
        state = .starting
        frameHandler = onFrame
        timestampedFrameHandler = onTimestampedFrame
        readyHandler = onReady
        failureHandler = onFailure
        startWatchdog(owner: owner)
        DebugFileLogger.log("focus audio: start queued generation=\(owner)")
        queue.async { [self, startCapture, setCaptureFailureHandler] in
            setCaptureFailureHandler? { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.captureDidFail(error, owner: owner)
                }
            }
            let result = Result {
                try startCapture(deviceUID) { [weak self] frame, timing in
                    guard let route = standbyAudio.receive(frame, timing: timing, owner: owner) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == owner, self.state == .running,
                              standbyAudio.mayDeliver(route) else { return }
                        if let timestampedFrameHandler = self.timestampedFrameHandler {
                            timestampedFrameHandler(frame, timing)
                        } else {
                            self.frameHandler?(frame)
                        }
                    }
                }
            }
            Task { @MainActor in self.finishStart(result, owner: owner) }
        }
        return true
    }

    /// Diverts capture directly to the ring until an editable focus takes ownership again.
    func enterStandby() {
        if state == .running || state == .starting {
            standbyAudio.configure(owner: generation, standby: true)
        }
    }

    /// Invalidates callbacks immediately and queues teardown without blocking the UI.
    func stop() {
        guard state == .starting || state == .running else { return }
        enqueueStop(preserveFailure: false)
    }

    /// Explicitly re-arms a failed monitor, but only after hardware cleanup has returned.
    ///
    /// Returns:
    ///   True when idle and safe to retry; false while hardware is still owned.
    @discardableResult
    func resetFailure() -> Bool {
        if state == .failed, !cleanupPending { state = .idle }
        return state == .idle
    }

    /// Waits cooperatively for actual hardware release before manual recording takes over.
    ///
    /// Returns:
    ///   False on cancellation or deadline; a failed-but-cleaned-up monitor is released.
    func waitUntilStopped() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(configuration.operationTimeout)
        while cleanupPending || state == .starting || state == .running {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: configuration.releasePollInterval) }
            catch { return false }
        }
        return !Task.isCancelled
    }

    /// Accepts hardware startup only if its request still owns this monitor.
    ///
    /// Args:
    ///   result: Outcome from the blocking hardware operation.
    ///   owner: Generation captured before startup was queued.
    private func finishStart(_ result: Result<Void, Error>, owner: Int) {
        guard generation == owner, state == .starting else { return }
        watchdog?.cancel()
        watchdog = nil
        switch result {
        case .success:
            state = .running
            let ready = readyHandler
            readyHandler = nil
            ready?()
        case .failure(let error):
            captureDidFail(error, owner: owner)
        }
    }

    /// Suspends one failed stream and rejects delayed failures from older hardware owners.
    ///
    /// Args:
    ///   error: Failure of startup or the currently owned companion stream.
    ///   owner: Capture generation frozen before its callbacks were installed.
    private func captureDidFail(_ error: Error, owner: Int) {
        guard generation == owner, state == .starting || state == .running else { return }
        let failure = failureHandler
        state = .failed
        enqueueStop(preserveFailure: true)
        failure?(error)
    }

    /// Queues exactly one cleanup behind startup, including startup that is still blocked.
    ///
    /// Args:
    ///   preserveFailure: Whether cleanup must leave automatic retries suspended.
    private func enqueueStop(preserveFailure: Bool) {
        generation &+= 1
        standbyAudio.configure(owner: nil, standby: false)
        let owner = generation
        watchdog?.cancel()
        watchdog = nil
        frameHandler = nil
        timestampedFrameHandler = nil
        readyHandler = nil
        cleanupPending = true
        if !preserveFailure { state = .stopping }
        queue.async { [stopCapture] in
            stopCapture()
            Task { @MainActor in
                guard self.generation == owner else { return }
                self.cleanupPending = false
                self.watchdog?.cancel()
                self.watchdog = nil
                self.failureHandler = nil
                if self.state == .stopping { self.state = .idle }
                DebugFileLogger.log("focus audio: hardware released generation=\(owner) state=\(self.state)")
                if self.state == .idle { self.onStopped?() }
            }
        }
        if !preserveFailure { startWatchdog(owner: owner) }
    }

    /// Bounds the UI-facing operation; never races another stop against a blocked driver.
    ///
    /// Args:
    ///   owner: Generation whose pending start or stop is being timed.
    private func startWatchdog(owner: Int) {
        watchdog?.cancel()
        let timeout = configuration.operationTimeout
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) }
            catch { return }
            guard let self, self.generation == owner else { return }
            let failure: Failure
            switch self.state {
            case .starting:
                failure = .startTimedOut
                self.state = .failed
                self.enqueueStop(preserveFailure: true)
            case .stopping:
                failure = .stopTimedOut
                self.state = .failed
            default:
                return
            }
            DebugFileLogger.log("focus audio: \(failure) after \(timeout)s; automatic retries suspended, cleanup still pending")
            self.failureHandler?(failure)
        }
    }
}
