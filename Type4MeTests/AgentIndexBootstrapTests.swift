import Foundation
import XCTest
@testable import Type4Me

final class AgentIndexBootstrapTests: XCTestCase {
    func testSwitchingVerifiedListenersPreservesEmbeddingIdentityAndDisablesStaleEndpoint() throws {
        let home = URL(fileURLWithPath: "/fixture")
        let config = try policy()
        let primary = try AgentIndexBootstrap.render(home: home, embeddingEndpoint: .primary,
                                                      previous: nil, configuration: config)
        let fallback = try AgentIndexBootstrap.render(home: home, embeddingEndpoint: .fallback,
                                                       previous: Data(primary.utf8), configuration: config)
        XCTAssertTrue(fallback.contains("endpoint = \"http://127.0.0.1:18743/v1\""))
        XCTAssertEqual(fallback, primary.replacingOccurrences(of: "127.0.0.1:18741", with: "127.0.0.1:18743"))
        let disabled = try AgentIndexBootstrap.render(home: home, embeddingEndpoint: nil,
                                                       previous: Data(fallback.utf8), configuration: config)
        XCTAssertTrue(disabled.contains("[vector]\nenabled = false"))
        XCTAssertTrue(disabled.contains("run_after_sync = false"))
        XCTAssertFalse(disabled.contains("18743"))
    }

    /// Checks that a fresh install creates only a private config and leaves ingestion to the helper.
    ///
    /// Raises:
    ///   Error: The isolated fixture or bundled policy could not be read or written.
    func testFreshKeywordProfileDoesNotCopyOrCreatePersonalDatabases() throws {
        try withDirectory { root in
            let profile = root.appendingPathComponent("profile")
            let result = try AgentIndexBootstrap.prepare(directory: profile,
                                                         home: root.appendingPathComponent("home"),
                                                         embeddingEndpoint: nil, configuration: policy())
            XCTAssertTrue(result.createdProfile)
            XCTAssertFalse(result.semanticEnabled)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: profile.path), ["config.toml"])
            let text = try String(contentsOf: profile.appendingPathComponent("config.toml"), encoding: .utf8)
            XCTAssertTrue(text.contains("[vector]\nenabled = false"))
            XCTAssertTrue(text.contains("run_after_sync = false"))
            XCTAssertTrue(text.contains("compact_dialogue = true"))
            XCTAssertTrue(text.contains("max_wait = \"15m\""))
            XCTAssertTrue(text.contains("backstop_interval = \"1h\""))
            XCTAssertTrue(text.contains("archive_content = \"dialogue\""))
            XCTAssertTrue(text.contains("reconcile_agents = [\"claude\", \"codex\", \"workbuddy\", \"antigravity\", \"antigravity-cli\"]"))
            XCTAssertTrue(text.contains("[agents.codex]\ndirs = [\"\(root.path)/home/.codex/sessions\", \"\(root.path)/home/.codex/archived_sessions\"]"))
            XCTAssertFalse(text.contains("[agents.chatgpt]"))
            XCTAssertTrue(text.contains("[agents.workbuddy]\ndirs = [\"\(root.path)/home/.workbuddy/projects\"]\ncurrent_account_only = true"))
            XCTAssertFalse(try policy().disabledAgents.contains("workbuddy"))
            XCTAssertFalse(try policy().disabledAgents.contains("antigravity"))
            XCTAssertFalse(try policy().disabledAgents.contains("antigravity-cli"))
            XCTAssertTrue(text.contains("[agents.antigravity-cli]\ndirs = [\"\(root.path)/home/.gemini/antigravity-cli\"]"))
            XCTAssertTrue(text.contains("[agents.antigravity]\ndirs = [\"\(root.path)/home/.gemini/antigravity\"]"))
            XCTAssertEqual(try permissions(profile), 0o700)
            XCTAssertEqual(try permissions(profile.appendingPathComponent("config.toml")), 0o600)
        }
    }

    /// Checks a prior config cannot carry remote uploads or extraction into the managed profile.
    ///
    /// Raises:
    ///   Error: The fixture could not be prepared or migrated.
    func testMigrationRemovesExternalIntegrationsAndPreservesIndexFilesAndIdentity() throws {
        try withDirectory { root in
            let original = """
            archive_content = "dialogue"
            remote_hosts = [{host = "remote.example", interval = "1m"}]
            auth_token = "synthetic-local-token"
            [vector.embeddings]
            model = "qwen3-embedding:0.6b"
            dimension = 1024
            max_input_chars = 1536
            query_prefix = "Existing query prefix\\n"
            document_prefix = "Existing document prefix"
            input_suffix = "suffix"
            request_dimensions = true
            [vector.embeddings.servers.cloud]
            endpoint = "https://embedding.example/v1"
            api_key_env = "REMOTE_SECRET"
            [recall.extract]
            enabled = true
            [insights]
            endpoint = "https://insights.example/v1"
            model = "remote-model"
            [pg]
            url = "postgres://remote.example/sessions"
            [duckdb]
            url = "https://replica.example"
            """
            let config = root.appendingPathComponent("config.toml")
            try Data(original.utf8).write(to: config)
            let archive = Data("synthetic archive fixture".utf8)
            let vectors = Data("synthetic vector fixture".utf8)
            try archive.write(to: root.appendingPathComponent("sessions.db"))
            try vectors.write(to: root.appendingPathComponent("vectors.db"))
            let result = try AgentIndexBootstrap.prepare(directory: root, home: root.appendingPathComponent("home"),
                                                         embeddingEndpoint: .primary, configuration: policy())
            XCTAssertTrue(result.configurationChanged)
            let generated = try String(contentsOf: config, encoding: .utf8)
            XCTAssertFalse(generated.contains("example"))
            XCTAssertFalse(generated.contains("REMOTE_SECRET"))
            XCTAssertFalse(generated.contains("[pg]"))
            XCTAssertFalse(generated.contains("[duckdb]"))
            XCTAssertFalse(generated.contains("[insights]"))
            XCTAssertTrue(generated.contains("remote_hosts = []"))
            XCTAssertTrue(generated.contains("[recall.extract]\nenabled = false"))
            XCTAssertTrue(generated.contains("endpoint = \"http://127.0.0.1:18741/v1\""))
            XCTAssertTrue(generated.contains("max_input_chars = 1536"))
            XCTAssertTrue(generated.contains("query_prefix = \"Existing query prefix\\n\""))
            XCTAssertTrue(generated.contains("document_prefix = \"Existing document prefix\""))
            XCTAssertTrue(generated.contains("input_suffix = \"suffix\""))
            XCTAssertTrue(generated.contains("request_dimensions = true"))
            XCTAssertTrue(generated.contains("auth_token = \"synthetic-local-token\""))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("sessions.db")), archive)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("vectors.db")), vectors)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.before-local-search.toml")), Data(original.utf8))
        }
    }

    /// Checks readiness changes preserve an old backup and do not rebuild or replace databases.
    ///
    /// Raises:
    ///   Error: Fixture setup or either mode transition failed.
    func testReadinessTransitionsAreIdempotentAndDoNotOverwriteBackup() throws {
        try withDirectory { root in
            let home = root.appendingPathComponent("home")
            let config = try policy()
            _ = try AgentIndexBootstrap.prepare(directory: root, home: home, embeddingEndpoint: nil, configuration: config)
            let keywordConfig = try Data(contentsOf: root.appendingPathComponent("config.toml"))
            let unchanged = try AgentIndexBootstrap.prepare(directory: root, home: home, embeddingEndpoint: nil, configuration: config)
            XCTAssertFalse(unchanged.configurationChanged)
            _ = try AgentIndexBootstrap.prepare(directory: root, home: home, embeddingEndpoint: .primary, configuration: config)
            let backToKeywords = try AgentIndexBootstrap.prepare(directory: root, home: home, embeddingEndpoint: nil, configuration: config)
            XCTAssertTrue(backToKeywords.configurationChanged)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.toml")), keywordConfig)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.before-local-search.toml")), keywordConfig)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sessions.db").path))
        }
    }

    /// Checks quoted helper keys and unusual home paths cannot alter generated TOML structure.
    ///
    /// Raises:
    ///   Error: The fixture could not be rendered.
    func testQuotedLegacyKeysAndEscapedHomePathArePreservedSafely() throws {
        let previous = """
        ["vector"."embeddings"]
        "model" = "qwen3-embedding:0.6b"
        "dimension" = 1024
        "query_prefix" = "kept"
        "max_input_chars" = 2048
        """
        let text = try AgentIndexBootstrap.render(home: URL(fileURLWithPath: "/synthetic/quoted\"home\nline"),
                                                  embeddingEndpoint: nil, previous: Data(previous.utf8), configuration: policy())
        XCTAssertTrue(text.contains("query_prefix = \"kept\""))
        XCTAssertTrue(text.contains("quoted\\\"home\\nline/.claude/projects"))
    }

    /// Checks malformed preserved identity fails before an existing config or database is rewritten.
    ///
    /// Raises:
    ///   Error: Fixture setup or preserved-byte inspection failed.
    func testAmbiguousEmbeddingIdentityIsRejectedWithoutRewriting() throws {
        try withDirectory { root in
            let original = Data("[vector.embeddings]\nmodel = \"qwen3-embedding:0.6b\"\nmodel = \"different\"\n".utf8)
            let file = root.appendingPathComponent("config.toml")
            try original.write(to: file)
            XCTAssertThrowsError(try AgentIndexBootstrap.prepare(directory: root, home: root,
                                                                 embeddingEndpoint: .primary, configuration: policy()))
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("config.before-local-search.toml").path))
        }
    }

    /// Checks a linked database cannot redirect helper writes to an unrelated archive.
    ///
    /// Raises:
    ///   Error: Fixture or symlink creation failed.
    func testLinkedDatabaseIsRejectedBeforeConfigCreation() throws {
        try withDirectory { root in
            let profile = root.appendingPathComponent("profile")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
            let outside = root.appendingPathComponent("outside.db")
            let bytes = Data("outside fixture".utf8)
            try bytes.write(to: outside)
            try FileManager.default.createSymbolicLink(at: profile.appendingPathComponent("sessions.db"), withDestinationURL: outside)
            XCTAssertThrowsError(try AgentIndexBootstrap.prepare(directory: profile, home: root,
                                                                 embeddingEndpoint: nil, configuration: policy()))
            XCTAssertEqual(try Data(contentsOf: outside), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("config.toml").path))
        }
    }

    /// Reads the same non-secret policy resource shipped with the application.
    ///
    /// Returns:
    ///   Decoded bootstrap policy.
    ///
    /// Raises:
    ///   Error: The test source checkout is missing or has invalid policy data.
    private func policy() throws -> AgentIndexBootstrap.Configuration {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let resource = repository.appendingPathComponent("Type4Me/Resources/AgentIndexBootstrapConfig.json")
        return try JSONDecoder().decode(AgentIndexBootstrap.Configuration.self, from: Data(contentsOf: resource))
    }

    /// Reads only the POSIX permission bits relevant to private local storage.
    ///
    /// Args:
    ///   file: Isolated fixture file or directory.
    ///
    /// Returns:
    ///   POSIX permission bits.
    ///
    /// Raises:
    ///   Error: File attributes could not be read.
    private func permissions(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    /// Provides a temporary fixture without reading or changing the user's actual profile.
    ///
    /// Args:
    ///   body: Fixture-only assertions.
    ///
    /// Raises:
    ///   Error: Fixture preparation or assertions failed.
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mytype-index-bootstrap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
}
