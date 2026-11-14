import CryptoKit
import Foundation
import Security

/// Supplies the one application master key without exposing provider-specific Keychain items.
protocol PrivateVaultKeyProviding: AnyObject, Sendable {
    var isUnlocked: Bool { get }
    func key(allowInteraction: Bool, createIfMissing: Bool) throws -> SymmetricKey
    func lock()
}

/// Separates missing data, denied interaction and cancellation so callers cannot recreate lost keys.
enum PrivateVaultKeyStoreError: Error, Equatable, LocalizedError {
    case keyMissing
    case interactionRequired
    case cancelled
    case invalidKey
    case keychain(OSStatus)
    case interactionPolicy(OSStatus)
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .keyMissing:
            return L("未找到私密信息主密钥，请在设置中检查私密信息状态。",
                     "The private-data master key is missing. Check private-data settings.")
        case .interactionRequired:
            return L("私密信息尚未解锁，请在设置中集中解锁。",
                     "Private data is locked. Unlock it in Settings.")
        case .cancelled:
            return L("已取消私密信息授权。", "Private-data authorization was cancelled.")
        case .invalidKey:
            return L("保存的私密信息主密钥格式无效，已停止访问。",
                     "The saved private-data master key is invalid. Access stopped.")
        case .keychain(let status):
            return L("无法访问私密信息的钥匙串记录（错误 \(status)）。",
                     "The private-data Keychain item is unavailable (error \(status)).")
        case .interactionPolicy(let status):
            return L("无法按预期控制系统授权窗口，操作已停止（错误 \(status)）。",
                     "The system authorization policy could not be applied. Operation stopped (error \(status)).")
        case .verificationFailed:
            return L("无法核验刚保存的私密信息主密钥，已停止访问。",
                     "The newly saved private-data master key could not be verified. Access stopped.")
        }
    }
}

/// Injectable Keychain operations keep tests away from a real user's secrets and authorization UI.
protocol PrivateVaultKeychainAccessing: AnyObject, Sendable {
    func read(service: String, account: String) -> (status: OSStatus, data: Data?)
    func add(_ data: Data, service: String, account: String) -> OSStatus
    func delete(service: String, account: String) -> OSStatus
}

/// Controls the legacy macOS interaction policy around a single serialized Keychain operation.
protocol PrivateVaultUserInteractionControlling: AnyObject, Sendable {
    func currentAllowed() -> (status: OSStatus, allowed: Bool)
    func setAllowed(_ allowed: Bool) -> OSStatus
}

/// Caches a verified master key while keeping all legacy Keychain UI policy changes serialized.
final class PrivateVaultKeyStore: PrivateVaultKeyProviding, @unchecked Sendable {
    static let shared = PrivateVaultKeyStore()
    static let service = "com.mytype.private-vault"
    static let account = "master-key"
    static let keyByteCount = 32

    private static let interactionLock = NSLock()
    private static let legacyFaceService = "com.mytype.owner-face.v1"
    private static let legacyFaceAccount = "enrolled-owner"
    private static let maximumLegacyFaceBytes = 32 * 1024

    // Interactive system calls may block this lock, never the small cache-state lock.
    private let operationLock = NSLock()
    private let stateLock = NSLock()
    private let backend: any PrivateVaultKeychainAccessing
    private let interaction: any PrivateVaultUserInteractionControlling
    private var cachedKey: SymmetricKey?
    private var stateGeneration: UInt = 0

    var isUnlocked: Bool { stateLock.withLock { cachedKey != nil } }

    /// Creates a dormant system-backed store without reading or changing the Keychain.
    convenience init() {
        self.init(backend: SystemPrivateVaultKeychain(), interaction: SystemPrivateVaultUserInteraction())
    }

    /// Creates an isolated store using injectable synchronous system boundaries.
    ///
    /// Args:
    ///   backend: Read/add/delete implementation; invoked only from the serialized operation path.
    ///   interaction: Legacy interaction-policy implementation, restored before returning.
    init(backend: any PrivateVaultKeychainAccessing,
         interaction: any PrivateVaultUserInteractionControlling) {
        self.backend = backend
        self.interaction = interaction
    }

    /// Reads or explicitly initializes the fixed master-key item and reuses a verified cached key.
    ///
    /// Args:
    ///   allowInteraction: Whether this foreground action may display the system authorization UI.
    ///   createIfMissing: Whether the caller has confirmed no encrypted vault exists and permits creation.
    /// Returns:
    ///   The existing or verified new 256-bit application master key.
    /// Throws:
    ///   A specific storage error for missing, cancelled, inaccessible or malformed key data.
    ///   Creation is never attempted from a noninteractive request.
    func key(allowInteraction: Bool, createIfMissing: Bool) throws -> SymmetricKey {
        guard allowInteraction || !createIfMissing else { throw PrivateVaultKeyStoreError.interactionRequired }
        operationLock.lock()
        defer { operationLock.unlock() }
        let initial = stateLock.withLock { (cachedKey, stateGeneration) }
        if let cached = initial.0 { return cached }
        let bytes = try withInteractionPolicy(allowInteraction) {
            if let existing = try readMasterKey() { return existing }
            guard createIfMissing else { throw PrivateVaultKeyStoreError.keyMissing }
            let proposed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let status = backend.add(proposed, service: Self.service, account: Self.account)
            if status == errSecDuplicateItem {
                // Another process won creation. Its existing key remains authoritative.
                guard let existing = try readMasterKey() else {
                    throw PrivateVaultKeyStoreError.verificationFailed
                }
                return existing
            }
            guard status == errSecSuccess else { throw Self.error(for: status) }
            guard let verified = try readMasterKey(), verified == proposed else {
                throw PrivateVaultKeyStoreError.verificationFailed
            }
            return verified
        }
        let resolved = SymmetricKey(data: bytes)
        return try stateLock.withLock {
            // A lock action during a system prompt wins over its late successful result.
            guard stateGeneration == initial.1 else { throw PrivateVaultKeyStoreError.interactionRequired }
            cachedKey = resolved
            return resolved
        }
    }

    /// Drops the process-local key and invalidates an authorization operation still in flight.
    func lock() {
        stateLock.withLock {
            cachedKey = nil
            stateGeneration &+= 1
        }
    }

    /// Reads only the known pre-vault face template without displaying its old authorization UI.
    ///
    /// Args:
    ///   service: Exact supported legacy face service, never a provider or the master-key service.
    ///   account: Exact supported legacy face account.
    /// Returns:
    ///   Temporary template bytes, or nil when no legacy face item exists.
    /// Throws:
    ///   A storage error if access requires interaction or the record is malformed.
    func readLegacyItemWithoutInteraction(service: String, account: String) throws -> Data? {
        try validateLegacyItem(service: service, account: account)
        operationLock.lock()
        defer { operationLock.unlock() }
        return try withInteractionPolicy(false) {
            let result = backend.read(service: service, account: account)
            if result.status == errSecItemNotFound { return nil }
            guard result.status == errSecSuccess else { throw Self.error(for: result.status) }
            guard let data = result.data, data.count <= Self.maximumLegacyFaceBytes else {
                throw PrivateVaultKeyStoreError.keychain(errSecDecode)
            }
            return data
        }
    }

    /// Removes only the known legacy face item after the caller verifies its encrypted replacement.
    ///
    /// Args:
    ///   service: Exact supported legacy face service.
    ///   account: Exact supported legacy face account.
    /// Throws:
    ///   A storage error; a denied deletion never retries with interactive access.
    func deleteLegacyItemWithoutInteraction(service: String, account: String) throws {
        try validateLegacyItem(service: service, account: account)
        operationLock.lock()
        defer { operationLock.unlock() }
        try withInteractionPolicy(false) {
            let status = backend.delete(service: service, account: account)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.error(for: status) }
        }
    }

    /// Reads an exact-sized master key while preserving missing-versus-denied semantics.
    ///
    /// Returns:
    ///   Existing 256-bit key bytes, or nil only for a genuinely absent item.
    /// Throws:
    ///   A format, authorization or Keychain availability error.
    private func readMasterKey() throws -> Data? {
        let result = backend.read(service: Self.service, account: Self.account)
        if result.status == errSecItemNotFound { return nil }
        guard result.status == errSecSuccess else { throw Self.error(for: result.status) }
        guard let data = result.data, data.count == Self.keyByteCount else { throw PrivateVaultKeyStoreError.invalidKey }
        return data
    }

    /// Applies the legacy process-wide policy only within one bounded synchronous operation.
    ///
    /// Args:
    ///   allowed: Whether the explicit caller allows an authorization dialog.
    ///   operation: Internal synchronous Keychain work; no asynchronous work or client callbacks.
    /// Returns:
    ///   The operation result only after the prior interaction state is restored.
    /// Throws:
    ///   A policy or operation error. Failed restoration never permits a key to be cached.
    private func withInteractionPolicy<T>(_ allowed: Bool, operation: () throws -> T) throws -> T {
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        let original = interaction.currentAllowed()
        guard original.status == errSecSuccess else {
            throw PrivateVaultKeyStoreError.interactionPolicy(original.status)
        }
        let changed = interaction.setAllowed(allowed)
        guard changed == errSecSuccess else {
            let restored = interaction.setAllowed(original.allowed)
            throw PrivateVaultKeyStoreError.interactionPolicy(restored == errSecSuccess ? changed : restored)
        }
        let result = Result { try operation() }
        let restored = interaction.setAllowed(original.allowed)
        guard restored == errSecSuccess else { throw PrivateVaultKeyStoreError.interactionPolicy(restored) }
        return try result.get()
    }

    /// Restricts migration helpers to one known face record instead of creating a generic scanner.
    ///
    /// Args:
    ///   service: Requested legacy service identifier.
    ///   account: Requested legacy account identifier.
    /// Throws:
    ///   A parameter error before any system operation for an unsupported item.
    private func validateLegacyItem(service: String, account: String) throws {
        guard service == Self.legacyFaceService, account == Self.legacyFaceAccount else {
            throw PrivateVaultKeyStoreError.keychain(errSecParam)
        }
    }

    /// Maps only documented status categories without including secret values in errors or logs.
    ///
    /// Args:
    ///   status: Security framework result for the exact requested operation.
    /// Returns:
    ///   A semantic error whose payload contains no key or template bytes.
    private static func error(for status: OSStatus) -> PrivateVaultKeyStoreError {
        switch status {
        case errSecUserCanceled: return .cancelled
        case errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed: return .interactionRequired
        default: return .keychain(status)
        }
    }
}

/// Uses a single traditional Keychain item compatible with the current local signing identity.
private final class SystemPrivateVaultKeychain: PrivateVaultKeychainAccessing, @unchecked Sendable {
    /// Creates the fixed item's query without querying unrelated applications or synchronizing secrets.
    ///
    /// Args:
    ///   service: Exact service chosen by the store's narrow API.
    ///   account: Exact account chosen by that API.
    /// Returns:
    ///   Match attributes for one local generic-password record.
    private func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    /// Reads only one exact item from the user's traditional Keychain.
    ///
    /// Args:
    ///   service: Exact authorized service identifier.
    ///   account: Exact authorized account identifier.
    /// Returns:
    ///   The system status and optional bytes, without interpreting absence as authorization failure.
    func read(service: String, account: String) -> (status: OSStatus, data: Data?) {
        var request = query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        return (status, result as? Data)
    }

    /// Adds a new master key without updating or replacing an existing item.
    ///
    /// Args:
    ///   data: Newly generated 256-bit master-key bytes.
    ///   service: Fixed application master-key service.
    ///   account: Fixed application master-key account.
    /// Returns:
    ///   The system add result; duplicate items are resolved by the store with a separate read.
    func add(_ data: Data, service: String, account: String) -> OSStatus {
        var request = query(service: service, account: account)
        request[kSecValueData as String] = data
        request[kSecAttrLabel as String] = "MyType"
        return SecItemAdd(request as CFDictionary, nil)
    }

    /// Removes only the exact legacy item requested by the narrow migration API.
    ///
    /// Args:
    ///   service: Supported legacy face service.
    ///   account: Supported legacy face account.
    /// Returns:
    ///   The deletion status without retrying or changing other records.
    func delete(service: String, account: String) -> OSStatus {
        SecItemDelete(query(service: service, account: account) as CFDictionary)
    }
}

/// Bridges the legacy Keychain UI flag that per-query LAContext settings do not reliably cover.
private final class SystemPrivateVaultUserInteraction: PrivateVaultUserInteractionControlling, @unchecked Sendable {
    /// Returns the current process-wide interaction policy without accessing any secret item.
    func currentAllowed() -> (status: OSStatus, allowed: Bool) {
        var allowed = DarwinBoolean(false)
        let status = SecKeychainGetUserInteractionAllowed(&allowed)
        return (status, allowed.boolValue)
    }

    /// Changes the legacy UI policy only while the shared store serializes the corresponding call.
    func setAllowed(_ allowed: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(allowed)
    }
}
