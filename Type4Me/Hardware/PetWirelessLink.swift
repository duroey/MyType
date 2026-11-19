import Foundation
import Network
import Security

extension Notification.Name {
    /// Main-queue notification for a changed pairing, network session or route.
    static let petWirelessConnectionChanged = Notification.Name("MyTypePetWirelessConnectionChanged")
}

/// Owns a single USB-paired Pet session. Capture is opt-in for each individual consumer.
final class PetWirelessLink: @unchecked Sendable {
    static let shared = PetWirelessLink()
    static let selectionKey = "tf_petWirelessSelected"
    static var isSelected: Bool {
        HardwareCompanionInputConfiguration.isEnabled() && UserDefaults.standard.bool(forKey: selectionKey)
    }

    enum Status { case off, unpaired, waiting, connected, unavailable }
    enum EndReason: String {
        case configurationChanged, pairingChanged, listenerFailed, connectionFailed, connectionCancelled
        case pongTimeout, writeStalled, writeFailed, invalidHeader, readFailed, peerEOF, emptyRead
    }
    /// First cause only; contains neither an endpoint nor payloads from the device.
    struct SessionEnd {
        let reason: EndReason
        let errorDomain: String
        let errorCode: Int
        let durationMS: Int
        let sincePongMS: Int
    }
    typealias Receiver = (Data, CapturedAudioFrameTiming?) -> Void
    private struct MicrophoneBlock {
        let captured: UInt64
        let data: Data
        let timing: CapturedAudioFrameTiming?
        let arrived: TimeInterval
    }
    private struct Subscriber {
        let kind: PetWirelessProtocol.Kind
        let receive: Receiver
        let disconnected: () -> Void
        let barrierGeneration: UInt64
        var minimumCaptureUS: UInt64?
        var recording: PetWirelessPCMContinuity?
        var pendingAudio: MicrophoneBlock?
        var lastAudioAt: TimeInterval = 0
    }
    private typealias Wire = PetWirelessProtocol
    private typealias Transport = PetWirelessProtocol.Transport
    private let queue = DispatchQueue(label: "com.mytype.pet.wireless", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let port: NWEndpoint.Port
    private let loopbackOnly: Bool
    private let keyProvider: (String) throws -> Data?
    private var status: Status = .off
    private var enabled = false
    private var pairedID: String?
    private var listener: NWListener?
    private var candidates: [ObjectIdentifier: NWConnection] = [:]
    private var peer: NWConnection?
    private var waitingError: NWError?
    private var subscribers: [UUID: Subscriber] = [:]
    private var heartbeat: DispatchSourceTimer?
    private var clock = PetWirelessClock()
    private var connectedAt: TimeInterval = 0
    private var lastPingAt: TimeInterval = 0
    private var lastReceivedAt: TimeInterval = 0
    private var epoch: UInt64 = 0
    private var sessionSerial: UInt64 = 0
    private var endedSession: SessionEnd?
    private var lastDeviceUptimeUS: UInt64?
    private var writeInFlight: (kind: Wire.Kind, startedAt: TimeInterval)?
    private var subscriptionsPending = false
    private var statePending = false
    private var probePending = false
    private var probeWake: DispatchWorkItem?
    private var subscriptionGeneration: UInt64 = 0
    private var sentSubscriptionGeneration: UInt64 = 0
    private var featuresPending = false
    private var featuresRequested = false
    private var receivedDiagnostics = false
    private var jpegAssembler = PetWirelessJPEGAssembler()
    private var rebindGeneration: UInt64 = 0
    private var snapshot = HardwareCompanionSnapshot.resting.withoutEvent
    private var occurrences = HardwareCompanionEventBuffer()
    private var revision: UInt32 = 0
    private var sequence: UInt32 = 0
    private var lastReport: HardwareCompanionSnapshot?
    private var hasRemoteReply = false
    /// A live control connection can outlast its microphone. Bound silent recording startup/stalls.
    private static let microphoneTimeout: TimeInterval = 2
    /// An established recording may catch up the firmware's finite real-sample backlog.
    private static let microphoneRecoveryTimeout: TimeInterval = 3
    /// Give a potentially delayed DMA interrupt two block periods to be disambiguated.
    private static let successorWait: TimeInterval = 0.020
    private static let pskAES128GCM = tls_ciphersuite_t(rawValue: 0x00A8)!

    /// Configures an isolated endpoint. Device-free transport tests bind only to loopback.
    init(port: NWEndpoint.Port = NWEndpoint.Port(rawValue: PetWirelessProtocol.port)!,
         loopbackOnly: Bool = false, keyProvider: @escaping (String) throws -> Data? = PetWirelessPairing.readKey) {
        self.port = port
        self.loopbackOnly = loopbackOnly
        self.keyProvider = keyProvider
        queue.setSpecific(key: queueKey, value: true)
    }

    /// Accesses queue-owned values without deadlocking a subscription callback.
    private func onQueue<T>(_ action: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return action() }
        return queue.sync(execute: action)
    }

    var connectionStatus: Status { onQueue { status } }
    var isConnected: Bool { connectionStatus == .connected }
    var sourceIdentity: String? { onQueue { hasRemoteReply ? pairedID : nil } }
    var connectionGeneration: UInt64 { onQueue { epoch } }
    var lastSessionEnd: SessionEnd? { onQueue { endedSession } }
    var listeningPort: NWEndpoint.Port? {
        onQueue {
            guard let port = listener?.port, port != .any else { return nil }
            return port
        }
    }

    /// Selects a route and retains short-lived events only while the paired Pet is present.
    func update(snapshot: HardwareCompanionSnapshot, enabled: Bool, pairedID: String?) {
        queue.async { [self] in
            if self.enabled != enabled || self.pairedID != pairedID {
                if self.pairedID != pairedID { lastDeviceUptimeUS = nil }
                self.enabled = enabled
                self.pairedID = pairedID
                stopListener(reason: .configurationChanged)
                if enabled { listen() } else { setStatus(.off) }
            }
            let latest = snapshot.withoutEvent
            let changed = self.snapshot != latest
            self.snapshot = latest
            guard hasRemoteReply else { return }
            let before = occurrences.newestOrdinal
            occurrences.append(snapshot.activity, now: ProcessInfo.processInfo.systemUptime)
            if changed || before != occurrences.newestOrdinal { transmitState() }
        }
    }

    /// Reloads credentials even when a repaired pairing uses the previously selected board ID.
    func pairingDidComplete(for deviceID: String) {
        queue.async { [self] in
            guard enabled, pairedID == deviceID else { return }
            stopListener(reason: .pairingChanged)
            listen()
        }
    }

    /// Uses the single TLS 1.2 PSK suite supported by both the Mac and firmware.
    static func parameters(key: Data, loopbackOnly: Bool = false) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_append_tls_ciphersuite(options, pskAES128GCM)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Wire.identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        if loopbackOnly { params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any) }
        return params
    }

    /// Loads the paired device's secret only when the selected route changes or is retried.
    private func listen() {
        guard enabled, let pairedID else { setStatus(.unpaired); return }
        do {
            guard let key = try keyProvider(pairedID), key.count == Wire.secretBytes else {
                setStatus(.unpaired)
                return
            }
            let server = try NWListener(using: Self.parameters(key: key, loopbackOnly: loopbackOnly), on: port)
            listener = server
            server.newConnectionHandler = { [weak self, weak server] connection in
                guard let self, let server, self.listener === server else { connection.cancel(); return }
                self.accept(connection)
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready: if self.peer == nil { self.setStatus(.waiting) }
                case .waiting: if self.peer == nil { self.setStatus(.unavailable) }
                case .failed(let error):
                    self.stopListener(reason: .listenerFailed, error: error)
                    self.retryListener()
                default: break
                }
            }
            setStatus(.waiting)
            server.start(queue: queue)
        } catch {
            retryListener()
        }
    }

    /// Reopens after a port or local credential store becomes available.
    private func retryListener() {
        setStatus(.unavailable)
        let generation = rebindGeneration
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.enabled, self.rebindGeneration == generation, self.listener == nil else { return }
            self.listen()
        }
    }

    /// Limits incomplete handshakes. Unauthenticated clients cannot evict an active Pet.
    private func accept(_ connection: NWConnection) {
        guard peer == nil, candidates.count < 4 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        candidates[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                if self.peer === connection { self.waitingError = nil; return }
                guard self.candidates.removeValue(forKey: id) != nil,
                      let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == Self.pskAES128GCM,
                      self.enabled, self.peer == nil else { connection.cancel(); return }
                self.openSession(connection)
            case .failed(let error):
                self.candidates.removeValue(forKey: id)
                if self.peer === connection { self.closeSession(reason: .connectionFailed, error: error) }
            case .cancelled:
                self.candidates.removeValue(forKey: id)
                if self.peer === connection { self.closeSession(reason: .connectionCancelled) }
            case .waiting(let error):
                if self.peer === connection { self.waitingError = error }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Transport.peerTimeout) { [weak self] in
            self?.candidates.removeValue(forKey: id)?.cancel()
        }
    }

    /// Requires a matching clock echo before declaring the asynchronous stream usable.
    private func openSession(_ connection: NWConnection) {
        peer = connection
        waitingError = nil
        sessionSerial &+= 1
        connectedAt = ProcessInfo.processInfo.systemUptime
        lastReceivedAt = connectedAt
        lastPingAt = 0
        clock = PetWirelessClock()
        lastReport = nil
        occurrences.discardPending()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: HardwareCompanionConfiguration.heartbeatSeconds)
        timer.setEventHandler { [weak self] in self?.tick() }
        heartbeat = timer
        timer.resume()
        readHeader(connection)
    }

    /// Sends an unchanged state heartbeat and independently checks the return path.
    private func tick() {
        guard peer != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let writeInFlight, now - writeInFlight.startedAt >= Transport.writeTimeout {
            closeSession(reason: .writeStalled, error: waitingError)
            return
        }
        guard now - (clock.lastReply ?? connectedAt) < Transport.peerTimeout else {
            closeSession(reason: .pongTimeout, error: waitingError)
            return
        }
        for (id, sink) in subscribers where sink.recording != nil {
            if let block = sink.pendingAudio, now - block.arrived >= Self.successorWait {
                flushAudio(id)
            }
            let timeout = (sink.recording?.receivedPackets ?? 0) > 0
                ? Self.microphoneRecoveryTimeout : Self.microphoneTimeout
            if now - sink.lastAudioAt >= timeout { interruptRecording(id, reason: "noSamples") }
        }
        if now - lastPingAt >= Transport.probeInterval { probePending = true }
        transmitState()
    }

    /// Coalesces ordinary state while retaining distinct semantic events in the bounded log.
    private func transmitState() {
        statePending = true
        drainWrites()
    }

    /// Preserves state, occurrence and heartbeat counters across ordinary reconnects.
    private func snapshotBody(_ report: HardwareCompanionSnapshot) -> Data {
        if lastReport != report { revision &+= 1; lastReport = report }
        sequence &+= 1
        return Data(report.featureReport(enabled: true, stateRevision: revision, heartbeatSequence: sequence))
    }

    /// Submits one bounded control record; bursts replace unsent state and subscription masks.
    /// Events stay in their existing finite log until a successful write, never in an unbounded
    /// Data queue. A stalled actual write has its own deadline even if incoming PONGs continue.
    private func drainWrites() {
        guard let peer, writeInFlight == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let kind: Wire.Kind, body: Data
        var deliveredEvent: UInt64?
        if subscriptionsPending {
            subscriptionsPending = false
            sentSubscriptionGeneration = subscriptionGeneration
            let mask = subscribers.values.reduce(UInt8(0)) { $0 | ($1.kind == .jpeg ? 1 : 2) }
            kind = .subscriptions
            body = Data([mask])
        } else if featuresPending {
            featuresPending = false
            featuresRequested = true
            kind = .ping
            body = Wire.featureProbe
        } else if probePending, now - lastPingAt >= Transport.minimumProbeSpacing {
            probePending = false
            probeWake?.cancel()
            probeWake = nil
            lastPingAt = now
            kind = .ping
            body = clock.ping(at: now, barrier: sentSubscriptionGeneration)
        } else {
            scheduleProbeWake(at: now)
            if let event = occurrences.pending(after: 0, now: now, limit: 1).first {
                deliveredEvent = event.ordinal
                kind = .state
                body = snapshotBody(snapshot.withActivity(snapshot.activity?.carrying(event.activity) ?? event.activity))
            } else if statePending {
                statePending = false
                kind = .state
                body = snapshotBody(snapshot)
            } else { return }
        }
        writeInFlight = (kind, now)
        peer.send(content: Wire.frame(kind, body), completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, self.peer === peer else { return }
            if let error { self.closeSession(reason: .writeFailed, error: error); return }
            self.writeInFlight = nil
            if let deliveredEvent { self.occurrences.acknowledge(through: deliveredEvent) }
            self.drainWrites()
        })
    }

    /// Coalesces rapid barrier requests without letting them evict every unexpired probe.
    /// Args: now: Monotonic time on the link queue.
    private func scheduleProbeWake(at now: TimeInterval) {
        guard probePending, probeWake == nil else { return }
        let session = sessionSerial
        let wake = DispatchWorkItem { [weak self] in
            guard let self, self.sessionSerial == session, self.peer != nil else { return }
            self.probeWake = nil
            self.drainWrites()
        }
        probeWake = wake
        queue.asyncAfter(deadline: .now() + max(0, Transport.minimumProbeSpacing - (now - lastPingAt)), execute: wake)
    }

    /// Reads a fixed-size header before accepting any length supplied by the peer.
    private func readHeader(_ connection: NWConnection) {
        readExact(Wire.headerSize, from: connection) { [weak self] bytes in
            guard let self else { return }
            guard let (kind, count) = Wire.incomingHeader(bytes) else {
                self.closeSession(reason: .invalidHeader)
                return
            }
            self.readExact(count, from: connection) { [weak self] body in
                guard let self else { return }
                self.consume(kind, body)
                if self.peer === connection { self.readHeader(connection) }
            }
        }
    }

    /// A truncated record is discarded with its entire session.
    private func readExact(_ count: Int, from connection: NWConnection, deliver: @escaping (Data) -> Void) {
        var result = Data()
        result.reserveCapacity(count)
        func readPart() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: min(32 * 1024, count - result.count)) {
                [weak self, weak connection] data, _, eof, error in
                guard let self, let connection, self.peer === connection else { return }
                if let error { self.closeSession(reason: .readFailed, error: error); return }
                guard let data, !data.isEmpty else {
                    self.closeSession(reason: eof ? .peerEOF : .emptyRead)
                    return
                }
                self.lastReceivedAt = ProcessInfo.processInfo.systemUptime
                result.append(data)
                if result.count == count { deliver(result) }
                if eof {
                    if self.peer === connection { self.closeSession(reason: .peerEOF) }
                } else if result.count < count { readPart() }
            }
        }
        readPart()
    }

    /// Dispatches only the media explicitly requested by a live consumer.
    private func consume(_ kind: Wire.Kind, _ body: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        if kind == .pong {
            // Legacy firmware echoes the feature request as an ordinary PONG. It is neither
            // a clock sample nor a post-subscription permission barrier.
            guard body.prefix(8) != Wire.featureProbe else { return }
            guard clock.pong(body, now: now) else { return }
            let barrier = Wire.readTime(body.suffix(8))
            guard barrier > 0, barrier <= UInt64(Int64.max) else { return }
            for id in Array(subscribers.keys) where subscribers[id]?.minimumCaptureUS == nil {
                if let sink = subscribers[id], sink.barrierGeneration <= clock.lastReplyBarrier {
                    subscribers[id]?.minimumCaptureUS = barrier
                }
            }
            if !hasRemoteReply {
                let regressed = lastDeviceUptimeUS.map { barrier < $0 ? "true" : "false" } ?? "unknown"
                DebugFileLogger.log("pet wireless session connected session=\(sessionSerial) " +
                    "deviceUptimeMS=\(barrier / 1_000) deviceClockRegressed=\(regressed)")
                lastDeviceUptimeUS = barrier
                hasRemoteReply = true
                epoch &+= 1
                featuresPending = true
                setStatus(.connected)
                sendSubscriptions()
            } else {
                lastDeviceUptimeUS = max(lastDeviceUptimeUS ?? 0, barrier)
            }
            return
        }
        guard hasRemoteReply else { return }
        if kind == .diagnostics {
            guard featuresRequested, !receivedDiagnostics, PetWirelessSessionReport(body) != nil else { return }
            receivedDiagnostics = true
            PetWirelessSessionReport.log(body)
            return
        }
        if kind == .jpegChunk {
            guard featuresRequested, subscribers.values.contains(where: { $0.kind == .jpeg }) else { return }
            // Reassembly precedes the same per-consumer barrier and source-clock validation
            // used for original JPEGs. No camera lease means no accumulation of image bytes.
            if let complete = jpegAssembler.consume(body) { consume(.jpeg, complete) }
            return
        }
        guard kind == .jpeg || kind == .pcm else { return }
        let captured = Wire.readTime(body)
        let sinks = subscribers.filter { _, sink in
            guard sink.kind == kind, let minimum = sink.minimumCaptureUS else { return false }
            return captured >= minimum
        }
        guard !sinks.isEmpty else { return }
        let data = Data(body.dropFirst(8))
        for (id, sink) in sinks {
            guard subscribers[id] != nil else { continue }
            let timing: CapturedAudioFrameTiming?
            let maximumAge = sink.recording == nil ? 1 : PetWirelessPCMQueue.recoveryWindow
            switch clock.deliveryTime(captured, now: now, maximumAge: maximumAge) {
            case .invalid: continue
            case .uncorrelated: timing = nil
            case .captured(let value): timing = value
            }
            if sink.recording != nil {
                if let held = sink.pendingAudio {
                    if captured == held.captured { continue }
                    guard captured > held.captured else { interruptRecording(id, reason: "backwardsClock"); continue }
                    flushAudio(id, successor: captured)
                }
                deliverAudio(MicrophoneBlock(captured: captured, data: data, timing: timing, arrived: now), to: id)
            } else {
                sink.receive(data, timing)
            }
        }
    }

    /// Resolves the one ambiguous timestamp before releasing a lease or delivering its successor.
    private func flushAudio(_ id: UUID, successor: UInt64? = nil) {
        guard let held = subscribers[id]?.pendingAudio else { return }
        subscribers[id]?.pendingAudio = nil
        deliverAudio(held, to: id, successor: successor, finalize: true)
    }

    /// Keeps the order of real samples and marks any confirmed padding as untimed.
    /// Args: block: Real device samples. id: Recording lease. successor: Next sample clock if known.
    ///   finalize: Resolve the last packet when the input stalls or the caller stops recording.
    private func deliverAudio(_ block: MicrophoneBlock, to id: UUID, successor: UInt64? = nil, finalize: Bool = false) {
        guard let sink = subscribers[id], var recording = sink.recording else { return }
        let delivery = recording.accept(captured: block.captured, sampleCount: block.data.count / MemoryLayout<Int16>.size,
                                        successorUS: successor, finalize: finalize)
        subscribers[id]?.recording = recording
        switch delivery {
        case .duplicate: return
        case .interrupted: interruptRecording(id, reason: "sampleGap")
        case .awaitSuccessor:
            subscribers[id]?.pendingAudio = block
            subscribers[id]?.lastAudioAt = block.arrived
        case .deliver(let missingSamples):
            subscribers[id]?.lastAudioAt = block.arrived
            if missingSamples > 0 {
                sink.receive(Data(repeating: 0, count: missingSamples * MemoryLayout<Int16>.size), nil)
                guard subscribers[id] != nil else { return }
            }
            sink.receive(block.data, block.timing)
        }
    }

    /// Removes only a recording that lost too much speech; camera and level monitoring continue.
    /// Args: id: Lease on this connection. reason: Non-identifying failure category.
    private func interruptRecording(_ id: UUID, reason: String) {
        guard let removed = subscribers.removeValue(forKey: id) else { return }
        logRecording(removed, reason: reason)
        sendSubscriptions()
        removed.disconnected()
    }

    /// Records sample counts for troubleshooting without retaining any audio.
    private func logRecording(_ sink: Subscriber, reason: String) {
        guard let record = sink.recording else { return }
        DebugFileLogger.log("pet wireless recording end reason=\(reason) packets=\(record.receivedPackets) missingSamples=\(record.missingSamples) offsetUS=\(record.lastOffsetUS)")
    }

    /// Subscribes a recording that must keep missing samples in their real place in time.
    func subscribeMicrophone(_ receive: @escaping Receiver, disconnected: @escaping () -> Void) -> UUID? {
        subscribe(.pcm, recording: PetWirelessPCMContinuity(), receive: receive, disconnected: disconnected)
    }

    /// Delivers only actual microphone samples to the level meter, including after missing blocks.
    func subscribeMicrophoneLevels(_ receive: @escaping Receiver, disconnected: @escaping () -> Void) -> UUID? {
        subscribe(.pcm, receive: receive, disconnected: disconnected)
    }

    /// Receives complete, bounded JPEGs on the link queue. Consumers enqueue their own work.
    func subscribeCamera(_ receive: @escaping Receiver, disconnected: @escaping () -> Void) -> UUID? {
        subscribe(.jpeg, receive: receive, disconnected: disconnected)
    }

    /// Creates a consumer that waits for a probe sent after its subscription control record.
    /// Args: kind: Requested media. recording: Optional continuity policy. receive: Data callback.
    ///   disconnected: Called exactly once if this lease loses its session or recording continuity.
    /// Returns: A lease only for the currently authenticated session.
    private func subscribe(_ kind: Wire.Kind, recording: PetWirelessPCMContinuity? = nil,
                           receive: @escaping Receiver, disconnected: @escaping () -> Void) -> UUID? {
        onQueue {
            guard hasRemoteReply else { return nil }
            if kind == .jpeg, !subscribers.values.contains(where: { $0.kind == .jpeg }) { jpegAssembler.reset() }
            subscriptionGeneration &+= 1
            let id = UUID()
            subscribers[id] = Subscriber(kind: kind, receive: receive, disconnected: disconnected,
                                         barrierGeneration: subscriptionGeneration, recording: recording,
                                         lastAudioAt: ProcessInfo.processInfo.systemUptime)
            // This requests a future send. It does not register a probe while an earlier
            // control write is still pending, nor accept an echo sent before this lease.
            probePending = true
            sendSubscriptions()
            return id
        }
    }

    /// Releases just this subscriber, allowing a preview and dictation to overlap.
    func unsubscribe(_ id: UUID) {
        onQueue {
            flushAudio(id)
            if let removed = subscribers.removeValue(forKey: id) {
                logRecording(removed, reason: "released")
                if removed.kind == .jpeg, !subscribers.values.contains(where: { $0.kind == .jpeg }) {
                    jpegAssembler.reset()
                }
                sendSubscriptions()
            }
        }
    }

    /// Derives both capture bits from current subscriptions after every ownership change.
    private func sendSubscriptions() {
        subscriptionsPending = true
        drainWrites()
    }

    /// Records the first cause and invalidates owners before invoking any disconnect callback.
    /// Args: reason: Fixed non-identifying category. error: Network.framework domain and code only.
    private func closeSession(reason: EndReason, error: NWError? = nil) {
        if peer != nil { recordSessionEnd(reason: reason, error: error) }
        heartbeat?.cancel()
        heartbeat = nil
        probeWake?.cancel()
        probeWake = nil
        let previous = peer
        peer = nil
        previous?.cancel()
        waitingError = nil
        writeInFlight = nil
        subscriptionsPending = false
        statePending = false
        probePending = false
        subscriptionGeneration = 0
        sentSubscriptionGeneration = 0
        featuresPending = false
        featuresRequested = false
        receivedDiagnostics = false
        jpegAssembler.reset()
        let old = Array(subscribers.values)
        subscribers.removeAll()
        if hasRemoteReply { epoch &+= 1 }
        hasRemoteReply = false
        occurrences.discardPending()
        setStatus(enabled ? .waiting : .off)
        for sink in old {
            logRecording(sink, reason: "connectionEnded")
            sink.disconnected()
        }
    }

    /// Writes only transport metadata; neither endpoints, credentials nor sensor content is logged.
    /// Args: reason: First terminal decision. error: Optional underlying network failure.
    private func recordSessionEnd(reason: EndReason, error: NWError?) {
        let now = ProcessInfo.processInfo.systemUptime
        let domain: String, code: Int
        switch error {
        case .posix(let value): domain = "posix"; code = Int(value.rawValue)
        case .dns(let value): domain = "dns"; code = Int(value)
        case .tls(let value): domain = "tls"; code = Int(value)
        case nil: domain = "none"; code = 0
        case .some(let value):
            // New OS error families still have a numeric NSError identity. Never log userInfo
            // or localizedDescription, which may embed addresses or other connection details.
            let identity = value as NSError
            domain = identity.domain
            code = identity.code
        }
        let summary = SessionEnd(reason: reason, errorDomain: domain, errorCode: code,
            durationMS: Int(max(0, now - connectedAt) * 1_000),
            sincePongMS: clock.lastReply.map { Int(max(0, now - $0) * 1_000) } ?? -1)
        endedSession = summary
        DebugFileLogger.log("pet wireless session end session=\(sessionSerial) reason=\(reason.rawValue) " +
            "nwDomain=\(domain) nwCode=\(code) durationMS=\(summary.durationMS) sincePongMS=\(summary.sincePongMS) " +
            "sinceReceiveMS=\(Int(max(0, now - lastReceivedAt) * 1_000)) " +
            "writeKind=\(writeInFlight?.kind.rawValue ?? 0) " +
            "writeAgeMS=\(writeInFlight.map { Int(max(0, now - $0.startedAt) * 1_000) } ?? 0) " +
            "probes=\(clock.outstandingProbeCount) subscribers=\(subscribers.count)")
    }

    /// Stops both listener and active ownership, retaining the initiating close reason.
    /// Args: reason: User/configuration or listener failure category. error: Optional listener error.
    private func stopListener(reason: EndReason, error: NWError? = nil) {
        rebindGeneration &+= 1
        let server = listener
        listener = nil
        server?.cancel()
        for candidate in candidates.values { candidate.cancel() }
        candidates.removeAll()
        closeSession(reason: reason, error: error)
    }

    /// Announces a route transition on the application's existing reconciliation queue.
    private func setStatus(_ new: Status) {
        guard status != new else { return }
        status = new
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .petWirelessConnectionChanged, object: self)
        }
    }
}
