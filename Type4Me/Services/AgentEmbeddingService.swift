import AppKit
import Foundation
import Observation

/// Detects local software, reuses verified local runtimes, and supervises only its own child.
@MainActor
@Observable
final class AgentEmbeddingService {
    struct Configuration: Codable, Equatable, Sendable {
        var endpoint = AgentEmbeddingEndpoint.primary.baseURL
        var applicationBundleID = "com.electron.ollama"
        var executableRelativePath = "Contents/Resources/ollama"
        var manifestRelativePath = "manifests/registry.ollama.ai/library/qwen3-embedding/0.6b"
        var model = "qwen3-embedding:0.6b"
        var downloadURL = "https://ollama.com/download/mac"
        var executablePaths = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"]
        var requestTimeoutSeconds: Double = 2
        var startupTimeoutSeconds: Double = 15
        var startupProbeIntervalSeconds: Double = 0.5
        var shutdownTimeoutSeconds: Double = 5
        var maximumLaunchAttempts = 3
        var maximumInspectedProcesses = 4096
        var maximumInspectedDescriptors = 4096
        var maximumProcessArgumentBytes = 262_144
        var downloadRequestTimeoutSeconds: Double = 120
        var downloadResourceTimeoutSeconds: Double = 1800
        var maximumResponseBytes = 1_048_576
        var maximumProgressLineBytes = 65_536
        var maximumDownloadResponseBytes = 16_777_216
        var approximateModelBytes: Int64 = 639_150_858
        var maximumModelBytes: Int64 = 2_147_483_648
        var keepAlive = "2m"

        /// Rejects external inference destinations, unexpected models and unbounded work.
        var isValid: Bool {
            endpoint == AgentEmbeddingEndpoint.primary.baseURL
                && applicationBundleID == "com.electron.ollama"
                && executableRelativePath == "Contents/Resources/ollama"
                && manifestRelativePath == "manifests/registry.ollama.ai/library/qwen3-embedding/0.6b"
                && model == "qwen3-embedding:0.6b" && downloadURL == "https://ollama.com/download/mac"
                && executablePaths == ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"]
                && requestTimeoutSeconds > 0 && requestTimeoutSeconds <= 2
                && startupTimeoutSeconds > 0 && startupTimeoutSeconds <= 30
                && startupProbeIntervalSeconds > 0 && startupProbeIntervalSeconds <= 2
                && shutdownTimeoutSeconds > 0 && shutdownTimeoutSeconds <= 10
                && (1...3).contains(maximumLaunchAttempts)
                && (128...16_384).contains(maximumInspectedProcesses)
                && (128...16_384).contains(maximumInspectedDescriptors)
                && (4096...1_048_576).contains(maximumProcessArgumentBytes)
                && downloadRequestTimeoutSeconds > 0 && downloadRequestTimeoutSeconds <= 180
                && downloadResourceTimeoutSeconds >= downloadRequestTimeoutSeconds
                && downloadResourceTimeoutSeconds <= 3600
                && (1024...1_048_576).contains(maximumResponseBytes)
                && (1024...65_536).contains(maximumProgressLineBytes)
                && (65_536...16_777_216).contains(maximumDownloadResponseBytes)
                && approximateModelBytes > 0 && approximateModelBytes <= maximumModelBytes
                && maximumModelBytes <= 2_147_483_648 && keepAlive == "2m"
        }
    }

    enum Phase: String, Sendable, CaseIterable {
        case disabled, checking, ollamaMissing, modelMissing, starting, downloading, ready, portOccupied, failed

        /// Renders semantic state on demand so changing the UI language takes effect immediately.
        ///
        /// Args:
        ///   language: Current settings language.
        ///
        /// Returns:
        ///   A short explanation containing no backend error body or conversation text.
        func summary(language: AppLanguage) -> String {
            let zh = language == .zh
            switch self {
            case .disabled: return zh ? "使用本地关键词搜索" : "Using local keyword search"
            case .checking: return zh ? "正在检测本地模型…" : "Checking for a local model…"
            case .ollamaMissing: return zh ? "尚未安装 Ollama，仍可使用关键词搜索" : "Install Ollama to add semantic search; keyword search remains available"
            case .modelMissing: return zh ? "Ollama 已识别，还需要下载检索模型" : "Ollama detected; the search model still needs to be downloaded"
            case .starting: return zh ? "正在启动本地检索模型…" : "Starting the local search model…"
            case .downloading: return zh ? "正在下载检索模型，关键词搜索仍可用" : "Downloading the search model; keyword search remains available"
            case .ready: return zh ? "本地模型已就绪，语义索引将在后台更新" : "Local model ready; the semantic index updates in the background"
            case .portOccupied: return zh ? "模型端口被其他程序占用，暂用关键词搜索" : "Another process is using the model port; using keyword search"
            case .failed: return zh ? "本地模型暂不可用，请重新检测；仍可使用关键词搜索" : "The local model is unavailable. Check again; keyword search remains available"
            }
        }
    }

    enum RuntimeError: Error, Equatable { case unavailable, occupied, invalidResponse, downloadFailed }
    private struct Manifest: Decodable {
        struct Blob: Decodable { let digest: String; let size: Int64 }
        let config: Blob
        let layers: [Blob]
    }
    private struct ModelList: Decodable {
        struct Model: Decodable { let name: String; let remote_host: String?; let remote_model: String? }
        let models: [Model]
    }
    struct DownloadProgress: Decodable, Equatable, Sendable {
        let status: String?
        let digest: String?
        let total: Int64?
        let completed: Int64?
        let error: String?

        /// Validates registry progress before it can affect the UI.
        ///
        /// Args:
        ///   maximumBytes: Maximum permitted model download size.
        ///
        /// Returns:
        ///   Whether byte counts are bounded and no download error was reported.
        func isValid(maximumBytes: Int64) -> Bool {
            error == nil && (total == nil || (total! >= 0 && total! <= maximumBytes))
                && (completed == nil || (completed! >= 0 && completed! <= maximumBytes))
                && (total == nil || completed == nil || completed! <= total!)
        }
    }

    static let shared = AgentEmbeddingService()
    private(set) var phase: Phase = .disabled
    private(set) var runtimeInstalled = false
    private(set) var hasModel = false
    private(set) var downloadedBytes: Int64 = 0
    private(set) var totalDownloadBytes: Int64 = 0
    private(set) var downloadFailed = false
    @ObservationIgnored private let configuration: Configuration?
    @ObservationIgnored private let modelDirectories: [URL]
    @ObservationIgnored private let defaultModels: URL
    @ObservationIgnored private var executable: URL?
    @ObservationIgnored private var models: URL?
    @ObservationIgnored private var runningModels: URL?
    @ObservationIgnored private var runningEndpoint: AgentEmbeddingEndpoint?
    @ObservationIgnored private var child: Process?
    @ObservationIgnored private var retiringChild: Process?
    @ObservationIgnored private var identity: AgentIndexProcessIdentity?
    @ObservationIgnored private var borrowedIdentity: AgentIndexProcessIdentity?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadSession: URLSession?

    var readyEndpoint: AgentEmbeddingEndpoint? {
        guard phase == .ready, AgentSemanticSearchPreference.isEnabled, runtimeIsAlive else { return nil }
        return runningEndpoint
    }
    var isReady: Bool { readyEndpoint != nil }
    var isDownloading: Bool { phase == .downloading || downloadTask != nil }
    var approximateModelBytes: Int64 { configuration?.approximateModelBytes ?? Configuration().approximateModelBytes }

    /// Retains readiness only while the verified process generation still exists.
    private var runtimeIsAlive: Bool {
        if let borrowedIdentity { return AgentIndexProcessIdentity.read(pid: borrowedIdentity.pid) == borrowedIdentity }
        guard let identity, child?.isRunning == true else { return false }
        return AgentIndexProcessIdentity.read(pid: identity.pid) == identity
    }

    /// Resolves paths without starting software, writing preferences or reading conversations.
    private init() {
        if let url = Bundle.main.url(forResource: "AgentEmbeddingConfig", withExtension: "json") {
            configuration = (try? JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url)))
                .flatMap { $0.isValid ? $0 : nil }
        } else { configuration = Configuration() }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        defaultModels = home.appendingPathComponent(".ollama/models", isDirectory: true)
        modelDirectories = [support.appendingPathComponent(AppDataLocation.profileDirectoryName)
            .appendingPathComponent("agent-index/models", isDirectory: true), defaultModels]
    }

    /// Rechecks dependencies after a user installs Ollama or downloads a model externally.
    func refresh() async {
        guard !isDownloading else { return }
        if phase == .failed { terminateOwnedRuntime() }
        attempts = 0
        await ensureAvailable()
    }

    /// Starts local inference only after explicit opt-in and detection of complete model files.
    ///
    /// Returns:
    ///   Nothing. Missing dependencies leave the search service on its keyword path.
    func ensureAvailable() async {
        guard let configuration, configuration.isValid else { phase = .failed; return }
        guard AgentSemanticSearchPreference.isEnabled else {
            stop()
            detect(configuration)
            return
        }
        guard !probing, !isDownloading, !Task.isCancelled else { return }
        detect(configuration)
        guard runtimeInstalled else { terminateOwnedRuntime(); phase = .ollamaMissing; return }
        guard hasModel, let models else { terminateOwnedRuntime(); phase = .modelMissing; return }
        let owner = generation
        probing = true
        defer { if generation == owner { probing = false } }
        do {
            try await startRuntime(configuration, models: models, owner: owner)
            try requireOwner(owner)
            guard try await runtimeHasModel(configuration) else { phase = .modelMissing; return }
            try requireOwner(owner)
            phase = .ready
        } catch is CancellationError { }
        catch {
            guard generation == owner else { return }
            phase = (error as? RuntimeError) == .occupied ? .portOccupied : .failed
        }
    }

    /// Opens only the fixed vendor installer page after an explicit user action.
    func openOllamaDownload() {
        guard let configuration, configuration.isValid, let url = URL(string: configuration.downloadURL) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Starts a cancellable model-only download that survives closing the settings window.
    func downloadModel() {
        guard downloadTask == nil, !probing, AgentSemanticSearchPreference.isEnabled,
              let configuration, configuration.isValid else { return }
        detect(configuration)
        guard runtimeInstalled else { phase = .ollamaMissing; return }
        guard !hasModel else { return }
        let owner = generation
        downloadedBytes = 0
        totalDownloadBytes = 0
        downloadFailed = false
        phase = .downloading
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == owner { self.downloadTask = nil; self.downloadSession = nil } }
            do {
                try FileManager.default.createDirectory(at: self.defaultModels, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try await self.startRuntime(configuration, models: self.defaultModels, owner: owner)
                self.phase = .downloading
                try await self.pullModel(configuration, owner: owner)
                try self.requireOwner(owner)
                self.detect(configuration)
                guard self.hasModel, try await self.runtimeHasModel(configuration) else { throw RuntimeError.downloadFailed }
                try self.requireOwner(owner)
                self.phase = .ready
            } catch is CancellationError {
                if self.generation == owner { self.phase = .modelMissing }
            } catch {
                guard self.generation == owner else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self.phase = .modelMissing
                    return
                }
                self.downloadFailed = true
                self.phase = (error as? RuntimeError) == .occupied ? .portOccupied : .failed
            }
        }
    }

    /// Cancels only this app's request, preserving reusable model layers and keyword search.
    func cancelDownload() {
        downloadTask?.cancel()
        downloadSession?.invalidateAndCancel()
    }

    /// Stops owned work without signalling another Ollama process or deleting shared models.
    func stop() {
        generation &+= 1
        downloadTask?.cancel()
        downloadSession?.invalidateAndCancel()
        downloadTask = nil
        downloadSession = nil
        probing = false
        attempts = 0
        terminateOwnedRuntime()
        phase = .disabled
    }

    /// Finds known installation locations without shell startup files or an unbounded scan.
    ///
    /// Args:
    ///   configuration: Packaged executable paths and model identity.
    private func detect(_ configuration: Configuration) {
        let applications = [NSWorkspace.shared.urlForApplication(withBundleIdentifier: configuration.applicationBundleID),
                            URL(fileURLWithPath: "/Applications/Ollama.app"),
                            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app")]
        let application = applications.compactMap { $0 }.first { Bundle(url: $0)?.bundleIdentifier == configuration.applicationBundleID }
        executable = Self.resolveExecutable(application: application, relativePath: configuration.executableRelativePath,
                                            candidates: configuration.executablePaths.map { URL(fileURLWithPath: $0) })
        runtimeInstalled = executable != nil
        models = Self.findModelDirectory(in: modelDirectories, manifestPath: configuration.manifestRelativePath)
        hasModel = models != nil
    }

    /// Selects an existing app or standard Homebrew executable without invoking a shell.
    ///
    /// Args:
    ///   application: Verified Ollama app location, if available.
    ///   relativePath: Packaged path inside that application.
    ///   candidates: Explicit alternate executable locations.
    ///
    /// Returns:
    ///   The first executable file, or nil if Ollama is absent.
    nonisolated static func resolveExecutable(application: URL?, relativePath: String, candidates: [URL]) -> URL? {
        let paths = application.map { [$0.appendingPathComponent(relativePath)] } ?? []
        return (paths + candidates).first { url in
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    /// Reuses a complete cache in place rather than copying its weights.
    ///
    /// Args:
    ///   directories: Known private and standard Ollama cache roots, in preference order.
    ///   manifestPath: Fixed model tag's relative manifest path.
    ///
    /// Returns:
    ///   The first complete model directory, or nil.
    nonisolated static func findModelDirectory(in directories: [URL], manifestPath: String) -> URL? {
        directories.first { modelFilesExist(in: $0, manifestPath: manifestPath) }
    }

    /// Checks manifest-referenced files without loading large weights into memory.
    ///
    /// Args:
    ///   directory: Existing local cache root.
    ///   manifestPath: Relative model manifest path.
    ///
    /// Returns:
    ///   Whether every expected blob exists at the recorded size inside the cache.
    nonisolated static func modelFilesExist(in directory: URL, manifestPath: String) -> Bool {
        guard !manifestPath.hasPrefix("/"), !manifestPath.split(separator: "/").contains("..") else { return false }
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let url = directory.appendingPathComponent(manifestPath).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 65_536, let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              !manifest.layers.isEmpty, manifest.layers.count <= 32 else { return false }
        return ([manifest.config] + manifest.layers).allSatisfy { blob in
            guard blob.digest.range(of: "^sha256:[a-f0-9]{64}$", options: .regularExpression) != nil, blob.size > 0 else { return false }
            let file = directory.appendingPathComponent("blobs")
                .appendingPathComponent(blob.digest.replacingOccurrences(of: ":", with: "-"))
                .resolvingSymlinksInPath().standardizedFileURL
            guard file.path.hasPrefix(root), let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) else { return false }
            return values.isRegularFile == true && values.fileSize.map(Int64.init) == blob.size
        }
    }

    /// An update can leave an old, unverifiable Ollama listening on the primary port.
    /// Leave it untouched and try the other local address under the same ownership rules.
    private func selectRuntime(_ configuration: Configuration, executable: URL, models: URL,
                               owner: Int) async throws -> (AgentEmbeddingEndpoint, AgentIndexProcessIdentity?) {
        for endpoint in AgentEmbeddingEndpoint.allCases {
            let available = await portIsAbsent(configuration, endpoint: endpoint)
            try requireOwner(owner)
            if available { return (endpoint, nil) }
            let inspection = Task.detached(priority: .utility) {
                AgentEmbeddingRuntimeInspector.find(
                    executable: executable, models: models, endpoint: endpoint,
                    maximumProcesses: configuration.maximumInspectedProcesses,
                    maximumDescriptors: configuration.maximumInspectedDescriptors,
                    maximumArgumentBytes: configuration.maximumProcessArgumentBytes
                )
            }
            let existing = await withTaskCancellationHandler {
                await inspection.value
            } onCancel: { inspection.cancel() }
            try requireOwner(owner)
            if let existing, AgentIndexProcessIdentity.read(pid: existing.pid) == existing {
                return (endpoint, existing)
            }
        }
        throw RuntimeError.occupied
    }

    /// Reuses a verified local-only runtime or launches a child when the port is free.
    ///
    /// Args:
    ///   configuration: Bounded local transport configuration.
    ///   models: Reusable cache or user-authorized download destination.
    ///   owner: Current lifecycle generation.
    ///
    /// Raises:
    ///   Error: Port conflict, startup failure or cancellation.
    private func startRuntime(_ configuration: Configuration, models: URL, owner: Int) async throws {
        try requireOwner(owner)
        if runtimeIsAlive, runningModels == models, runningEndpoint != nil { return }
        terminateOwnedRuntime()
        let shutdownClock = ContinuousClock()
        let shutdownDeadline = shutdownClock.now.advanced(by: .seconds(configuration.shutdownTimeoutSeconds))
        while retiringChild?.isRunning == true {
            try requireOwner(owner)
            guard shutdownClock.now < shutdownDeadline else { throw RuntimeError.unavailable }
            try await Task.sleep(for: .seconds(configuration.startupProbeIntervalSeconds))
        }
        retiringChild = nil
        guard let executable else { throw RuntimeError.unavailable }
        let (endpoint, existing) = try await selectRuntime(configuration, executable: executable, models: models, owner: owner)
        try requireOwner(owner)
        if let existing {
            borrowedIdentity = existing
            runningModels = models
            runningEndpoint = endpoint
            DebugFileLogger.log("embedding runtime: reused verified local process port=\(endpoint.rawValue)")
            return
        }
        guard attempts < configuration.maximumLaunchAttempts else { throw RuntimeError.unavailable }
        attempts += 1
        let process = Process()
        process.executableURL = executable
        process.arguments = ["serve"]
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory(),
            "OLLAMA_HOST": endpoint.address, "OLLAMA_MODELS": models.path,
            "OLLAMA_NO_CLOUD": "1", "OLLAMA_NOPRUNE": "1",
            "OLLAMA_KEEP_ALIVE": configuration.keepAlive, "OLLAMA_NUM_PARALLEL": "1",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        try process.run()
        child = process
        runningModels = models
        identity = AgentIndexProcessIdentity.read(pid: process.processIdentifier)
        guard let identity else {
            if process.isRunning { process.terminate() }
            child = nil
            throw RuntimeError.unavailable
        }
        if !isDownloading { phase = .starting }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(configuration.startupTimeoutSeconds))
        while clock.now < deadline {
            try requireOwner(owner)
            guard process.isRunning else { throw RuntimeError.unavailable }
            if let body = try? await read(configuration, endpoint: endpoint, path: "/api/version"),
               let version = try? JSONDecoder().decode([String: String].self, from: body),
               version["version"]?.isEmpty == false {
                try requireOwner(owner)
                // A different listener can win the race between probing and binding the port.
                guard AgentEmbeddingRuntimeInspector.ownsListener(identity, endpoint: endpoint,
                        maximumDescriptors: configuration.maximumInspectedDescriptors) else {
                    terminateOwnedRuntime()
                    throw RuntimeError.occupied
                }
                runningEndpoint = endpoint
                DebugFileLogger.log("embedding runtime: verified local child port=\(endpoint.rawValue)")
                return
            }
            try await Task.sleep(for: .seconds(configuration.startupProbeIntervalSeconds))
        }
        terminateOwnedRuntime()
        throw RuntimeError.unavailable
    }

    /// Confirms the verified runtime sees the fixed local model instead of a cloud alias.
    ///
    /// Args:
    ///   configuration: Fixed model and local transport limits.
    ///
    /// Returns:
    ///   Whether a locally backed model of the expected name is available.
    ///
    /// Raises:
    ///   Error: The bounded model-list request failed.
    private func runtimeHasModel(_ configuration: Configuration) async throws -> Bool {
        guard let runningEndpoint, runtimeIsAlive else { throw RuntimeError.unavailable }
        let data = try await read(configuration, endpoint: runningEndpoint, path: "/api/tags")
        let list = try JSONDecoder().decode(ModelList.self, from: data)
        return list.models.contains { $0.name == configuration.model && $0.remote_host == nil && $0.remote_model == nil }
    }

    /// Pulls only the fixed model name; no conversation or search query enters this request.
    ///
    /// Args:
    ///   configuration: Model identity and bounded download deadlines.
    ///   owner: Current generation for progress updates.
    ///
    /// Raises:
    ///   Error: Download, response bounds, progress validation or cancellation failed.
    private func pullModel(_ configuration: Configuration, owner: Int) async throws {
        let session = makeSession(configuration, download: true)
        downloadSession = session
        defer { session.invalidateAndCancel() }
        guard let runningEndpoint, runtimeIsAlive else { throw RuntimeError.unavailable }
        var request = URLRequest(url: URL(string: runningEndpoint.baseURL + "/api/pull")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": configuration.model, "stream": true])
        try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RuntimeError.downloadFailed }
            var line = Data()
            var count = 0
            var success = false
            var layers: [String: (Int64, Int64)] = [:]
            for try await byte in bytes {
                try requireOwner(owner)
                count += 1
                guard count <= configuration.maximumDownloadResponseBytes else { throw RuntimeError.invalidResponse }
                if byte == 10 {
                    if !line.isEmpty {
                        let progress = try JSONDecoder().decode(DownloadProgress.self, from: line)
                        guard progress.isValid(maximumBytes: configuration.maximumModelBytes) else { throw RuntimeError.downloadFailed }
                        if progress.status == "success" { success = true }
                        if let digest = progress.digest, let total = progress.total, let done = progress.completed {
                            guard layers[digest] != nil || layers.count < 32 else { throw RuntimeError.invalidResponse }
                            layers[digest] = (done, total)
                            downloadedBytes = layers.values.reduce(0) { $0 + $1.0 }
                            totalDownloadBytes = layers.values.reduce(0) { $0 + $1.1 }
                            guard totalDownloadBytes <= configuration.maximumModelBytes else { throw RuntimeError.invalidResponse }
                        }
                        line.removeAll(keepingCapacity: true)
                    }
                } else {
                    guard line.count < configuration.maximumProgressLineBytes else { throw RuntimeError.invalidResponse }
                    line.append(byte)
                }
            }
            if !line.isEmpty {
                let last = try JSONDecoder().decode(DownloadProgress.self, from: line)
                guard last.isValid(maximumBytes: configuration.maximumModelBytes) else { throw RuntimeError.downloadFailed }
                success = success || last.status == "success"
            }
            guard success else { throw RuntimeError.downloadFailed }
        } onCancel: { session.invalidateAndCancel() }
    }

    /// Reads a bounded health response without proxies, redirects or persistent cache.
    ///
    /// Args:
    ///   configuration: Local transport deadlines and response limit.
    ///   path: Internal fixed API path.
    ///
    /// Returns:
    ///   Bounded response bytes.
    ///
    /// Raises:
    ///   Error: Transport, status, cancellation or size validation failed.
    private func read(_ configuration: Configuration, endpoint: AgentEmbeddingEndpoint, path: String) async throws -> Data {
        let session = makeSession(configuration)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(from: URL(string: endpoint.baseURL + path)!)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RuntimeError.invalidResponse }
            var body = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard body.count < configuration.maximumResponseBytes else { throw RuntimeError.invalidResponse }
                body.append(byte)
            }
            return body
        } onCancel: { session.invalidateAndCancel() }
    }

    /// Creates a transport that cannot redirect an internal request away from loopback.
    ///
    /// Args:
    ///   configuration: Packaged request bounds.
    ///   download: Whether to use the longer model-download deadline.
    ///
    /// Returns:
    ///   An ephemeral session with no proxy or cookie persistence.
    private func makeSession(_ configuration: Configuration, download: Bool = false) -> URLSession {
        let options = URLSessionConfiguration.ephemeral
        options.connectionProxyDictionary = [:]
        options.urlCache = nil
        options.httpCookieStorage = nil
        options.httpShouldSetCookies = false
        options.timeoutIntervalForRequest = download ? configuration.downloadRequestTimeoutSeconds : configuration.requestTimeoutSeconds
        options.timeoutIntervalForResource = download ? configuration.downloadResourceTimeoutSeconds : configuration.requestTimeoutSeconds
        return URLSession(configuration: options, delegate: EmbeddingProbeNoRedirect(), delegateQueue: nil)
    }

    /// Treats only connection refusal as permission to bind the dedicated local port.
    ///
    /// Args:
    ///   configuration: Local health probe settings.
    ///
    /// Returns:
    ///   True only if no listener accepts a connection.
    private func portIsAbsent(_ configuration: Configuration, endpoint: AgentEmbeddingEndpoint) async -> Bool {
        do { _ = try await read(configuration, endpoint: endpoint, path: "/api/version"); return false }
        catch let error as URLError { return error.code == .cannotConnectToHost }
        catch { return false }
    }

    /// Rejects work belonging to a stopped or disabled inference cycle.
    ///
    /// Args:
    ///   owner: Generation captured before asynchronous work.
    ///
    /// Raises:
    ///   CancellationError: The task or its owning lifecycle ended.
    private func requireOwner(_ owner: Int) throws {
        try Task.checkCancellation()
        guard owner == generation, AgentSemanticSearchPreference.isEnabled else { throw CancellationError() }
    }

    /// Signals only the child whose kernel start time still matches this service's record.
    private func terminateOwnedRuntime() {
        if let child, let identity, identity.isCurrentChild(child) {
            child.terminate()
            retiringChild = child
        }
        child = nil
        identity = nil
        borrowedIdentity = nil
        runningModels = nil
        runningEndpoint = nil
    }
}

private final class EmbeddingProbeNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Keeps model-control and health requests on their original endpoint.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
