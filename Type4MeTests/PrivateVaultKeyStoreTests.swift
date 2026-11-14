import CryptoKit
import Foundation
import Security
import XCTest
@testable import Type4Me

final class PrivateVaultKeyStoreTests: XCTestCase {
    private typealias ReadResult = (status: OSStatus, data: Data?)

    private final class FakeInteraction: PrivateVaultUserInteractionControlling, @unchecked Sendable {
        private let lock = NSLock()
        var allowed = true
        var getStatus: OSStatus = errSecSuccess
        var setStatuses: [OSStatus] = []
        private(set) var changes: [Bool] = []

        /// Reports isolated test policy rather than reading the real system's Keychain policy.
        func currentAllowed() -> (status: OSStatus, allowed: Bool) {
            lock.withLock { (getStatus, allowed) }
        }

        /// Records policy changes and models controlled policy failures.
        func setAllowed(_ allowed: Bool) -> OSStatus {
            lock.withLock {
                changes.append(allowed)
                let status = setStatuses.isEmpty ? errSecSuccess : setStatuses.removeFirst()
                if status == errSecSuccess { self.allowed = allowed }
                return status
            }
        }
    }

    private final class FakeBackend: PrivateVaultKeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        var item: Data?
        var readStatus: OSStatus?
        var addStatus: OSStatus = errSecSuccess
        var deleteStatus: OSStatus = errSecSuccess
        var duplicateWinner: Data?
        var corruptReadBack = false
        var onRead: (() -> Void)?
        private(set) var reads = 0
        private(set) var adds = 0
        private(set) var deletes = 0
        private(set) var identities: [String] = []

        /// Returns only synthetic test bytes, optionally simulating an authorization failure.
        func read(service: String, account: String) -> ReadResult {
            let result: ReadResult = lock.withLock {
                reads += 1
                identities.append(service + "/" + account)
                if let readStatus { return (readStatus, nil) }
                if let item {
                    if corruptReadBack, adds > 0 {
                        var different = item
                        different[0] ^= 1
                        return (errSecSuccess, different)
                    }
                    return (errSecSuccess, item)
                }
                return (errSecItemNotFound, nil)
            }
            onRead?()
            return result
        }

        /// Creates a synthetic item or models another process winning the create race.
        func add(_ data: Data, service: String, account: String) -> OSStatus {
            lock.withLock {
                adds += 1
                identities.append(service + "/" + account)
                if addStatus == errSecDuplicateItem { item = duplicateWinner }
                else if addStatus == errSecSuccess { item = data }
                return addStatus
            }
        }

        /// Records legacy-template removal without ever touching a real Keychain item.
        func delete(service: String, account: String) -> OSStatus {
            lock.withLock {
                deletes += 1
                identities.append(service + "/" + account)
                if deleteStatus == errSecSuccess { item = nil }
                return deleteStatus
            }
        }
    }

    private final class ConcurrentResults: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Data] = []
        private var errors: [Error] = []

        /// Keeps concurrent test observations race-free without invoking product storage callbacks.
        func record(_ result: Result<SymmetricKey, Error>) {
            lock.withLock {
                switch result {
                case .success(let key): values.append(key.withUnsafeBytes { Data($0) })
                case .failure(let error): errors.append(error)
                }
            }
        }

        var snapshot: (values: [Data], errors: [Error]) { lock.withLock { (values, errors) } }
    }

    private let syntheticKey = Data(repeating: 0x2A, count: PrivateVaultKeyStore.keyByteCount)

    /// Builds an injected store; no test initializes the system backend or invokes real Keychain APIs.
    private func makeStore(_ backend: FakeBackend, _ policy: FakeInteraction) -> PrivateVaultKeyStore {
        PrivateVaultKeyStore(backend: backend, interaction: policy)
    }

    /// Reads use the one fixed item with UI disabled and restore the previous policy afterwards.
    func testBackgroundReadUsesFixedMasterItemAndRestoresPolicy() throws {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.item = syntheticKey
        backend.onRead = { XCTAssertFalse(policy.currentAllowed().allowed) }
        let store = makeStore(backend, policy)
        let key = try store.key(allowInteraction: false, createIfMissing: false)
        XCTAssertEqual(key.withUnsafeBytes { Data($0) }, syntheticKey)
        XCTAssertEqual(backend.identities, ["com.mytype.private-vault/master-key"])
        XCTAssertEqual(policy.changes, [false, true])
        XCTAssertTrue(policy.currentAllowed().allowed)
        XCTAssertTrue(store.isUnlocked)
    }

    /// A cached application key serves any later caller without more Keychain or policy operations.
    func testCacheAvoidsPerProviderReadsAndLockRequiresFreshRead() throws {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.item = syntheticKey
        let store = makeStore(backend, policy)
        _ = try store.key(allowInteraction: true, createIfMissing: false)
        for _ in 0..<20 { _ = try store.key(allowInteraction: false, createIfMissing: false) }
        XCTAssertEqual(backend.reads, 1)
        XCTAssertEqual(policy.changes.count, 2)
        store.lock()
        XCTAssertFalse(store.isUnlocked)
        _ = try store.key(allowInteraction: false, createIfMissing: false)
        XCTAssertEqual(backend.reads, 2)
    }

    /// Missing records are not silently recreated by ordinary reads.
    func testMissingMasterKeyDoesNotCreateAReplacement() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: false, createIfMissing: false)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .keyMissing)
        }
        XCTAssertEqual(backend.adds, 0)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertTrue(policy.currentAllowed().allowed)
    }

    /// Creation requires a separate explicit foreground action, even when an item is absent.
    func testBackgroundCreationIsRejectedBeforeAnySystemOperation() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: false, createIfMissing: true)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .interactionRequired)
        }
        XCTAssertEqual(backend.reads, 0)
        XCTAssertEqual(backend.adds, 0)
        XCTAssertTrue(policy.changes.isEmpty)
    }

    /// Initialization saves a 32-byte key and reads back the identical item before unlocking.
    func testExplicitCreationVerifiesBeforeCachingAndRestoresDisabledPolicy() throws {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        policy.allowed = false
        backend.onRead = { XCTAssertTrue(policy.currentAllowed().allowed) }
        let store = makeStore(backend, policy)
        let key = try store.key(allowInteraction: true, createIfMissing: true)
        XCTAssertEqual(backend.adds, 1)
        XCTAssertEqual(backend.reads, 2)
        XCTAssertEqual(backend.item?.count, 32)
        XCTAssertEqual(key.withUnsafeBytes { Data($0) }, backend.item)
        XCTAssertEqual(policy.changes, [true, false])
        XCTAssertFalse(policy.currentAllowed().allowed)
        XCTAssertTrue(store.isUnlocked)
    }

    /// The winning existing record is reused after a cross-process duplicate-create race.
    func testDuplicateCreationReusesExistingKeyWithoutOverwriting() throws {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.addStatus = errSecDuplicateItem
        backend.duplicateWinner = syntheticKey
        let store = makeStore(backend, policy)
        let key = try store.key(allowInteraction: true, createIfMissing: true)
        XCTAssertEqual(key.withUnsafeBytes { Data($0) }, syntheticKey)
        XCTAssertEqual(backend.item, syntheticKey)
        XCTAssertEqual(backend.adds, 1)
        XCTAssertEqual(backend.deletes, 0)
    }

    /// Denied, cancelled and unavailable records stay distinct from an absent item.
    func testAuthorizationFailuresNeverCreateOrCacheAnotherKey() {
        let failures: [(OSStatus, PrivateVaultKeyStoreError)] = [
            (errSecUserCanceled, .cancelled),
            (errSecInteractionNotAllowed, .interactionRequired),
            (errSecInteractionRequired, .interactionRequired),
            (errSecAuthFailed, .interactionRequired),
            (errSecNotAvailable, .keychain(errSecNotAvailable)),
        ]
        for (status, expected) in failures {
            let backend = FakeBackend()
            let policy = FakeInteraction()
            backend.readStatus = status
            let store = makeStore(backend, policy)
            XCTAssertThrowsError(try store.key(allowInteraction: true, createIfMissing: true)) {
                XCTAssertEqual($0 as? PrivateVaultKeyStoreError, expected)
            }
            XCTAssertEqual(backend.adds, 0)
            XCTAssertFalse(store.isUnlocked)
            XCTAssertTrue(policy.currentAllowed().allowed)
        }
    }

    /// Malformed existing keys fail without updating, deleting or replacing the record.
    func testInvalidExistingKeyCannotBecomeAnInitializationRequest() {
        for size in [0, 1, 31, 33, 1024] {
            let backend = FakeBackend()
            let policy = FakeInteraction()
            backend.item = Data(repeating: 1, count: size)
            let store = makeStore(backend, policy)
            XCTAssertThrowsError(try store.key(allowInteraction: true, createIfMissing: true)) {
                XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .invalidKey)
            }
            XCTAssertEqual(backend.adds, 0)
            XCTAssertEqual(backend.deletes, 0)
            XCTAssertFalse(store.isUnlocked)
        }
    }

    /// A successful write with inconsistent read-back bytes cannot unlock the vault.
    func testReadBackMismatchDoesNotCacheTheProposedKey() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.corruptReadBack = true
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: true, createIfMissing: true)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .verificationFailed)
        }
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(backend.adds, 1)
        XCTAssertTrue(policy.currentAllowed().allowed)
    }

    /// Cancellation while saving restores policy and never caches generated key material.
    func testCreationFailureLeavesStoreLocked() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.addStatus = errSecUserCanceled
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: true, createIfMissing: true)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .cancelled)
        }
        XCTAssertNil(backend.item)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertTrue(policy.currentAllowed().allowed)
    }

    /// An unreadable interaction policy prevents the secret read entirely.
    func testPolicyReadFailureDoesNotAccessTheItem() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        policy.getStatus = errSecNotAvailable
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: false, createIfMissing: false)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .interactionPolicy(errSecNotAvailable))
        }
        XCTAssertEqual(backend.reads, 0)
        XCTAssertTrue(policy.changes.isEmpty)
    }

    /// Failed policy application attempts restoration before propagating the failure.
    func testPolicyChangeFailureRestoresThePreviousStateAndSkipsSecretRead() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        policy.setStatuses = [errSecNotAvailable, errSecSuccess]
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: false, createIfMissing: false)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .interactionPolicy(errSecNotAvailable))
        }
        XCTAssertEqual(policy.changes, [false, true])
        XCTAssertEqual(backend.reads, 0)
        XCTAssertFalse(store.isUnlocked)
    }

    /// Secret bytes must not become a cached key when restoring the legacy policy fails.
    func testPolicyRestoreFailureDoesNotUnlockTheStore() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.item = syntheticKey
        policy.setStatuses = [errSecSuccess, errSecNotAvailable]
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.key(allowInteraction: false, createIfMissing: false)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .interactionPolicy(errSecNotAvailable))
        }
        XCTAssertEqual(policy.changes, [false, true])
        XCTAssertFalse(store.isUnlocked)
    }

    /// Parallel provider requests share one initialization and never generate competing master keys.
    func testConcurrentRequestsCreateAndReadBackOnlyOnce() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        let store = makeStore(backend, policy)
        let group = DispatchGroup()
        let results = ConcurrentResults()
        for _ in 0..<16 {
            group.enter()
            DispatchQueue.global().async {
                results.record(Result { try store.key(allowInteraction: true, createIfMissing: true) })
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 3), .success)
        let snapshot = results.snapshot
        XCTAssertTrue(snapshot.errors.isEmpty)
        XCTAssertEqual(snapshot.values.count, 16)
        XCTAssertTrue(snapshot.values.allSatisfy { $0 == backend.item })
        XCTAssertEqual(backend.adds, 1)
        XCTAssertEqual(backend.reads, 2)
    }

    /// Explicit lock stays immediate and wins over a successful authorization completing later.
    func testLockDuringAuthorizationRejectsLateSuccess() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.item = syntheticKey
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        backend.onRead = {
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
        }
        let store = makeStore(backend, policy)
        let results = ConcurrentResults()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            results.record(Result { try store.key(allowInteraction: true, createIfMissing: false) })
            finished.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(store.isUnlocked)
        store.lock()
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(results.snapshot.errors.first as? PrivateVaultKeyStoreError, .interactionRequired)
    }

    /// The global UI policy is serialized even when separate store instances run concurrently.
    func testInteractionPolicyIsSharedAcrossStoreInstances() {
        let first = FakeBackend()
        let second = FakeBackend()
        let policy = FakeInteraction()
        first.item = syntheticKey
        second.item = syntheticKey
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        first.onRead = {
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
        }
        let storeA = makeStore(first, policy)
        let storeB = makeStore(second, policy)
        let finished = DispatchGroup()
        let results = ConcurrentResults()
        finished.enter()
        DispatchQueue.global().async {
            results.record(Result { try storeA.key(allowInteraction: false, createIfMissing: false) })
            finished.leave()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        finished.enter()
        DispatchQueue.global().async {
            results.record(Result { try storeB.key(allowInteraction: true, createIfMissing: false) })
            finished.leave()
        }
        // The second store cannot change the shared policy until the first call returns.
        XCTAssertEqual(policy.currentAllowed().allowed, false)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(results.snapshot.errors.isEmpty)
        XCTAssertEqual(policy.changes, [false, true, true, true])
        XCTAssertTrue(policy.currentAllowed().allowed)
    }

    /// Legacy migration is narrow, noninteractive, and never initializes the master key.
    func testLegacyFaceReadAndDeleteShareNoninteractivePolicy() throws {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        let face = Data("synthetic-face-template".utf8)
        backend.item = face
        backend.onRead = { XCTAssertFalse(policy.currentAllowed().allowed) }
        let store = makeStore(backend, policy)
        XCTAssertEqual(try store.readLegacyItemWithoutInteraction(
            service: "com.mytype.owner-face.v1", account: "enrolled-owner"), face)
        try store.deleteLegacyItemWithoutInteraction(service: "com.mytype.owner-face.v1", account: "enrolled-owner")
        XCTAssertEqual(policy.changes, [false, true, false, true])
        XCTAssertEqual(backend.adds, 0)
        XCTAssertEqual(backend.deletes, 1)
        XCTAssertFalse(store.isUnlocked)
    }

    /// Migration helpers cannot be repurposed to scan provider items or extract the master key.
    func testLegacyMigrationRejectsAnyOtherItemBeforeAccess() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.readLegacyItemWithoutInteraction(
            service: PrivateVaultKeyStore.service, account: PrivateVaultKeyStore.account)) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .keychain(errSecParam))
        }
        XCTAssertThrowsError(try store.deleteLegacyItemWithoutInteraction(service: "provider", account: "secret"))
        XCTAssertEqual(backend.reads, 0)
        XCTAssertEqual(backend.deletes, 0)
        XCTAssertTrue(policy.changes.isEmpty)
    }

    /// A denied legacy read neither retries with interaction nor creates replacement data.
    func testLegacyDeniedReadDoesNotPromptOrCreate() {
        let backend = FakeBackend()
        let policy = FakeInteraction()
        backend.readStatus = errSecInteractionRequired
        let store = makeStore(backend, policy)
        XCTAssertThrowsError(try store.readLegacyItemWithoutInteraction(
            service: "com.mytype.owner-face.v1", account: "enrolled-owner")) {
            XCTAssertEqual($0 as? PrivateVaultKeyStoreError, .interactionRequired)
        }
        XCTAssertEqual(policy.changes, [false, true])
        XCTAssertEqual(backend.adds, 0)
        XCTAssertFalse(store.isUnlocked)
    }
}
