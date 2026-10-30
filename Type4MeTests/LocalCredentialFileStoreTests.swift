import Darwin
import XCTest
@testable import Type4Me

final class LocalCredentialFileStoreTests: XCTestCase {
    private var root: URL!
    private var store: LocalCredentialFileStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("local-credential-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = LocalCredentialFileStore(directory: root.appendingPathComponent("private", isDirectory: true))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    /// Production and isolated profiles use the same file-backed credential policy.
    func testStoragePolicyIsMetadataOnlyAndAlwaysLocal() {
        XCTAssertTrue(KeychainService.usesLocalCredentialStorage)
    }

    /// Missing files are nil, and scalar or grouped bytes survive replacement and deletion.
    func testLocalBytesRoundTripWithoutAKeychain() throws {
        XCTAssertNil(try store.load(namespace: "fixture.scalar", account: "apiKey"))
        let first = Data("fixture-value".utf8)
        try store.save(first, namespace: "fixture.scalar", account: "apiKey")
        XCTAssertEqual(try store.load(namespace: "fixture.scalar", account: "apiKey"), first)
        let replacement = Data([0, 1, 2, 255])
        try store.save(replacement, namespace: "fixture.scalar", account: "apiKey")
        XCTAssertEqual(try store.load(namespace: "fixture.scalar", account: "apiKey"), replacement)
        try store.delete(namespace: "fixture.scalar", account: "apiKey")
        XCTAssertNil(try store.load(namespace: "fixture.scalar", account: "apiKey"))
        try store.delete(namespace: "fixture.scalar", account: "apiKey")
    }

    /// A private directory and every published file use the owner's permissions only.
    func testDirectoryAndEveryReplacementUsePrivatePermissions() throws {
        for value in ["first-fixture", "second-fixture"] {
            try store.save(Data(value.utf8), namespace: "fixture.group", account: "provider")
            let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture.group", account: "provider"))
            XCTAssertEqual(try permissions(store.directory), 0o700)
            XCTAssertEqual(try permissions(file), 0o600)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [file.lastPathComponent])
        }
    }

    /// Namespace/account boundaries remain unambiguous even with punctuation and path-like accounts.
    func testEncodedNamesCannotCollideOrEscapeThePrivateDirectory() throws {
        let first = try store.itemFileName(namespace: "a|b", account: "c")
        let second = try store.itemFileName(namespace: "a", account: "b|c")
        XCTAssertNotEqual(first, second)
        let pathLike = try store.itemFileName(namespace: "fixture", account: "../nested/密钥")
        XCTAssertFalse(pathLike.contains("/"))
        try store.save(Data("fixture".utf8), namespace: "fixture", account: "../nested/密钥")
        XCTAssertEqual(try store.load(namespace: "fixture", account: "../nested/密钥"), Data("fixture".utf8))
        XCTAssertThrowsError(try store.readFile(named: "../outside"))
    }

    /// Credential operations reject a symlink and never read, replace, or delete its target.
    func testItemSymlinkIsRejectedForEveryOperation() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside")
        let fixture = Data("outside-fixture".utf8)
        try fixture.write(to: outside)
        let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture", account: "apiKey"))
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertThrowsError(try store.load(namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.save(Data("replacement".utf8), namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.delete(namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(try Data(contentsOf: outside), fixture)
        XCTAssertTrue(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    /// A linked managed directory cannot redirect storage or have its target chmodded.
    func testDirectorySymlinkIsRejectedBeforeAnyMutation() throws {
        let outside = root.appendingPathComponent("outside-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
        try FileManager.default.createSymbolicLink(at: store.directory, withDestinationURL: outside)
        XCTAssertThrowsError(try store.load(namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.save(Data("fixture".utf8), namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.delete(namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(try permissions(outside), 0o755)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    /// Non-regular destinations fail promptly instead of blocking on a FIFO or replacing a directory.
    func testNonRegularItemsAreRejected() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(mkfifo(file.path, mode_t(0o600)), 0)
        XCTAssertThrowsError(try store.load(namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.save(Data("fixture".utf8), namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.delete(namespace: "fixture", account: "apiKey"))
    }

    /// A hard link cannot use a credential operation to change another file identity.
    func testHardLinkedItemIsRejectedWithoutChangingTheOriginal() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("linked-original")
        let fixture = Data("outside-fixture".utf8)
        try fixture.write(to: outside)
        let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture", account: "apiKey"))
        try FileManager.default.linkItem(at: outside, to: file)
        XCTAssertThrowsError(try store.load(namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.save(Data("replacement".utf8), namespace: "fixture", account: "apiKey"))
        XCTAssertThrowsError(try store.delete(namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(try Data(contentsOf: outside), fixture)
    }

    /// Oversized reads are errors, and a rejected replacement leaves prior complete bytes intact.
    func testSizeBoundsDoNotConvertErrorsToMissingItems() throws {
        store.configuration.maximumItemBytes = 16
        let fixture = Data("original".utf8)
        try store.save(fixture, namespace: "fixture", account: "apiKey")
        XCTAssertThrowsError(try store.save(Data(repeating: 1, count: 17), namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(try store.load(namespace: "fixture", account: "apiKey"), fixture)
        let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture", account: "apiKey"))
        try Data(repeating: 1, count: 17).write(to: file)
        XCTAssertThrowsError(try store.load(namespace: "fixture", account: "apiKey"))
    }

    /// Reads tighten an existing owned file's permissions instead of exposing future writes.
    func testExistingOwnedFilesAreRestrictedToTheCurrentAccount() throws {
        try store.save(Data("fixture".utf8), namespace: "fixture", account: "apiKey")
        let file = store.directory.appendingPathComponent(try store.itemFileName(namespace: "fixture", account: "apiKey"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNotNil(try store.load(namespace: "fixture", account: "apiKey"))
        XCTAssertEqual(try permissions(store.directory), 0o700)
        XCTAssertEqual(try permissions(file), 0o600)
    }

    /// Reads only permission metadata from this test's temporary paths.
    ///
    /// Args:
    ///   url: Isolated directory or file to inspect.
    /// Returns:
    ///   POSIX permission bits used for assertions.
    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue & 0o777
    }
}
