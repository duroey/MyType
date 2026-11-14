import Foundation

/// Shared, bounded defaults for the application's encrypted private-record container.
enum PrivateVaultSettings {
    static let formatVersion = 1
    static let vaultFileName = "private-vault.enc"
    static let lockFileName = ".private-vault.lock"
    static let authenticatedDomain = "com.mytype.private-vault.envelope.v1"
    static let initialPromptDelay: TimeInterval = 0.30

    struct Configuration: Sendable {
        var maximumEncryptedBytes = 8 * 1_024 * 1_024
        var maximumPlaintextBytes = 6 * 1_024 * 1_024
        var maximumItemBytes = 1_024 * 1_024
        var maximumRecords = 4_096
        var maximumIdentifierBytes = 4_096
        var maximumLegacyDirectoryEntries = 8_192
        var lockTimeout: TimeInterval = 3
        var lockPollInterval: TimeInterval = 0.01

        var isValid: Bool {
            maximumEncryptedBytes > 0 && maximumPlaintextBytes > 0
                && maximumPlaintextBytes < maximumEncryptedBytes
                && maximumItemBytes > 0 && maximumItemBytes <= maximumPlaintextBytes
                && maximumRecords > 0 && maximumIdentifierBytes > 0
                && maximumLegacyDirectoryEntries > 0
                && lockTimeout.isFinite && lockTimeout > 0
                && lockPollInterval.isFinite && lockPollInterval > 0 && lockPollInterval <= lockTimeout
        }
    }
}
