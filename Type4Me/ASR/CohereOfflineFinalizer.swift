import Foundation

/// Opt-in, machine-local trial. No endpoint can be configured except authenticated IPv4 loopback.
struct CohereOfflineFinalizer: Sendable {
    let port: UInt16
    let token: String
    static let maximumAudioBytes = 60 * 16_000 * 2

    private struct Endpoint: Decodable {
        let port: UInt16
        let token: String
    }

    static func configured() -> Self? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MyType/CohereFinalizer/endpoint.json")
        guard let bytes = try? Data(contentsOf: url), bytes.count < 1024,
              let endpoint = try? JSONDecoder().decode(Endpoint.self, from: bytes),
              endpoint.port > 1023, endpoint.token.utf8.count == 64,
              endpoint.token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return Self(port: endpoint.port, token: endpoint.token)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func transcribe(_ pcm: Data) async -> String? {
        guard !pcm.isEmpty, pcm.count <= Self.maximumAudioBytes,
              let url = URL(string: "http://127.0.0.1:\(port)/transcribe") else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 1.65
        configuration.timeoutIntervalForResource = 1.65
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = pcm
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 32_768,
                  let output = try JSONSerialization.jsonObject(with: data) as? [String: String],
                  let text = output["text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        } catch { return nil }
    }
}
