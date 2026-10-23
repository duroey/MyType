import Foundation

struct MyTypeLLMConfig: LLMProviderConfig {
    static let provider = LLMProvider.mytype
    static var credentialFields: [CredentialField] { MyTypeServiceConfiguration.credentialFields }
    let accessToken: String

    /// Builds a service configuration with fixed public routing and a private account token.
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

    /// Adapts service authorization to the existing streaming chat transport.
    ///
    /// Returns:
    ///   The fixed gateway model and address with the account token as bearer authorization.
    func toLLMConfig() -> LLMConfig {
        LLMConfig(apiKey: accessToken, model: MyTypeServiceConfiguration.model, baseURL: MyTypeServiceConfiguration.baseURL)
    }
}
