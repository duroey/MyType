import AppKit
import ApplicationServices
import Foundation

/// Frozen keyboard ownership for delayed input, without storing the field's contents.
///
/// Accessibility identities cannot identify a logical chat when an application reuses
/// the same control and exposes no document identity. This guard checks only the
/// concrete input evidence available from the operating system.
struct ConcurrentRecordingTarget: @unchecked Sendable {
    let application: NSRunningApplication
    private let focus: FocusedInputResolver.Snapshot
    private let identity: ContextInputIdentity
    private let configuration: TextDeliveryConfiguration

    /// Captures a positively identified input without reading its value or activating it.
    ///
    /// Returns:
    ///   The exact control and its available metadata, or nil without positive focus evidence.
    static func capture() -> Self? {
        guard let configuration = try? TextDeliveryConfiguration.bundled(),
              let focus = FocusedInputResolver.resolve(configuration: configuration),
              let element = focus.element,
              !focus.application.isTerminated,
              focus.application.bundleIdentifier != Bundle.main.bundleIdentifier else {
            DebugFileLogger.log("buffered target capture failed reason=missingTarget")
            return nil
        }
        let role = attribute(kAXRoleAttribute, of: element, configuration: configuration) as? String ?? ""
        let subrole = attribute(kAXSubroleAttribute, of: element, configuration: configuration) as? String ?? ""
        guard ![role, subrole].contains(where: {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }), attribute(kAXEnabledAttribute, of: element, configuration: configuration) as? Bool != false else {
            DebugFileLogger.log("buffered target capture failed reason=protectedOrDisabled")
            return nil
        }
        return Self(
            application: focus.application, focus: focus,
            identity: identity(for: focus, element: element, configuration: configuration),
            configuration: configuration
        )
    }

    /// Uses the input and document bound to this recording to prepare its native request.
    ///
    /// Args:
    ///   options: ASR settings captured at the start of the segment.
    /// Returns:
    ///   A request with permitted hints, or the original options if focus or privacy checks fail.
    func asrOptions(from options: ASRRequestOptions, provider: ASRProvider) async -> ASRRequestOptions {
        guard provider.acceptsRequestHotwords,
              provider != .volcano || options.boostingTableID?.isEmpty != false else { return options }
        return await DoubaoOfflineContext.capture(
            options: options, focus: focus, identity: identity, includeNativeContext: provider == .doubaoOffline
        )
    }

    /// Revalidates the captured owner and control without switching focus.
    ///
    /// Returns:
    ///   True only when the available process, element, window, and document evidence agree.
    func isCurrent() -> Bool {
        guard !application.isTerminated,
              let element = focus.element,
              FocusedInputResolver.isCurrent(focus, configuration: configuration) else {
            DebugFileLogger.log("buffered target validation failed reason=focusMismatch")
            return false
        }
        // The resolver has already proved this exact process and control, including panel hit tests.
        let currentIdentity = Self.identity(for: focus, element: element, configuration: configuration)
        let windowMatches: Bool?
        switch (identity.window, currentIdentity.window) {
        case (nil, nil): windowMatches = nil
        case (let original?, let current?): windowMatches = CFEqual(original, current)
        default: windowMatches = false
        }
        let matches = Self.permitsDelivery(
            ownerMatches: true, elementMatches: true, windowMatches: windowMatches,
            originalIdentity: identity, currentIdentity: currentIdentity
        )
        if !matches { DebugFileLogger.log("buffered target validation failed reason=metadataMismatch") }
        return matches
    }

    /// Evaluates exact-control proof and optional metadata without issuing Accessibility requests.
    ///
    /// Args:
    ///   ownerMatches: Whether the same process owns the exact focused control.
    ///   elementMatches: Whether the focused Accessibility controls are identical.
    ///   windowMatches: True for equal windows, false for changed evidence, nil when both are absent.
    ///   originalIdentity: Metadata captured before processing, without input contents.
    ///   currentIdentity: Metadata exposed by the same focused control now.
    /// Returns:
    ///   True when exact ownership and all known metadata agree; two absent windows are permitted.
    static func permitsDelivery(
        ownerMatches: Bool, elementMatches: Bool, windowMatches: Bool?,
        originalIdentity: ContextInputIdentity, currentIdentity: ContextInputIdentity
    ) -> Bool {
        ownerMatches && elementMatches && windowMatches != false && originalIdentity.matches(currentIdentity)
    }

    /// Reads one bounded metadata attribute, never AXValue or selected text.
    private static func attribute(
        _ name: String, of element: AXUIElement, configuration: TextDeliveryConfiguration
    ) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, Float(configuration.accessibilityTimeoutSeconds))
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// Resolves the window already associated with the focused control.
    private static func window(
        for focus: FocusedInputResolver.Snapshot, configuration: TextDeliveryConfiguration
    ) -> AXUIElement? {
        if let window = focus.floatingWindow { return window }
        guard let element = focus.element,
              let value = attribute(kAXWindowAttribute, of: element, configuration: configuration),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    /// Reads only optional identity metadata from the already proven control.
    ///
    /// Args:
    ///   focus: Captured keyboard ownership, including any independently proven floating window.
    ///   element: Exact control whose focus was established by the resolver.
    ///   configuration: Finite timeout shared by each metadata request.
    /// Returns:
    ///   Separate metadata sources whose previously available values must stay unchanged.
    private static func identity(
        for focus: FocusedInputResolver.Snapshot, element: AXUIElement,
        configuration: TextDeliveryConfiguration
    ) -> ContextInputIdentity {
        let window = window(for: focus, configuration: configuration)
        return ContextInputIdentity(
            window: window,
            controlIdentifier: attribute(kAXIdentifierAttribute, of: element, configuration: configuration) as? String,
            controlDocument: attribute(kAXDocumentAttribute, of: element, configuration: configuration) as? String,
            windowDocument: window.flatMap { attribute(kAXDocumentAttribute, of: $0, configuration: configuration) as? String },
            windowTitle: window.flatMap { attribute(kAXTitleAttribute, of: $0, configuration: configuration) as? String }
        )
    }
}

/// Centralized limits for PCM waiting behind an earlier recording's output pipeline.
struct BufferedRecordingConfiguration: Equatable, Sendable {
    static let defaultMaximumSegments = 3
    static let defaultMaximumDuration: TimeInterval = 120
    static let defaultMaximumBytes = 12 * 1_024 * 1_024
    static let minimumReplayUploadSeconds: TimeInterval = 2
    static let maximumReplayUploadSeconds: TimeInterval = 30
    static let replayUploadSecondsPerAudioSecond: TimeInterval = 0.5
    static let hardMaximumSegments = 8
    static let hardMaximumDuration: TimeInterval = 300
    static let hardMaximumBytes = 32 * 1_024 * 1_024
    static let bytesPerSample = MemoryLayout<Int16>.size
    static let bytesPerSecond = Int(AudioCaptureEngine.sampleRate) * bytesPerSample
    static let storageChunkBytes = AudioCaptureEngine.chunkByteSize

    let maximumSegments: Int
    let maximumDuration: TimeInterval
    let maximumBytes: Int

    /// Creates validated limits; malformed values use defaults and large values are capped.
    ///
    /// Args:
    ///   maximumSegments: Total number of active and waiting segments.
    ///   maximumDuration: Maximum physical duration of one recording, in seconds.
    ///   maximumBytes: Total retained PCM bytes across this queue.
    init(
        maximumSegments: Int = Self.defaultMaximumSegments,
        maximumDuration: TimeInterval = Self.defaultMaximumDuration,
        maximumBytes: Int = Self.defaultMaximumBytes
    ) {
        self.maximumSegments = maximumSegments > 0
            ? min(maximumSegments, Self.hardMaximumSegments) : Self.defaultMaximumSegments
        self.maximumDuration = maximumDuration.isFinite && maximumDuration > 0
            ? min(maximumDuration, Self.hardMaximumDuration) : Self.defaultMaximumDuration
        let boundedBytes = maximumBytes >= Self.bytesPerSample
            ? min(maximumBytes, Self.hardMaximumBytes) : Self.defaultMaximumBytes
        self.maximumBytes = boundedBytes - boundedBytes % Self.bytesPerSample
    }

    /// Loads optional tuning without modifying preferences.
    ///
    /// Args:
    ///   defaults: Preferences containing the buffered-recording limits.
    /// Returns:
    ///   Validated, hard-capped queue limits.
    static func load(defaults: UserDefaults = .standard) -> Self {
        Self(
            maximumSegments: (defaults.object(forKey: "tf_bufferedRecordingMaximumSegments") as? NSNumber)?.intValue
                ?? defaultMaximumSegments,
            maximumDuration: (defaults.object(forKey: "tf_bufferedRecordingMaximumDuration") as? NSNumber)?.doubleValue
                ?? defaultMaximumDuration,
            maximumBytes: (defaults.object(forKey: "tf_bufferedRecordingMaximumBytes") as? NSNumber)?.intValue
                ?? defaultMaximumBytes
        )
    }

    /// Allows complete buffered uploads more time than a realtime stream's trailing packet.
    ///
    /// Args:
    ///   audioDuration: Duration of PCM to upload, excluding queue waiting time.
    /// Returns:
    ///   A bounded upload budget; failure still retries the complete retained audio.
    func replayUploadTimeout(audioDuration: TimeInterval) -> Duration {
        .seconds(min(Self.maximumReplayUploadSeconds, max(Self.minimumReplayUploadSeconds,
            audioDuration * Self.replayUploadSecondsPerAudioSecond)))
    }

    /// Maximum PCM payload of one segment, independent of callback timing or wall-clock changes.
    var maximumSegmentBytes: Int {
        let bytes = Int(maximumDuration * Double(Self.bytesPerSecond))
        return min(maximumBytes, max(Self.bytesPerSample, bytes - bytes % Self.bytesPerSample))
    }
}

/// Immutable audio and input intent captured before the ASR pipeline becomes available.
struct BufferedRecording: @unchecked Sendable {
    let id: Int
    let mode: ProcessingMode
    let startedAt: Date
    let endedAt: Date
    let target: ConcurrentRecordingTarget?
    let audioDeviceUID: String?
    let chunks: [Data]
    let speechDetected: Bool
    let byteCount: Int

    var duration: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
}

/// Thread-safe, bounded FIFO. Only audio capture is concurrent; its consumer remains serial.
///
/// Queue memory is capped in PCM bytes plus at most one fixed-size tail per recording.
/// Chunks are coalesced so tiny callbacks cannot create an unbounded array of allocations.
/// A dequeued immutable recording transfers ownership to the single processing consumer.
final class BoundedRecordingQueue: @unchecked Sendable {
    enum StartFailure: Error, Equatable { case alreadyRecording, capacityReached, invalidDate, identifierExhausted }
    enum StopReason: Equatable, Sendable { case durationLimit, memoryLimit }
    enum AppendResult: Equatable, Sendable {
        case accepted
        case stopRequired(StopReason)
        case staleRecording
        case invalidPCM
    }

    struct Snapshot {
        let activeID: Int?
        let activeMode: ProcessingMode?
        let activeStartedAt: Date?
        let pendingIDs: [Int]
        let retainedBytes: Int
        let canStart: Bool

        var pendingCount: Int { pendingIDs.count }
    }

    private struct Active {
        let id: Int
        var mode: ProcessingMode
        let startedAt: Date
        let target: ConcurrentRecordingTarget?
        let audioDeviceUID: String?
        var chunks: [Data] = []
        var tail = Data()
        var speechDetected = false
        var byteCount = 0
        var stopReason: StopReason?
    }

    let configuration: BufferedRecordingConfiguration
    private let lock = NSLock()
    private static let identifierLock = NSLock()
    private static var nextIdentifier = -1
    private var active: Active?
    private var pending: [BufferedRecording] = []
    private var retainedBytes = 0

    /// Creates an isolated queue; it does not access microphone hardware or preferences by default.
    ///
    /// Args:
    ///   configuration: Validated limits for all active and pending recordings.
    init(configuration: BufferedRecordingConfiguration = .init()) {
        self.configuration = configuration
    }

    /// Reserves one recording with a process-unique negative owner ID.
    ///
    /// Args:
    ///   mode: Frozen processing mode for this segment.
    ///   target: Input identity captured by the caller without reading text.
    ///   audioDeviceUID: Microphone used for this capture, independent of later ASR processing.
    ///   at: Actual capture start time.
    /// Returns:
    ///   The owner ID, or a reason no new recording can be accepted.
    func start(
        mode: ProcessingMode, target: ConcurrentRecordingTarget?, audioDeviceUID: String? = nil, at: Date = Date()
    ) -> Result<Int, StartFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard active == nil else { return .failure(.alreadyRecording) }
        guard pending.count < configuration.maximumSegments,
              retainedBytes < configuration.maximumBytes else { return .failure(.capacityReached) }
        guard at.timeIntervalSinceReferenceDate.isFinite else { return .failure(.invalidDate) }
        Self.identifierLock.lock()
        guard Self.nextIdentifier > Int.min else {
            Self.identifierLock.unlock()
            return .failure(.identifierExhausted)
        }
        let id = Self.nextIdentifier
        Self.nextIdentifier -= 1
        Self.identifierLock.unlock()
        active = Active(id: id, mode: mode, startedAt: at, target: target, audioDeviceUID: audioDeviceUID)
        return .success(id)
    }

    /// Adds complete PCM16 samples without allowing a stale callback or oversized payload to grow memory.
    ///
    /// Args:
    ///   data: Mono, 16 kHz, little-endian PCM16 samples.
    ///   to: Owner ID returned by start.
    ///   speechDetected: Whether speech has already been observed in this callback.
    ///   at: Time at which the capture callback arrived.
    /// Returns:
    ///   Whether capture may continue. Stop-required results retain only the bounded prefix.
    func append(_ data: Data, to id: Int, speechDetected: Bool = false, at: Date = Date()) -> AppendResult {
        lock.lock()
        defer { lock.unlock() }
        guard var current = active, current.id == id else { return .staleRecording }
        guard data.count.isMultiple(of: BufferedRecordingConfiguration.bytesPerSample) else { return .invalidPCM }
        if let reason = current.stopReason { return .stopRequired(reason) }
        current.speechDetected = current.speechDetected || speechDetected
        guard at.timeIntervalSinceReferenceDate.isFinite,
              at.timeIntervalSince(current.startedAt) < configuration.maximumDuration else {
            current.stopReason = .durationLimit
            active = current
            return .stopRequired(.durationLimit)
        }
        let segmentRemaining = configuration.maximumSegmentBytes - current.byteCount
        let queueRemaining = configuration.maximumBytes - retainedBytes
        let accepted = min(data.count, segmentRemaining, queueRemaining)
        var offset = 0
        while offset < accepted {
            let count = min(BufferedRecordingConfiguration.storageChunkBytes - current.tail.count, accepted - offset)
            let lower = data.index(data.startIndex, offsetBy: offset)
            let upper = data.index(lower, offsetBy: count)
            current.tail.append(contentsOf: data[lower..<upper])
            offset += count
            if current.tail.count == BufferedRecordingConfiguration.storageChunkBytes {
                current.chunks.append(current.tail)
                current.tail = Data()
            }
        }
        current.byteCount += accepted
        retainedBytes += accepted
        if current.byteCount >= configuration.maximumSegmentBytes || retainedBytes >= configuration.maximumBytes {
            current.stopReason = retainedBytes >= configuration.maximumBytes ? .memoryLimit : .durationLimit
        }
        active = current
        return current.stopReason.map(AppendResult.stopRequired) ?? .accepted
    }

    /// Records speech evidence from a separate level callback without storing samples.
    ///
    /// Args:
    ///   id: Owner whose capture produced the level update.
    func markSpeech(for id: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard active?.id == id else { return }
        active?.speechDetected = true
    }

    /// Applies the existing cross-hotkey finish policy to the active segment only.
    ///
    /// Args:
    ///   mode: Processing mode chosen by the finishing shortcut.
    /// Returns:
    ///   True when an active buffered recording was updated.
    @discardableResult
    func switchActiveMode(to mode: ProcessingMode) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active != nil else { return false }
        active?.mode = mode
        return true
    }

    /// Freezes the final tail and enqueues the segment after capture has actually stopped.
    ///
    /// Args:
    ///   id: Owner of the stopped capture.
    ///   at: Actual capture stop time, excluding subsequent ASR and polish waits.
    /// Returns:
    ///   The immutable queued segment, or nil for a stale/invalid completion.
    @discardableResult
    func finish(id: Int, at: Date = Date()) -> BufferedRecording? {
        lock.lock()
        defer { lock.unlock() }
        guard var current = active, current.id == id,
              at.timeIntervalSinceReferenceDate.isFinite else { return nil }
        if !current.tail.isEmpty { current.chunks.append(current.tail) }
        let recording = BufferedRecording(
            id: current.id, mode: current.mode, startedAt: current.startedAt,
            endedAt: max(current.startedAt, at), target: current.target, audioDeviceUID: current.audioDeviceUID,
            chunks: current.chunks, speechDetected: current.speechDetected, byteCount: current.byteCount
        )
        pending.append(recording)
        active = nil
        return recording
    }

    /// Removes only the named recording, keeping unrelated pending work intact.
    ///
    /// Args:
    ///   id: Active or pending recording to cancel.
    /// Returns:
    ///   True if a matching recording was removed.
    @discardableResult
    func cancel(id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let current = active, current.id == id {
            retainedBytes -= current.byteCount
            active = nil
            return true
        }
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return false }
        retainedBytes -= pending.remove(at: index).byteCount
        return true
    }

    /// Transfers the oldest finished segment to the sole downstream processing consumer.
    ///
    /// Returns:
    ///   The oldest segment, or nil when no completed capture is waiting.
    func dequeue() -> BufferedRecording? {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else { return nil }
        let recording = pending.removeFirst()
        retainedBytes -= recording.byteCount
        return recording
    }

    /// Returns lightweight queue state without copying audio or exposing target metadata.
    ///
    /// Returns:
    ///   Current capture ownership, FIFO order, retained bytes, and admission availability.
    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            activeID: active?.id, activeMode: active?.mode, activeStartedAt: active?.startedAt,
            pendingIDs: pending.map(\.id), retainedBytes: retainedBytes,
            canStart: active == nil && pending.count < configuration.maximumSegments
                && retainedBytes < configuration.maximumBytes
        )
    }
}
