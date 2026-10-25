import Darwin
import Foundation

struct MyTypeServiceActivation: Decodable {
    let activationID: String?
    let baseURL: String
    let audioURL: String
    let model: String
    let tokenFile: String

    enum CodingKeys: String, CodingKey {
        case activationID = "client_activation_id"
        case baseURL = "base_url"
        case audioURL = "audio_url"
        case model
        case tokenFile = "token_file"
    }
}

enum MyTypeServiceBootstrap {
    static let importMarkerKey = "tf_mytypeServiceActivationID"
    static let previousASRKey = "tf_mytypeServicePreviousASRProvider"
    static let previousLLMKey = "tf_mytypeServicePreviousLLMProvider"

    static var activationDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MyTypeGateway", isDirectory: true)
    }

    /// Imports an explicitly requested local activation once, never from the application bundle.
    ///
    /// Args:
    ///   directory: Private directory created by the local installer, outside the app bundle.
    ///   defaults: Store for activation markers and reversible provider selections.
    /// Returns:
    ///   Whether the MyType account was activated during this call.
    /// Throws:
    ///   A sanitized validation error or Keychain error. Existing providers remain selected on failure.
    @discardableResult
    static func importIfRequested(
        directory: URL = activationDirectory,
        defaults: UserDefaults = .standard
    ) throws -> Bool {
        let connectionURL = directory.appendingPathComponent("connection.json")
        guard FileManager.default.fileExists(atPath: connectionURL.path) else { return false }
        try validatePrivateItem(directory, directory: true)
        try validatePrivateItem(connectionURL, directory: false)
        let data = try Data(contentsOf: connectionURL)
        guard let activation = try? JSONDecoder().decode(MyTypeServiceActivation.self, from: data) else {
            throw MyTypeServiceError.invalidActivation
        }
        guard let id = activation.activationID else { return false }
        guard UUID(uuidString: id) != nil else { throw MyTypeServiceError.invalidActivation }
        guard defaults.string(forKey: importMarkerKey) != id else { return false }
        let tokenURL = directory.appendingPathComponent("owner-beta.token")
        guard activation.baseURL == MyTypeServiceConfiguration.baseURL,
              activation.audioURL == MyTypeServiceConfiguration.audioURL.absoluteString,
              activation.model == MyTypeServiceConfiguration.model,
              URL(fileURLWithPath: activation.tokenFile).standardizedFileURL == tokenURL.standardizedFileURL else {
            throw MyTypeServiceError.invalidActivation
        }
        try validatePrivateItem(tokenURL, directory: false)
        let tokenData = try Data(contentsOf: tokenURL)
        guard tokenData.count <= MyTypeServiceConfiguration.maximumTokenBytes,
              let token = String(data: tokenData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              MyTypeServiceConfiguration.isValidToken(token) else {
            throw MyTypeServiceError.invalidActivation
        }
        let credentials = ["accessToken": token]
        // Complete both secure writes before changing either provider selection.
        try KeychainService.saveASRCredentials(for: .mytype, values: credentials)
        try KeychainService.saveLLMCredentials(for: .mytype, values: credentials)
        defaults.set(defaults.string(forKey: "tf_selectedASRProvider"), forKey: previousASRKey)
        defaults.set(defaults.string(forKey: "tf_selectedLLMProvider"), forKey: previousLLMKey)
        KeychainService.selectedASRProvider = .mytype
        KeychainService.selectedLLMProvider = .mytype
        defaults.set(id, forKey: importMarkerKey)
        return true
    }

    /// Rejects symlinks, other owners, permissive modes, and unbounded activation files.
    ///
    /// Args:
    ///   url: File or directory to inspect before reading account authorization.
    ///   directory: Whether this item must be a private directory rather than a regular file.
    /// Throws:
    ///   `unsafeActivationFile` when the local installation boundary is not private.
    private static func validatePrivateItem(_ url: URL, directory: Bool) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let expectedType: FileAttributeType = directory ? .typeDirectory : .typeRegular
        let expectedPermissions = directory ? 0o700 : 0o600
        guard url.resolvingSymlinksInPath().standardizedFileURL == url.standardizedFileURL,
              attributes[.type] as? FileAttributeType == expectedType,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == expectedPermissions,
              directory || ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= MyTypeServiceConfiguration.maximumActivationBytes else {
            throw MyTypeServiceError.unsafeActivationFile
        }
    }
}
