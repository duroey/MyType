import Foundation

struct ResolvedLLMRuntime: Sendable {
    let providerID: String
    let client: any LLMClient
    let config: LLMConfig
}

struct ResolvedLLMRuntimeCacheEntry: Sendable {
    let runtime: ResolvedLLMRuntime
    let reused: Bool
    let invalidated: (any LLMClient)?
    let invalidationReasons: [String]
}

enum LLMRuntime {
    /// Resolves a synchronous runtime while retaining local credential failures for its caller.
    ///
    /// Args:
    ///   isCloudMode: Whether the explicitly selected subscription route is in use.
    ///   cache: Session-owned client cache, updated only after configuration succeeds.
    /// Returns:
    ///   Authorized client state, or nil when credentials are genuinely unconfigured.
    /// Throws:
    ///   The original local credential read error, without requesting authorization here.
    static func resolve(
        isCloudMode: Bool = false,
        cache: inout LLMClientCache
    ) throws -> ResolvedLLMRuntimeCacheEntry? {
        let bypassProxy = ProxyBypassMode.current.bypassLLM
        #if HAS_CLOUD_SUBSCRIPTION
        if isCloudMode {
            let config = LLMConfig(apiKey: "", model: "cloud")
            return resolveCached(
                providerID: "cloud",
                config: config,
                bypassProxy: bypassProxy,
                cache: &cache
            ) {
                CloudLLMClient(bypassProxy: bypassProxy)
            }
        }
        #endif

        let provider = KeychainService.selectedLLMProvider
        guard let config = try KeychainService.loadLLMProviderConfigForUse(for: provider)?.toLLMConfig() else {
            return nil
        }
        return resolveConfigured(provider: provider, config: config, bypassProxy: bypassProxy, cache: &cache)
    }

    /// Updates the client cache only after credential access and authorization have completed.
    ///
    /// Args:
    ///   provider: Identity frozen before requesting authorization.
    ///   config: Successfully read provider configuration.
    ///   bypassProxy: Proxy policy captured for this resolution.
    ///   cache: Session-local client cache, never held across an authorization suspension.
    /// Returns:
    ///   The new or reused client and any retired connection.
    static func resolveConfigured(provider: LLMProvider, config: LLMConfig, bypassProxy: Bool,
                                  cache: inout LLMClientCache) -> ResolvedLLMRuntimeCacheEntry {
        return resolveCached(
            providerID: provider.rawValue,
            config: config,
            bypassProxy: bypassProxy,
            cache: &cache
        ) {
            LLMClientFactory.make(for: provider, bypassProxy: bypassProxy)
        }
    }

    static func resolveCached(
        providerID: String,
        config: LLMConfig,
        bypassProxy: Bool,
        cache: inout LLMClientCache,
        makeClient: () -> any LLMClient
    ) -> ResolvedLLMRuntimeCacheEntry {
        let key = LLMClientCacheKey(
            providerID: providerID,
            apiKey: config.apiKey,
            model: config.model,
            baseURL: config.baseURL,
            bypassProxy: bypassProxy
        )
        let resolution = cache.resolve(key: key, makeClient: makeClient)
        return ResolvedLLMRuntimeCacheEntry(
            runtime: ResolvedLLMRuntime(
                providerID: providerID,
                client: resolution.client,
                config: config
            ),
            reused: resolution.reused,
            invalidated: resolution.invalidated,
            invalidationReasons: resolution.reasons
        )
    }
}
