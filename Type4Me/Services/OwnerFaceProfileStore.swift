import Foundation

/// Storage seam keeps tests and calibration cancellation away from the real keychain.
protocol OwnerFaceProfileStoring {
    func load() throws -> OwnerFaceProfile?
    func save(_ profile: OwnerFaceProfile) throws
    func delete() throws
}

/// Stores face memory in the same encrypted application vault as provider and login credentials.
struct OwnerFaceProfileStore: OwnerFaceProfileStoring {
    enum Failure: Error { case invalidTemplate, incompatibleModel, verificationFailed }

    /// A null profile records deletion/migration so an old template cannot reappear.
    private struct Record: Codable {
        let version: Int
        let profile: OwnerFaceProfile?
    }

    /// Reads the model identity before the strict current-version embedding decoder.
    private struct ProfileHeader: Decodable {
        let modelVersion: String
    }

    /// Separates unsupported record schemas from an identity needing explicit reenrollment.
    private struct RecordHeader: Decodable {
        let version: Int
        let profile: ProfileHeader?
    }

    struct LegacyAccess {
        var read: () throws -> Data?
        var delete: () throws -> Void

        static var system: LegacyAccess {
            LegacyAccess(read: {
                try PrivateVaultKeyStore.shared.readLegacyItemWithoutInteraction(
                    service: OwnerFaceSettings.keychainService, account: OwnerFaceSettings.keychainAccount)
            }, delete: {
                try PrivateVaultKeyStore.shared.deleteLegacyItemWithoutInteraction(
                    service: OwnerFaceSettings.keychainService, account: OwnerFaceSettings.keychainAccount)
            })
        }

        static var none: LegacyAccess { LegacyAccess(read: { nil }, delete: {}) }
    }

    private let vault: PrivateDataVault
    private let legacy: LegacyAccess

    /// Creates a shared-vault adapter without opening the keychain or capturing a face.
    ///
    /// Args:
    ///   vault: Application-wide encrypted container, injectable for isolated tests.
    ///   legacy: One known old face item; migration never grants it interactive authorization.
    init(vault: PrivateDataVault = PrivateVaultRegistry.sharedVault, legacy: LegacyAccess? = nil) {
        self.vault = vault
        self.legacy = legacy ?? (PrivateVaultRegistry.usesEphemeralKeys ? .none : .system)
    }

    /// Reads a protected template without opening a system authorization prompt.
    ///
    /// Returns:
    ///   Valid enrolled features, or nil when no identity has been saved.
    /// Throws:
    ///   A keychain or template-validation failure; failures never enable fallback faces.
    func load() throws -> OwnerFaceProfile? {
        try vault.withExclusiveAccess {
            if let data = try vault.load(namespace: OwnerFaceSettings.keychainService,
                                         account: OwnerFaceSettings.keychainAccount) {
                return try decode(data)
            }
            let profile: OwnerFaceProfile?
            if let data = try legacy.read() {
                guard data.count <= OwnerFaceSettings.maximumTemplateBytes else { throw Failure.invalidTemplate }
                let header = try JSONDecoder().decode(ProfileHeader.self, from: data)
                guard header.modelVersion == OwnerFaceSettings.modelVersion else { throw Failure.incompatibleModel }
                profile = try JSONDecoder().decode(OwnerFaceProfile.self, from: data)
            } else { profile = nil }
            let encoded = try encode(profile)
            try vault.save(encoded, namespace: OwnerFaceSettings.keychainService,
                           account: OwnerFaceSettings.keychainAccount)
            guard try vault.load(namespace: OwnerFaceSettings.keychainService,
                                 account: OwnerFaceSettings.keychainAccount) == encoded else {
                throw Failure.verificationFailed
            }
            if profile != nil {
                do { try legacy.delete() }
                catch { DebugFileLogger.log("private-vault: legacy face cleanup deferred; encrypted record is authoritative") }
            }
            return profile
        }
    }

    /// Atomically replaces a template only after a complete explicit enrollment.
    ///
    /// Args:
    ///   profile: Valid new identity; raw images are never serialized.
    /// Throws:
    ///   A keychain or validation failure, leaving an existing item intact on failure.
    func save(_ profile: OwnerFaceProfile) throws {
        guard profile.isValid else { throw Failure.invalidTemplate }
        try vault.save(encode(profile), namespace: OwnerFaceSettings.keychainService,
                       account: OwnerFaceSettings.keychainAccount)
    }

    /// Deletes the enrolled template only for an explicit confirmed UI action.
    ///
    /// Throws:
    ///   A keychain failure when deletion could not be completed.
    func delete() throws {
        try vault.withExclusiveAccess {
            try vault.save(encode(nil), namespace: OwnerFaceSettings.keychainService,
                           account: OwnerFaceSettings.keychainAccount)
            try legacy.delete()
        }
    }

    /// Encodes one bounded record, including an explicit empty/deleted state.
    ///
    /// Args:
    ///   profile: Complete template or nil for an explicit empty record.
    /// Returns:
    ///   Versioned bytes to authenticate and encrypt in the shared vault.
    /// Throws:
    ///   Encoding or template-size failures.
    private func encode(_ profile: OwnerFaceProfile?) throws -> Data {
        let data = try JSONEncoder().encode(Record(version: 1, profile: profile))
        guard data.count <= OwnerFaceSettings.maximumTemplateBytes else { throw Failure.invalidTemplate }
        return data
    }

    /// Validates the face-specific contract after vault authentication has succeeded.
    ///
    /// Args:
    ///   data: Authenticated, decrypted face record bytes.
    /// Returns:
    ///   Valid features or the explicit empty/deleted state.
    /// Throws:
    ///   An incompatible-model error without rewriting the saved record, or a malformed-template error.
    private func decode(_ data: Data) throws -> OwnerFaceProfile? {
        guard data.count <= OwnerFaceSettings.maximumTemplateBytes else { throw Failure.invalidTemplate }
        let header = try JSONDecoder().decode(RecordHeader.self, from: data)
        guard header.version == 1 else { throw Failure.invalidTemplate }
        if let profile = header.profile, profile.modelVersion != OwnerFaceSettings.modelVersion {
            throw Failure.incompatibleModel
        }
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.version == 1, record.profile?.isValid ?? true else { throw Failure.invalidTemplate }
        return record.profile
    }
}
