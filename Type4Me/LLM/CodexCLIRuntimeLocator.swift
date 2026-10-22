import AppKit
import Foundation

enum CodexCLIRuntimeLocator {
    private static let applicationIdentifiers = ["com.openai.codex", "com.openai.chat"]
    private static let applicationNames = ["Codex.app", "ChatGPT.app"]
    private static let embeddedCommandPaths = [
        "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "Contents/Resources/CodexCLI.app/Contents/MacOS/codex",
        "Contents/Resources/codex",
    ]

    /// Discovers Codex through system app registration, PATH, and conventional install locations.
    ///
    /// Args:
    ///   fileManager: Filesystem access for checking candidate executables.
    ///   homeDirectory: Current user's home, independent of a developer's installation.
    ///   searchPath: Process PATH; GUI launches may provide only system directories.
    ///   applicationDirectories: Optional conventional app directories for isolated checks.
    ///   applicationLookup: Launch Services lookup, including moved or renamed applications.
    /// Returns:
    ///   An existing executable file, without launching a shell or scanning the filesystem.
    /// Throws:
    ///   CodexCLIError.notInstalled when no usable command is available.
    static func locate(
        fileManager: FileManager = .default,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        searchPath: String? = ProcessInfo.processInfo.environment["PATH"],
        applicationDirectories: [URL]? = nil,
        applicationLookup: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) throws -> URL {
        let directories = applicationDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
        let applications = applicationIdentifiers.compactMap(applicationLookup) + directories.flatMap { directory in
            applicationNames.map { directory.appendingPathComponent($0, isDirectory: true) }
        }
        let verifiedApplications = applications.filter { application in
            applicationIdentifiers.contains { identifier in
                AgentDesktopLauncherService.isValidApplication(at: application, bundleIdentifier: identifier)
            }
        }
        for candidate in candidates(
            homeDirectory: homeDirectory, applicationURLs: verifiedApplications, searchPath: searchPath
        ) {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: candidate.path) else { continue }
            return candidate
        }
        throw CodexCLIError.notInstalled
    }

    /// Orders dynamically discovered locations before compatibility fallbacks.
    ///
    /// Args:
    ///   homeDirectory: Current user's home for conventional CLI locations.
    ///   applicationURLs: Existing supported bundles, found by identity rather than folder name.
    ///   searchPath: Colon-separated absolute command directories; relative entries are ignored.
    /// Returns:
    ///   Unique file URLs in lookup order, without depending on shell startup files.
    static func candidates(homeDirectory: URL, applicationURLs: [URL] = [], searchPath: String? = nil) -> [URL] {
        var locations = applicationURLs.filter(\.isFileURL).flatMap { application in
            embeddedCommandPaths.map { application.appendingPathComponent($0) }
        }
        locations.append(contentsOf: (searchPath ?? "").split(separator: ":").compactMap { entry in
            guard entry.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: String(entry), isDirectory: true).appendingPathComponent("codex")
        })
        locations.append(contentsOf: ["/opt/homebrew/bin", "/usr/local/bin"].map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("codex")
        })
        locations.append(contentsOf: [".local/bin", ".npm-global/bin", ".bun/bin"].map {
            homeDirectory.appendingPathComponent($0, isDirectory: true).appendingPathComponent("codex")
        })
        var seen: Set<String> = []
        return locations.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }
}
