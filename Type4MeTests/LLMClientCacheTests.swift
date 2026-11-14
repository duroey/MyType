import XCTest
@testable import Type4Me

final class LLMClientCacheTests: XCTestCase {
    /// A locked vault must remain a typed read failure rather than appearing unconfigured.
    func testRuntimeResolutionPreservesLockedCredentialError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-runtime-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        KeychainService.useIsolatedStorageForTesting(
            directory: directory, namespace: UUID().uuidString, isolateDefaults: true
        )
        defer {
            KeychainService.resetStorageAfterTesting()
            try? FileManager.default.removeItem(at: directory)
        }
        KeychainService.selectedLLMProvider = .deepseek
        try KeychainService.saveLLMCredentials(for: .deepseek,
            values: ["apiKey": "isolated-fixture-key", "model": "deepseek-chat"])
        PrivateVaultRegistry.vault(directory: directory, testing: true).lock()
        var cache = LLMClientCache()
        XCTAssertThrowsError(try LLMRuntime.resolve(cache: &cache)) { error in
            guard let readError = error as? KeychainReadError, case .locked = readError else {
                return XCTFail("The original locked-vault error must reach the foreground recovery boundary")
            }
        }
    }

    func testReusesClientForMatchingConfiguration() {
        var cache = LLMClientCache()
        let key = makeKey()
        let first = cache.resolve(key: key) { StubLLMClient() }
        let second = cache.resolve(key: key) { StubLLMClient() }

        XCTAssertFalse(first.reused)
        XCTAssertTrue(second.reused)
        XCTAssertEqual(
            ObjectIdentifier(first.client),
            ObjectIdentifier(second.client)
        )
        XCTAssertNil(second.invalidated)
    }

    func testInvalidatesClientWhenConfigurationChanges() async {
        var cache = LLMClientCache()
        let first = cache.resolve(key: makeKey()) { StubLLMClient() }
        let updatedKey = LLMClientCacheKey(
            providerID: "doubao",
            apiKey: "new-key",
            model: "new-model",
            baseURL: "https://new.example.com/v1",
            bypassProxy: true
        )
        let second = cache.resolve(key: updatedKey) { StubLLMClient() }

        XCTAssertFalse(second.reused)
        XCTAssertNotEqual(
            ObjectIdentifier(first.client),
            ObjectIdentifier(second.client)
        )
        XCTAssertEqual(
            second.reasons,
            ["apiKey", "model", "baseURL", "proxyBypass"]
        )

        await second.invalidated?.invalidate()
        let oldClient = first.client as? StubLLMClient
        let wasInvalidated = await oldClient?.isInvalidated
        XCTAssertEqual(wasInvalidated, true)
    }

    func testProviderChangeInvalidatesCachedClient() {
        var cache = LLMClientCache()
        _ = cache.resolve(key: makeKey()) { StubLLMClient() }
        let claudeKey = LLMClientCacheKey(
            providerID: "claude",
            apiKey: "key",
            model: "model",
            baseURL: "https://example.com/v1",
            bypassProxy: false
        )

        let resolution = cache.resolve(key: claudeKey) { StubLLMClient() }

        XCTAssertEqual(resolution.reasons, ["provider"])
        XCTAssertNotNil(resolution.invalidated)
    }

    func testRuntimeResolutionUsesOneClientForRepeatedRequests() {
        var cache = LLMClientCache()
        var creationCount = 0
        let config = LLMConfig(
            apiKey: "key",
            model: "model",
            baseURL: "https://example.com/v1"
        )

        let first = LLMRuntime.resolveCached(
            providerID: "doubao",
            config: config,
            bypassProxy: false,
            cache: &cache
        ) {
            creationCount += 1
            return StubLLMClient()
        }
        let second = LLMRuntime.resolveCached(
            providerID: "doubao",
            config: config,
            bypassProxy: false,
            cache: &cache
        ) {
            creationCount += 1
            return StubLLMClient()
        }

        XCTAssertEqual(creationCount, 1)
        XCTAssertFalse(first.reused)
        XCTAssertTrue(second.reused)
        XCTAssertEqual(
            ObjectIdentifier(first.runtime.client),
            ObjectIdentifier(second.runtime.client)
        )
        XCTAssertNil(second.invalidated)
    }

    func testRuntimeResolutionReturnsOldClientWhenProxyChanges() async {
        var cache = LLMClientCache()
        let config = LLMConfig(
            apiKey: "key",
            model: "model",
            baseURL: "https://example.com/v1"
        )
        let first = LLMRuntime.resolveCached(
            providerID: "doubao",
            config: config,
            bypassProxy: false,
            cache: &cache
        ) { StubLLMClient() }
        let second = LLMRuntime.resolveCached(
            providerID: "doubao",
            config: config,
            bypassProxy: true,
            cache: &cache
        ) { StubLLMClient() }

        XCTAssertEqual(second.invalidationReasons, ["proxyBypass"])
        XCTAssertNotNil(second.invalidated)
        await second.invalidated?.invalidate()
        let oldClient = first.runtime.client as? StubLLMClient
        let wasInvalidated = await oldClient?.isInvalidated
        XCTAssertEqual(wasInvalidated, true)
    }

    private func makeKey() -> LLMClientCacheKey {
        LLMClientCacheKey(
            providerID: "doubao",
            apiKey: "key",
            model: "model",
            baseURL: "https://example.com/v1",
            bypassProxy: false
        )
    }
}

private actor StubLLMClient: LLMClient {
    private(set) var isInvalidated = false

    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        text
    }

    func warmUp(baseURL: String) async {}

    func invalidate() async {
        isInvalidated = true
    }
}
