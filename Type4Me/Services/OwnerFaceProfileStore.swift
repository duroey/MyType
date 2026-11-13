import Foundation
import LocalAuthentication
import Security

/// Storage seam keeps tests and calibration cancellation away from the real keychain.
protocol OwnerFaceProfileStoring {
    func load() throws -> OwnerFaceProfile?
    func save(_ profile: OwnerFaceProfile) throws
    func delete() throws
}

/// Stores only the enrolled person's bounded template in the local, nonsynchronizing keychain.
struct OwnerFaceProfileStore: OwnerFaceProfileStoring {
    enum Failure: Error { case keychain(OSStatus), invalidTemplate }

    private var query: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: OwnerFaceSettings.keychainService,
         kSecAttrAccount as String: OwnerFaceSettings.keychainAccount,
         kSecAttrSynchronizable as String: false,
         kSecUseAuthenticationContext as String: context]
    }

    /// Reads a protected template without opening a system authorization prompt.
    ///
    /// Returns:
    ///   Valid enrolled features, or nil when no identity has been saved.
    /// Throws:
    ///   A keychain or template-validation failure; failures never enable fallback faces.
    func load() throws -> OwnerFaceProfile? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        guard let data = result as? Data, data.count <= OwnerFaceSettings.maximumTemplateBytes else {
            throw Failure.invalidTemplate
        }
        return try JSONDecoder().decode(OwnerFaceProfile.self, from: data)
    }

    /// Atomically replaces a template only after a complete explicit enrollment.
    ///
    /// Args:
    ///   profile: Valid new identity; raw images are never serialized.
    /// Throws:
    ///   A keychain or validation failure, leaving an existing item intact on failure.
    func save(_ profile: OwnerFaceProfile) throws {
        guard profile.isValid else { throw Failure.invalidTemplate }
        let data = try JSONEncoder().encode(profile)
        guard data.count <= OwnerFaceSettings.maximumTemplateBytes else { throw Failure.invalidTemplate }
        let attributes = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure.keychain(update) }
        let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    /// Deletes the enrolled template only for an explicit confirmed UI action.
    ///
    /// Throws:
    ///   A keychain failure when deletion could not be completed.
    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }
}
