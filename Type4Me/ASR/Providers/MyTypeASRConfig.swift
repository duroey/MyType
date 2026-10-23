import Foundation

struct MyTypeASRConfig: ASRProviderConfig {
    static let provider = ASRProvider.mytype
    static var displayName: String { provider.displayName }
    static var credentialFields: [CredentialField] { MyTypeServiceConfiguration.credentialFields }
    let accessToken: String
    var uid: String { ASRIdentityStore.loadOrCreateUID() }
    var isValid: Bool { MyTypeServiceConfiguration.isValidToken(accessToken) }

    /// Builds a service configuration without accepting supplier keys or arbitrary endpoints.
    ///
    /// Args:
    ///   credentials: Keychain-backed MyType account token.
    init?(credentials: [String: String]) {
        guard let token = credentials["accessToken"], MyTypeServiceConfiguration.isValidToken(token) else { return nil }
        accessToken = token
    }

    /// Returns the secure field for provider-aware Keychain storage.
    ///
    /// Returns:
    ///   The account token under its secure credential key.
    func toCredentials() -> [String: String] { ["accessToken": accessToken] }
}
