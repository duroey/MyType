import Foundation

/// Public service routing and transport limits. No account or supplier credentials belong here.
enum MyTypeServiceConfiguration {
    static let baseURL = "https://mytype-beta-eddcdba0.italynorth.cloudapp.azure.com/v1"
    static let audioURL = URL(string: "wss://mytype-beta-eddcdba0.italynorth.cloudapp.azure.com/v1/asr/volcano")!
    static let model = "deepseek-v4-flash"
    static let audioChunkBytes = 32_000
    static let connectionCheckTimeout: TimeInterval = 10
    static let minimumTokenBytes = 32
    static let maximumTokenBytes = 4_096
    static let maximumActivationBytes = 16_384

    static var credentialFields: [CredentialField] {
        [CredentialField(
            key: "accessToken", label: L("服务授权码", "Service access code"),
            placeholder: L("输入你的 MyType 授权码", "Enter your MyType access code"),
            isSecure: true, isOptional: false, defaultValue: ""
        )]
    }

    /// Validates an opaque account token before it becomes an HTTP header.
    ///
    /// Args:
    ///   token: Account access token, never a supplier API key.
    /// Returns:
    ///   Whether the token has a bounded length and contains only visible ASCII characters.
    static func isValidToken(_ token: String) -> Bool {
        (minimumTokenBytes...maximumTokenBytes).contains(token.utf8.count)
            && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Checks account access without opening a paid recognition or generation session.
    ///
    /// Args:
    ///   token: Account token read from the credential draft or Keychain.
    /// Throws:
    ///   A transport or service-access error; response bodies and credentials are never logged.
    static func validateAccessToken(_ token: String) async throws {
        guard isValidToken(token) else { throw MyTypeServiceError.invalidActivation }
        var request = URLRequest(url: URL(string: baseURL + "/models")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = connectionCheckTimeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: MyTypeServiceNoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw MyTypeServiceError.invalidResponse }
        guard response.statusCode == 200 else { throw MyTypeServiceError.accessDenied(response.statusCode) }
        struct Models: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        guard let models = try? JSONDecoder().decode(Models.self, from: data),
              models.data.contains(where: { $0.id == model }) else {
            throw MyTypeServiceError.invalidResponse
        }
    }
}

enum MyTypeServiceError: Error, LocalizedError {
    case invalidActivation
    case unsafeActivationFile
    case invalidResponse
    case accessDenied(Int)

    var errorDescription: String? {
        switch self {
        case .invalidActivation:
            return L("MyType 服务授权配置无效，请重新激活。", "MyType service activation is invalid. Please activate again.")
        case .unsafeActivationFile:
            return L("MyType 本机授权文件权限不正确，尚未切换服务。", "MyType activation file permissions are invalid. The service was not switched.")
        case .invalidResponse:
            return L("MyType 服务返回异常，请稍后重试。", "MyType service returned an unexpected response. Please try again later.")
        case .accessDenied(let status):
            return L("MyType 服务连接未通过（\(status)）。", "MyType service access failed (\(status)).")
        }
    }
}

private final class MyTypeServiceNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Prevents service authorization from being forwarded to another endpoint.
    ///
    /// Args:
    ///   session: Owning URL session.
    ///   task: Task receiving the redirect.
    ///   response: Redirect response.
    ///   request: Proposed redirected request, which is refused.
    ///   completionHandler: Completion called with no redirected request.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
