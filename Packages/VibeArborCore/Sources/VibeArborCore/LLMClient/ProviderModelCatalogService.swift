import Foundation
import VibeArborContracts

/// Discovers available models from BYOK and LAN/Tailscale LLM provider endpoints
/// and maintains a strictly non-secret disk cache in `VibeArborInternal.noindex/db/provider-model-catalogs.json`.
///
/// Security invariants:
/// - Validates base URLs via `LLMProviderStore.validateEndpointURL(...)` and rejects URL userinfo.
/// - Blocks ALL HTTP 3xx redirects (`completionHandler(nil)`) so API keys are never forwarded via `Location`.
/// - Caps streaming responses at 8 MiB and enforces a 20s per-request timeout.
/// - Redacts API keys and bearer/token suffixes from all thrown error descriptions.
public final class ProviderModelCatalogService: @unchecked Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 20.0
    public static let maxResponseBytes: Int = 8 * 1024 * 1024 // 8 MiB
    public static let maxPaginationPages: Int = 5
    public static let maxOllamaShowEnrichments: Int = 12
    public static let ollamaShowTimeoutSeconds: TimeInterval = 3.0

    public enum CatalogError: Error, LocalizedError, Sendable, Equatable {
        case redirectBlocked(statusCode: Int)
        case responseTooLarge(bytes: Int, limit: Int)
        case timedOut(seconds: TimeInterval)
        case invalidResponse
        case httpError(statusCode: Int, message: String)
        case decodingError(String)
        case networkError(String)

        public var errorDescription: String? {
            switch self {
            case let .redirectBlocked(statusCode):
                return "Blocked HTTP \(statusCode) redirect on provider model catalog request to protect API credentials."
            case let .responseTooLarge(bytes, limit):
                return "Provider model catalog response (\(bytes) bytes) exceeds limit of \(limit) bytes."
            case let .timedOut(seconds):
                return "Provider model catalog request timed out after \(Int(seconds.rounded(.up)))s."
            case .invalidResponse:
                return "Provider returned a non-HTTP response."
            case let .httpError(statusCode, message):
                return "HTTP \(statusCode): \(message)"
            case let .decodingError(detail):
                return "Failed to decode provider model catalog: \(detail)"
            case let .networkError(detail):
                return "Model catalog request failed: \(detail)"
            }
        }
    }

    private struct TransferResult: Sendable {
        let data: Data
        let httpResponse: HTTPURLResponse?
    }

    private let urlSession: URLSession
    private let transport: HTTPTransport?
    public let cacheFileURL: URL
    private let timeoutSeconds: TimeInterval
    private let maxResponseBytes: Int
    private let lock = NSLock()

    public static func makeDefaultURLSession(
        timeoutSeconds: TimeInterval = ProviderModelCatalogService.defaultTimeoutSeconds
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        return URLSession(configuration: config)
    }

    public init(
        urlSession: URLSession = ProviderModelCatalogService.makeDefaultURLSession(),
        transport: HTTPTransport? = nil,
        cacheFileURL: URL? = nil,
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        timeoutSeconds: TimeInterval = ProviderModelCatalogService.defaultTimeoutSeconds,
        maxResponseBytes: Int = ProviderModelCatalogService.maxResponseBytes
    ) {
        self.urlSession = urlSession
        self.transport = transport
        self.cacheFileURL = cacheFileURL
            ?? appGroupContainer.layoutURLs().db
                .appendingPathComponent("provider-model-catalogs.json", isDirectory: false)
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.maxResponseBytes = max(1, maxResponseBytes)
    }

    // MARK: - Disk Cache (Non-Secret)

    public func cachedCatalog(for providerID: UUID) -> CachedProviderModelCatalog? {
        lock.withLock {
            let all = (try? loadCacheUnlocked()) ?? [:]
            return all[providerID]
        }
    }

    public func allCachedCatalogs() -> [UUID: CachedProviderModelCatalog] {
        lock.withLock {
            (try? loadCacheUnlocked()) ?? [:]
        }
    }

    public func saveCatalog(_ catalog: CachedProviderModelCatalog) throws {
        try lock.withLock {
            var all = (try? loadCacheUnlocked()) ?? [:]
            all[catalog.providerID] = catalog
            try saveCacheUnlocked(all)
        }
    }

    public func deleteCatalog(for providerID: UUID) throws {
        try lock.withLock {
            var all = (try? loadCacheUnlocked()) ?? [:]
            guard all.removeValue(forKey: providerID) != nil else {
                return
            }
            try saveCacheUnlocked(all)
        }
    }

    // MARK: - Discovery & Refresh

    public func fetchModels(
        for provider: LLMProviderConfig,
        apiKey: String?
    ) async throws -> [DiscoveredModelMetadata] {
        let baseURL = try Self.validateBaseURL(for: provider)
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let secrets = Self.redactionCandidates(for: resolvedKey)

        let rawModels: [DiscoveredModelMetadata]
        switch provider.kind {
        case .openRouter:
            rawModels = try await fetchOpenRouterModels(baseURL: baseURL, apiKey: resolvedKey, secrets: secrets)
        case .anthropic:
            rawModels = try await fetchAnthropicModels(baseURL: baseURL, apiKey: resolvedKey, secrets: secrets)
        case .openAI:
            rawModels = try await fetchOpenAIModels(baseURL: baseURL, apiKey: resolvedKey, secrets: secrets)
        case .googleGemini:
            rawModels = try await fetchGeminiModels(baseURL: baseURL, apiKey: resolvedKey, secrets: secrets)
        case .mistral:
            rawModels = try await fetchMistralModels(baseURL: baseURL, apiKey: resolvedKey, secrets: secrets)
        case .customOpenAILAN:
            rawModels = try await fetchCustomOpenAILANModels(
                baseURL: baseURL,
                isLANEndpoint: provider.isLANEndpoint,
                apiKey: resolvedKey,
                secrets: secrets
            )
        }

        return Self.deduplicateAndSort(rawModels)
    }

    @discardableResult
    public func refreshModels(
        for provider: LLMProviderConfig,
        apiKey: String?
    ) async throws -> CachedProviderModelCatalog {
        let models = try await fetchModels(for: provider, apiKey: apiKey)
        let catalog = CachedProviderModelCatalog(
            providerID: provider.id,
            fetchedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            models: models
        )
        try saveCatalog(catalog)
        return catalog
    }

    // MARK: - Provider Discovery Implementations

    private func fetchOpenRouterModels(
        baseURL: URL,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        if let apiKey {
            let userEndpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models/user", ensurePrefix: "api/v1")
            let request = makeGETRequest(url: userEndpoint, headers: ["Authorization": "Bearer \(apiKey)"])
            let (data, response) = try await performValidatedRequest(request, secrets: secrets, throwOnHTTPError: false)
            if response.isSuccessStatusCode {
                let parsed = try Self.parseOpenRouterModels(data: data)
                if !parsed.isEmpty {
                    return parsed
                }
            } else if response.statusCode != 404 && response.statusCode != 401 {
                throw Self.makeHTTPError(response: response, data: data, secrets: secrets)
            }
        }

        let publicEndpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "api/v1")
        var headers: [String: String] = [:]
        if let apiKey {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        let request = makeGETRequest(url: publicEndpoint, headers: headers)
        let (data, response) = try await performValidatedRequest(request, secrets: secrets)
        return try Self.parseOpenRouterModels(data: data, response: response)
    }

    private func fetchAnthropicModels(
        baseURL: URL,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        let endpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "v1")
        var headers: [String: String] = ["anthropic-version": "2023-06-01"]
        if let apiKey {
            headers["x-api-key"] = apiKey
        }

        var collected: [DiscoveredModelMetadata] = []
        var afterID: String?
        var seenCursors = Set<String>()

        for _ in 0..<Self.maxPaginationPages {
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) ?? URLComponents()
            var queryItems = [URLQueryItem(name: "limit", value: "100")]
            if let afterID, !afterID.isEmpty {
                queryItems.append(URLQueryItem(name: "after_id", value: afterID))
            }
            components.queryItems = queryItems
            guard let pageURL = components.url else {
                throw LLMProviderStore.StoreError.invalidEndpointURL(endpoint.absoluteString)
            }

            let request = makeGETRequest(url: pageURL, headers: headers)
            let (data, response) = try await performValidatedRequest(request, secrets: secrets)
            let page = try Self.parseAnthropicModelsPage(data: data, response: response)
            collected.append(contentsOf: page.models)

            guard page.hasMore, let nextCursor = page.lastID, !nextCursor.isEmpty else {
                break
            }
            if !seenCursors.insert(nextCursor).inserted {
                break
            }
            afterID = nextCursor
        }

        return collected
    }

    private func fetchOpenAIModels(
        baseURL: URL,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        let endpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "v1")
        var headers: [String: String] = [:]
        if let apiKey {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        let request = makeGETRequest(url: endpoint, headers: headers)
        let (data, response) = try await performValidatedRequest(request, secrets: secrets)
        return try Self.parseOpenAIModels(data: data, response: response)
    }

    private func fetchGeminiModels(
        baseURL: URL,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        let endpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "v1beta")
        var headers: [String: String] = [:]
        if let apiKey {
            headers["x-goog-api-key"] = apiKey
        }

        var collected: [DiscoveredModelMetadata] = []
        var pageToken: String?
        var seenTokens = Set<String>()

        for _ in 0..<Self.maxPaginationPages {
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) ?? URLComponents()
            var queryItems = [URLQueryItem(name: "pageSize", value: "200")]
            if let pageToken, !pageToken.isEmpty {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            components.queryItems = queryItems
            guard let pageURL = components.url else {
                throw LLMProviderStore.StoreError.invalidEndpointURL(endpoint.absoluteString)
            }

            let request = makeGETRequest(url: pageURL, headers: headers)
            let (data, response) = try await performValidatedRequest(request, secrets: secrets)
            let page = try Self.parseGeminiModelsPage(data: data, response: response)
            collected.append(contentsOf: page.models)

            guard let nextToken = page.nextPageToken, !nextToken.isEmpty else {
                break
            }
            if !seenTokens.insert(nextToken).inserted {
                break
            }
            pageToken = nextToken
        }

        return collected
    }

    private func fetchMistralModels(
        baseURL: URL,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        let endpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "v1")
        var headers: [String: String] = [:]
        if let apiKey {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        let request = makeGETRequest(url: endpoint, headers: headers)
        let (data, response) = try await performValidatedRequest(request, secrets: secrets)
        return try Self.parseMistralModels(data: data, response: response)
    }

    private func fetchCustomOpenAILANModels(
        baseURL: URL,
        isLANEndpoint: Bool,
        apiKey: String?,
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        let endpoint = Self.appendEndpointPath(baseURL: baseURL, suffix: "models", ensurePrefix: "v1")
        var headers: [String: String] = [:]
        if let apiKey {
            headers["Authorization"] = "Bearer \(apiKey)"
        }

        do {
            let request = makeGETRequest(url: endpoint, headers: headers)
            let (data, response) = try await performValidatedRequest(request, secrets: secrets)
            let parsed = try Self.parseCustomOpenAIModels(data: data, response: response)
            if !parsed.isEmpty || !isLANEndpoint {
                return parsed
            }
        } catch let error as CatalogError {
            switch error {
            case .redirectBlocked, .responseTooLarge, .timedOut:
                throw error
            case let .httpError(statusCode, _) where statusCode == 401 || statusCode == 403:
                throw error
            default:
                guard isLANEndpoint else { throw error }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard isLANEndpoint else { throw error }
        }

        // Ollama `/api/tags` fallback strictly limited to `isLANEndpoint == true`.
        let tagsURL = try Self.ollamaTagsURL(from: baseURL)
        let tagsRequest = makeGETRequest(url: tagsURL, headers: headers)
        let (tagsData, tagsResponse) = try await performValidatedRequest(tagsRequest, secrets: secrets)
        let models = try Self.parseOllamaTags(data: tagsData, response: tagsResponse)
        return try await enrichOllamaModelsWithShow(models, baseURL: baseURL, headers: headers, secrets: secrets)
    }

    private func enrichOllamaModelsWithShow(
        _ models: [DiscoveredModelMetadata],
        baseURL: URL,
        headers: [String: String],
        secrets: [String]
    ) async throws -> [DiscoveredModelMetadata] {
        guard let showURL = try? Self.ollamaShowURL(from: baseURL) else {
            return models
        }

        let showTimeout = min(timeoutSeconds, Self.ollamaShowTimeoutSeconds)
        var enriched = models
        var attempts = 0

        for index in enriched.indices {
            try Task.checkCancellation()
            guard attempts < Self.maxOllamaShowEnrichments else { break }
            let model = enriched[index]
            guard model.contextWindow == nil else { continue }
            attempts += 1

            do {
                let bodyData = try JSONSerialization.data(withJSONObject: ["name": model.id])
                let request = makePOSTRequest(
                    url: showURL,
                    headers: headers,
                    body: bodyData,
                    timeout: showTimeout
                )
                let (showData, _) = try await performValidatedRequest(
                    request,
                    secrets: secrets,
                    timeoutOverride: showTimeout
                )
                if let contextWindow = Self.parseOllamaShowContextWindow(data: showData) {
                    enriched[index] = DiscoveredModelMetadata(
                        id: model.id,
                        name: model.name,
                        contextWindow: contextWindow,
                        maxOutputTokens: model.maxOutputTokens,
                        supportsReasoning: model.supportsReasoning,
                        supportsVision: model.supportsVision,
                        inputCostPerMillionUSD: model.inputCostPerMillionUSD,
                        outputCostPerMillionUSD: model.outputCostPerMillionUSD,
                        cacheReadCostPerMillionUSD: model.cacheReadCostPerMillionUSD,
                        cacheWriteCostPerMillionUSD: model.cacheWriteCostPerMillionUSD
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let catalogError as CatalogError {
                switch catalogError {
                case .redirectBlocked, .responseTooLarge:
                    throw catalogError
                default:
                    continue
                }
            } catch {
                // Best-effort enrichment: never fail the whole catalog fetch if `/api/show` fails.
                continue
            }
        }

        return enriched
    }

    // MARK: - JSON Parsing

    private static func parseOpenRouterModels(
        data: Data,
        response: HTTPURLResponse? = nil
    ) throws -> [DiscoveredModelMetadata] {
        let items = try decodeObjectArray(from: data, key: "data", response: response)
        return items.compactMap { item -> DiscoveredModelMetadata? in
            guard let id = nonEmptyString(item["id"]) else { return nil }
            let name = nonEmptyString(item["name"]) ?? id
            let contextWindow = positiveInt(item["context_length"])

            var maxOutputTokens: Int?
            if let topProvider = item["top_provider"] as? [String: Any] {
                maxOutputTokens = positiveInt(topProvider["max_completion_tokens"])
                    ?? positiveInt(topProvider["max_output_tokens"])
            }
            if maxOutputTokens == nil {
                maxOutputTokens = positiveInt(item["max_completion_tokens"])
                    ?? positiveInt(item["max_output_tokens"])
            }

            let supportedParameters = stringArray(item["supported_parameters"])?.map { $0.lowercased() }
            let supportsReasoning: Bool? = supportedParameters.map { params in
                params.contains("reasoning") || params.contains("include_reasoning")
            }

            var supportsVision: Bool?
            if let arch = item["architecture"] as? [String: Any],
               let modalities = stringArray(arch["input_modalities"])
            {
                supportsVision = modalities.contains { $0.lowercased() == "image" }
            }

            var inputCost: Double?
            var outputCost: Double?
            var cacheReadCost: Double?
            var cacheWriteCost: Double?
            if let pricing = item["pricing"] as? [String: Any] {
                inputCost = openRouterPricePerMillion(pricing["prompt"])
                outputCost = openRouterPricePerMillion(pricing["completion"])
                cacheReadCost = openRouterPricePerMillion(pricing["input_cache_read"])
                cacheWriteCost = openRouterPricePerMillion(pricing["input_cache_write"])
            }

            return DiscoveredModelMetadata(
                id: id,
                name: name,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens,
                supportsReasoning: supportsReasoning,
                supportsVision: supportsVision,
                inputCostPerMillionUSD: inputCost,
                outputCostPerMillionUSD: outputCost,
                cacheReadCostPerMillionUSD: cacheReadCost,
                cacheWriteCostPerMillionUSD: cacheWriteCost
            )
        }
    }

    private static func parseAnthropicModelsPage(
        data: Data,
        response: HTTPURLResponse
    ) throws -> (models: [DiscoveredModelMetadata], hasMore: Bool, lastID: String?) {
        let root = try decodeJSONObject(from: data, response: response)
        guard let items = root["data"] as? [[String: Any]] else {
            throw CatalogError.decodingError("Missing 'data' array in Anthropic models response.")
        }

        let models = items.compactMap { item -> DiscoveredModelMetadata? in
            guard let id = nonEmptyString(item["id"]) else { return nil }
            let name = nonEmptyString(item["display_name"])
                ?? nonEmptyString(item["name"])
                ?? id
            let contextWindow = positiveInt(item["max_input_tokens"])
            let maxOutputTokens = positiveInt(item["max_tokens"])

            return DiscoveredModelMetadata(
                id: id,
                name: name,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens
            )
        }

        let hasMore = (root["has_more"] as? Bool) ?? false
        let lastID = nonEmptyString(root["last_id"]) ?? models.last?.id
        return (models, hasMore, lastID)
    }

    private static let openAINonChatPrefixes: [String] = [
        "text-embedding-",
        "embedding-",
        "whisper-",
        "tts-",
        "dall-e-",
        "omni-moderation-",
        "moderation-",
        "babbage-",
        "davinci-",
        "sora-",
        "gpt-image-",
        "chatgpt-image-",
        "gpt-realtime-",
        "gpt-audio-",
        "gpt-4o-transcribe",
        "gpt-4o-mini-transcribe",
        "gpt-4o-mini-tts",
    ]

    private static func parseOpenAIModels(
        data: Data,
        response: HTTPURLResponse
    ) throws -> [DiscoveredModelMetadata] {
        let items = try decodeObjectArray(from: data, key: "data", response: response)
        return items.compactMap { item -> DiscoveredModelMetadata? in
            guard let id = nonEmptyString(item["id"]) else { return nil }
            let lowerID = id.lowercased()
            if openAINonChatPrefixes.contains(where: { lowerID.hasPrefix($0) }) {
                return nil
            }
            let name = nonEmptyString(item["name"]) ?? id
            return DiscoveredModelMetadata(id: id, name: name)
        }
    }

    private static func parseGeminiModelsPage(
        data: Data,
        response: HTTPURLResponse
    ) throws -> (models: [DiscoveredModelMetadata], nextPageToken: String?) {
        let root = try decodeJSONObject(from: data, response: response)
        let items: [[String: Any]]
        if let modelsArray = root["models"] as? [[String: Any]] {
            items = modelsArray
        } else if root["models"] == nil {
            items = []
        } else {
            throw CatalogError.decodingError("Invalid 'models' field in Google Gemini response.")
        }

        let models = items.compactMap { item -> DiscoveredModelMetadata? in
            guard let rawName = nonEmptyString(item["name"]) else { return nil }
            let methods = stringArray(item["supportedGenerationMethods"]) ?? []
            guard methods.contains("generateContent") else { return nil }

            let id = rawName.hasPrefix("models/")
                ? String(rawName.dropFirst("models/".count))
                : rawName
            guard !id.isEmpty else { return nil }

            let displayName = nonEmptyString(item["displayName"]) ?? id
            let contextWindow = positiveInt(item["inputTokenLimit"])
            let maxOutputTokens = positiveInt(item["outputTokenLimit"])

            return DiscoveredModelMetadata(
                id: id,
                name: displayName,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens
            )
        }

        let nextPageToken = nonEmptyString(root["nextPageToken"])
        return (models, nextPageToken)
    }

    private static func parseMistralModels(
        data: Data,
        response: HTTPURLResponse
    ) throws -> [DiscoveredModelMetadata] {
        let items = try decodeObjectArray(from: data, key: "data", response: response)
        return items.compactMap { item -> DiscoveredModelMetadata? in
            guard let id = nonEmptyString(item["id"]) else { return nil }

            let capabilities = item["capabilities"] as? [String: Any]
            let completionChat = capabilities?["completion_chat"] as? Bool
            let modelType = nonEmptyString(item["type"])?.lowercased()

            if completionChat == false {
                return nil
            }
            if completionChat == nil,
               let modelType,
               modelType == "embedding" || modelType == "moderation" || modelType == "ocr"
            {
                return nil
            }

            let name = nonEmptyString(item["name"]) ?? id
            let contextWindow = positiveInt(item["max_context_length"])
                ?? positiveInt(item["context_length"])
            let supportsVision = capabilities?["vision"] as? Bool
            let supportsReasoning = capabilities?["reasoning"] as? Bool

            return DiscoveredModelMetadata(
                id: id,
                name: name,
                contextWindow: contextWindow,
                supportsReasoning: supportsReasoning,
                supportsVision: supportsVision
            )
        }
    }

    private static func parseCustomOpenAIModels(
        data: Data,
        response: HTTPURLResponse
    ) throws -> [DiscoveredModelMetadata] {
        let items = try decodeObjectArray(from: data, key: "data", response: response)
        return items.compactMap { item -> DiscoveredModelMetadata? in
            guard let id = nonEmptyString(item["id"]) else { return nil }
            let name = nonEmptyString(item["name"]) ?? id
            let contextWindow = positiveInt(item["context_length"])
                ?? positiveInt(item["context_window"])
                ?? positiveInt(item["max_context_length"])
            let maxOutputTokens = positiveInt(item["max_output_tokens"])
                ?? positiveInt(item["max_tokens"])
                ?? positiveInt(item["max_completion_tokens"])

            return DiscoveredModelMetadata(
                id: id,
                name: name,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens
            )
        }
    }

    private static func parseOllamaTags(
        data: Data,
        response: HTTPURLResponse
    ) throws -> [DiscoveredModelMetadata] {
        let items = try decodeObjectArray(from: data, key: "models", response: response)
        return items.compactMap { item -> DiscoveredModelMetadata? in
            guard let name = nonEmptyString(item["name"]) ?? nonEmptyString(item["model"]) else {
                return nil
            }
            return DiscoveredModelMetadata(id: name, name: name)
        }
    }

    internal static func parseOllamaShowContextWindow(data: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let modelInfo = root["model_info"] as? [String: Any] {
            for key in modelInfo.keys.sorted() where key.hasSuffix(".context_length") {
                if let value = positiveInt(modelInfo[key]) {
                    return value
                }
            }
        }

        if let parameters = root["parameters"] as? String {
            let pattern = #"(?i)\bnum_ctx\s+(\d+)\b"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let nsRange = NSRange(parameters.startIndex..<parameters.endIndex, in: parameters)
                if let match = regex.firstMatch(in: parameters, options: [], range: nsRange),
                   match.numberOfRanges >= 2,
                   let numRange = Range(match.range(at: 1), in: parameters),
                   let parsed = Int(parameters[numRange]),
                   parsed > 0
                {
                    return parsed
                }
            }
        }

        return nil
    }

    // MARK: - Networking & Security Helpers

    private func makeGETRequest(url: URL, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private func makePOSTRequest(
        url: URL,
        headers: [String: String],
        body: Data,
        timeout: TimeInterval
    ) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private func performValidatedRequest(
        _ request: URLRequest,
        secrets: [String],
        throwOnHTTPError: Bool = true,
        timeoutOverride: TimeInterval? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: HTTPURLResponse

        if let transport {
            let (rawData, httpResponse) = try await transport.send(request)
            if (300..<400).contains(httpResponse.statusCode) {
                throw CatalogError.redirectBlocked(statusCode: httpResponse.statusCode)
            }
            if rawData.count > maxResponseBytes {
                throw CatalogError.responseTooLarge(bytes: rawData.count, limit: maxResponseBytes)
            }
            data = rawData
            response = httpResponse
        } else {
            let transfer = try await performStreamingURLSessionRequest(
                request,
                secrets: secrets,
                timeoutOverride: timeoutOverride
            )
            guard let httpResponse = transfer.httpResponse else {
                throw CatalogError.invalidResponse
            }
            data = transfer.data
            response = httpResponse
        }

        if throwOnHTTPError && !response.isSuccessStatusCode {
            throw Self.makeHTTPError(response: response, data: data, secrets: secrets)
        }
        return (data, response)
    }

    private func performStreamingURLSessionRequest(
        _ request: URLRequest,
        secrets: [String],
        timeoutOverride: TimeInterval? = nil
    ) async throws -> TransferResult {
        let delegate = CatalogTaskDelegate(
            maxResponseBytes: maxResponseBytes,
            timeoutSeconds: timeoutOverride ?? timeoutSeconds,
            secretsToRedact: secrets
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = urlSession.dataTask(with: request)
                task.delegate = delegate
                delegate.start(task: task, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private static func validateBaseURL(for provider: LLMProviderConfig) throws -> URL {
        let validated = try LLMProviderStore.validateEndpointURL(
            provider.baseURL,
            isLANEndpoint: provider.isLANEndpoint,
            allowPlaintextLAN: provider.allowPlaintextLAN
        )
        if let components = URLComponents(url: validated, resolvingAgainstBaseURL: true),
           components.user != nil || components.password != nil
        {
            throw LLMProviderStore.StoreError.invalidEndpointURL(provider.baseURL)
        }
        return validated
    }

    private static func appendEndpointPath(baseURL: URL, suffix: String, ensurePrefix: String) -> URL {
        let trimmedPath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var result = baseURL
        if trimmedPath.isEmpty {
            for segment in ensurePrefix.split(separator: "/").map(String.init) where !segment.isEmpty {
                result = result.appendingPathComponent(segment, isDirectory: false)
            }
        }
        for segment in suffix.split(separator: "/").map(String.init) where !segment.isEmpty {
            result = result.appendingPathComponent(segment, isDirectory: false)
        }
        return result
    }

    private static func ollamaTagsURL(from baseURL: URL) throws -> URL {
        try ollamaEndpointURL(from: baseURL, path: "/api/tags")
    }

    private static func ollamaShowURL(from baseURL: URL) throws -> URL {
        try ollamaEndpointURL(from: baseURL, path: "/api/show")
    }

    private static func ollamaEndpointURL(from baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              components.scheme != nil,
              components.host != nil
        else {
            throw LLMProviderStore.StoreError.invalidEndpointURL(baseURL.absoluteString)
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw LLMProviderStore.StoreError.invalidEndpointURL(baseURL.absoluteString)
        }
        return url
    }

    private static func makeHTTPError(
        response: HTTPURLResponse,
        data: Data,
        secrets: [String]
    ) -> CatalogError {
        let rawMessage = ForgeJSONCoding.extractErrorMessage(from: data)
        let message = rawMessage.isEmpty
            ? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            : rawMessage
        return .httpError(
            statusCode: response.statusCode,
            message: redactSecrets(message, secrets: secrets)
        )
    }

    internal static func redactionCandidates(for apiKey: String?) -> [String] {
        guard let apiKey else { return [] }
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidates: [String] = [trimmed]
        let tokens = trimmed.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        for token in tokens where token.count >= 8 {
            candidates.append(String(token))
        }
        let schemeAndRemainder = trimmed.split(
            maxSplits: 1,
            omittingEmptySubsequences: true,
            whereSeparator: \.isWhitespace
        )
        if schemeAndRemainder.count == 2, schemeAndRemainder[1].count >= 8 {
            candidates.append(String(schemeAndRemainder[1]))
        }
        return candidates
    }

    public static func redactSecrets(_ text: String, secrets: [String]) -> String {
        var sanitized = text
        var expanded: [String] = []
        for secret in secrets {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            expanded.append(trimmed)
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               encoded != trimmed
            {
                expanded.append(encoded)
            }
        }

        for candidate in Set(expanded).sorted(by: { $0.count > $1.count }) {
            sanitized = sanitized.replacingOccurrences(of: candidate, with: "[REDACTED]")
        }

        let patterns: [(String, String)] = [
            (#"(?i)Bearer\s+[A-Za-z0-9._\-+/=]+"#, "Bearer [REDACTED]"),
            (#"sk-[A-Za-z0-9_-]{8,}"#, "sk-[REDACTED]"),
            (#"AIza[A-Za-z0-9_-]{8,}"#, "AIza[REDACTED]"),
        ]
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: template)
            }
        }
        return sanitized
    }

    // MARK: - Deduplication & JSON Helpers

    internal static func deduplicateAndSort(_ models: [DiscoveredModelMetadata]) -> [DiscoveredModelMetadata] {
        var byID: [String: DiscoveredModelMetadata] = [:]
        byID.reserveCapacity(models.count)

        for model in models {
            let cleanID = model.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { continue }
            let normalized = DiscoveredModelMetadata(
                id: cleanID,
                name: model.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanID : model.name,
                contextWindow: model.contextWindow,
                maxOutputTokens: model.maxOutputTokens,
                supportsReasoning: model.supportsReasoning,
                supportsVision: model.supportsVision,
                inputCostPerMillionUSD: model.inputCostPerMillionUSD,
                outputCostPerMillionUSD: model.outputCostPerMillionUSD,
                cacheReadCostPerMillionUSD: model.cacheReadCostPerMillionUSD,
                cacheWriteCostPerMillionUSD: model.cacheWriteCostPerMillionUSD
            )

            if let existing = byID[cleanID] {
                byID[cleanID] = mergeModel(existing: existing, incoming: normalized)
            } else {
                byID[cleanID] = normalized
            }
        }

        return byID.values.sorted { lhs, rhs in
            let cmp = lhs.id.localizedCaseInsensitiveCompare(rhs.id)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    private static func mergeModel(
        existing: DiscoveredModelMetadata,
        incoming: DiscoveredModelMetadata
    ) -> DiscoveredModelMetadata {
        let preferredName: String = {
            if existing.name == existing.id && incoming.name != incoming.id {
                return incoming.name
            }
            return existing.name
        }()

        return DiscoveredModelMetadata(
            id: existing.id,
            name: preferredName,
            contextWindow: existing.contextWindow ?? incoming.contextWindow,
            maxOutputTokens: existing.maxOutputTokens ?? incoming.maxOutputTokens,
            supportsReasoning: existing.supportsReasoning ?? incoming.supportsReasoning,
            supportsVision: existing.supportsVision ?? incoming.supportsVision,
            inputCostPerMillionUSD: existing.inputCostPerMillionUSD ?? incoming.inputCostPerMillionUSD,
            outputCostPerMillionUSD: existing.outputCostPerMillionUSD ?? incoming.outputCostPerMillionUSD,
            cacheReadCostPerMillionUSD: existing.cacheReadCostPerMillionUSD ?? incoming.cacheReadCostPerMillionUSD,
            cacheWriteCostPerMillionUSD: existing.cacheWriteCostPerMillionUSD ?? incoming.cacheWriteCostPerMillionUSD
        )
    }

    private static func decodeJSONObject(
        from data: Data,
        response: HTTPURLResponse?
    ) throws -> [String: Any] {
        do {
            let parsed = try JSONSerialization.jsonObject(with: data)
            guard let object = parsed as? [String: Any] else {
                throw CatalogError.decodingError("Expected JSON object response.")
            }
            return object
        } catch let error as CatalogError {
            throw error
        } catch {
            let statusInfo = response.map { " (HTTP \($0.statusCode))" } ?? ""
            throw CatalogError.decodingError("Invalid JSON payload\(statusInfo): \(error.localizedDescription)")
        }
    }

    private static func decodeObjectArray(
        from data: Data,
        key: String,
        response: HTTPURLResponse?
    ) throws -> [[String: Any]] {
        let root = try decodeJSONObject(from: data, response: response)
        guard let array = root[key] as? [[String: Any]] else {
            throw CatalogError.decodingError("Missing '\(key)' array in JSON response.")
        }
        return array
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringArray(_ raw: Any?) -> [String]? {
        guard let array = raw as? [Any] else { return nil }
        return array.compactMap { $0 as? String }
    }

    private static func positiveInt(_ raw: Any?) -> Int? {
        if let value = raw as? Int {
            return value > 0 ? value : nil
        }
        if let number = raw as? NSNumber {
            let value = number.intValue
            return value > 0 ? value : nil
        }
        if let str = raw as? String, let value = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return value > 0 ? value : nil
        }
        return nil
    }

    private static func openRouterPricePerMillion(_ raw: Any?) -> Double? {
        let rawDouble: Double?
        if let str = raw as? String {
            rawDouble = Double(str.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let num = raw as? Double {
            rawDouble = num
        } else if let num = raw as? Int {
            rawDouble = Double(num)
        } else if let num = raw as? NSNumber {
            rawDouble = num.doubleValue
        } else {
            rawDouble = nil
        }

        guard let value = rawDouble, value.isFinite, value >= 0 else {
            return nil
        }
        let perMillion = value * 1_000_000.0
        guard perMillion.isFinite, perMillion >= 0 else {
            return nil
        }
        return perMillion
    }

    // MARK: - Disk Cache Persistence

    private func loadCacheUnlocked() throws -> [UUID: CachedProviderModelCatalog] {
        guard FileManager.default.fileExists(atPath: cacheFileURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: cacheFileURL)
        let decoded = try JSONDecoder().decode([String: CachedProviderModelCatalog].self, from: data)
        var mapped: [UUID: CachedProviderModelCatalog] = [:]
        mapped.reserveCapacity(decoded.count)
        for (rawKey, catalog) in decoded {
            if let uuid = UUID(uuidString: rawKey) {
                mapped[uuid] = catalog
            } else {
                mapped[catalog.providerID] = catalog
            }
        }
        return mapped
    }

    private func saveCacheUnlocked(_ catalogs: [UUID: CachedProviderModelCatalog]) throws {
        let directory = cacheFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var keyed: [String: CachedProviderModelCatalog] = [:]
        keyed.reserveCapacity(catalogs.count)
        for (uuid, catalog) in catalogs {
            keyed[uuid.uuidString] = catalog
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(keyed)
        try data.write(to: cacheFileURL, options: .atomic)
    }

    // MARK: - Per-Task Redirect-Blocking & 8 MiB Size-Capped URLSession Delegate

    private final class CatalogTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxResponseBytes: Int
        private let timeoutSeconds: TimeInterval
        private let secretsToRedact: [String]

        private let lock = NSLock()
        private weak var task: URLSessionDataTask?
        private var continuation: CheckedContinuation<TransferResult, Error>?
        private var timeoutWorkItem: DispatchWorkItem?
        private var buffer = Data()
        private var httpResponse: HTTPURLResponse?
        private var overrideError: CatalogError?
        private var settled = false
        private var cancelled = false

        init(
            maxResponseBytes: Int,
            timeoutSeconds: TimeInterval,
            secretsToRedact: [String]
        ) {
            self.maxResponseBytes = maxResponseBytes
            self.timeoutSeconds = timeoutSeconds
            self.secretsToRedact = secretsToRedact
        }

        func start(
            task: URLSessionDataTask,
            continuation: CheckedContinuation<TransferResult, Error>
        ) {
            let alreadyCancelled: Bool = lock.withLock {
                if self.cancelled || self.settled {
                    return true
                }
                let timerItem = DispatchWorkItem { [weak self, weak task] in
                    guard let self else { return }
                    let shouldCancel: Bool = self.lock.withLock {
                        guard !self.settled, !self.cancelled, self.overrideError == nil else { return false }
                        self.overrideError = .timedOut(seconds: self.timeoutSeconds)
                        return true
                    }
                    if shouldCancel {
                        task?.cancel()
                    }
                }
                self.task = task
                self.continuation = continuation
                self.timeoutWorkItem = timerItem
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timerItem)
                return false
            }

            if alreadyCancelled {
                let contToResume: CheckedContinuation<TransferResult, Error>? = lock.withLock {
                    guard !self.settled else { return nil }
                    self.settled = true
                    self.timeoutWorkItem?.cancel()
                    self.timeoutWorkItem = nil
                    let cont = continuation
                    self.continuation = nil
                    return cont
                }
                contToResume?.resume(throwing: CancellationError())
                task.cancel()
            }
        }

        func cancel() {
            let activeTask = lock.withLock { () -> URLSessionDataTask? in
                cancelled = true
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
                return task
            }
            activeTask?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Strictly block ALL HTTP redirects so provider API keys never leak via Location forwarding.
            lock.withLock {
                if overrideError == nil {
                    overrideError = .redirectBlocked(statusCode: response.statusCode)
                }
            }
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode) {
                lock.withLock {
                    httpResponse = http
                    if overrideError == nil {
                        overrideError = .redirectBlocked(statusCode: http.statusCode)
                    }
                }
                completionHandler(.cancel)
                return
            }

            let expected = response.expectedContentLength
            if expected > Int64(maxResponseBytes) {
                lock.withLock {
                    httpResponse = response as? HTTPURLResponse
                    overrideError = .responseTooLarge(bytes: Int(expected), limit: maxResponseBytes)
                }
                completionHandler(.cancel)
                return
            }

            lock.withLock {
                httpResponse = response as? HTTPURLResponse
            }
            completionHandler(.allow)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            let exceededBytes: Int? = lock.withLock {
                guard !settled, !cancelled, overrideError == nil else {
                    return nil
                }
                let newCount = buffer.count + data.count
                if newCount > maxResponseBytes {
                    overrideError = .responseTooLarge(bytes: newCount, limit: maxResponseBytes)
                    return newCount
                }
                buffer.append(data)
                return nil
            }
            if exceededBytes != nil {
                dataTask.cancel()
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            let completion: (CheckedContinuation<TransferResult, Error>?, Result<TransferResult, Error>) = lock.withLock {
                guard !settled else {
                    return (nil, .failure(CatalogError.networkError("Already settled")))
                }
                settled = true
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
                let cont = continuation
                continuation = nil

                if let overrideError {
                    return (cont, .failure(overrideError))
                }
                if cancelled {
                    return (cont, .failure(CancellationError()))
                }
                if let error {
                    let nsErr = error as NSError
                    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                        return (cont, .failure(CatalogError.timedOut(seconds: timeoutSeconds)))
                    }
                    let redacted = ProviderModelCatalogService.redactSecrets(
                        error.localizedDescription,
                        secrets: secretsToRedact
                    )
                    return (cont, .failure(CatalogError.networkError(redacted)))
                }
                return (
                    cont,
                    .success(TransferResult(data: buffer, httpResponse: httpResponse))
                )
            }

            switch completion.1 {
            case let .success(result):
                completion.0?.resume(returning: result)
            case let .failure(err):
                completion.0?.resume(throwing: err)
            }
        }
    }
}
