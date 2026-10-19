import Foundation

/// Non-secret limits shared by nearby text, explicit selection, and delivery binding reads.
struct ContextCaptureConfiguration: Codable, Equatable, Sendable {
    var totalTimeoutSeconds = 0.3
    var accessibilityTimeoutSeconds = 0.03
    var maximumConcurrentReads = 2
    var beforeUTF16Limit = 300
    var afterUTF16Limit = 100
    var selectedUTF16Limit = 400
    var maximumFallbackUTF16Length = 100_000
    var maximumPromptSelectionUTF16Length = 20_000
    var maximumPromptClipboardUTF16Length = 20_000
    var temporaryCopyTimeoutSeconds = 0.25
    var temporaryCopyPollIntervalSeconds = 0.025
    var maximumTemporaryPasteboardItems = 8
    var maximumTemporaryPasteboardBytes = 1_000_000

    enum ConfigurationError: Error { case missingResource, invalidConfiguration }

    /// Loads packaged limits, or the repository resource for an unpackaged build.
    ///
    /// Args:
    ///   bundle: Bundle containing the production resources.
    /// Returns:
    ///   Validated limits; an invalid resource never silently becomes another policy.
    /// Throws:
    ///   A missing resource, decoding, or configuration validation error.
    static func bundled(in bundle: Bundle = .main) throws -> Self {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/ContextCaptureConfig.json")
        let resourceURL = bundle.url(forResource: "ContextCaptureConfig", withExtension: "json")
        let value: Self
        if let resourceURL {
            value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: resourceURL))
        } else if bundle.bundleURL.pathExtension != "app", FileManager.default.fileExists(atPath: sourceURL.path) {
            value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: sourceURL))
        } else if bundle.bundleURL.pathExtension != "app" {
            value = Self()
        } else {
            throw ConfigurationError.missingResource
        }
        try value.validate()
        return value
    }

    /// Rejects excessive reads and non-finite timing before accessing other applications.
    ///
    /// Throws:
    ///   ConfigurationError.invalidConfiguration when any limit is unsafe or inconsistent.
    func validate() throws {
        guard totalTimeoutSeconds.isFinite, (0.05...0.5).contains(totalTimeoutSeconds),
              accessibilityTimeoutSeconds.isFinite, (0.005...0.1).contains(accessibilityTimeoutSeconds),
              accessibilityTimeoutSeconds <= totalTimeoutSeconds,
              (1...2).contains(maximumConcurrentReads),
              (1...1_000).contains(beforeUTF16Limit), (1...1_000).contains(afterUTF16Limit),
              (1...1_000).contains(selectedUTF16Limit),
              (1...100_000).contains(maximumFallbackUTF16Length),
              (1...20_000).contains(maximumPromptSelectionUTF16Length),
              (1...20_000).contains(maximumPromptClipboardUTF16Length),
              temporaryCopyTimeoutSeconds.isFinite, (0.01...0.3).contains(temporaryCopyTimeoutSeconds),
              temporaryCopyTimeoutSeconds <= totalTimeoutSeconds,
              temporaryCopyPollIntervalSeconds.isFinite, (0.005...0.05).contains(temporaryCopyPollIntervalSeconds),
              temporaryCopyPollIntervalSeconds <= temporaryCopyTimeoutSeconds,
              (1...8).contains(maximumTemporaryPasteboardItems),
              (1...1_000_000).contains(maximumTemporaryPasteboardBytes) else {
            throw ConfigurationError.invalidConfiguration
        }
    }
}
