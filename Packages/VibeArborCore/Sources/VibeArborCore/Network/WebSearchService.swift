import Foundation
import VibeArborContracts

/// Errors thrown by `WebSearchConfigStore` and `WebSearchService`.
/// All error descriptions are guaranteed to never embed raw API keys.
public enum WebSearchError: Error, LocalizedError, Sendable, Equatable {
    case emptyQuery
    case emptyAPIKey
    case notConfigured(String)
    case consentRequired(providerName: String, host: String)
    case keychainFailure(String)
    case redirectBlocked(statusCode: Int)
    case responseTooLarge(bytes: Int, limit: Int)
    case timedOut(seconds: TimeInterval)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Web search query must not be empty."
        case .emptyAPIKey:
            return "Web search API key must not be empty."
        case let .notConfigured(guidance):
            return guidance
        case let .consentRequired(providerName, host):
            return "Third-party AI data sharing consent is required for \(providerName) (\(host)) before sending web search queries. Authorize it in Settings → Oh My Pi → Web Search."
        case let .keychainFailure(detail):
            return "Keychain error: \(detail)"
        case let .redirectBlocked(statusCode):
            return "Blocked HTTP \(statusCode) redirect on outbound web search request to protect API credentials."
        case let .responseTooLarge(bytes, limit):
            return "Search response size (\(bytes) bytes) exceeds limit of \(limit) bytes."
        case let .timedOut(seconds):
            return "Web search request timed out after \(String(format: "%.1f", seconds))s."
        case let .httpError(statusCode, message):
            return "Search provider returned HTTP \(statusCode): \(message)"
        case let .invalidResponse(detail):
            return "Invalid search provider response: \(detail)"
        case let .networkError(message):
            return "Web search network error: \(message)"
        }
    }
}

/// Persists non-secret BYOK web search provider metadata and default selection in
/// `VibeArborInternal.noindex/db/web-search-providers.json` while storing raw API keys
/// strictly in device-only Apple Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
public final class WebSearchConfigStore: @unchecked Sendable {
    public static let keyTagPrefix = "app.vibearbor.websearch."

    private struct StoreMetadata: Codable, Equatable {
        var defaultProvider: WebSearchProviderKind?
        var providers: [WebSearchProviderConfig]
    }

    private let keychain: KeychainStoring
    private let metadataFileURL: URL
    private let lock = NSLock()

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        self.keychain = keychain
        self.metadataFileURL = appGroupContainer.layoutURLs().db
            .appendingPathComponent("web-search-providers.json", isDirectory: false)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
    }

    public static func keychainRef(for kind: WebSearchProviderKind) -> String {
        "\(keyTagPrefix)\(kind.rawValue)"
    }

    public func listProviders() throws -> [WebSearchProviderConfig] {
        try lock.withLock {
            try loadMetadataUnlocked().providers
        }
    }

    public func config(for kind: WebSearchProviderKind) throws -> WebSearchProviderConfig? {
        try lock.withLock {
            try loadMetadataUnlocked().providers.first(where: { $0.kind == kind })
        }
    }

    public func preferredProvider() throws -> WebSearchProviderKind? {
        try lock.withLock {
            try loadMetadataUnlocked().defaultProvider
        }
    }

    public func setPreferredProvider(_ kind: WebSearchProviderKind?) throws {
        try lock.withLock {
            var metadata = try loadMetadataUnlocked()
            metadata.defaultProvider = kind
            try saveMetadataUnlocked(metadata)
        }
    }

    @discardableResult
    public func saveAPIKey(
        _ apiKey: String,
        for kind: WebSearchProviderKind,
        enabled: Bool = true,
        requireBiometrics: Bool = false
    ) throws -> WebSearchProviderConfig {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebSearchError.emptyAPIKey
        }

        let tag = Self.keychainRef(for: kind)
        do {
            try keychain.setData(Data(trimmed.utf8), forTag: tag, requireBiometrics: requireBiometrics)
        } catch {
            let safe = WebSearchService.redactSecrets(error.localizedDescription, secrets: [trimmed])
            throw WebSearchError.keychainFailure(safe)
        }

        return try lock.withLock {
            var metadata = try loadMetadataUnlocked()
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let existingID = metadata.providers.first(where: { $0.kind == kind })?.id ?? UUID()
            let updated = WebSearchProviderConfig(
                id: existingID,
                kind: kind,
                enabled: enabled,
                keychainRef: tag,
                updatedAtMs: nowMs
            )

            if let idx = metadata.providers.firstIndex(where: { $0.kind == kind }) {
                metadata.providers[idx] = updated
            } else {
                metadata.providers.append(updated)
            }

            if metadata.defaultProvider == nil && enabled {
                metadata.defaultProvider = kind
            }
            try saveMetadataUnlocked(metadata)
            return updated
        }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, for kind: WebSearchProviderKind) throws -> WebSearchProviderConfig? {
        try lock.withLock {
            var metadata = try loadMetadataUnlocked()
            guard let idx = metadata.providers.firstIndex(where: { $0.kind == kind }) else {
                return nil
            }
            let existing = metadata.providers[idx]
            let updated = WebSearchProviderConfig(
                id: existing.id,
                kind: existing.kind,
                enabled: enabled,
                keychainRef: existing.keychainRef,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            metadata.providers[idx] = updated
            if !enabled && metadata.defaultProvider == kind {
                metadata.defaultProvider = metadata.providers.first(where: { $0.enabled })?.kind
            } else if enabled && metadata.defaultProvider == nil {
                metadata.defaultProvider = kind
            }
            try saveMetadataUnlocked(metadata)
            return updated
        }
    }

    public func deleteProvider(_ kind: WebSearchProviderKind) throws {
        try lock.withLock {
            var metadata = try loadMetadataUnlocked()
            let tag = metadata.providers.first(where: { $0.kind == kind })?.keychainRef
                ?? Self.keychainRef(for: kind)
            do {
                try keychain.deleteData(forTag: tag)
            } catch {
                throw WebSearchError.keychainFailure(error.localizedDescription)
            }
            metadata.providers.removeAll { $0.kind == kind }
            if metadata.defaultProvider == kind {
                metadata.defaultProvider = metadata.providers.first(where: { $0.enabled })?.kind
            }
            try saveMetadataUnlocked(metadata)
        }
    }

    public func loadAPIKey(for kind: WebSearchProviderKind) throws -> String? {
        let tag = try lock.withLock {
            try loadMetadataUnlocked().providers.first(where: { $0.kind == kind })?.keychainRef
        } ?? Self.keychainRef(for: kind)

        let data: Data?
        do {
            data = try keychain.getData(forTag: tag)
        } catch {
            throw WebSearchError.keychainFailure(error.localizedDescription)
        }
        guard let data,
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else {
            return nil
        }
        return key
    }

    public func hasConfiguredKey(for kind: WebSearchProviderKind) -> Bool {
        let tag = (try? lock.withLock {
            try loadMetadataUnlocked().providers.first(where: { $0.kind == kind })?.keychainRef
        }) ?? Self.keychainRef(for: kind)
        return (try? keychain.hasData(forTag: tag)) ?? false
    }

    /// Resolves the provider kind that would handle an incoming search request (useful for policy scoping).
    public func activeProviderKind(requested: WebSearchProviderKind? = nil) -> WebSearchProviderKind? {
        if let requested {
            return requested
        }
        if let metadata = try? lock.withLock({ try loadMetadataUnlocked() }) {
            if let preferred = metadata.defaultProvider {
                let preferredConfig = metadata.providers.first(where: { $0.kind == preferred })
                if preferredConfig?.enabled ?? true, hasConfiguredKey(for: preferred) {
                    return preferred
                }
            }
            for config in metadata.providers where config.enabled {
                if hasConfiguredKey(for: config.kind) {
                    return config.kind
                }
            }
            for kind in WebSearchProviderKind.allCases {
                if let config = metadata.providers.first(where: { $0.kind == kind }), !config.enabled {
                    continue
                }
                if hasConfiguredKey(for: kind) {
                    return kind
                }
            }
        }
        return try? preferredProvider()
    }

    public func resolveProviderAndKey(
        requested: WebSearchProviderKind? = nil
    ) throws -> (kind: WebSearchProviderKind, apiKey: String)? {
        if let requested {
            let config = try config(for: requested)
            if let config, !config.enabled {
                return nil
            }
            if let key = try loadAPIKey(for: requested) {
                return (requested, key)
            }
            return nil
        }

        let metadata = try lock.withLock {
            try loadMetadataUnlocked()
        }

        var candidates: [WebSearchProviderKind] = []
        if let preferred = metadata.defaultProvider {
            candidates.append(preferred)
        }
        for config in metadata.providers where config.enabled && !candidates.contains(config.kind) {
            candidates.append(config.kind)
        }
        for kind in WebSearchProviderKind.allCases where !candidates.contains(kind) {
            if let config = metadata.providers.first(where: { $0.kind == kind }), !config.enabled {
                continue
            }
            candidates.append(kind)
        }

        for kind in candidates {
            if let config = metadata.providers.first(where: { $0.kind == kind }), !config.enabled {
                continue
            }
            if let key = try loadAPIKey(for: kind) {
                return (kind, key)
            }
        }
        return nil
    }

    // MARK: - Persistence

    private func loadMetadataUnlocked() throws -> StoreMetadata {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return StoreMetadata(defaultProvider: nil, providers: [])
        }
        let data = try Data(contentsOf: metadataFileURL)
        return try JSONDecoder().decode(StoreMetadata.self, from: data)
    }

    private func saveMetadataUnlocked(_ metadata: StoreMetadata) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(metadata)
        try data.write(to: metadataFileURL, options: .atomic)
    }
}

/// Keychain-safe native `URLSession` client for optional BYOK web search (Brave, Tavily, Exa).
/// Strictly blocks all HTTP 3xx redirects so API credentials are never forwarded across origins,
/// caps response bodies at 1 MiB, enforces a 15s timeout, redacts secrets/queries from errors & logs,
/// and records every invocation in `NetworkAuditLog`.
public final class WebSearchService: @unchecked Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 15.0
    public static let maxDownloadBytes: Int = 1 * 1024 * 1024 // 1 MiB
    public static let defaultMaxResults: Int = 5
    public static let maxAllowedResults: Int = 10
    public static let maxFormattedChars: Int = RTKToolLimits.defaultMaxChars // 24_000

    public let configStore: WebSearchConfigStore
    private let urlSession: URLSession
    private let timeoutSeconds: TimeInterval
    private let maxDownloadBytes: Int
    private let consentChecker: (@Sendable (_ host: String) -> Bool)?

    public static func makeDefaultURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = defaultTimeoutSeconds
        config.timeoutIntervalForResource = defaultTimeoutSeconds
        return URLSession(configuration: config)
    }

    public init(
        configStore: WebSearchConfigStore = WebSearchConfigStore(),
        urlSession: URLSession = WebSearchService.makeDefaultURLSession(),
        timeoutSeconds: TimeInterval = WebSearchService.defaultTimeoutSeconds,
        maxDownloadBytes: Int = WebSearchService.maxDownloadBytes,
        consentChecker: (@Sendable (_ host: String) -> Bool)? = nil
    ) {
        self.configStore = configStore
        self.urlSession = urlSession
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.maxDownloadBytes = max(1, maxDownloadBytes)
        self.consentChecker = consentChecker
    }

    public static func unconfiguredMessage(requestedProvider: WebSearchProviderKind? = nil) -> String {
        if let requestedProvider {
            return "Web search provider '\(requestedProvider.displayName)' does not have a configured API key. Add a BYOK API key for Brave Search, Tavily, or Exa in Settings → Web Search (BYOK) (stored strictly in device-only Keychain), or connect a remote HTTP/SSE MCP search server."
        }
        return "No BYOK web search provider is configured. Add an API key for Brave Search, Tavily, or Exa in Settings → Web Search (BYOK) (stored strictly in device-only Keychain), or connect a remote HTTP/SSE MCP search server."
    }

    /// Executes a web search query using the requested or configured BYOK provider.
    public func search(
        query: String,
        maxResults: Int = WebSearchService.defaultMaxResults,
        provider: WebSearchProviderKind? = nil,
        auditLog: NetworkAuditLog? = nil
    ) async throws -> WebSearchResponse {
        let start = Date()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw WebSearchError.emptyQuery
        }

        let resolved: (kind: WebSearchProviderKind, apiKey: String)?
        do {
            resolved = try configStore.resolveProviderAndKey(requested: provider)
        } catch let error as WebSearchError {
            let targetKind = provider ?? .brave
            auditLog?.record(
                tool: "web_search",
                method: targetKind == .brave ? "GET" : "POST",
                url: targetKind.endpointURL.absoluteString,
                host: targetKind.endpointURL.host,
                decision: .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: Self.redactSecrets(error.localizedDescription, secrets: [trimmedQuery])
            )
            throw error
        }

        guard let (activeKind, apiKey) = resolved else {
            let guidance = Self.unconfiguredMessage(requestedProvider: provider)
            let targetKind = provider ?? .brave
            auditLog?.record(
                tool: "web_search",
                method: targetKind == .brave ? "GET" : "POST",
                url: targetKind.endpointURL.absoluteString,
                host: targetKind.endpointURL.host,
                decision: .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: Self.redactSecrets(guidance, secrets: [trimmedQuery])
            )
            throw WebSearchError.notConfigured(guidance)
        }

        let host = activeKind.endpointURL.host?.lowercased() ?? ""
        if let consentChecker, !consentChecker(host) {
            let err = WebSearchError.consentRequired(providerName: activeKind.displayName, host: host)
            auditLog?.record(
                tool: "web_search",
                method: activeKind == .brave ? "GET" : "POST",
                url: NetworkAuditLog.sanitizeURL(activeKind.endpointURL),
                host: host,
                decision: .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: Self.redactSecrets(err.localizedDescription, secrets: [trimmedQuery])
            )
            throw err
        }

        let clampedResults = max(1, min(maxResults, Self.maxAllowedResults))
        let request: URLRequest
        do {
            request = try buildRequest(
                kind: activeKind,
                query: trimmedQuery,
                maxResults: clampedResults,
                apiKey: apiKey
            )
        } catch {
            let redacted = Self.redactSecrets(error.localizedDescription, secrets: [apiKey, trimmedQuery])
            auditLog?.record(
                tool: "web_search",
                method: activeKind == .brave ? "GET" : "POST",
                url: activeKind.endpointURL.absoluteString,
                host: activeKind.endpointURL.host,
                decision: .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: redacted
            )
            throw WebSearchError.networkError(redacted)
        }

        let method = request.httpMethod ?? "GET"
        let endpointSanitized = NetworkAuditLog.sanitizeURL(activeKind.endpointURL)

        var recordedAudit = false
        do {
            let transfer = try await performRequest(request, secretsToRedact: [apiKey, trimmedQuery])
            let durationMs = elapsedMs(since: start)
            let status = transfer.httpResponse?.statusCode ?? 200

            guard (200..<300).contains(status) else {
                let rawSnippet = String(data: transfer.data.prefix(512), encoding: .utf8) ?? HTTPURLResponse.localizedString(forStatusCode: status)
                let cleanMsg = Self.redactSecrets(rawSnippet, secrets: [apiKey, trimmedQuery])
                let err = WebSearchError.httpError(statusCode: status, message: cleanMsg)
                auditLog?.record(
                    tool: "web_search",
                    method: method,
                    url: endpointSanitized,
                    host: host,
                    decision: .approved,
                    httpStatus: status,
                    bytesReceived: transfer.data.count,
                    durationMs: durationMs,
                    errorSummary: Self.redactSecrets(err.localizedDescription, secrets: [apiKey, trimmedQuery])
                )
                recordedAudit = true
                throw err
            }

            let items = try Self.parseResults(from: transfer.data, provider: activeKind, maxResults: clampedResults)
            auditLog?.record(
                tool: "web_search",
                method: method,
                url: endpointSanitized,
                host: host,
                decision: .approved,
                httpStatus: status,
                bytesReceived: transfer.data.count,
                durationMs: durationMs
            )
            recordedAudit = true

            return WebSearchResponse(
                provider: activeKind,
                query: trimmedQuery,
                results: items,
                durationMs: durationMs
            )
        } catch let error as WebSearchError {
            if !recordedAudit {
                let statusCode: Int? = switch error {
                case let .redirectBlocked(code): code
                case let .httpError(code, _): code
                default: nil
                }
                auditLog?.record(
                    tool: "web_search",
                    method: method,
                    url: endpointSanitized,
                    host: host,
                    decision: .approved,
                    httpStatus: statusCode,
                    durationMs: elapsedMs(since: start),
                    errorSummary: Self.redactSecrets(error.localizedDescription, secrets: [apiKey, trimmedQuery])
                )
            }
            throw error
        } catch {
            let safeMessage = Self.redactSecrets(error.localizedDescription, secrets: [apiKey, trimmedQuery])
            let wrapped = WebSearchError.networkError(safeMessage)
            if !recordedAudit {
                auditLog?.record(
                    tool: "web_search",
                    method: method,
                    url: endpointSanitized,
                    host: host,
                    decision: .approved,
                    durationMs: elapsedMs(since: start),
                    errorSummary: safeMessage
                )
            }
            throw wrapped
        }
    }

    /// Formats normalized search results into concise Markdown capped at `maxChars` (default `24_000`).
    public static func formatMarkdown(
        _ response: WebSearchResponse,
        maxChars: Int = WebSearchService.maxFormattedChars
    ) -> String {
        guard !response.results.isEmpty else {
            return "No web search results found via \(response.provider.displayName)."
        }

        var lines: [String] = []
        lines.reserveCapacity(response.results.count + 1)
        lines.append("Web search results (\(response.provider.displayName)):")

        for (index, item) in response.results.enumerated() {
            let cleanTitle = collapseWhitespace(item.title).isEmpty ? item.url : collapseWhitespace(item.title)
            let cleanURL = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanSnippet = collapseWhitespace(item.snippet)
            let dateSuffix = item.publishedDate
                .map { collapseWhitespace($0) }
                .flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""

            if cleanSnippet.isEmpty {
                lines.append("\(index + 1). [\(cleanTitle)](\(cleanURL))\(dateSuffix)")
            } else {
                lines.append("\(index + 1). [\(cleanTitle)](\(cleanURL))\(dateSuffix) — \(cleanSnippet)")
            }
        }

        let joined = lines.joined(separator: "\n")
        return RTKToolLimits.truncatePreservingFormatting(joined, maxChars: maxChars)
    }

    // MARK: - Request Construction

    internal func buildRequest(
        kind: WebSearchProviderKind,
        query: String,
        maxResults: Int,
        apiKey: String
    ) throws -> URLRequest {
        switch kind {
        case .brave:
            guard var components = URLComponents(url: kind.endpointURL, resolvingAgainstBaseURL: false) else {
                throw WebSearchError.networkError("Invalid Brave Search endpoint URL.")
            }
            components.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "count", value: String(maxResults)),
            ]
            guard let finalURL = components.url else {
                throw WebSearchError.networkError("Failed to construct Brave Search URL.")
            }
            var request = URLRequest(url: finalURL, timeoutInterval: timeoutSeconds)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("VibeArbor/1.0 (iPadOS; +https://vibearbor.app)", forHTTPHeaderField: "User-Agent")
            return request

        case .tavily:
            var request = URLRequest(url: kind.endpointURL, timeoutInterval: timeoutSeconds)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("VibeArbor/1.0 (iPadOS; +https://vibearbor.app)", forHTTPHeaderField: "User-Agent")
            let payload: [String: Any] = [
                "api_key": apiKey,
                "query": query,
                "max_results": maxResults,
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
            return request

        case .exa:
            var request = URLRequest(url: kind.endpointURL, timeoutInterval: timeoutSeconds)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("VibeArbor/1.0 (iPadOS; +https://vibearbor.app)", forHTTPHeaderField: "User-Agent")
            let payload: [String: Any] = [
                "query": query,
                "numResults": maxResults,
                "contents": [
                    "text": [
                        "maxCharacters": 400,
                    ],
                ],
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
            return request
        }
    }

    // MARK: - Response Parsing

    internal static func parseResults(
        from data: Data,
        provider: WebSearchProviderKind,
        maxResults: Int
    ) throws -> [WebSearchResultItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WebSearchError.invalidResponse("Expected JSON object from \(provider.displayName).")
        }

        let rawItems: [[String: Any]]
        switch provider {
        case .brave:
            if let web = root["web"] as? [String: Any],
               let results = web["results"] as? [[String: Any]]
            {
                rawItems = results
            } else if let results = root["results"] as? [[String: Any]] {
                rawItems = results
            } else {
                rawItems = []
            }
        case .tavily, .exa:
            rawItems = (root["results"] as? [[String: Any]]) ?? []
        }

        var items: [WebSearchResultItem] = []
        items.reserveCapacity(min(rawItems.count, maxResults))

        for entry in rawItems.prefix(maxResults) {
            let url = (entry["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !url.isEmpty else { continue }
            let rawTitle = (entry["title"] as? String) ?? url

            let snippet: String
            switch provider {
            case .brave:
                snippet = (entry["description"] as? String)
                    ?? (entry["snippet"] as? String)
                    ?? ""
            case .tavily:
                snippet = (entry["content"] as? String)
                    ?? (entry["snippet"] as? String)
                    ?? ""
            case .exa:
                if let text = entry["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    snippet = text
                } else if let highlights = entry["highlights"] as? [String], !highlights.isEmpty {
                    snippet = highlights.joined(separator: " ")
                } else {
                    snippet = (entry["summary"] as? String) ?? ""
                }
            }

            let publishedDate = (entry["publishedDate"] as? String)
                ?? (entry["published_date"] as? String)
                ?? (entry["page_age"] as? String)
                ?? (entry["age"] as? String)

            items.append(
                WebSearchResultItem(
                    title: collapseWhitespace(rawTitle),
                    url: url,
                    snippet: collapseWhitespace(snippet),
                    publishedDate: publishedDate.map(collapseWhitespace).flatMap { $0.isEmpty ? nil : $0 }
                )
            )
        }

        return items
    }

    // MARK: - Low-Level URLSession Execution (Redirects Blocked + 1 MiB Cap + 15s Timeout)

    fileprivate struct TransferResult: Sendable {
        let data: Data
        let httpResponse: HTTPURLResponse?
    }

    private func performRequest(
        _ request: URLRequest,
        secretsToRedact: [String]
    ) async throws -> TransferResult {
        try Task.checkCancellation()
        let delegate = WebSearchTaskDelegate(
            maxDownloadBytes: maxDownloadBytes,
            timeoutSeconds: timeoutSeconds,
            secretsToRedact: secretsToRedact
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

    // MARK: - Helpers

    /// Resolves the `ACPPermissionPolicy` host scope (`web-search:<provider>`) strictly from `args["provider"]`
    /// (never trusting spoofable `args["host"]`), returning `"web-search:unsupported"` for unrecognized non-empty providers.
    public static func scopedPolicyHost(
        fromArguments args: [String: Any],
        store: WebSearchConfigStore? = nil
    ) -> String {
        if let rawProvider = (args["provider"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !rawProvider.isEmpty
        {
            if let valid = WebSearchProviderKind(rawValue: rawProvider) {
                return "web-search:\(valid.rawValue)"
            }
            return "web-search:unsupported"
        }
        if let resolved = store?.activeProviderKind(requested: nil) {
            return "web-search:\(resolved.rawValue)"
        }
        return "web-search:default"
    }

    internal static func redactSecrets(_ text: String, secrets: [String]) -> String {
        let rfc3986Unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        var candidates: [String] = []
        candidates.reserveCapacity(secrets.count * 4)

        for secret in secrets {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            candidates.append(trimmed)
            if let rfc3986 = trimmed.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
               rfc3986 != trimmed
            {
                candidates.append(rfc3986)
                let formPlus = rfc3986.replacingOccurrences(of: "%20", with: "+")
                if formPlus != rfc3986 {
                    candidates.append(formPlus)
                }
            }
            if let queryAllowed = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               queryAllowed != trimmed
            {
                candidates.append(queryAllowed)
            }
            let spacePlus = trimmed.replacingOccurrences(of: " ", with: "+")
            if spacePlus != trimmed {
                candidates.append(spacePlus)
            }
        }

        // Replace longer variants first so partial substrings do not leave encoded fragments behind.
        var output = text
        for candidate in Set(candidates).sorted(by: { $0.count > $1.count }) {
            output = output.replacingOccurrences(of: candidate, with: "[REDACTED]")
        }
        return output
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func elapsedMs(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1000))
    }
}

// MARK: - Per-Task Redirect-Blocking, Size-Capped & Secret-Redacting Delegate

private final class WebSearchTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxDownloadBytes: Int
    private let timeoutSeconds: TimeInterval
    private let secretsToRedact: [String]

    private let lock = NSLock()
    private weak var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<WebSearchService.TransferResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var overrideError: WebSearchError?
    private var settled = false
    private var cancelled = false

    init(
        maxDownloadBytes: Int,
        timeoutSeconds: TimeInterval,
        secretsToRedact: [String]
    ) {
        self.maxDownloadBytes = maxDownloadBytes
        self.timeoutSeconds = timeoutSeconds
        self.secretsToRedact = secretsToRedact
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<WebSearchService.TransferResult, Error>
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
            let contToResume: CheckedContinuation<WebSearchService.TransferResult, Error>? = lock.withLock {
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
            if !settled && overrideError == nil {
                overrideError = .networkError("Cancelled")
            }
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
        // Strictly block ALL HTTP redirects so search API keys are never leaked via Location forwarding.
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
        if expected > Int64(maxDownloadBytes) {
            lock.withLock {
                httpResponse = response as? HTTPURLResponse
                overrideError = .responseTooLarge(bytes: Int(expected), limit: maxDownloadBytes)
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
            if newCount > maxDownloadBytes {
                overrideError = .responseTooLarge(bytes: newCount, limit: maxDownloadBytes)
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
        let completion: (CheckedContinuation<WebSearchService.TransferResult, Error>?, Result<WebSearchService.TransferResult, Error>) = lock.withLock {
            guard !settled else {
                return (nil, .failure(WebSearchError.networkError("Already settled")))
            }
            settled = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            let cont = continuation
            continuation = nil

            if let overrideError {
                return (cont, .failure(overrideError))
            }
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                    return (cont, .failure(WebSearchError.timedOut(seconds: timeoutSeconds)))
                }
                let redacted = WebSearchService.redactSecrets(error.localizedDescription, secrets: secretsToRedact)
                return (cont, .failure(WebSearchError.networkError(redacted)))
            }
            return (
                cont,
                .success(WebSearchService.TransferResult(data: buffer, httpResponse: httpResponse))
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
