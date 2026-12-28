import Foundation
import XCTest
@testable import Type4Me

final class AgentEmbeddingRuntimeInspectorTests: XCTestCase {
    private let models = URL(fileURLWithPath: "/tmp/MyType fixture/models")

    func testFallbackRequiresItsOwnLoopbackPortAndTheSameLocalPolicy() throws {
        XCTAssertEqual(AgentEmbeddingEndpoint.allCases.map(\.address), ["127.0.0.1:18741", "127.0.0.1:18743"])
        let launch = try XCTUnwrap(AgentEmbeddingRuntimeInspector.parseLaunch(
            fixture(overrides: ["OLLAMA_HOST": "127.0.0.1:18743"])
        ))
        XCTAssertTrue(launch.isCompatible(models: models, endpoint: .fallback))
        XCTAssertFalse(launch.isCompatible(models: models, endpoint: .primary))
        for change in [["OLLAMA_HOST": "0.0.0.0:18743"], ["OLLAMA_NO_CLOUD": "0"],
                       ["OLLAMA_MODELS": "/tmp/different-models"], ["OLLAMA_HOST": "127.0.0.1:18741"]] {
            var fields = ["OLLAMA_HOST": "127.0.0.1:18743"]
            fields.merge(change) { _, new in new }
            let other = try XCTUnwrap(AgentEmbeddingRuntimeInspector.parseLaunch(fixture(overrides: fields)))
            XCTAssertFalse(other.isCompatible(models: models, endpoint: .fallback))
        }
    }

    /// Preserves paths with spaces while discarding unrelated environment values.
    func testLegacyLocalLaunchIsRecognizedWithoutRetainingOtherEnvironment() {
        let launch = AgentEmbeddingRuntimeInspector.parseLaunch(fixture(extra: ["UNRELATED_SECRET=fixture-only"]))
        XCTAssertEqual(launch?.arguments, ["/Applications/Ollama.app/Contents/Resources/ollama", "serve"])
        XCTAssertEqual(launch?.environment.count, 3)
        XCTAssertNil(launch?.environment["UNRELATED_SECRET"])
        XCTAssertTrue(launch?.isCompatible(models: models) == true)
    }

    /// Requires explicit cloud disablement, the selected cache, and the fixed loopback listener.
    func testUnsafeLaunchPoliciesAreRejected() {
        let changes = [
            ["OLLAMA_NO_CLOUD": "0"],
            ["OLLAMA_NO_CLOUD": ""],
            ["OLLAMA_HOST": "0.0.0.0:18741"],
            ["OLLAMA_HOST": "127.0.0.1:11434"],
            ["OLLAMA_MODELS": "/tmp/another-cache"],
            ["OLLAMA_MODELS": "relative/models"],
        ]
        for change in changes {
            let launch = AgentEmbeddingRuntimeInspector.parseLaunch(fixture(overrides: change))
            XCTAssertFalse(launch?.isCompatible(models: models) == true, "Rejected policy: \(change.keys.sorted())")
        }
        XCTAssertFalse(AgentEmbeddingRuntimeInspector.parseLaunch(fixture(command: "run"))?.isCompatible(models: models) == true)
    }

    /// Rejects ambiguous policy keys instead of selecting the more permissive value.
    func testDuplicatePolicyValuesAreRejected() {
        XCTAssertNil(AgentEmbeddingRuntimeInspector.parseLaunch(fixture(extra: ["OLLAMA_NO_CLOUD=0"])))
    }

    /// Rejects incomplete native records and unexpected argument layouts.
    func testMalformedArgumentRecordsAreRejected() {
        XCTAssertNil(AgentEmbeddingRuntimeInspector.parseLaunch(Data()))
        var truncated = fixture()
        truncated.removeLast()
        XCTAssertNil(AgentEmbeddingRuntimeInspector.parseLaunch(truncated))
        var unexpected = fixture()
        var count: Int32 = 3
        withUnsafeBytes(of: &count) { unexpected.replaceSubrange(0..<MemoryLayout<Int32>.size, with: $0) }
        XCTAssertNil(AgentEmbeddingRuntimeInspector.parseLaunch(unexpected))
    }

    /// Keeps all process-inspection resource limits bounded before native APIs are invoked.
    func testUnboundedInspectionIsRejected() {
        XCTAssertNil(AgentEmbeddingRuntimeInspector.find(
            executable: URL(fileURLWithPath: "/fixture/ollama"), models: models,
            maximumProcesses: .max, maximumDescriptors: 4096, maximumArgumentBytes: 262_144
        ))
    }

    /// Encodes a native argument record without reading the real process environment.
    ///
    /// Args:
    ///   overrides: Replacement policy values used by negative fixtures.
    ///   extra: Additional synthetic environment fields.
    ///   command: Ollama command represented by the fixture.
    /// Returns:
    ///   A KERN_PROCARGS2-shaped byte sequence with executable padding and two arguments.
    private func fixture(overrides: [String: String] = [:], extra: [String] = [], command: String = "serve") -> Data {
        let executable = "/Applications/Ollama.app/Contents/Resources/ollama"
        var environment = ["OLLAMA_HOST": "127.0.0.1:18741", "OLLAMA_MODELS": models.path, "OLLAMA_NO_CLOUD": "1"]
        environment.merge(overrides) { _, replacement in replacement }
        var argumentCount: Int32 = 2
        var result = withUnsafeBytes(of: &argumentCount) { Data($0) }
        result.append(contentsOf: (executable + "\0\0\0" + executable + "\0" + command + "\0").utf8)
        for field in environment.sorted(by: { $0.key < $1.key }).map({ $0.key + "=" + $0.value }) + extra {
            result.append(contentsOf: (field + "\0").utf8)
        }
        return result
    }
}
