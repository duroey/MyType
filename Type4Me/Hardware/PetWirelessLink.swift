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
        var minimumCaptureUS: UInt64?
        var recording: PetWirelessPCMContinuity?
        var pendingAudio: MicrophoneBlock?
        var lastAudioAt: TimeInterval = 0
    }
    private typealias Wire = PetWirelessProtocol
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
    private var subscribers: [UUID: Subscriber] = [:]
    private var heartbeat: DispatchSourceTimer?
    private var clock = PetWirelessClock()
    private var connectedAt: TimeInterval = 0
    private var lastPingAt: TimeInterval = 0
    private var epoch: UInt64 = 0
    private var outstanding = 0
    private var rebindGeneration: UInt64 = 0
    private var snapshot = HardwareCompanionSnapshot.resting.withoutEvent
    private var occurrences = HardwareCompanionEventBuffer()
    private var revision: UInt32 = 0
    private var sequence: UInt32 = 0
    private var lastReport: HardwareCompanionSnapshot?
    private var hasRemoteReply = false
    private static let peerTimeout: TimeInterval = 5
    /// A live control connection can outlast its microphone. Bound silent recording startup/stalls.
    private static let microphoneTimeout: TimeInterval = 2
    /// Give a potentially delayed DMA interrupt two block periods to be disambiguated.
    private static let successorWait: TimeInterval = 0.020
    private static let maximumPendingWrites = 12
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
                self.enabled = enabled
                self.pairedID = pairedID
                stopListener()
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
            stopListener()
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
                case .failed: self.stopListener(); self.retryListener()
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
                guard self.candidates.removeValue(forKey: id) != nil,
                      let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == Self.pskAES128GCM,
                      self.enabled, self.peer == nil else { connection.cancel(); return }
                self.openSession(connection)
            case .failed, .cancelled:
                self.candidates.removeValue(forKey: id)
                if self.peer === connection { self.closeSession() }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.peerTimeout) { [weak self] in
            self?.candidates.removeValue(forKey: id)?.cancel()
        }
    }

    /// Requires a matching clock echo before declaring the asynchronous stream usable.
    private func openSession(_ connection: NWConnection) {
        peer = connection
        connectedAt = ProcessInfo.processInfo.systemUptime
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
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (clock.lastReply ?? connectedAt) < Self.peerTimeout else { closeSession(); return }
        for (id, sink) in subscribers where sink.recording != nil {
            if let block = sink.pendingAudio, now - block.arrived >= Self.successorWait {
                flushAudio(id)
            }
            if now - sink.lastAudioAt >= Self.microphoneTimeout { interruptRecording(id, reason: "noSamples") }
        }
        transmitState()
        if now - lastPingAt >= 1 {
            sendPing(at: now)
        }
    }

    /// A returned echo is also an ordered boundary after any earlier media on this TCP stream.
    private func sendPing(at now: TimeInterval) {
        lastPingAt = now
        send(.ping, clock.ping(at: now))
    }

    /// Sends events individually using the same ID1 payload as the USB writer.
    private func transmitState() {
        let events = occurrences.pending(after: 0, now: ProcessInfo.processInfo.systemUptime)
        if events.isEmpty { sendSnapshot(snapshot) }
        for event in events where peer != nil {
            sendSnapshot(snapshot.withActivity(snapshot.activity?.carrying(event.activity)))
            occurrences.acknowledge(through: event.ordinal)
        }
    }

    /// Preserves state, occurrence and heartbeat counters across ordinary reconnects.
    private func sendSnapshot(_ report: HardwareCompanionSnapshot) {
        if lastReport != report { revision &+= 1; lastReport = report }
        sequence &+= 1
        send(.state, Data(report.featureReport(enabled: true, stateRevision: revision, heartbeatSequence: sequence)))
    }

    /// Bounds queued writes if the device stalls while its socket still appears connected.
    private func send(_ kind: Wire.Kind, _ body: Data) {
        guard let peer else { return }
        guard outstanding < Self.maximumPendingWrites else { closeSession(); return }
        outstanding += 1
        peer.send(content: Wire.frame(kind, body), completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, self.peer === peer else { return }
            self.outstanding -= 1
            if error != nil { self.closeSession() }
        })
    }

    /// Reads a fixed-size header before accepting any length supplied by the peer.
    private func readHeader(_ connection: NWConnection) {
        readExact(Wire.headerSize, from: connection) { [weak self] bytes in
            guard let self else { return }
            guard let (kind, count) = Wire.incomingHeader(bytes) else { self.closeSession(); return }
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
                guard error == nil, let data, !data.isEmpty else { self.closeSession(); return }
                result.append(data)
                if result.count == count { deliver(result) }
                if eof {
                    if self.peer === connection { self.closeSession() }
                } else if result.count < count { readPart() }
            }
        }
        readPart()
    }

    /// Dispatches only the media explicitly requested by a live consumer.
    private func consume(_ kind: Wire.Kind, _ body: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        if kind == .pong {
            guard clock.pong(body, now: now) else { return }
            let barrier = Wire.readTime(body.suffix(8))
            guard barrier > 0 else { return }
            for id in Array(subscribers.keys) where subscribers[id]?.minimumCaptureUS == nil {
                subscribers[id]?.minimumCaptureUS = barrier
            }
            if !hasRemoteReply {
                hasRemoteReply = true
                epoch &+= 1
                setStatus(.connected)
                sendSubscriptions()
            }
            return
        }
        guard hasRemoteReply else { return }
        let captured = Wire.readTime(body)
        let sinks = subscribers.filter { _, sink in
            guard sink.kind == kind, let minimum = sink.minimumCaptureUS else { return false }
            return captured >= minimum
        }
        guard !sinks.isEmpty else { return }
        let timing: CapturedAudioFrameTiming?
        switch clock.deliveryTime(captured, now: now) {
        case .invalid: return
        case .uncorrelated: timing = nil
        case .captured(let value): timing = value
        }
        let data = Data(body.dropFirst(8))
        for (id, sink) in sinks {
            guard subscribers[id] != nil else { continue }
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

    private func subscribe(_ kind: Wire.Kind, recording: PetWirelessPCMContinuity? = nil,
                           receive: @escaping Receiver, disconnected: @escaping () -> Void) -> UUID? {
        onQueue {
            guard hasRemoteReply else { return nil }
            let id = UUID()
            subscribers[id] = Subscriber(kind: kind, receive: receive, disconnected: disconnected,
                                         recording: recording, lastAudioAt: ProcessInfo.processInfo.systemUptime)
            sendSubscriptions()
            // In-flight bytes from a previous subscription must never enter a new recording.
            sendPing(at: ProcessInfo.processInfo.systemUptime)
            return id
        }
    }

    /// Releases just this subscriber, allowing a preview and dictation to overlap.
    func unsubscribe(_ id: UUID) {
        onQueue {
            flushAudio(id)
            if let removed = subscribers.removeValue(forKey: id) {
                logRecording(removed, reason: "released")
                sendSubscriptions()
            }
        }
    }

    /// Derives both capture bits from current subscriptions after every ownership change.
    private func sendSubscriptions() {
        let mask = subscribers.values.reduce(UInt8(0)) { $0 | ($1.kind == .jpeg ? 1 : 2) }
        send(.subscriptions, Data([mask]))
    }

    /// Invalidates capture owners before invoking any disconnect callback.
    private func closeSession() {
        heartbeat?.cancel()
        heartbeat = nil
        let previous = peer
        peer = nil
        previous?.cancel()
        outstanding = 0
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

    private func stopListener() {
        rebindGeneration &+= 1
        let server = listener
        listener = nil
        server?.cancel()
        for candidate in candidates.values { candidate.cancel() }
        candidates.removeAll()
        closeSession()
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
