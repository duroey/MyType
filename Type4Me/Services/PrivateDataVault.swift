import CryptoKit
import Foundation

/// One authenticated private-record container, with one shared key and bounded persistent state.
final class PrivateDataVault: @unchecked Sendable {
    enum Failure: Error, Equatable, LocalizedError {
        case locked
        case invalidKey
        case invalidConfiguration
        case invalidIdentifier
        case invalidEnvelope
        case unsupportedVersion
        case invalidContents
        case sizeLimit
        case missingStore
        case rollbackFailed

        var errorDescription: String? {
            switch self {
            case .locked:
                return L("私密信息尚未解锁，请到通用设置集中解锁。",
                         "Private information is locked. Unlock it in General Settings.")
            case .invalidKey:
                return L("私密信息主密钥格式异常，已停止访问并保留现有数据。",
                         "The private-data master key is invalid. Access stopped and existing data is retained.")
            case .invalidConfiguration:
                return L("私密信息存储配置无效，已停止读取和保存。",
                         "Private-data storage configuration is invalid. Reading and saving stopped.")
            case .invalidIdentifier:
                return L("私密信息记录标识无效，操作未完成。",
                         "The private-data record identifier is invalid. The operation was not completed.")
            case .invalidEnvelope:
                return L("无法核验保险库数据，文件可能已损坏或密钥不匹配。现有数据已保留，请检查后重试。",
                         "The vault could not be authenticated. Its data may be damaged or the key may not match. Existing data is retained; check it before retrying.")
            case .unsupportedVersion:
                return L("当前应用无法读取此保险库版本，现有数据已保留。请检查应用版本后重试。",
                         "This vault version is not supported. Existing data is retained. Check the application version before retrying.")
            case .invalidContents:
                return L("保险库记录格式异常，已停止访问并保留现有数据。",
                         "The vault records are invalid. Access stopped and existing data is retained.")
            case .sizeLimit:
                return L("私密信息或保险库超过大小限制，未保存此次更改。",
                         "The private data or vault exceeds its size limit. This change was not saved.")
            case .missingStore:
                return L("未找到已初始化的加密保险库，已停止访问。请检查本机数据后重试。",
                         "The initialized encrypted vault is missing. Access stopped. Check this Mac's data before retrying.")
            case .rollbackFailed:
                return L("私密信息操作失败，且无法完整恢复上一状态。已停止操作，请在设置中检查保存状态后重试。",
                         "The private-data operation failed and the previous state could not be fully restored. Operation stopped; check saved data in Settings before retrying.")
            }
        }
    }

    private struct Envelope: Codable {
        let version: Int
        let sealed: Data
    }

    private struct Contents: Codable {
        var records: [String: Data] = [:]
        var deleted: Set<String> = []
    }

    private struct PresenceSnapshot {
        let recordIDs: Set<String>
        let fileIdentity: LocalCredentialFileStore.FileIdentity
    }

    let directory: URL
    private let keyProvider: any PrivateVaultKeyProviding
    private let configuration: PrivateVaultSettings.Configuration
    private let stateLock = NSRecursiveLock()
    private var exclusiveDepth = 0
    private var sessionKey: SymmetricKey?
    private var presenceSnapshot: PresenceSnapshot?
    private var lockGeneration: UInt64 = 0

    private var encryptedFiles: LocalCredentialFileStore {
        var store = LocalCredentialFileStore(directory: directory)
        store.configuration.maximumItemBytes = configuration.maximumEncryptedBytes
        return store
    }

    private var legacyFiles: LocalCredentialFileStore { LocalCredentialFileStore(directory: directory) }

    /// Creates an inert container without reading credentials, opening the keychain or creating files.
    ///
    /// Args:
    ///   directory: Private application directory shared by this vault and its legacy files.
    ///   keyProvider: The only component permitted to access the one protected master key.
    ///   configuration: Named size, record and locking limits.
    init(directory: URL, keyProvider: any PrivateVaultKeyProviding,
         configuration: PrivateVaultSettings.Configuration = .init()) {
        self.directory = directory
        self.keyProvider = keyProvider
        self.configuration = configuration
    }

    /// Reports session readiness without querying any keychain record.
    var isUnlocked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if !keyProvider.isUnlocked {
            sessionKey = nil
            presenceSnapshot = nil
        }
        return sessionKey != nil
    }

    /// Reports encrypted-container presence without reading its secret bytes or the keychain.
    var hasEncryptedStore: Bool {
        // An unsafe path is treated as present here so callers cannot initialize over it.
        // The actual unlock/read operation retains and reports the concrete safety error.
        (try? encryptedFiles.containsFile(named: PrivateVaultSettings.vaultFileName,
                                         restrictDirectoryPermissions: false)) ?? true
    }

    /// Resolves the single master key and validates or initializes the encrypted container.
    ///
    /// Args:
    ///   allowInteraction: Whether a deliberate foreground action may authorize the master key.
    /// Throws:
    ///   Key, file, configuration and authentication errors; existing ciphertext is never replaced on failure.
    func unlock(allowInteraction: Bool) throws {
        guard configuration.isValid else { throw Failure.invalidConfiguration }
        stateLock.lock()
        let generation = lockGeneration
        stateLock.unlock()
        let exists = try encryptedFiles.containsFile(named: PrivateVaultSettings.vaultFileName)
        let key = try keyProvider.key(allowInteraction: allowInteraction,
                                      createIfMissing: allowInteraction && !exists)
        guard key.bitCount == 256 else { throw Failure.invalidKey }
        do {
            try withExclusiveAccess {
                guard generation == lockGeneration else { throw Failure.locked }
                if try encryptedFiles.containsFile(named: PrivateVaultSettings.vaultFileName) {
                    _ = try readContents(using: key)
                } else {
                    try writeContents(Contents(), using: key)
                }
                sessionKey = key
            }
        } catch {
            stateLock.lock()
            if generation == lockGeneration {
                sessionKey = nil
                presenceSnapshot = nil
            }
            stateLock.unlock()
            throw error
        }
    }

    /// Drops in-memory key access without deleting either the protected key or encrypted records.
    func lock() {
        stateLock.lock()
        lockGeneration &+= 1
        sessionKey = nil
        presenceSnapshot = nil
        stateLock.unlock()
        keyProvider.lock()
    }

    /// Loads one record using only the already unlocked session key.
    ///
    /// Args:
    ///   namespace: Application-owned logical service name.
    ///   account: Stable record identifier within that namespace.
    /// Returns:
    ///   Authenticated private bytes, or nil only for a genuinely missing or explicitly deleted record.
    /// Throws:
    ///   Locked, malformed, tampered, file and bounded-migration errors without plaintext fallback.
    func load(namespace: String, account: String) throws -> Data? {
        try withExclusiveAccess {
            let key = try unlockedKey()
            let identity = try identifier(namespace: namespace, account: account)
            let contents = try readContents(using: key)
            if let value = contents.records[identity] { return value }
            guard !contents.deleted.contains(identity) else { return nil }
            guard try legacyFiles.contains(namespace: namespace, account: account) else { return nil }
            _ = try migrateLegacyItemsLocked([.init(namespace: namespace, account: account)], using: key)
            return try readContents(using: key).records[identity]
        }
    }

    /// Atomically replaces one record without consulting or creating any keychain item.
    ///
    /// Args:
    ///   data: Private bytes within the configured item limit.
    ///   namespace: Application-owned logical service name.
    ///   account: Stable record identifier within that namespace.
    /// Throws:
    ///   Locked, validation, authenticated-read and atomic-write failures.
    func save(_ data: Data, namespace: String, account: String) throws {
        try withExclusiveAccess {
            guard data.count <= configuration.maximumItemBytes else { throw Failure.sizeLimit }
            let key = try unlockedKey()
            let identity = try identifier(namespace: namespace, account: account)
            var contents = try readContents(using: key)
            contents.records[identity] = data
            contents.deleted.remove(identity)
            try writeContents(contents, using: key)
        }
    }

    /// Commits a deletion tombstone so a leftover legacy file cannot restore a removed secret.
    ///
    /// Args:
    ///   namespace: Application-owned logical service name.
    ///   account: Stable record identifier within that namespace.
    /// Throws:
    ///   Locked, validation, authentication and file errors; a cleanup failure restores the previous encrypted state.
    func delete(namespace: String, account: String) throws {
        try withExclusiveAccess {
            let key = try unlockedKey()
            let identity = try identifier(namespace: namespace, account: account)
            let original = try readContents(using: key)
            var contents = original
            contents.records.removeValue(forKey: identity)
            contents.deleted.insert(identity)
            try writeContents(contents, using: key)
            do {
                try legacyFiles.delete(namespace: namespace, account: account)
            } catch {
                let failure = error
                do { try writeContents(original, using: key) }
                catch { throw Failure.rollbackFailed }
                throw failure
            }
        }
    }

    /// Checks one authenticated record's presence without accessing the keychain or migrating data.
    ///
    /// Args:
    ///   namespace: Application-owned logical service name.
    ///   account: Stable record identifier within that namespace.
    /// Returns:
    ///   Whether the unlocked encrypted container has a current record.
    /// Throws:
    ///   Locked, identifier, file and authentication failures rather than false absence.
    func contains(namespace: String, account: String) throws -> Bool {
        try withExclusiveAccess {
            let key = try unlockedKey()
            let identity = try identifier(namespace: namespace, account: account)
            return try readContents(using: key).records[identity] != nil
        }
    }

    /// Returns only already authenticated record presence without opening ciphertext or the keychain.
    ///
    /// Args:
    ///   namespace: Application-owned logical service name.
    ///   account: Stable record identifier within that namespace.
    /// Returns:
    ///   Current cached presence, or nil while locked, uninspected or changed by another writer.
    /// Throws:
    ///   Identifier and unsafe-file/metadata failures; these are never treated as absence.
    func knownPresence(namespace: String, account: String) throws -> Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard sessionKey != nil, keyProvider.isUnlocked, let presenceSnapshot else {
            self.presenceSnapshot = nil
            return nil
        }
        let identity = try identifier(namespace: namespace, account: account)
        guard try encryptedFiles.fileIdentity(named: PrivateVaultSettings.vaultFileName)
            == presenceSnapshot.fileIdentity else {
            self.presenceSnapshot = nil
            return nil
        }
        return presenceSnapshot.recordIDs.contains(identity)
    }

    /// Serializes immediate persistent mutations across threads and application processes.
    ///
    /// Args:
    ///   body: Synchronous transaction that may recursively call this same vault instance.
    /// Returns:
    ///   The transaction's result; writes inside the transaction commit immediately.
    /// Throws:
    ///   Configuration, file-lock or transaction errors.
    func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        guard configuration.isValid else { throw Failure.invalidConfiguration }
        stateLock.lock()
        defer { stateLock.unlock() }
        if exclusiveDepth > 0 { return try body() }
        return try encryptedFiles.withExclusiveFileLock(
            named: PrivateVaultSettings.lockFileName, timeout: configuration.lockTimeout,
            pollInterval: configuration.lockPollInterval
        ) {
            exclusiveDepth += 1
            defer { exclusiveDepth -= 1 }
            return try body()
        }
    }

    /// Migrates only explicitly owned legacy namespaces after the vault is unlocked.
    ///
    /// Args:
    ///   namespaces: Application-owned local namespaces eligible for encrypted migration.
    /// Returns:
    ///   Number of legacy source files safely retired; repeated calls return zero.
    /// Throws:
    ///   Locked, invalid legacy-source, encryption, verification and cleanup failures.
    func migrateLegacyItems(namespaces: Set<String>) throws -> Int {
        try withExclusiveAccess {
            let key = try unlockedKey()
            let items = try legacyFiles.legacyItems(namespaces: namespaces,
                                                   maximumEntries: configuration.maximumLegacyDirectoryEntries)
            return try migrateLegacyItemsLocked(items, using: key)
        }
    }

    /// Imports each source only after the destination document has authenticated successfully.
    ///
    /// Args:
    ///   items: Canonical local identities from the caller's bounded namespace selection.
    ///   key: Cached session master key; no authorization is requested here.
    /// Returns:
    ///   Number of legacy files retired after their encrypted destination was verified.
    /// Throws:
    ///   Authentication, source-validation, write, verification and cleanup failures.
    private func migrateLegacyItemsLocked(_ items: [LocalCredentialFileStore.ItemIdentity],
                                          using key: SymmetricKey) throws -> Int {
        var retired = 0
        for item in items {
            let identity = try identifier(namespace: item.namespace, account: item.account)
            guard let source = try legacyFiles.load(namespace: item.namespace, account: item.account) else { continue }
            guard source.count <= configuration.maximumItemBytes else { throw Failure.sizeLimit }
            var contents = try readContents(using: key)
            if contents.records[identity] == nil && !contents.deleted.contains(identity) {
                contents.records[identity] = source
                try writeContents(contents, using: key)
            }
            let verified = try readContents(using: key)
            guard verified.records[identity] == contents.records[identity],
                  verified.deleted.contains(identity) == contents.deleted.contains(identity),
                  verified.records[identity] != nil || verified.deleted.contains(identity) else {
                throw Failure.invalidContents
            }
            try legacyFiles.delete(namespace: item.namespace, account: item.account)
            retired += 1
        }
        return retired
    }

    /// Obtains only cached session material; business calls never read the system keychain.
    ///
    /// Returns:
    ///   The verified session key while its provider remains unlocked.
    /// Throws:
    ///   A locked failure when another explicit unlock is needed.
    private func unlockedKey() throws -> SymmetricKey {
        guard keyProvider.isUnlocked, let sessionKey else {
            self.sessionKey = nil
            presenceSnapshot = nil
            throw Failure.locked
        }
        return sessionKey
    }

    /// Encodes a collision-free logical identity that cannot act as a file path.
    ///
    /// Args:
    ///   namespace: Nonempty bounded application service name.
    ///   account: Nonempty bounded record identifier.
    /// Returns:
    ///   Canonical Base64 of the two-component JSON identity.
    /// Throws:
    ///   An identifier or encoding failure.
    private func identifier(namespace: String, account: String) throws -> String {
        guard !namespace.isEmpty, !account.isEmpty,
              namespace.utf8.count <= configuration.maximumIdentifierBytes,
              account.utf8.count <= configuration.maximumIdentifierBytes else { throw Failure.invalidIdentifier }
        return try JSONEncoder().encode([namespace, account]).base64EncodedString()
    }

    /// Authenticates the complete persistent document before any record is exposed.
    ///
    /// Args:
    ///   key: Cached key for the current container.
    /// Returns:
    ///   A fully authenticated and bounded record/tombstone document.
    /// Throws:
    ///   Missing-file, unsafe-file, unsupported-format, authentication and content failures.
    private func readContents(using key: SymmetricKey) throws -> Contents {
        presenceSnapshot = nil
        let before = try encryptedFiles.fileIdentity(named: PrivateVaultSettings.vaultFileName)
        guard let data = try encryptedFiles.readFile(named: PrivateVaultSettings.vaultFileName) else {
            throw Failure.missingStore
        }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: data) }
        catch { throw Failure.invalidEnvelope }
        guard envelope.version == PrivateVaultSettings.formatVersion else { throw Failure.unsupportedVersion }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.sealed)
            plaintext = try AES.GCM.open(box, using: key, authenticating: authenticatedData())
        } catch { throw Failure.invalidEnvelope }
        guard plaintext.count <= configuration.maximumPlaintextBytes else { throw Failure.sizeLimit }
        let contents: Contents
        do { contents = try JSONDecoder().decode(Contents.self, from: plaintext) }
        catch { throw Failure.invalidContents }
        try validate(contents)
        if let before, let after = try encryptedFiles.fileIdentity(named: PrivateVaultSettings.vaultFileName),
           before == after {
            presenceSnapshot = PresenceSnapshot(recordIDs: Set(contents.records.keys), fileIdentity: after)
        }
        return contents
    }

    /// Seals with a fresh system-generated nonce before atomically publishing one complete document.
    ///
    /// Args:
    ///   contents: Complete replacement records and deletion tombstones.
    ///   key: Cached 256-bit master key.
    /// Throws:
    ///   Validation, size, encryption and atomic-file-write failures.
    private func writeContents(_ contents: Contents, using key: SymmetricKey) throws {
        try validate(contents)
        let plaintext = try JSONEncoder().encode(contents)
        guard plaintext.count <= configuration.maximumPlaintextBytes else { throw Failure.sizeLimit }
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: authenticatedData())
        guard let combined = sealed.combined else { throw Failure.invalidEnvelope }
        let data = try JSONEncoder().encode(Envelope(version: PrivateVaultSettings.formatVersion, sealed: combined))
        guard data.count <= configuration.maximumEncryptedBytes else { throw Failure.sizeLimit }
        try encryptedFiles.writeFile(data, named: PrivateVaultSettings.vaultFileName)
        // Presence caching is optional bookkeeping after the atomic commit, never a new write failure.
        if let identity = try? encryptedFiles.fileIdentity(named: PrivateVaultSettings.vaultFileName) {
            presenceSnapshot = PresenceSnapshot(recordIDs: Set(contents.records.keys), fileIdentity: identity)
        } else { presenceSnapshot = nil }
    }

    /// Validates bounded records and tombstones without accepting duplicate live/deleted identities.
    ///
    /// Args:
    ///   contents: Decoded or newly prepared private records.
    /// Throws:
    ///   A content, identifier or item-size failure.
    private func validate(_ contents: Contents) throws {
        guard contents.records.count + contents.deleted.count <= configuration.maximumRecords,
              Set(contents.records.keys).isDisjoint(with: contents.deleted) else { throw Failure.invalidContents }
        for (identity, value) in contents.records {
            try validateIdentity(identity)
            guard value.count <= configuration.maximumItemBytes else { throw Failure.sizeLimit }
        }
        for identity in contents.deleted { try validateIdentity(identity) }
    }

    /// Rejects malformed stored identities even when they arrived in an authenticated document.
    ///
    /// Args:
    ///   identity: Canonical encoded namespace/account key from the encrypted document.
    /// Throws:
    ///   A content-validation failure for malformed or noncanonical identity data.
    private func validateIdentity(_ identity: String) throws {
        guard let data = Data(base64Encoded: identity),
              let fields = try? JSONDecoder().decode([String].self, from: data), fields.count == 2,
              try identifier(namespace: fields[0], account: fields[1]) == identity else { throw Failure.invalidContents }
    }

    /// Binds the ciphertext to the application and current envelope-format version.
    ///
    /// Returns:
    ///   The immutable application/format authentication domain.
    private func authenticatedData() -> Data { Data(PrivateVaultSettings.authenticatedDomain.utf8) }
}
