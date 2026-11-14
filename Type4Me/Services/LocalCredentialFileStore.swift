import Darwin
import Foundation

/// Stores private credential bytes without consulting the system Keychain.
struct LocalCredentialFileStore: Sendable {
    struct Configuration: Sendable {
        var maximumItemBytes = 1_048_576
        var maximumFileNameBytes = 255
    }

    enum StoreError: Error, Equatable, LocalizedError {
        case unsafeDirectory, unsafeFile, invalidName, itemTooLarge

        var errorDescription: String? {
            switch self {
            case .unsafeDirectory, .unsafeFile:
                return L("本地凭据文件的位置或权限异常，已停止读取和保存。", "The local credential location or permissions are unsafe. Reading and saving stopped.")
            case .invalidName:
                return L("本地凭据标识无效。", "The local credential identifier is invalid.")
            case .itemTooLarge:
                return L("本地凭据文件超过大小限制。", "The local credential file exceeds its size limit.")
            }
        }
    }

    let directory: URL
    var configuration = Configuration()

    /// Reads one namespace/account item; only a genuinely absent file returns nil.
    ///
    /// Args:
    ///   namespace: Logical service name retained for compatibility with existing accounts.
    ///   account: Credential account within that namespace.
    /// Returns:
    ///   Stored bytes, or nil when no local item exists.
    /// Throws:
    ///   Unsafe-path, size, permission, and I/O errors without treating them as absence.
    func load(namespace: String, account: String) throws -> Data? {
        try readFile(named: itemFileName(namespace: namespace, account: account))
    }

    /// Atomically replaces one private item, with mode 0600 from temporary-file creation.
    ///
    /// Args:
    ///   data: Bytes to persist; they are protected by account permissions, not encryption.
    ///   namespace: Logical service name.
    ///   account: Credential account.
    /// Throws:
    ///   Unsafe-path, size, permission, and I/O errors.
    func save(_ data: Data, namespace: String, account: String) throws {
        try writeFile(data, named: itemFileName(namespace: namespace, account: account))
    }

    /// Deletes only one local item; it never changes a system Keychain entry.
    ///
    /// Args:
    ///   namespace: Logical service name.
    ///   account: Credential account.
    /// Throws:
    ///   Unsafe-path, permission, and I/O errors; missing items are already deleted.
    func delete(namespace: String, account: String) throws {
        try deleteFile(named: itemFileName(namespace: namespace, account: account))
    }

    /// Checks local item presence without reading its credential bytes.
    ///
    /// Args:
    ///   namespace: Logical service name.
    ///   account: Credential account.
    /// Returns:
    ///   Whether an owned regular item exists in this local store.
    /// Throws:
    ///   Unsafe-path and I/O errors, which must not be represented as absence.
    func contains(namespace: String, account: String) throws -> Bool {
        let name = try itemFileName(namespace: namespace, account: account)
        return try containsFile(named: name)
    }

    /// Checks a fixed managed file without reading bytes or following its destination.
    ///
    /// Args:
    ///   name: One filename component inside the private directory.
    ///   restrictDirectoryPermissions: Whether an existing directory's permissions may be repaired.
    /// Returns:
    ///   Whether an owned regular file exists.
    /// Throws:
    ///   Unsafe-path and I/O errors instead of representing them as absence.
    func containsFile(named name: String, restrictDirectoryPermissions: Bool = true) throws -> Bool {
        try validateName(name)
        guard let directoryFD = try openDirectory(create: false, restrictPermissions: restrictDirectoryPermissions) else {
            return false
        }
        defer { Darwin.close(directoryFD) }
        var info = stat()
        guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw posixError()
        }
        try validateFile(info)
        return true
    }

    struct ItemIdentity: Hashable, Sendable {
        let namespace: String
        let account: String
    }

    /// Non-content metadata used only to invalidate already authenticated presence information.
    struct FileIdentity: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let changeSeconds: Int64
        let changeNanoseconds: Int64
        let permissions: UInt16
    }

    /// Inspects an owned regular file without reading its bytes or changing permissions.
    ///
    /// Args:
    ///   name: One bounded filename component in the managed directory.
    /// Returns:
    ///   Kernel metadata identity, or nil for a genuinely absent file or directory.
    /// Throws:
    ///   Unsafe-file and metadata-access failures.
    func fileIdentity(named name: String) throws -> FileIdentity? {
        try validateName(name)
        guard let directoryFD = try openDirectory(create: false, restrictPermissions: false) else { return nil }
        defer { Darwin.close(directoryFD) }
        var info = stat()
        guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        try validateFile(info)
        return FileIdentity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                            changeSeconds: Int64(info.st_ctimespec.tv_sec),
                            changeNanoseconds: Int64(info.st_ctimespec.tv_nsec), permissions: info.st_mode)
    }

    /// Enumerates only canonical legacy items in explicitly allowed namespaces.
    ///
    /// Args:
    ///   namespaces: Application-owned legacy namespaces eligible for migration.
    ///   maximumEntries: Maximum directory entries to inspect, including unrelated names.
    /// Returns:
    ///   Bounded identities without reading their secret contents.
    /// Throws:
    ///   Unsafe-file, enumeration-limit and I/O errors.
    func legacyItems(namespaces: Set<String>, maximumEntries: Int) throws -> [ItemIdentity] {
        guard maximumEntries > 0 else { throw StoreError.itemTooLarge }
        guard !namespaces.isEmpty, let directoryFD = try openDirectory(create: false) else { return [] }
        defer { Darwin.close(directoryFD) }
        let copiedFD = dup(directoryFD)
        guard copiedFD >= 0 else { throw posixError() }
        guard let stream = fdopendir(copiedFD) else {
            Darwin.close(copiedFD)
            throw posixError()
        }
        defer { closedir(stream) }
        var inspected = 0
        var result: [ItemIdentity] = []
        errno = 0
        while let entry = readdir(stream) {
            inspected += 1
            guard inspected <= maximumEntries else { throw StoreError.itemTooLarge }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard name.hasPrefix("credential-") else { errno = 0; continue }
            var encoded = String(name.dropFirst("credential-".count))
                .replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
            while !encoded.count.isMultiple(of: 4) { encoded.append("=") }
            guard let bytes = Data(base64Encoded: encoded),
                  let fields = try? JSONDecoder().decode([String].self, from: bytes), fields.count == 2,
                  namespaces.contains(fields[0]),
                  try itemFileName(namespace: fields[0], account: fields[1]) == name else { errno = 0; continue }
            try validateExistingFile(named: name, directoryFD: directoryFD)
            result.append(ItemIdentity(namespace: fields[0], account: fields[1]))
            errno = 0
        }
        guard errno == 0 else { throw posixError() }
        return result.sorted { ($0.namespace, $0.account) < ($1.namespace, $1.account) }
    }

    /// Runs one transaction under a stable, owned advisory lock shared across app processes.
    ///
    /// Args:
    ///   name: Dedicated lock-file component that is never unlinked on release.
    ///   timeout: Positive bounded time to wait for another process.
    ///   pollInterval: Positive interval between nonblocking acquisition attempts.
    ///   body: Synchronous operation after the exclusive lock is acquired.
    /// Returns:
    ///   The operation's result.
    /// Throws:
    ///   File safety, timeout and operation errors.
    func withExclusiveFileLock<T>(named name: String, timeout: TimeInterval,
                                  pollInterval: TimeInterval, _ body: () throws -> T) throws -> T {
        try validateName(name)
        guard timeout.isFinite, timeout > 0, pollInterval.isFinite, pollInterval > 0,
              pollInterval <= timeout else { throw StoreError.invalidName }
        guard let directoryFD = try openDirectory(create: true) else { throw POSIXError(.ENOENT) }
        defer { Darwin.close(directoryFD) }
        try validateExistingFile(named: name, directoryFD: directoryFD)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var descriptor: Int32 = -1
        repeat {
            descriptor = openat(directoryFD, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            if descriptor >= 0 { break }
            guard errno == ENOENT else { throw posixError() }
            descriptor = openat(directoryFD, name,
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if descriptor >= 0 { break }
            // A concurrent first launch may win creation between the lookup and exclusive add.
            guard errno == EEXIST || errno == ENOENT else { throw posixError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw POSIXError(.ETIMEDOUT) }
            Thread.sleep(forTimeInterval: min(pollInterval, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
        } while descriptor < 0
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        try validateFile(info)
        guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw posixError() }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR else { throw posixError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw POSIXError(.ETIMEDOUT) }
            Thread.sleep(forTimeInterval: min(pollInterval, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        var current = stat()
        guard fstatat(directoryFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
        try validateFile(current)
        guard current.st_dev == info.st_dev, current.st_ino == info.st_ino else { throw StoreError.unsafeFile }
        return try body()
    }

    /// Resolves the encoded item filename without reading or creating credential storage.
    ///
    /// Args:
    ///   namespace: Logical service name.
    ///   account: Credential account.
    /// Returns:
    ///   A collision-free filename component containing neither paths nor secret values.
    /// Throws:
    ///   An identifier error if the encoded name cannot be represented safely.
    func itemFileName(namespace: String, account: String) throws -> String {
        let encoded = try JSONEncoder().encode([namespace, account]).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        let name = "credential-" + encoded
        try validateName(name)
        return name
    }

    /// Reads a fixed metadata filename through the same private-directory boundary as secrets.
    ///
    /// Args:
    ///   name: Single filename component inside the managed directory.
    /// Returns:
    ///   Complete bounded bytes, or nil only when the directory or file is absent.
    /// Throws:
    ///   Unsafe-path, size, permission, and I/O errors.
    func readFile(named name: String) throws -> Data? {
        try validateName(name)
        guard let directoryFD = try openDirectory(create: false) else { return nil }
        defer { Darwin.close(directoryFD) }
        try validateExistingFile(named: name, directoryFD: directoryFD)
        let descriptor = openat(directoryFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        try validateFile(info)
        guard info.st_size >= 0, info.st_size <= configuration.maximumItemBytes else { throw StoreError.itemTooLarge }
        if info.st_mode & mode_t(0o777) != mode_t(0o600) {
            guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw posixError() }
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: min(configuration.maximumItemBytes + 1, 65_536))
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            if count == 0 { return result }
            guard count <= configuration.maximumItemBytes - result.count else { throw StoreError.itemTooLarge }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    /// Publishes a complete private metadata or credential file with an atomic rename.
    ///
    /// Args:
    ///   data: Complete replacement bytes.
    ///   name: Single filename component inside the managed directory.
    /// Throws:
    ///   Unsafe-path, size, permission, and I/O errors; failed writes leave the original intact.
    func writeFile(_ data: Data, named name: String) throws {
        try validateName(name)
        guard data.count <= configuration.maximumItemBytes else { throw StoreError.itemTooLarge }
        guard let directoryFD = try openDirectory(create: true) else { throw POSIXError(.ENOENT) }
        defer { Darwin.close(directoryFD) }
        try validateExistingFile(named: name, directoryFD: directoryFD)
        let temporaryName = ".credential-write-" + UUID().uuidString
        let descriptor = openat(directoryFD, temporaryName,
                                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw posixError() }
        defer {
            Darwin.close(descriptor)
            _ = unlinkat(directoryFD, temporaryName, 0)
        }
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                guard count > 0 else { throw POSIXError(.EIO) }
                written += count
            }
        }
        guard fsync(descriptor) == 0 else { throw posixError() }
        try validateExistingFile(named: name, directoryFD: directoryFD)
        guard renameat(directoryFD, temporaryName, directoryFD, name) == 0 else { throw posixError() }
    }

    /// Removes an owned regular file without following a symlink at its destination.
    ///
    /// Args:
    ///   name: Single filename component inside the managed directory.
    /// Throws:
    ///   Unsafe-path, permission, and I/O errors.
    func deleteFile(named name: String) throws {
        try validateName(name)
        guard let directoryFD = try openDirectory(create: false) else { return }
        defer { Darwin.close(directoryFD) }
        try validateExistingFile(named: name, directoryFD: directoryFD)
        guard unlinkat(directoryFD, name, 0) == 0 || errno == ENOENT else { throw posixError() }
    }

    /// Opens the managed directory itself without following a symlink, and enforces mode 0700.
    ///
    /// Args:
    ///   create: Whether an absent final directory component may be created.
    ///   restrictPermissions: Whether this operation may tighten an existing directory to mode 0700.
    /// Returns:
    ///   An owned directory descriptor, or nil for an absent directory during a read.
    /// Throws:
    ///   Unsafe-directory and I/O errors.
    private func openDirectory(create: Bool, restrictPermissions: Bool = true) throws -> Int32? {
        var descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT, create {
            guard mkdir(directory.path, mode_t(0o700)) == 0 || errno == EEXIST else { throw posixError() }
            descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT, !create { return nil }
            throw posixError()
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let error = posixError()
            Darwin.close(descriptor)
            throw error
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_uid == getuid() else {
            Darwin.close(descriptor)
            throw StoreError.unsafeDirectory
        }
        if restrictPermissions, info.st_mode & mode_t(0o777) != mode_t(0o700), fchmod(descriptor, mode_t(0o700)) != 0 {
            let error = posixError()
            Darwin.close(descriptor)
            throw error
        }
        return descriptor
    }

    /// Rejects symlinks, directories, foreign files, and hard-linked files before replacing or deleting.
    ///
    /// Args:
    ///   name: Destination component to inspect.
    ///   directoryFD: Already verified managed directory.
    /// Throws:
    ///   Unsafe-file and I/O errors; an absent destination is allowed.
    private func validateExistingFile(named name: String, directoryFD: Int32) throws {
        var info = stat()
        guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw posixError()
        }
        try validateFile(info)
    }

    /// Checks the file's identity rather than trusting its extension or pathname.
    ///
    /// Args:
    ///   info: Kernel metadata for the opened file or inspected directory entry.
    /// Throws:
    ///   An unsafe-file error unless this account owns one unlinked regular-file identity.
    private func validateFile(_ info: stat) throws {
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == getuid(), info.st_nlink == 1 else {
            throw StoreError.unsafeFile
        }
    }

    /// Restricts fixed metadata names and encoded accounts to one bounded filename component.
    ///
    /// Args:
    ///   name: Filename component to validate.
    /// Throws:
    ///   An identifier error for paths, empty names, or oversized components.
    private func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              name.utf8.count <= configuration.maximumFileNameBytes else { throw StoreError.invalidName }
    }

    /// Captures the current POSIX failure without embedding filenames or credential contents.
    ///
    /// Returns:
    ///   A conventional I/O error preserving the operating system's status.
    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
