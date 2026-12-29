import Foundation

/// Creates the managed, local-only archive without importing another user's databases.
enum AgentIndexBootstrap {
    struct Configuration: Decodable, Sendable {
        let maximumConfigurationBytes: Int
        let maximumIdentityCharacters: Int
        let model: String
        let dimension: Int
        let maximumInputCharacters: Int
        let queryPrefix: String
        let indexDays: Int
        let indexReconciliationInterval: String
        let sourceReconciliationInterval: String
        let embeddingBackstopInterval: String
        let embeddingMaximumWait: String
        let embeddingBatchSize: Int
        let embeddingConcurrency: Int
        let embeddingTimeout: String
        let embeddingMaximumRetries: Int
        let disabledAgents: [String]

        /// Reads the shipped index policy without reading any conversation contents.
        ///
        /// Args:
        ///   bundle: Application bundle containing the index policy.
        ///
        /// Returns:
        ///   The bounded, local-only policy used to render the helper configuration.
        ///
        /// Raises:
        ///   AgentIndexError: A resource is missing or contains unsupported policy values.
        static func bundled(in bundle: Bundle = .main) throws -> Self {
            guard let resource = bundle.url(forResource: "AgentIndexBootstrapConfig", withExtension: "json") else {
                throw AgentIndexError.configurationMissing
            }
            do {
                let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: resource))
                try value.validate()
                return value
            } catch { throw AgentIndexError.invalidConfiguration }
        }

        /// Rejects policy values that could change the supported model, scope, or work bounds.
        ///
        /// Raises:
        ///   AgentIndexError: A packaged policy value is invalid.
        func validate() throws {
            let durations = [indexReconciliationInterval, sourceReconciliationInterval,
                             embeddingBackstopInterval, embeddingMaximumWait, embeddingTimeout]
            guard (1024...1_048_576).contains(maximumConfigurationBytes),
                  (1...8192).contains(maximumIdentityCharacters), model == "qwen3-embedding:0.6b",
                  dimension == 1024, (128...8192).contains(maximumInputCharacters),
                  queryPrefix.count <= maximumIdentityCharacters, indexDays == 30,
                  (1...32).contains(embeddingBatchSize), embeddingConcurrency == 1,
                  (0...3).contains(embeddingMaximumRetries),
                  durations.allSatisfy({ $0.range(of: "^[1-9][0-9]{0,2}[smh]$", options: .regularExpression) != nil }),
                  !disabledAgents.isEmpty, disabledAgents.count <= 128,
                  Set(disabledAgents).count == disabledAgents.count,
                  !disabledAgents.contains("claude"), !disabledAgents.contains("codex"),
                  !disabledAgents.contains("workbuddy"), !disabledAgents.contains("antigravity"),
                  !disabledAgents.contains("antigravity-cli"),
                  disabledAgents.allSatisfy({ $0.range(of: "^[a-z][a-z0-9-]{0,63}$", options: .regularExpression) != nil }) else {
                throw AgentIndexError.invalidConfiguration
            }
        }
    }

    struct Result: Equatable, Sendable {
        let configurationChanged: Bool
        let createdProfile: Bool
        let semanticEnabled: Bool
    }

    private struct EmbeddingIdentity {
        var model: String
        var dimension: Int
        var maximumInputCharacters: Int
        var queryPrefix: String
        var documentPrefix = ""
        var inputSuffix = ""
        var requestDimensions = false
        var modelContextTokens = 0
    }

    /// Prepares only the managed config; the helper itself creates and incrementally fills its databases.
    ///
    /// Args:
    ///   directory: MyType's private index directory, never a source archive.
    ///   home: User home used to locate supported local transcript roots.
    ///   embeddingEndpoint: Verified local model listener, or nil for keyword search only.
    ///   configuration: Packaged privacy policy and bounded defaults.
    ///
    /// Returns:
    ///   Whether the config changed and whether this is a new managed profile.
    ///
    /// Raises:
    ///   AgentIndexError: Existing paths or model identity cannot be safely preserved.
    ///   Error: Private directory, backup, or config creation failed.
    static func prepare(directory: URL, home: URL, embeddingEndpoint: AgentEmbeddingEndpoint?,
                        configuration: Configuration) throws -> Result {
        try configuration.validate()
        let manager = FileManager.default
        let existed = manager.fileExists(atPath: directory.path)
        if existed {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw AgentIndexError.invalidConfiguration
            }
        } else {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        // Do not let a copied or manually linked profile redirect writes outside this directory.
        for name in ["config.toml", "sessions.db", "sessions.db-wal", "sessions.db-shm",
                     "vectors.db", "vectors.db-wal", "vectors.db-shm", "config.before-local-search.toml"] {
            let file = directory.appendingPathComponent(name)
            if let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]) {
                guard values.isSymbolicLink != true, values.isRegularFile == true else {
                    throw AgentIndexError.invalidConfiguration
                }
            }
        }
        let target = directory.appendingPathComponent("config.toml")
        var previous: Data?
        if manager.fileExists(atPath: target.path) {
            let values = try target.resourceValues(forKeys: [.fileSizeKey])
            guard let bytes = values.fileSize, bytes <= configuration.maximumConfigurationBytes else {
                throw AgentIndexError.invalidConfiguration
            }
            previous = try Data(contentsOf: target)
        }
        let rendered = try render(home: home, embeddingEndpoint: embeddingEndpoint,
                                  previous: previous, configuration: configuration)
        let data = Data(rendered.utf8)
        guard data.count <= configuration.maximumConfigurationBytes else { throw AgentIndexError.invalidConfiguration }
        let changed = previous != data
        if changed {
            let backup = directory.appendingPathComponent("config.before-local-search.toml")
            if let previous, !manager.fileExists(atPath: backup.path) {
                try previous.write(to: backup, options: .withoutOverwriting)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            }
            try data.write(to: target, options: .atomic)
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return Result(configurationChanged: changed, createdProfile: !existed, semanticEnabled: embeddingEndpoint != nil)
    }

    /// Renders an allowlisted config while retaining only compatible embedding identity and local helper secrets.
    ///
    /// Args:
    ///   home: User home supplying Claude, Codex and current-account WorkBuddy transcripts.
    ///   embeddingEndpoint: Verified local model listener, or nil to disable vector indexing.
    ///   previous: Optional prior configuration, bounded by the caller.
    ///   configuration: Packaged defaults and privacy limits.
    ///
    /// Returns:
    ///   A TOML configuration with no external endpoints, replication targets, or cloud extraction.
    ///
    /// Raises:
    ///   AgentIndexError: An existing embedding identity is unsupported or ambiguous.
    static func render(home: URL, embeddingEndpoint: AgentEmbeddingEndpoint?, previous: Data?,
                       configuration: Configuration) throws -> String {
        try configuration.validate()
        let semanticEnabled = embeddingEndpoint != nil
        let existing = try preservedScalars(previous, maximumBytes: configuration.maximumConfigurationBytes)
        let identity = try embeddingIdentity(existing, configuration: configuration)
        let auth = ["auth_token", "cursor_secret"].compactMap { key -> String? in
            guard let raw = existing[key], let value = try? string(raw),
                  !value.isEmpty, value.utf8.count <= 256,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else { return nil }
            return "\(key) = \(quote(value))"
        }.joined(separator: "\n")
        return """
        # Managed by MyType: conversation indexing and embedding stay on this computer.
        archive_content = "dialogue"
        host = "127.0.0.1"
        port = 18742
        disable_update_check = true
        scan_protected_paths = false
        remote_hosts = []
        disabled_agents = [\(configuration.disabledAgents.map(quote).joined(separator: ", "))]
        \(auth)

        [agents.claude]
        dirs = [\(quote(home.appendingPathComponent(".claude/projects").path))]

        [agents.codex]
        dirs = [\(quote(home.appendingPathComponent(".codex/sessions").path)), \(quote(home.appendingPathComponent(".codex/archived_sessions").path))]

        [agents.workbuddy]
        dirs = [\(quote(home.appendingPathComponent(".workbuddy/projects").path))]
        current_account_only = true

        [agents.antigravity]
        dirs = [\(quote(home.appendingPathComponent(".gemini/antigravity").path))]

        [agents.antigravity-cli]
        dirs = [\(quote(home.appendingPathComponent(".gemini/antigravity-cli").path))]

        [index_scope]
        active_days = \(configuration.indexDays)
        reconcile_interval = \(quote(configuration.indexReconciliationInterval))

        [source_sync]
        reconcile_interval = \(quote(configuration.sourceReconciliationInterval))
        reconcile_agents = ["claude", "codex", "workbuddy", "antigravity", "antigravity-cli"]

        [vector]
        enabled = \(semanticEnabled)
        include_automated = false

        [vector.embed]
        compact_dialogue = true
        run_after_sync = \(semanticEnabled)
        recall = false
        backstop_interval = \(quote(configuration.embeddingBackstopInterval))
        max_wait = \(quote(configuration.embeddingMaximumWait))

        [vector.embeddings]
        model = \(quote(identity.model))
        dimension = \(identity.dimension)
        max_input_chars = \(identity.maximumInputCharacters)
        query_prefix = \(quote(identity.queryPrefix))
        document_prefix = \(quote(identity.documentPrefix))
        input_suffix = \(quote(identity.inputSuffix))
        request_dimensions = \(identity.requestDimensions)
        model_context_tokens = \(identity.modelContextTokens)
        default_server = "local"

        [vector.embeddings.servers.local]
        endpoint = "\((embeddingEndpoint ?? .primary).baseURL)/v1"
        api_key_env = ""
        batch_size = \(configuration.embeddingBatchSize)
        concurrency = \(configuration.embeddingConcurrency)
        timeout = \(quote(configuration.embeddingTimeout))
        max_retries = \(configuration.embeddingMaximumRetries)
        ollama_cpu_fallback = true

        [recall.extract]
        enabled = false

        [terminal]
        mode = "clipboard"

        """
    }

    /// Preserves the compatible embedding space so changing transport does not invalidate vectors.
    ///
    /// Args:
    ///   existing: Allowlisted scalar values from an existing config.
    ///   configuration: Defaults used only for absent fields on first installation.
    ///
    /// Returns:
    ///   Identity fields for the existing Qwen vector generation.
    ///
    /// Raises:
    ///   AgentIndexError: A saved identity is not compatible with the supported local model.
    private static func embeddingIdentity(_ existing: [String: String], configuration: Configuration) throws -> EmbeddingIdentity {
        var result = EmbeddingIdentity(model: configuration.model, dimension: configuration.dimension,
                                       maximumInputCharacters: configuration.maximumInputCharacters,
                                       queryPrefix: configuration.queryPrefix)
        let prefix = "vector.embeddings."
        // Absent identity fields in a pre-existing vector config use the backend's defaults, not new-install defaults.
        if existing[prefix + "model"] != nil {
            result.maximumInputCharacters = 8192
            result.queryPrefix = ""
        }
        if let value = existing[prefix + "model"] { result.model = try string(value) }
        if let value = existing[prefix + "dimension"] {
            guard let parsed = Int(value) else { throw AgentIndexError.invalidConfiguration }
            result.dimension = parsed
        }
        if let value = existing[prefix + "max_input_chars"] {
            guard let parsed = Int(value) else { throw AgentIndexError.invalidConfiguration }
            result.maximumInputCharacters = parsed
        }
        if let value = existing[prefix + "query_prefix"] { result.queryPrefix = try string(value) }
        if let value = existing[prefix + "document_prefix"] { result.documentPrefix = try string(value) }
        if let value = existing[prefix + "input_suffix"] { result.inputSuffix = try string(value) }
        if let value = existing[prefix + "request_dimensions"] {
            guard let parsed = Bool(value) else { throw AgentIndexError.invalidConfiguration }
            result.requestDimensions = parsed
        }
        if let value = existing[prefix + "model_context_tokens"] {
            guard let parsed = Int(value) else { throw AgentIndexError.invalidConfiguration }
            result.modelContextTokens = parsed
        }
        guard result.model == configuration.model, result.dimension == configuration.dimension,
              (1...8192).contains(result.maximumInputCharacters), (0...131_072).contains(result.modelContextTokens),
              [result.queryPrefix, result.documentPrefix, result.inputSuffix].allSatisfy({ $0.count <= configuration.maximumIdentityCharacters }) else {
            throw AgentIndexError.invalidConfiguration
        }
        return result
    }

    /// Reads only known scalar fields from the helper's single-line TOML serialization.
    ///
    /// Args:
    ///   data: Prior config bytes; nil denotes a fresh install.
    ///   maximumBytes: Maximum accepted config size.
    ///
    /// Returns:
    ///   Local helper secrets and vector identity, never transport or integration settings.
    ///
    /// Raises:
    ///   AgentIndexError: Preserved fields are duplicated, oversized, or not valid UTF-8.
    private static func preservedScalars(_ data: Data?, maximumBytes: Int) throws -> [String: String] {
        guard let data else { return [:] }
        guard data.count <= maximumBytes, let content = String(data: data, encoding: .utf8) else {
            throw AgentIndexError.invalidConfiguration
        }
        let identity = Set(["model", "dimension", "max_input_chars", "query_prefix", "document_prefix",
                            "input_suffix", "request_dimensions", "model_context_tokens"])
        var section = ""
        var result: [String: String] = [:]
        for raw in content.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("[") {
                section = String(line.dropFirst().prefix { $0 != "]" })
                    .replacingOccurrences(of: "\"", with: "")
                    .replacingOccurrences(of: "'", with: "")
                    .replacingOccurrences(of: " ", with: "")
                continue
            }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let preserve = (section.isEmpty && ["auth_token", "cursor_secret"].contains(key))
                || (section == "vector.embeddings" && identity.contains(key))
            guard preserve else { continue }
            let path = section.isEmpty ? key : section + "." + key
            guard result[path] == nil else { throw AgentIndexError.invalidConfiguration }
            result[path] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    /// Decodes the supported TOML basic or literal scalar without executing its contents.
    ///
    /// Args:
    ///   value: Single-line quoted scalar emitted by the index helper.
    ///
    /// Returns:
    ///   The unescaped string.
    ///
    /// Raises:
    ///   AgentIndexError: The scalar uses an unsupported or malformed representation.
    private static func string(_ value: String) throws -> String {
        if value.hasPrefix("'"), value.hasSuffix("'"), !value.hasPrefix("'''") {
            return String(value.dropFirst().dropLast())
        }
        guard let result = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) else {
            throw AgentIndexError.invalidConfiguration
        }
        return result
    }

    /// Encodes text as a TOML-compatible basic string, including paths with quotes or newlines.
    ///
    /// Args:
    ///   value: Literal value to encode into the generated config.
    ///
    /// Returns:
    ///   A quoted and escaped string containing no executable interpolation.
    private static func quote(_ value: String) -> String {
        // JSON basic string escapes are also accepted by TOML for these string values.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(data: try! encoder.encode(value), encoding: .utf8)!
    }
}
