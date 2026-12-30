import Darwin
import Foundation

/// Some local threads have no per-turn receipt. The desktop sidebar publishes their
/// unread membership, scoped to a signed-in identity and execution host.
struct CodexSidebarReadReceipts {
    struct Scope: Hashable {
        let identity: String
        let host: String
    }

    struct Snapshot {
        let device: dev_t
        let inode: ino_t
        let unread: [Scope: Set<String>]

        private struct Document: Decodable {
            let version: Int
            let unreadByIdentity: [String: [String: [String]]]
        }

        init?(data: Data, device: dev_t, inode: ino_t) {
            guard let value = try? JSONDecoder().decode(Document.self, from: data), value.version == 1 else { return nil }
            var lists: [Scope: Set<String>] = [:]
            for (identity, hosts) in value.unreadByIdentity where !identity.isEmpty {
                for (host, threads) in hosts where host.hasPrefix("local:") && host.count > "local:".count {
                    guard threads.allSatisfy({ UUID(uuidString: $0) != nil }) else { return nil }
                    lists[Scope(identity: identity, host: host)] = Set(threads.map { $0.lowercased() })
                }
            }
            self.device = device
            self.inode = inode
            self.unread = lists
        }
    }

    private struct Observation {
        let turn: String
        let scope: Scope
        let device: dev_t
        let inode: ino_t
    }

    // Keep only the bindings for eligible inbox rows. Never retain the entire sidebar.
    private var observed: [String: Observation] = [:]

    mutating func retain(_ pending: [String: String]) {
        observed = observed.filter { pending[$0.key] == $0.value.turn }
    }

    /// Absence alone proves nothing. Require a positive unread observation for this
    /// exact completion followed by removal from the same still-present local list.
    mutating func consume(_ snapshot: Snapshot?, pending: [String: String]) -> [String: String] {
        let prior = observed
        observed.removeAll(keepingCapacity: true)
        guard let snapshot else { return [:] }
        var read: [String: String] = [:]
        for (thread, turn) in pending where UUID(uuidString: thread) != nil {
            let key = thread.lowercased()
            let matches = snapshot.unread.compactMap { $0.value.contains(key) ? $0.key : nil }
            if matches.count == 1, let scope = matches.first {
                observed[thread] = Observation(turn: turn, scope: scope, device: snapshot.device, inode: snapshot.inode)
            } else if matches.isEmpty, let old = prior[thread], old.turn == turn,
                      old.device == snapshot.device, old.inode == snapshot.inode,
                      snapshot.unread[old.scope] != nil {
                read[thread] = turn
            }
        }
        return read
    }
}
