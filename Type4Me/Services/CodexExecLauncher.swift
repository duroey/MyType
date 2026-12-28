import Darwin
import Foundation
import Security

/// Identifies a live CLI invocation without inspecting prompts, arguments, or the environment.
enum CodexExecLauncher {
    struct FileID: Hashable, Sendable {
        let device: UInt32
        let inode: UInt64

        init(_ file: stat) {
            device = UInt32(bitPattern: file.st_dev)
            inode = file.st_ino
        }

        init(_ file: vnode_fdinfo) {
            device = file.pvi.vi_stat.vst_dev
            inode = file.pvi.vi_stat.vst_ino
        }
    }

    struct Invocation: Sendable {
        let lock: FileID
        let transcript: FileID
        let startedAt: Date
    }

    /// macOS can report -1 for a flock owner. Require one same-user Codex process with
    /// both files open for writing and a verified agent in its launch chain.
    static func isAgentLaunched(_ invocation: Invocation, configuration: AgentNotificationConfiguration) -> Bool {
        var pids = [pid_t](repeating: 0, count: 4096)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, capacity)
        guard bytes > 0, bytes < capacity else { return false }
        var writer: AgentIndexProcessIdentity?
        var name = [CChar](repeating: 0, count: 128)
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride) where pid > 1 {
            guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "codex",
                  let process = AgentIndexProcessIdentity.read(pid: pid), process.executable.hasSuffix("/codex"),
                  Double(process.startMilliseconds) / 1000 <= invocation.startedAt.timeIntervalSince1970,
                  holdsFiles(pid: pid, invocation: invocation) else { continue }
            guard writer == nil else { return false }
            writer = process
        }
        guard let writer, hasAgentParent(writer, configuration: configuration) else { return false }
        return AgentIndexProcessIdentity.read(pid: writer.pid) == writer && holdsFiles(pid: writer.pid, invocation: invocation)
    }

    private static func holdsFiles(pid: pid_t, invocation: Invocation) -> Bool {
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 4096)
        let capacity = Int32(entries.count * MemoryLayout<proc_fdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &entries, capacity)
        guard bytes > 0, bytes < capacity else { return false }
        var targets: Set = [invocation.lock, invocation.transcript]
        guard targets.count == 2 else { return false }
        for entry in entries.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
            where entry.proc_fdtype == PROX_FDTYPE_VNODE {
            var file = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEINFO, &file, size) == size,
                  file.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            targets.remove(FileID(file))
            if targets.isEmpty { return true }
        }
        return false
    }

    /// Only cross shell wrappers. In particular, an editor hosting a user's terminal,
    /// an arbitrary Node/Python process, or a shell on its own is insufficient evidence.
    static func hasAgentParent(
        _ writer: AgentIndexProcessIdentity, configuration: AgentNotificationConfiguration,
        parent: (AgentIndexProcessIdentity) -> AgentIndexProcessIdentity? = parentProcess,
        signedBy: (pid_t, String) -> Bool = matchesTeam
    ) -> Bool {
        var child = writer
        for _ in 0..<6 {
            guard let process = parent(child), process.startMilliseconds <= child.startMilliseconds else { return false }
            let path = process.executable
            let team: String
            switch URL(fileURLWithPath: path).lastPathComponent {
            case "sh", "bash", "zsh", "dash", "fish", "env":
                child = process
                continue
            case "language_server" where path.hasSuffix("/Antigravity.app/Contents/Resources/bin/language_server"), "agy":
                team = configuration.antigravitySigningTeamIdentifier
            case "codex-code-mode-host", "codex":
                team = configuration.codexSigningTeamIdentifier
            case "claude", "claude-code":
                team = configuration.claudeSigningTeamIdentifier
            case "codebuddy":
                team = configuration.workBuddySigningTeamIdentifier
            default:
                return false
            }
            return signedBy(process.pid, team) && parent(child) == process
        }
        return false
    }

    private static func parentProcess(_ child: AgentIndexProcessIdentity) -> AgentIndexProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(child.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec * 1000 + info.pbi_start_tvusec / 1000 == child.startMilliseconds,
              info.pbi_uid == getuid(), info.pbi_ppid > 1 else { return nil }
        let parentPID = pid_t(info.pbi_ppid)
        if info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0 {
            // Stop at an interactive job boundary, including a terminal embedded
            // in an agent. An automated command can itself have a fresh PTY.
            var parent = proc_bsdinfo()
            guard proc_pidinfo(parentPID, PROC_PIDTBSDINFO, 0, &parent, size) == size else { return nil }
            if parent.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0, parent.e_tdev == info.e_tdev,
               parent.pbi_pgid != info.pbi_pgid { return nil }
        }
        return AgentIndexProcessIdentity.read(pid: parentPID)
    }

    private static func matchesTeam(_ pid: pid_t, _ team: String) -> Bool {
        guard team.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return false }
        let expression = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
