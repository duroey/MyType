import Foundation

/// Local runtime settings; this provider never accepts service credentials.
struct DoubaoOfflineASRConfig: ASRProviderConfig, Sendable {
    static let provider = ASRProvider.doubaoOffline
    /// One native worker owns the shared model; its declared limits also cover cold startup.
    static let sessionPolicy = ASRSessionPolicy(
        resource: .exclusive("doubao-native"), acquisitionTimeout: DoubaoOfflineLimits.replayTimeout,
        connectionTimeout: DoubaoOfflineLimits.initializationTimeout + DoubaoOfflineLimits.beginTimeout,
        finalizationTimeout: DoubaoOfflineLimits.completionTimeout
    )
    static var displayName: String { L("离线语音", "Offline Speech") }
    static var defaultRuntimeDirectory: String {
        resolveDefaultRuntimeDirectory(
            resourceDirectory: Bundle.main.resourceURL,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        )
    }

    /// Prefer a complete app-bundled runtime before the separate user installation.
    ///
    /// Args:
    ///   resourceDirectory: Resources directory of the running application, when available.
    ///   homeDirectory: Current user's home directory for an externally installed runtime.
    /// Returns:
    ///   A validated bundled directory or the existing user installation location.
    static func resolveDefaultRuntimeDirectory(resourceDirectory: URL?, homeDirectory: URL) -> String {
        if let bundled = resourceDirectory?.appendingPathComponent("DoubaoOffline", isDirectory: true),
           let config = Self(credentials: ["runtimeDirectory": bundled.path]), config.isValid {
            return bundled.path
        }
        return homeDirectory.appendingPathComponent("Library/Application Support/Type4Me/doubao-offline").path
    }
    static var credentialFields: [CredentialField] {
        [CredentialField(
            key: "runtimeDirectory",
            label: L("本地引擎目录", "Local Runtime Directory"),
            placeholder: defaultRuntimeDirectory,
            isSecure: false,
            isOptional: true,
            defaultValue: ""
        )]
    }

    let runtimeDirectory: String

    /// Resolve an explicitly configured directory or the current bundled/local default.
    ///
    /// Args:
    ///   credentials: Saved non-secret provider settings.
    init?(credentials: [String: String]) {
        let value = credentials["runtimeDirectory"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        runtimeDirectory = (value.isEmpty ? Self.defaultRuntimeDirectory : (value as NSString).expandingTildeInPath)
        guard runtimeDirectory.hasPrefix("/"), !runtimeDirectory.contains("\0") else { return nil }
    }

    /// Serialize the single local setting without storing API credentials.
    func toCredentials() -> [String: String] { ["runtimeDirectory": runtimeDirectory] }

    var isValid: Bool { (try? validatedRuntime()) != nil }

    /// Validate the installed manifest and all worker entry resources.
    ///
    /// Returns:
    ///   A runtime whose schema, audio format, architecture and local paths match this client.
    /// Throws:
    ///   A localized error when the installation is missing or incompatible.
    func validatedRuntime() throws -> DoubaoOfflineRuntime {
        #if !arch(arm64)
        throw DoubaoOfflineASRError.unsupportedArchitecture
        #else
        let root = URL(fileURLWithPath: runtimeDirectory, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let manifestURL = root.appendingPathComponent("runtime.json")
        let attributes = try? FileManager.default.attributesOfItem(atPath: manifestURL.path)
        guard let bytes = attributes?[.size] as? NSNumber,
              bytes.intValue > 0, bytes.intValue <= DoubaoOfflineLimits.maximumManifestBytes,
              let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(DoubaoOfflineRuntimeManifest.self, from: data)
        else { throw DoubaoOfflineASRError.runtimeMissing(runtimeDirectory) }
        try manifest.validateCompatibility()
        let worker = try manifest.resourceURL(manifest.worker, root: root)
        let engine = try manifest.resourceURL(manifest.engine, root: root)
        let model = try manifest.resourceURL(manifest.model, root: root)
        guard FileManager.default.isExecutableFile(atPath: worker.path),
              [worker, engine, model].allSatisfy({ url in
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                  return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
                      && FileManager.default.isReadableFile(atPath: url.path)
              })
        else { throw DoubaoOfflineASRError.runtimeMissing(runtimeDirectory) }
        return DoubaoOfflineRuntime(directory: root, worker: worker, manifest: manifest)
        #endif
    }
}

struct DoubaoOfflineRuntime: Sendable {
    let directory: URL
    let worker: URL
    let manifest: DoubaoOfflineRuntimeManifest
}

struct DoubaoOfflineRuntimeManifest: Decodable, Sendable {
    let schemaVersion: Int
    let protocolVersion: Int
    let clientVersion: String
    let clientBuild: String
    let architecture: String
    let imageUUID: String
    let engine: String
    let model: String
    let executor: String
    let sampleRate: Int
    let channels: Int
    let sampleFormat: String
    let worker: String

    /// Check the wire and PCM contract before starting any executable.
    func validateCompatibility() throws {
        guard schemaVersion == 1, protocolVersion == 1, architecture == "arm64",
              sampleRate == 16_000, channels == 1, sampleFormat == "s16le",
              clientVersion == "1.0.2", clientBuild == "1000207",
              imageUUID.uppercased() == "8F8CE856-27EB-3934-8635-6183EAAF14B6",
              executor == "universal_asr_executor"
        else { throw DoubaoOfflineASRError.incompatibleRuntime }
    }

    /// Resolve a manifest entry while keeping it inside the selected installation.
    ///
    /// Args:
    ///   relativePath: A non-empty relative resource path from the manifest.
    ///   root: Canonical runtime installation directory.
    /// Returns:
    ///   Canonical child URL, including resolved symbolic links.
    func resourceURL(_ relativePath: String, root: URL) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\0"),
              !relativePath.split(separator: "/").contains("..")
        else { throw DoubaoOfflineASRError.incompatibleRuntime }
        let child = root.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard child.path.hasPrefix(root.path + "/") else {
            throw DoubaoOfflineASRError.incompatibleRuntime
        }
        return child
    }
}

/// Bounds for the local transport; audio format matches AudioCaptureEngine.
enum DoubaoOfflineLimits {
    static let bytesPerSample = 2
    static let bytesPerSecond = 16_000 * bytesPerSample
    static let maximumQueuedAudioBytes = 10 * bytesPerSecond
    static let maximumAudioFrameBytes = 2 * bytesPerSecond
    static let maximumManifestBytes = 64 * 1024
    static let maximumContextBytes = 64 * 1024
    static let maximumOutputLineBytes = 2 * 1024 * 1024
    static let maximumTranscriptBytes = 512 * 1024
    static let maximumSegments = 4096
    static let readChunkBytes = 16 * 1024
    static let stdoutQueueChunks = maximumOutputLineBytes / readChunkBytes + 1
    static let stderrQueueChunks = 8
    static let maximumStderrBytes = 32 * 1024
    static let recognitionEventCapacity = 32
    static let initializationTimeout: Duration = .seconds(60)
    static let beginTimeout: Duration = .seconds(30)
    static let completionTimeout: Duration = .seconds(60)
    // A ten-minute preserved recording took ~85 seconds to replay on the measured M4.
    // Include cold initialization and scheduling headroom when recovering that recording.
    static let replayTimeout: Duration = .seconds(180)
    static let writeTimeout: Duration = .seconds(10)
    static let writeRetryDelay: Duration = .milliseconds(10)
    static let shutdownGrace: TimeInterval = 1
    static let shutdownPollInterval: TimeInterval = 0.02
}

enum DoubaoOfflineASRError: LocalizedError, Sendable {
    case invalidConfiguration
    case unsupportedArchitecture
    case runtimeMissing(String)
    case incompatibleRuntime
    case busy
    case notReady
    case invalidAudio
    case queueFull
    case invalidOutput
    case outputTooLarge
    case timedOut
    case workerFailed(String)
    case workerExited(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return L("离线语音引擎配置无效。", "The offline speech runtime configuration is invalid.")
        case .unsupportedArchitecture:
            return L("离线语音需要 Apple Silicon Mac。", "Offline speech requires an Apple Silicon Mac.")
        case .runtimeMissing(let path):
            return L("未找到完整的离线语音引擎，请检查本地引擎目录：", "The offline speech runtime is incomplete. Check its directory: ") + path
        case .incompatibleRuntime:
            return L("离线语音引擎版本或音频格式不兼容，请重新安装匹配的引擎。", "The offline speech runtime version or audio format is incompatible. Install a matching runtime.")
        case .busy:
            return L("离线语音正在处理另一段录音。", "Offline speech is processing another recording.")
        case .notReady:
            return L("离线语音尚未就绪或录音已结束。", "Offline speech is not ready or the recording has ended.")
        case .invalidAudio:
            return L("离线语音需要 16 kHz 单声道 16 位 PCM 音频。", "Offline speech requires 16 kHz mono 16-bit PCM audio.")
        case .queueFull:
            return L("离线识别未能及时处理音频，已停止本次识别，请重试。", "Offline recognition could not keep up with the audio. This session stopped; please try again.")
        case .invalidOutput:
            return L("离线语音引擎返回了无法识别的数据。", "The offline speech runtime returned an invalid response.")
        case .outputTooLarge:
            return L("离线语音引擎返回的数据超出限制。", "The offline speech runtime response exceeded its limit.")
        case .timedOut:
            return L("离线语音引擎响应超时，请重试。", "The offline speech runtime timed out. Please try again.")
        case .workerFailed(let message):
            return L("离线语音识别失败：", "Offline speech recognition failed: ") + message
        case .workerExited(let status):
            return L("离线语音引擎意外退出，代码：", "The offline speech runtime exited unexpectedly with status: ") + String(status)
        }
    }
}
