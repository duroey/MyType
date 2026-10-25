import Foundation
import XCTest
@testable import Type4Me

@MainActor
final class AgentEmbeddingServiceTests: XCTestCase {
    /// Reuses a complete existing cache even when the private MyType cache is absent.
    ///
    /// Raises:
    ///   Error: The isolated model fixture could not be prepared.
    func testExistingModelIsDiscoveredWithoutCopyingWeights() throws {
        try withFixture { fixture in
            let absent = fixture.root.appendingPathComponent("not-installed")
            let found = AgentEmbeddingService.findModelDirectory(in: [absent, fixture.models], manifestPath: fixture.manifestPath)
            XCTAssertEqual(found, fixture.models)
            XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
        }
    }

    /// Rejects a cloud endpoint or cloud model even if every other packaged option is valid.
    func testConfigurationAllowsOnlyFixedLocalInference() {
        var configuration = AgentEmbeddingService.Configuration()
        XCTAssertTrue(configuration.isValid)
        configuration.endpoint = "https://ollama.com"
        XCTAssertFalse(configuration.isValid)
        configuration = .init()
        configuration.model = "qwen3-embedding:cloud"
        XCTAssertFalse(configuration.isValid)
        configuration = .init()
        configuration.downloadResourceTimeoutSeconds = .infinity
        XCTAssertFalse(configuration.isValid)
    }

    /// Recognizes an explicit executable without shell evaluation or requiring an app bundle.
    ///
    /// Raises:
    ///   Error: The synthetic executable could not be written.
    func testCommandLineInstallationIsDetected() throws {
        try withFixture { fixture in
            let executable = fixture.root.appendingPathComponent("ollama")
            try Data("fixture; never executed".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            XCTAssertEqual(AgentEmbeddingService.resolveExecutable(application: nil, relativePath: "Contents/Resources/ollama", candidates: [executable]), executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: executable.path)
            XCTAssertNil(AgentEmbeddingService.resolveExecutable(application: nil, relativePath: "Contents/Resources/ollama", candidates: [executable]))
        }
    }

    /// Requires opt-in even when the user's machine may already have a local model.
    func testFreshPreferenceDoesNotEnableSemanticInference() {
        let name = "mytype-semantic-fixture-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(AgentSemanticSearchPreference.isEnabled(in: defaults))
        defaults.set(true, forKey: AgentSemanticSearchPreference.storageKey)
        XCTAssertTrue(AgentSemanticSearchPreference.isEnabled(in: defaults))
        defaults.set(false, forKey: AgentSemanticSearchPreference.storageKey)
        XCTAssertFalse(AgentSemanticSearchPreference.isEnabled(in: defaults))
    }

    /// Rejects error and impossible download progress without displaying raw registry errors.
    ///
    /// Raises:
    ///   Error: Fixture JSON could not be decoded.
    func testDownloadProgressRejectsErrorsAndInvalidByteCounts() throws {
        let invalid = [#"{"total":100,"completed":101}"#, #"{"total":-1}"#,
                       #"{"total":1001}"#, #"{"error":"registry unavailable"}"#]
        for json in invalid {
            let progress = try JSONDecoder().decode(AgentEmbeddingService.DownloadProgress.self, from: Data(json.utf8))
            XCTAssertFalse(progress.isValid(maximumBytes: 1000))
        }
        let complete = try JSONDecoder().decode(AgentEmbeddingService.DownloadProgress.self, from: Data(#"{"status":"success"}"#.utf8))
        XCTAssertTrue(complete.isValid(maximumBytes: 1000))
    }

    /// Re-renders every persistent status in both supported languages.
    func testEveryEmbeddingStateHasChineseAndEnglishCopy() {
        for phase in AgentEmbeddingService.Phase.allCases {
            let chinese = phase.summary(language: .zh)
            let english = phase.summary(language: .en)
            XCTAssertFalse(chinese.isEmpty)
            XCTAssertFalse(english.isEmpty)
            XCTAssertNotEqual(chinese, english)
            XCTAssertEqual(phase.summary(language: .zh), chinese)
        }
    }

    /// Verifies a complete synthetic cache is accepted without starting the embedding runtime.
    ///
    /// Raises:
    ///   Error: The temporary fixture could not be prepared.
    func testCompleteModelCacheIsAccepted() throws {
        try withFixture { fixture in
            XCTAssertTrue(fixture.isValid)
        }
    }

    /// Verifies a missing manifest-referenced blob prevents runtime startup.
    ///
    /// Raises:
    ///   Error: The temporary fixture could not be prepared or changed.
    func testMissingModelBlobIsRejected() throws {
        try withFixture { fixture in
            try FileManager.default.removeItem(at: fixture.layer)
            XCTAssertFalse(fixture.isValid)
        }
    }

    /// Verifies a truncated blob is rejected even though its expected filename exists.
    ///
    /// Raises:
    ///   Error: The temporary fixture could not be prepared or changed.
    func testIncorrectModelBlobSizeIsRejected() throws {
        try withFixture { fixture in
            try Data([1]).write(to: fixture.layer)
            XCTAssertFalse(fixture.isValid)
        }
    }

    /// Verifies manifest and digest paths cannot escape the synthetic model directory.
    ///
    /// Raises:
    ///   Error: The temporary fixture could not be prepared or changed.
    func testManifestAndDigestTraversalAreRejected() throws {
        try withFixture { fixture in
            let outside = fixture.root.appendingPathComponent("outside.json")
            try fixture.manifestData.write(to: outside)
            XCTAssertFalse(AgentEmbeddingService.modelFilesExist(in: fixture.models, manifestPath: "../outside.json"))
            XCTAssertFalse(AgentEmbeddingService.modelFilesExist(in: fixture.models, manifestPath: outside.path))
            let invalid = try fixture.makeManifest(layerDigest: "sha256:../../outside.json")
            try invalid.write(to: fixture.manifest)
            XCTAssertFalse(fixture.isValid)
        }
    }

    /// Verifies valid-looking manifests and blobs reached through escaping symlinks are rejected.
    ///
    /// Raises:
    ///   Error: The temporary fixture could not be prepared or linked.
    func testEscapingManifestAndBlobSymlinksAreRejected() throws {
        try withFixture { fixture in
            let manager = FileManager.default
            let outsideManifest = fixture.root.appendingPathComponent("outside.json")
            try fixture.manifestData.write(to: outsideManifest)
            try manager.removeItem(at: fixture.manifest)
            try manager.createSymbolicLink(at: fixture.manifest, withDestinationURL: outsideManifest)
            XCTAssertFalse(fixture.isValid)
            try manager.removeItem(at: fixture.manifest)
            try fixture.manifestData.write(to: fixture.manifest)

            let outsideBlob = fixture.root.appendingPathComponent("outside-blob")
            try Data([1, 2, 3, 4]).write(to: outsideBlob)
            try manager.removeItem(at: fixture.layer)
            try manager.createSymbolicLink(at: fixture.layer, withDestinationURL: outsideBlob)
            XCTAssertFalse(fixture.isValid)
        }
    }

    /// Provides an isolated cache and always removes its synthetic files after the assertion body.
    ///
    /// Args:
    ///   body: Assertions that may inspect or mutate only the temporary fixture.
    ///
    /// Raises:
    ///   Error: Fixture preparation or the supplied assertion body failed.
    private func withFixture(_ body: (ModelFixture) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("mytype-embedding-test-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fixture = ModelFixture(root: root)
        try manager.createDirectory(at: fixture.manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: fixture.layer.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: fixture.config)
        try Data([1, 2, 3, 4]).write(to: fixture.layer)
        try fixture.manifestData.write(to: fixture.manifest)
        try body(fixture)
    }

    private struct ModelFixture {
        let root: URL
        let manifestPath = "manifests/registry.ollama.ai/library/qwen3-embedding/0.6b"
        let configDigest = "sha256:" + String(repeating: "a", count: 64)
        let layerDigest = "sha256:" + String(repeating: "b", count: 64)
        var models: URL { root.appendingPathComponent("models") }
        var manifest: URL { models.appendingPathComponent(manifestPath) }
        var config: URL { models.appendingPathComponent("blobs/" + configDigest.replacingOccurrences(of: ":", with: "-")) }
        var layer: URL { models.appendingPathComponent("blobs/" + layerDigest.replacingOccurrences(of: ":", with: "-")) }
        var manifestData: Data { get throws { try makeManifest(layerDigest: layerDigest) } }
        @MainActor var isValid: Bool { AgentEmbeddingService.modelFilesExist(in: models, manifestPath: manifestPath) }

        /// Encodes small synthetic references using Ollama's manifest field names.
        ///
        /// Args:
        ///   layerDigest: Valid or deliberately malformed digest used by the fixture.
        ///
        /// Returns:
        ///   Manifest bytes referencing only tiny fixture blobs.
        ///
        /// Raises:
        ///   Error: The fixture dictionary could not be encoded.
        func makeManifest(layerDigest: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "config": ["digest": configDigest, "size": 3],
                "layers": [["digest": layerDigest, "size": 4]],
            ])
        }
    }
}
