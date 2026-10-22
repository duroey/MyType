import Darwin
import Foundation

/// Verifies an existing local runtime without taking ownership of or signalling it.
enum AgentEmbeddingRuntimeInspector {
    struct Launch: Equatable, Sendable {
        let arguments: [String]
        let environment: [String: String]

        /// Requires the same local-only launch contract used by MyType's own runtime.
        ///
        /// Args:
        ///   models: Existing cache selected by the application.
        /// Returns:
        ///   True only for a local serve process using this cache with cloud features disabled.
        func isCompatible(models: URL) -> Bool {
            guard arguments.count == 2, arguments[1] == "serve",
                  environment["OLLAMA_HOST"] == "127.0.0.1:18741",
                  ["1", "true"].contains(environment["OLLAMA_NO_CLOUD"] ?? ""),
                  let path = environment["OLLAMA_MODELS"], path.hasPrefix("/") else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
                == models.resolvingSymlinksInPath().standardizedFileURL
        }
    }

    /// Finds the kernel-verified owner of the fixed local port among same-user Ollama processes.
    ///
    /// Args:
    ///   executable: Detected Ollama executable; no other executable is accepted.
    ///   models: Complete local cache selected by MyType.
    ///   maximumProcesses: Bound on same-user process enumeration.
    ///   maximumDescriptors: Bound on one candidate's open-file metadata.
    ///   maximumArgumentBytes: Bound on native launch metadata, never logged or persisted.
    /// Returns:
    ///   A stable compatible identity, or nil when ownership or local-only policy cannot be proven.
    static func find(executable: URL, models: URL, maximumProcesses: Int,
                     maximumDescriptors: Int, maximumArgumentBytes: Int) -> AgentIndexProcessIdentity? {
        guard (128...16_384).contains(maximumProcesses), (128...16_384).contains(maximumDescriptors),
              (4096...1_048_576).contains(maximumArgumentBytes) else { return nil }
        let expected = executable.resolvingSymlinksInPath().standardizedFileURL.path
        var pids = [Int32](repeating: 0, count: maximumProcesses)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.stride)
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, capacity)
        guard bytes > 0, bytes < capacity else { return nil }
        for pid in pids.prefix(Int(bytes) / MemoryLayout<Int32>.stride) where pid > 0 {
            guard !Task.isCancelled else { return nil }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  String(cString: path) == expected,
                  let identity = AgentIndexProcessIdentity.read(pid: pid), identity.executable == expected,
                  let launch = readLaunch(pid: pid, maximumBytes: maximumArgumentBytes),
                  launch.isCompatible(models: models),
                  hasLocalListener(pid: pid, maximumDescriptors: maximumDescriptors),
                  AgentIndexProcessIdentity.read(pid: pid) == identity else { continue }
            return identity
        }
        return nil
    }

    /// Decodes only the arguments and three required policy values from bounded native metadata.
    ///
    /// Args:
    ///   data: KERN_PROCARGS2 bytes supplied by the operating system or an isolated fixture.
    /// Returns:
    ///   Launch policy without unrelated environment values, or nil for malformed/ambiguous data.
    static func parseLaunch(_ data: Data) -> Launch? {
        guard data.count >= MemoryLayout<Int32>.size else { return nil }
        let argumentCount = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argumentCount == 2 else { return nil }
        let bytes = [UInt8](data)
        var offset = MemoryLayout<Int32>.size
        func nextField() -> ArraySlice<UInt8>? {
            guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0) else { return nil }
            let result = bytes[offset..<end]
            offset = end + 1
            return result
        }
        guard let executable = nextField(), !executable.isEmpty else { return nil }
        while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        var arguments: [String] = []
        for _ in 0..<argumentCount {
            guard let field = nextField(), let argument = String(bytes: field, encoding: .utf8) else { return nil }
            arguments.append(argument)
        }
        let keys = ["OLLAMA_HOST", "OLLAMA_MODELS", "OLLAMA_NO_CLOUD"]
        var environment: [String: String] = [:]
        while offset < bytes.count {
            guard let field = nextField() else { return nil }
            if field.isEmpty { continue }
            for key in keys {
                let prefix = Array((key + "=").utf8)
                guard field.starts(with: prefix) else { continue }
                guard environment[key] == nil,
                      let value = String(bytes: field.dropFirst(prefix.count), encoding: .utf8) else { return nil }
                environment[key] = value
            }
        }
        return Launch(arguments: arguments, environment: environment)
    }

    /// Reads native arguments only for an already matched same-user executable.
    ///
    /// Args:
    ///   pid: Kernel-verified candidate PID.
    ///   maximumBytes: Maximum accepted launch metadata size.
    /// Returns:
    ///   Allowlisted policy values, or nil if the kernel cannot provide a bounded record.
    private static func readLaunch(pid: Int32, maximumBytes: Int) -> Launch? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = maximumBytes
        var buffer = [UInt8](repeating: 0, count: maximumBytes)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0,
              length > 0, length <= maximumBytes else { return nil }
        return parseLaunch(Data(buffer.prefix(length)))
    }

    /// Confirms that this process actually owns an IPv4 loopback listener on the dedicated port.
    ///
    /// Args:
    ///   pid: Candidate whose executable and launch policy have been checked.
    ///   maximumDescriptors: Bound on open-file enumeration.
    /// Returns:
    ///   False for wildcard/public listeners, another port, metadata failure, or an exhausted bound.
    private static func hasLocalListener(pid: Int32, maximumDescriptors: Int) -> Bool {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: maximumDescriptors)
        let capacity = Int32(descriptors.count * MemoryLayout<proc_fdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, capacity)
        guard bytes > 0, bytes < capacity else { return false }
        for descriptor in descriptors.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
            where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_kind == SOCKINFO_TCP, socket.psi.soi_family == AF_INET else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            if tcp.tcpsi_state == TSI_S_LISTEN,
               UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == 18741,
               tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") { return true }
        }
        return false
    }
}
