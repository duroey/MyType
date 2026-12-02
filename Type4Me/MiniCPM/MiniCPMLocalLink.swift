import Foundation
import Network

/// The Colab output tab connects to this Mac. The notebook kernel never receives the pairing secret.
/// All connections deliver callbacks on the main queue, where the conversation owns this link.
final class MiniCPMLocalLink {
    var onListening: ((String) -> Void)?
    var onPaired: (() -> Void)?
    var onMessage: (([String: Any]) -> Void)?
    var onDisconnect: (() -> Void)?
    var onFailure: (() -> Void)?
    private var listener: NWListener?
    private var peer: NWConnection?
    private var candidates: [ObjectIdentifier: NWConnection] = [:]
    private var token = ""

    func start() throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 2 * 1_024 * 1_024
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let next = try NWListener(using: parameters)
        listener = next
        token = UUID().uuidString
        next.stateUpdateHandler = { [weak self, weak next] state in
            guard let self, let next, self.listener === next else { return }
            switch state {
            case .ready:
                if let port = next.port { self.onListening?("\(port.rawValue).\(self.token)") }
            case .failed:
                self.stop()
                self.onFailure?()
            default: break
            }
        }
        next.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        next.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        guard peer == nil, candidates.count < 4 else { connection.cancel(); return }
        candidates[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.remove(connection)
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak connection] in
            if let self, let connection, self.peer !== connection { self.remove(connection) }
        }
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection else { return }
            guard error == nil, let data, !data.isEmpty,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                self.remove(connection)
                return
            }
            if self.peer === connection {
                self.onMessage?(object)
            } else {
                guard self.candidates[ObjectIdentifier(connection)] != nil, self.peer == nil,
                      object["type"] as? String == "mytype.pair", object["token"] as? String == self.token else {
                    self.remove(connection)
                    return
                }
                self.candidates.removeValue(forKey: ObjectIdentifier(connection))
                self.peer = connection
                self.send(["type": "mytype.paired"])
                self.onPaired?()
            }
            if self.peer === connection { self.receive(connection) }
        }
    }

    func send(_ object: [String: Any]) {
        guard let peer, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let context = NWConnection.ContentContext(identifier: "json",
            metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        peer.send(content: data, contentContext: context, isComplete: true,
                  completion: .contentProcessed { [weak self, weak peer] error in
            if error != nil, let self, let peer { self.remove(peer) }
        })
    }

    private func remove(_ connection: NWConnection) {
        candidates.removeValue(forKey: ObjectIdentifier(connection))
        connection.stateUpdateHandler = nil
        connection.cancel()
        if peer === connection {
            peer = nil
            onDisconnect?()
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let open = Array(candidates.values) + [peer].compactMap { $0 }
        peer = nil
        candidates.removeAll()
        open.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        token = ""
    }
}
