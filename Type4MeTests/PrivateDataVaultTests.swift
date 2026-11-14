import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Type4Me

final class PrivateDataVaultTests: XCTestCase {
    private final class FixtureKey: PrivateVaultKeyProviding, @unchecked Sendable {
        private let stateLock = NSLock()
        private var unlocked = false
        private var callStorage: [(Bool, Bool)] = []
        var value = SymmetricKey(size: .bits256)
        var failure: Error?
        var onRead: (() -> Void)?

        var isUnlocked: Bool { stateLock.withLock { unlocked } }
        var calls: [(Bool, Bool)] { stateLock.withLock { callStorage } }

        /// Supplies only synthetic random keys, with no real system authorization.
        func key(allowInteraction: Bool, createIfMissing: Bool) throws -> SymmetricKey {
            stateLock.withLock { callStorage.append((allowInteraction, createIfMissing)) }
            onRead?()
            if let failure { throw failure }
            stateLock.withLock { unlocked = true }
            return value
        }

        /// Revokes fixture state without touching any user keychain or files.
        func lock() { stateLock.withLock { unlocked = false } }
    }

    private var directory: URL!
    private var provider: FixtureKey!
    private var vault: PrivateDataVault!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("private-vault-\(UUID().uuidString)")
        provider = FixtureKey()
        vault = PrivateDataVault(directory: directory, keyProvider: provider)
    }

    override func tearDownWithError() throws {
        if let directory, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        vault = nil
        provider = nil
        directory = nil
    }

    /// Operations require a deliberate unlock and cannot trigger a provider read themselves.
    func testLockedBusinessOperationsNeverReadTheMasterKey() {
        XCTAssertFalse(vault.hasEncryptedStore)
        XCTAssertFalse(vault.isUnlocked)
        XCTAssertThrowsError(try vault.load(namespace: "fixture", account: "one"))
        XCTAssertThrowsError(try vault.save(Data("secret".utf8), namespace: "fixture", account: "one"))
        XCTAssertThrowsError(try vault.delete(namespace: "fixture", account: "one"))
        XCTAssertThrowsError(try vault.contains(namespace: "fixture", account: "one"))
        XCTAssertEqual(provider.calls.count, 0)
    }

    /// A readiness badge may inspect presence without silently changing filesystem permissions.
    func testEncryptedStorePresenceIsReadOnly() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertFalse(vault.hasEncryptedStore)
        let after = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((after[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        XCTAssertEqual(provider.calls.count, 0)
    }

    /// Presence badges use authenticated IDs and metadata, with no key-provider operation.
    func testKnownPresenceIsUnknownUntilUnlockAndTracksLocalWrites() throws {
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "one"))
        XCTAssertEqual(provider.calls.count, 0)
        try vault.unlock(allowInteraction: true)
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "one"), false)
        try vault.save(Data("secret".utf8), namespace: "fixture", account: "one")
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "one"), true)
        provider.failure = POSIXError(.EACCES)
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "one"), true)
        XCTAssertEqual(provider.calls.count, 1)
        try vault.delete(namespace: "fixture", account: "one")
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "one"), false)
        vault.lock()
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "one"))
        XCTAssertEqual(provider.calls.count, 1)
    }

    /// Another writer invalidates metadata-only presence until a genuine read authenticates it.
    func testKnownPresenceBecomesUnknownAfterAnotherCoordinatorWrites() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("first".utf8), namespace: "fixture", account: "one")
        let otherProvider = FixtureKey()
        otherProvider.value = provider.value
        let other = PrivateDataVault(directory: directory, keyProvider: otherProvider)
        try other.unlock(allowInteraction: false)
        try other.save(Data("second".utf8), namespace: "fixture", account: "two")
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "one"))
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "two"))
        XCTAssertEqual(try vault.load(namespace: "fixture", account: "two"), Data("second".utf8))
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "one"), true)
        XCTAssertEqual(try vault.knownPresence(namespace: "fixture", account: "two"), true)
        XCTAssertEqual(provider.calls.count, 1)
    }

    /// Presence observation does not decode or authenticate externally damaged ciphertext.
    func testKnownPresenceDoesNotReadDamagedCiphertext() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("first".utf8), namespace: "fixture", account: "one")
        let location = directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)
        try Data("not-an-encrypted-envelope".utf8).write(to: location, options: .atomic)
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "one"))
        XCTAssertEqual(provider.calls.count, 1)
        XCTAssertThrowsError(try vault.contains(namespace: "fixture", account: "one"))
        XCTAssertNil(try vault.knownPresence(namespace: "fixture", account: "one"))
    }

    /// All record kinds reuse one key while authenticated ciphertext contains no clear secret bytes.
    func testMixedRecordsRoundTripUnderOneMasterKey() throws {
        try vault.unlock(allowInteraction: true)
        for (namespace, account, secret) in [("asr", "volcano", "fixture-volcano-secret"),
                                            ("llm", "openai", "fixture-openai-secret"),
                                            ("scalar", "github", "fixture-github-refresh"),
                                            ("face", "owner", "fixture-face-template")] {
            let data = Data(secret.utf8)
            try vault.save(data, namespace: namespace, account: account)
            XCTAssertEqual(try vault.load(namespace: namespace, account: account), data)
            XCTAssertTrue(try vault.contains(namespace: namespace, account: account))
        }
        XCTAssertEqual(provider.calls.count, 1)
        XCTAssertEqual(provider.calls.first?.0, true)
        XCTAssertEqual(provider.calls.first?.1, true)
        let disk = try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName))
        XCTAssertNil(disk.range(of: Data("fixture-volcano-secret".utf8)))
        XCTAssertNil(disk.range(of: Data("fixture-face-template".utf8)))
        XCTAssertFalse(try vault.contains(namespace: "fixture", account: "missing"))
        XCTAssertEqual(provider.calls.count, 1)
    }

    /// New encryptions of identical contents use distinct random nonces and authenticated bytes.
    func testNonceIsNotReusedForRepeatedIdenticalWrites() throws {
        try vault.unlock(allowInteraction: true)
        let secret = Data("repeatable-fixture".utf8)
        try vault.save(secret, namespace: "fixture", account: "one")
        let first = try encryptedBox()
        try vault.save(secret, namespace: "fixture", account: "one")
        let second = try encryptedBox()
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first.prefix(12), second.prefix(12))
    }

    /// Authentication and envelope failures never read or promote a plaintext legacy fallback.
    func testTamperedTruncatedAndWrongKeyVaultsFailWithoutOverwritingData() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("encrypted-fixture".utf8), namespace: "fixture", account: "one")
        let location = directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)
        let original = try Data(contentsOf: location)
        let legacy = LocalCredentialFileStore(directory: directory)
        try legacy.save(Data("legacy-fallback".utf8), namespace: "fixture", account: "one")
        var tampered = try encryptedBox()
        tampered[tampered.count - 1] ^= 1
        let envelope = try JSONSerialization.data(withJSONObject: ["version": 1, "sealed": tampered.base64EncodedString()])
        try legacy.writeFile(envelope, named: PrivateVaultSettings.vaultFileName)
        XCTAssertThrowsError(try vault.load(namespace: "fixture", account: "one"))
        XCTAssertEqual(try Data(contentsOf: location), envelope)
        XCTAssertTrue(try legacy.contains(namespace: "fixture", account: "one"))
        try legacy.writeFile(Data(original.prefix(19)), named: PrivateVaultSettings.vaultFileName)
        XCTAssertThrowsError(try vault.save(Data("replacement".utf8), namespace: "fixture", account: "two"))
        XCTAssertEqual(try Data(contentsOf: location), Data(original.prefix(19)))
        try legacy.writeFile(original, named: PrivateVaultSettings.vaultFileName)
        let wrongProvider = FixtureKey()
        let wrong = PrivateDataVault(directory: directory, keyProvider: wrongProvider)
        XCTAssertThrowsError(try wrong.unlock(allowInteraction: true))
        XCTAssertEqual(wrongProvider.calls.first?.1, false)
        XCTAssertFalse(wrong.isUnlocked)
        XCTAssertEqual(try Data(contentsOf: location), original)
    }

    /// An unavailable key for existing ciphertext is never replaced by a new key or empty vault.
    func testExistingCiphertextNeverPermitsKeyRecreation() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("fixture".utf8), namespace: "fixture", account: "one")
        let previous = try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName))
        let missingProvider = FixtureKey()
        missingProvider.failure = POSIXError(.ENOENT)
        let reopened = PrivateDataVault(directory: directory, keyProvider: missingProvider)
        XCTAssertThrowsError(try reopened.unlock(allowInteraction: true))
        XCTAssertEqual(missingProvider.calls.first?.1, false)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)), previous)
    }

    /// Explicit locking clears the cached vault key; reads remain noninteractive until another unlock.
    func testLockAndReopenReuseEncryptedDataWithoutNewBusinessAuthorization() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("fixture".utf8), namespace: "fixture", account: "one")
        vault.lock()
        XCTAssertFalse(vault.isUnlocked)
        XCTAssertThrowsError(try vault.load(namespace: "fixture", account: "one"))
        XCTAssertEqual(provider.calls.count, 1)
        try vault.unlock(allowInteraction: false)
        XCTAssertEqual(provider.calls.count, 2)
        XCTAssertEqual(provider.calls.last?.0, false)
        XCTAssertEqual(provider.calls.last?.1, false)
        XCTAssertEqual(try vault.load(namespace: "fixture", account: "one"), Data("fixture".utf8))
    }

    /// A lock racing an in-flight authorization cannot revive the old session on completion.
    func testLockBoundaryRejectsAnEarlierUnlockCompletion() {
        provider.onRead = { [weak vault] in vault?.lock() }
        XCTAssertThrowsError(try vault.unlock(allowInteraction: true))
        XCTAssertFalse(vault.isUnlocked)
    }

    /// Public transaction closures can re-enter load/save/delete without staging or deadlock.
    func testRecursiveTransactionsPersistEachWriteAndKeepOtherRecords() throws {
        try vault.unlock(allowInteraction: true)
        try vault.withExclusiveAccess {
            try vault.save(Data("first".utf8), namespace: "fixture", account: "one")
            try vault.withExclusiveAccess {
                XCTAssertEqual(try vault.load(namespace: "fixture", account: "one"), Data("first".utf8))
                try vault.save(Data("second".utf8), namespace: "fixture", account: "two")
            }
            try vault.delete(namespace: "fixture", account: "one")
        }
        XCTAssertNil(try vault.load(namespace: "fixture", account: "one"))
        XCTAssertEqual(try vault.load(namespace: "fixture", account: "two"), Data("second".utf8))
    }

    /// Legacy imports are retryable, preserve newer values, respect namespaces and retire sources last.
    func testMigrationKeepsNewValuesAndDoesNotReadUnrelatedNamespaces() throws {
        let legacy = LocalCredentialFileStore(directory: directory)
        try legacy.save(Data("old-one".utf8), namespace: "owned", account: "one")
        try legacy.save(Data("old-two".utf8), namespace: "owned", account: "two")
        try legacy.save(Data("unrelated".utf8), namespace: "other-app", account: "other")
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("new-one".utf8), namespace: "owned", account: "one")
        XCTAssertEqual(try vault.migrateLegacyItems(namespaces: ["owned"]), 2)
        XCTAssertEqual(try vault.load(namespace: "owned", account: "one"), Data("new-one".utf8))
        XCTAssertEqual(try vault.load(namespace: "owned", account: "two"), Data("old-two".utf8))
        XCTAssertFalse(try legacy.contains(namespace: "owned", account: "one"))
        XCTAssertTrue(try legacy.contains(namespace: "other-app", account: "other"))
        XCTAssertEqual(try vault.migrateLegacyItems(namespaces: ["owned"]), 0)
    }

    /// A late old-file reappearance cannot undo an explicit encrypted deletion.
    func testTombstonePreventsLegacyResurrection() throws {
        try vault.unlock(allowInteraction: true)
        try vault.save(Data("old".utf8), namespace: "owned", account: "one")
        try vault.delete(namespace: "owned", account: "one")
        let legacy = LocalCredentialFileStore(directory: directory)
        try legacy.save(Data("stale-old-file".utf8), namespace: "owned", account: "one")
        XCTAssertNil(try vault.load(namespace: "owned", account: "one"))
        XCTAssertEqual(try vault.migrateLegacyItems(namespaces: ["owned"]), 1)
        XCTAssertNil(try vault.load(namespace: "owned", account: "one"))
        try vault.save(Data("explicit-new".utf8), namespace: "owned", account: "one")
        XCTAssertEqual(try vault.load(namespace: "owned", account: "one"), Data("explicit-new".utf8))
    }

    /// A failed encryption/size boundary leaves plaintext input and the previously committed vault intact.
    func testMigrationFailureRetainsSourceAndCanRetry() throws {
        let legacy = LocalCredentialFileStore(directory: directory)
        try legacy.save(Data(repeating: 7, count: 80), namespace: "owned", account: "one")
        var limited = PrivateVaultSettings.Configuration()
        limited.maximumItemBytes = 16
        let restrictive = PrivateDataVault(directory: directory, keyProvider: provider, configuration: limited)
        try restrictive.unlock(allowInteraction: true)
        let location = directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)
        let original = try Data(contentsOf: location)
        XCTAssertThrowsError(try restrictive.migrateLegacyItems(namespaces: ["owned"]))
        XCTAssertTrue(try legacy.contains(namespace: "owned", account: "one"))
        XCTAssertEqual(try Data(contentsOf: location), original)
        try vault.unlock(allowInteraction: false)
        XCTAssertEqual(try vault.migrateLegacyItems(namespaces: ["owned"]), 1)
        XCTAssertEqual(try vault.load(namespace: "owned", account: "one"), Data(repeating: 7, count: 80))
    }

    /// One missing record may migrate lazily only after the session is already unlocked.
    func testLazyMigrationRequiresUnlockAndRetiresVerifiedSource() throws {
        let legacy = LocalCredentialFileStore(directory: directory)
        try legacy.save(Data("lazy-fixture".utf8), namespace: "owned", account: "one")
        XCTAssertThrowsError(try vault.load(namespace: "owned", account: "one"))
        XCTAssertEqual(provider.calls.count, 0)
        try vault.unlock(allowInteraction: true)
        XCTAssertEqual(try vault.load(namespace: "owned", account: "one"), Data("lazy-fixture".utf8))
        XCTAssertFalse(try legacy.contains(namespace: "owned", account: "one"))
    }

    /// Separate coordinator instances serialize against the same lock instead of dropping other writes.
    func testIndependentCoordinatorsDoNotLoseConcurrentRecords() throws {
        try vault.unlock(allowInteraction: true)
        let otherProvider = FixtureKey()
        otherProvider.value = provider.value
        let other = PrivateDataVault(directory: directory, keyProvider: otherProvider)
        try other.unlock(allowInteraction: false)
        let queue = DispatchQueue(label: "private-vault-concurrent-test", attributes: .concurrent)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for index in 0..<24 {
            group.enter()
            queue.async { [vault = vault!] in
                defer { group.leave() }
                do {
                    try (index.isMultiple(of: 2) ? vault : other).save(
                        Data("fixture-\(index)".utf8), namespace: "owned", account: "record-\(index)")
                } catch { errors.append(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(errors.count, 0)
        for index in 0..<24 {
            XCTAssertEqual(try vault.load(namespace: "owned", account: "record-\(index)"), Data("fixture-\(index)".utf8))
        }
    }

    /// Concurrent first launches must safely create one stable lock and container before writing.
    func testConcurrentFirstInitializationPreservesEveryRecord() throws {
        let key = provider.value
        let queue = DispatchQueue(label: "private-vault-first-launch-test", attributes: .concurrent)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for index in 0..<12 {
            group.enter()
            queue.async { [directory = directory!] in
                defer { group.leave() }
                do {
                    let provider = FixtureKey()
                    provider.value = key
                    let instance = PrivateDataVault(directory: directory, keyProvider: provider)
                    try instance.unlock(allowInteraction: true)
                    try instance.save(Data("fixture-\(index)".utf8), namespace: "first-launch", account: "record-\(index)")
                } catch { errors.append(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(errors.count, 0)
        try vault.unlock(allowInteraction: false)
        for index in 0..<12 {
            XCTAssertEqual(try vault.load(namespace: "first-launch", account: "record-\(index)"), Data("fixture-\(index)".utf8))
        }
    }

    /// Both the container and its lock reject linked paths and retain private permissions.
    func testPrivatePermissionsAndUnsafeVaultPaths() throws {
        try vault.unlock(allowInteraction: true)
        let location = directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let original = try Data(contentsOf: location)
        let renamed = directory.appendingPathComponent("original.enc")
        try FileManager.default.moveItem(at: location, to: renamed)
        try FileManager.default.createSymbolicLink(at: location, withDestinationURL: renamed)
        XCTAssertThrowsError(try vault.save(Data("bad".utf8), namespace: "owned", account: "one"))
        XCTAssertEqual(try Data(contentsOf: renamed), original)
        XCTAssertTrue(vault.hasEncryptedStore)
    }

    /// Truncation or replacement of the lock path cannot bypass source-file validation.
    func testUnsafeLockAndLegacyEnumerationAreRejected() throws {
        try vault.unlock(allowInteraction: true)
        let legacy = LocalCredentialFileStore(directory: directory)
        let destination = directory.appendingPathComponent("unrelated-file")
        try Data("external".utf8).write(to: destination)
        let accountFile = directory.appendingPathComponent(try legacy.itemFileName(namespace: "owned", account: "one"))
        try FileManager.default.createSymbolicLink(at: accountFile, withDestinationURL: destination)
        XCTAssertThrowsError(try vault.migrateLegacyItems(namespaces: ["owned"]))
        let lock = directory.appendingPathComponent(PrivateVaultSettings.lockFileName)
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: destination)
        XCTAssertThrowsError(try vault.load(namespace: "owned", account: "one"))
    }

    /// Unknown envelopes and non-256-bit master keys cannot initialize an apparently usable vault.
    func testUnsupportedVersionAndWrongKeySizeAreRejected() throws {
        provider.value = SymmetricKey(size: .bits128)
        XCTAssertThrowsError(try vault.unlock(allowInteraction: true))
        XCTAssertFalse(vault.hasEncryptedStore)
        provider.value = SymmetricKey(size: .bits256)
        try vault.unlock(allowInteraction: true)
        let legacy = LocalCredentialFileStore(directory: directory)
        let data = try JSONSerialization.data(withJSONObject: ["version": 999, "sealed": try encryptedBox().base64EncodedString()])
        try legacy.writeFile(data, named: PrivateVaultSettings.vaultFileName)
        XCTAssertThrowsError(try vault.load(namespace: "owned", account: "one"))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName)), data)
    }

    /// Reads only a synthetic test envelope to compare nonce/ciphertext identities.
    private func encryptedBox() throws -> Data {
        let bytes = try Data(contentsOf: directory.appendingPathComponent(PrivateVaultSettings.vaultFileName))
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let encoded = try XCTUnwrap(document["sealed"] as? String)
        return try XCTUnwrap(Data(base64Encoded: encoded))
    }

    private final class LockedErrors: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Error] = []
        var count: Int { lock.withLock { values.count } }
        func append(_ error: Error) { lock.withLock { values.append(error) } }
    }
}
