import CryptoKit
import Darwin
import Foundation

/// Reuses one vault coordinator per profile so all private stores share its key and file lock.
enum PrivateVaultRegistry {
    private static let lock = NSLock()
    private static var stores: [String: PrivateDataVault] = [:]

    /// Keeps unconfigured XCTest consumers isolated across separate test processes.
    static let defaultTestingDirectory: URL = {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MyType-default-vault-tests-\(UUID().uuidString)", isDirectory: true)
        atexit {
            try? FileManager.default.removeItem(at: PrivateVaultRegistry.defaultTestingDirectory)
        }
        return directory
    }()

    static var sharedVault: PrivateDataVault {
        let directory = isTesting ? defaultTestingDirectory : AppIdentity.appSupportDirectory()
        return vault(directory: directory, testing: isTesting)
    }

    static var usesEphemeralKeys: Bool { isTesting }

    /// Resolves one shared coordinator without reading a system keychain or any user secret.
    ///
    /// Args:
    ///   directory: Existing application profile or isolated test directory.
    ///   testing: Whether the caller requires an in-memory key instead of system credentials.
    /// Returns:
    ///   A stable coordinator for the same directory and key-provider policy.
    static func vault(directory: URL, testing: Bool) -> PrivateDataVault {
        lock.lock()
        defer { lock.unlock() }
        let identifier = (testing ? "test:" : "app:") + directory.standardizedFileURL.path
        if let store = stores[identifier] { return store }
        let provider: any PrivateVaultKeyProviding = testing ? EphemeralVaultKey() : PrivateVaultKeyStore.shared
        let store = PrivateDataVault(directory: directory, keyProvider: provider)
        if testing {
            // The key is a random fixture kept only in this test process, including simulated reopens.
            try? store.unlock(allowInteraction: false)
        }
        stores[identifier] = store
        return store
    }

    private static var isTesting: Bool {
        #if DEBUG
        let process = ProcessInfo.processInfo
        let name = process.processName.lowercased()
        return process.environment["XCTestConfigurationFilePath"] != nil
            || name == "xctest" || name.hasSuffix("packagetests")
            || CommandLine.arguments.first?.contains(".xctest") == true
        #else
        return false
        #endif
    }

    /// Supplies isolated test keys while exercising exactly the production encrypted file format.
    private final class EphemeralVaultKey: PrivateVaultKeyProviding, @unchecked Sendable {
        private let stateLock = NSLock()
        private let value = SymmetricKey(size: .bits256)
        private var unlocked = true

        var isUnlocked: Bool { stateLock.withLock { unlocked } }

        /// Returns a fixture key without calling Security or collecting user authorization.
        ///
        /// Args:
        ///   allowInteraction: Ignored because tests never interact with system authorization.
        ///   createIfMissing: Ignored because this fixture already owns a process-local key.
        /// Returns:
        ///   The same random fixture key across test-profile reopen operations.
        func key(allowInteraction: Bool, createIfMissing: Bool) throws -> SymmetricKey {
            stateLock.withLock { unlocked = true }
            return value
        }

        /// Revokes the fixture's current unlock state without deleting its persisted ciphertext.
        func lock() { stateLock.withLock { unlocked = false } }
    }
}
