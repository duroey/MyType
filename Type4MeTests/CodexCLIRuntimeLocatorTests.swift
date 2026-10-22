import XCTest
@testable import Type4Me

final class CodexCLIRuntimeLocatorTests: XCTestCase {
    /// Verifies discovery through system registration even after an app is moved or renamed.
    func testFindsRegisteredAppOutsideApplicationsWithEmptyGUIPath() throws {
        try withWorkspace { root in
            let app = root.appendingPathComponent("External Disk/My Renamed App.app")
            let executable = try makeApplication(at: app, layout: "codex-cli/CodexCLI.app/Contents/MacOS/codex")
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: "", applicationDirectories: [],
                applicationLookup: { $0 == "com.openai.codex" ? app : nil }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Preserves compatibility with older desktop bundles discovered by the system.
    func testFindsLegacyRegisteredChatGPTBundle() throws {
        try withWorkspace { root in
            let app = root.appendingPathComponent("ChatGPT.app")
            let executable = try makeApplication(at: app, layout: "codex", identifier: "com.openai.chat")
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: "", applicationDirectories: [],
                applicationLookup: { $0 == "com.openai.chat" ? app : nil }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Finds a CLI-only installation in the process search path without a desktop app.
    func testFindsExecutableOnCustomSearchPath() throws {
        try withWorkspace { root in
            let bin = root.appendingPathComponent("Custom Tools/bin")
            let executable = try makeExecutable(at: bin.appendingPathComponent("codex"))
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: bin.path, applicationDirectories: [],
                applicationLookup: { _ in nil }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Keeps CLI fallback available when Launch Services points to a removed app.
    func testStaleApplicationRegistrationFallsBackToCLI() throws {
        try withWorkspace { root in
            let executable = try makeExecutable(at: root.appendingPathComponent(".local/bin/codex"))
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: "", applicationDirectories: [],
                applicationLookup: { _ in root.appendingPathComponent("Removed.app") }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Rejects directories, non-executable files, and broken links before continuing discovery.
    func testInvalidCandidatesDoNotHideAWorkingExecutable() throws {
        try withWorkspace { root in
            let directories = ["directory", "plain-file", "broken-link", "valid"].map {
                root.appendingPathComponent($0)
            }
            try FileManager.default.createDirectory(at: directories[0].appendingPathComponent("codex"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directories[1], withIntermediateDirectories: true)
            try Data().write(to: directories[1].appendingPathComponent("codex"))
            try FileManager.default.createDirectory(at: directories[2], withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: directories[2].appendingPathComponent("codex"), withDestinationURL: root.appendingPathComponent("missing"))
            let executable = try makeExecutable(at: directories[3].appendingPathComponent("codex"))
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: directories.map(\.path).joined(separator: ":"),
                applicationDirectories: [], applicationLookup: { _ in nil }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Uses the current user's Applications directory when system registration is unavailable.
    func testFindsUserInstalledAppWithoutRegistration() throws {
        try withWorkspace { root in
            let app = root.appendingPathComponent("Applications/Codex.app")
            let executable = try makeApplication(at: app, layout: "CodexCLI.app/Contents/MacOS/codex")
            let result = try CodexCLIRuntimeLocator.locate(
                homeDirectory: root, searchPath: "", applicationDirectories: [root.appendingPathComponent("Applications")],
                applicationLookup: { _ in nil }
            )
            XCTAssertEqual(result, executable)
        }
    }

    /// Avoids executing a project-local command through relative or empty PATH entries.
    func testCandidatesIgnoreRelativePathEntriesAndRemoveDuplicates() {
        let candidates = CodexCLIRuntimeLocator.candidates(
            homeDirectory: URL(fileURLWithPath: "/Users/tester"),
            applicationURLs: [], searchPath: ":.:relative/bin:/custom/bin:/custom/bin"
        )
        XCTAssertEqual(candidates.first?.path, "/custom/bin/codex")
        XCTAssertEqual(candidates.filter { $0.path == "/custom/bin/codex" }.count, 1)
        XCTAssertFalse(candidates.contains { $0.path.contains("relative/bin") })
    }

    /// Runs filesystem fixtures in a temporary directory with guaranteed cleanup.
    ///
    /// Args:
    ///   body: Assertions that use the isolated temporary directory.
    private func withWorkspace(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    /// Creates an inert executable file for discovery; the fixture is never launched.
    ///
    /// Args:
    ///   url: Executable location inside the temporary workspace.
    /// Returns:
    ///   The created executable URL.
    private func makeExecutable(at url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Creates a minimal supported desktop bundle and an embedded command fixture.
    ///
    /// Args:
    ///   app: Bundle location inside the temporary workspace.
    ///   layout: Helper path relative to the bundle's Resources directory.
    ///   identifier: Bundle identity registered by the simulated system lookup.
    /// Returns:
    ///   The embedded command URL.
    private func makeApplication(at app: URL, layout: String, identifier: String = "com.openai.codex") throws -> URL {
        _ = try makeExecutable(at: app.appendingPathComponent("Contents/MacOS/Desktop"))
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Desktop"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return try makeExecutable(at: app.appendingPathComponent("Contents/Resources/" + layout))
    }
}
