import XCTest
@testable import Type4Me

final class DoubaoOfflineASRConfigTests: XCTestCase {
    /// Empty settings select the local default without inventing API credentials.
    func testDefaultConfigurationNeedsNoAPIKey() throws {
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: [:]))
        XCTAssertEqual(config.runtimeDirectory, DoubaoOfflineASRConfig.defaultRuntimeDirectory)
        XCTAssertEqual(Set(config.toCredentials().keys), ["runtimeDirectory"])
        XCTAssertTrue(DoubaoOfflineASRConfig.credentialFields.allSatisfy { !$0.isSecure })
        XCTAssertEqual(DoubaoOfflineASRConfig.credentialFields.first?.defaultValue, "")
        XCTAssertTrue(ASRProvider.doubaoOffline.isLocal)
    }

    /// A complete bundled runtime is available even without a separate user installation.
    func testDefaultDirectoryUsesCompleteBundledRuntime() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let resources = temporary.appendingPathComponent("Resources")
        let home = temporary.appendingPathComponent("User")
        let bundled = resources.appendingPathComponent("DoubaoOffline")
        try createRuntime(at: bundled)
        try createRuntime(at: home.appendingPathComponent("Library/Application Support/Type4Me/doubao-offline"))
        XCTAssertEqual(
            DoubaoOfflineASRConfig.resolveDefaultRuntimeDirectory(resourceDirectory: resources, homeDirectory: home),
            bundled.path
        )
    }

    /// Missing or incomplete app resources preserve the existing user installation default.
    func testDefaultDirectoryFallsBackWhenBundledRuntimeIsIncomplete() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("User")
        let resources = temporary.appendingPathComponent("Resources")
        let expected = home.appendingPathComponent("Library/Application Support/Type4Me/doubao-offline").path
        XCTAssertEqual(
            DoubaoOfflineASRConfig.resolveDefaultRuntimeDirectory(resourceDirectory: nil, homeDirectory: home),
            expected
        )
        let bundled = resources.appendingPathComponent("DoubaoOffline")
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: bundled.appendingPathComponent("runtime.json"))
        XCTAssertEqual(
            DoubaoOfflineASRConfig.resolveDefaultRuntimeDirectory(resourceDirectory: resources, homeDirectory: home),
            expected
        )
    }

    /// A user-selected external runtime always retains its explicit path.
    func testExplicitRuntimeDirectoryIsPreserved() throws {
        let selected = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": selected]))
        XCTAssertEqual(config.runtimeDirectory, selected)
        XCTAssertEqual(config.toCredentials()["runtimeDirectory"], selected)
    }

    /// Runtime labels and errors follow the current language without cached UI copy.
    func testRuntimeCopyFollowsLanguageChanges() {
        let previous = UserDefaults.standard.object(forKey: "tf_language")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "tf_language") }
            else { UserDefaults.standard.removeObject(forKey: "tf_language") }
        }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(DoubaoOfflineASRConfig.displayName, "离线语音")
        XCTAssertEqual(ASRProvider.doubaoOffline.displayName, "离线语音")
        XCTAssertEqual(DoubaoOfflineASRConfig.credentialFields.first?.label, "本地引擎目录")
        XCTAssertEqual(DoubaoOfflineASRError.invalidConfiguration.errorDescription, "离线语音引擎配置无效。")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(DoubaoOfflineASRConfig.displayName, "Offline Speech")
        XCTAssertEqual(ASRProvider.doubaoOffline.displayName, "Offline Speech")
        XCTAssertEqual(DoubaoOfflineASRConfig.credentialFields.first?.label, "Local Runtime Directory")
        XCTAssertEqual(DoubaoOfflineASRError.invalidConfiguration.errorDescription,
                       "The offline speech runtime configuration is invalid.")
    }

    /// A syntactically valid path does not pretend that missing resources are installed.
    func testMissingRuntimeIsNotValid() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let config = try XCTUnwrap(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": missing]))
        XCTAssertFalse(config.isValid)
        XCTAssertThrowsError(try config.validatedRuntime())
        XCTAssertNil(DoubaoOfflineASRConfig(credentials: ["runtimeDirectory": "relative/runtime"]))
    }

    /// The installed protocol and PCM format must match before the child is launched.
    func testManifestRejectsUnsupportedProtocolAndAudio() throws {
        try manifest().validateCompatibility()
        XCTAssertThrowsError(try manifest(protocolVersion: 2).validateCompatibility())
        XCTAssertThrowsError(try manifest(sampleRate: 48_000).validateCompatibility())
        XCTAssertThrowsError(try manifest(architecture: "x86_64").validateCompatibility())
        XCTAssertThrowsError(try manifest(clientVersion: "1.0.3").validateCompatibility())
        XCTAssertThrowsError(try manifest(clientBuild: "1000208").validateCompatibility())
        XCTAssertThrowsError(try manifest(imageUUID: UUID().uuidString).validateCompatibility())
        XCTAssertThrowsError(try manifest(executor: "another_executor").validateCompatibility())
    }

    /// Manifest paths cannot escape the selected local runtime.
    func testManifestRejectsEscapingResourcePaths() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let value = manifest()
        XCTAssertThrowsError(try value.resourceURL("../worker", root: root))
        XCTAssertThrowsError(try value.resourceURL("/usr/bin/true", root: root))
        XCTAssertThrowsError(try value.resourceURL("", root: root))
    }

    /// Create metadata and nonempty entry fixtures without executing a native runtime.
    ///
    /// Args:
    ///   directory: Temporary runtime root owned by the calling test.
    private func createRuntime(at directory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let metadata: [String: Any] = [
            "schemaVersion": 1, "protocolVersion": 1, "clientVersion": "1.0.2",
            "clientBuild": "1000207", "architecture": "arm64",
            "imageUUID": "8F8CE856-27EB-3934-8635-6183EAAF14B6",
            "engine": "DoubaoEngine.bundle", "model": "full.model", "executor": "universal_asr_executor",
            "sampleRate": 16_000, "channels": 1, "sampleFormat": "s16le", "worker": "bin/MyTypeDoubaoWorker"
        ]
        try JSONSerialization.data(withJSONObject: metadata).write(to: directory.appendingPathComponent("runtime.json"))
        for name in ["DoubaoEngine.bundle", "full.model", "bin/MyTypeDoubaoWorker"] {
            try Data([0]).write(to: directory.appendingPathComponent(name))
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("bin/MyTypeDoubaoWorker").path)
    }

    /// Build a metadata-only fixture without creating or executing a runtime.
    private func manifest(protocolVersion: Int = 1, sampleRate: Int = 16_000,
                          architecture: String = "arm64", clientVersion: String = "1.0.2",
                          clientBuild: String = "1000207",
                          imageUUID: String = "8F8CE856-27EB-3934-8635-6183EAAF14B6",
                          executor: String = "universal_asr_executor") -> DoubaoOfflineRuntimeManifest {
        DoubaoOfflineRuntimeManifest(
            schemaVersion: 1, protocolVersion: protocolVersion, clientVersion: clientVersion,
            clientBuild: clientBuild, architecture: architecture,
            imageUUID: imageUUID, engine: "DoubaoEngine.bundle",
            model: "full.model", executor: executor, sampleRate: sampleRate,
            channels: 1, sampleFormat: "s16le", worker: "bin/MyTypeDoubaoWorker"
        )
    }
}
