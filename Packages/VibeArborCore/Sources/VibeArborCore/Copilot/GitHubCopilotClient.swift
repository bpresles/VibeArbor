import Foundation
import VibeArborContracts

/// Client for GitHub Copilot OAuth Device Flow, Copilot internal session token exchange,
/// and Fill-In-the-Middle (FIM) inline completion requests.
public actor GitHubCopilotClient {
    public static let editorVersion = "vscode/1.100.0"
    public static let editorPluginVersion = "copilot/1.300.0"
    public static let userAgent = "GithubCopilot/1.300.0"
    public static let defaultProxyBaseURL = URL(string: "https://proxy.individual.githubcopilot.com")!
    public static let defaultPrimaryEngine = "gpt-41-copilot"
    public static let fallbackEngine = "gpt-4o-copilot"
    public static let proactiveRefreshWindowSeconds: TimeInterval = 60
    public static let completionTimeoutSeconds: TimeInterval = 7.0

    private let transport: HTTPTransport
    private let authStore: GitHubCopilotAuthStore
    private let auditLog: NetworkAuditLog
    private let nowProvider: @Sendable () -> Date

    private var authGeneration: UInt64 = 0
    private var cachedSessionToken: CopilotSessionToken?
    private var inflightTokenTask: Task<CopilotSessionToken, Error>?
    private var inflightTokenID: UUID?
    private var inflightTokenGeneration: UInt64?

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        authStore: GitHubCopilotAuthStore = GitHubCopilotAuthStore(),
        auditLog: NetworkAuditLog = NetworkAuditLog(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.authStore = authStore
        self.auditLog = auditLog
        self.nowProvider = nowProvider
    }

    // MARK: - Authentication & Entitlement

    /// Starts GitHub OAuth 2.0 Device Flow using `read:user` scope.
    public func startDeviceFlow(
        hostURL: String = GitHubCopilotAuthStore.defaultHostURL,
        clientID: String = GitHubCopilotAuthStore.defaultOAuthClientID
    ) async throws -> GitHubDeviceCodeResponse {
        let normalizedHost = try GitHubCopilotAuthStore.normalizeAndValidateHostURL(hostURL)
        let resolvedClientID = Self.resolveClientID(clientID)
        let apiBase = GitHubCopilotAuthStore.apiBaseURL(forHost: normalizedHost)
        let forgeClient = GitHubForgeClient(
            transport: transport,
            apiBaseURL: apiBase,
            oauthBaseURL: normalizedHost
        )
        return try await forgeClient.startDeviceFlow(
            clientID: resolvedClientID,
            scope: GitHubCopilotAuthStore.defaultScope
        )
    }

    /// Completes Device Flow polling, fetches the GitHub login, verifies Copilot entitlement
    /// via `/copilot_internal/v2/token`, and persists account + OAuth token only upon success.
    public func completeDeviceFlow(
        hostURL: String = GitHubCopilotAuthStore.defaultHostURL,
        clientID: String = GitHubCopilotAuthStore.defaultOAuthClientID,
        deviceCode: String,
        intervalSeconds: Int = 5,
        maxAttempts: Int = 60,
        sleepHandler: (@Sendable (Duration) async throws -> Void)? = nil
    ) async throws -> GitHubCopilotAccountMetadata {
        let normalizedHost = try GitHubCopilotAuthStore.normalizeAndValidateHostURL(hostURL)
        let resolvedClientID = Self.resolveClientID(clientID)
        let apiBase = GitHubCopilotAuthStore.apiBaseURL(forHost: normalizedHost)
        let forgeClient = GitHubForgeClient(
            transport: transport,
            apiBaseURL: apiBase,
            oauthBaseURL: normalizedHost
        )

        let expectedGeneration = authGeneration
        let oauthToken = try await forgeClient.pollDeviceFlowToken(
            clientID: resolvedClientID,
            deviceCode: deviceCode,
            intervalSeconds: intervalSeconds,
            maxAttempts: maxAttempts,
            sleepHandler: sleepHandler
        )
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CancellationError()
        }

        let username = try await forgeClient.fetchUser(token: oauthToken)
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CancellationError()
        }

        let session = try await exchangeSessionToken(oauthToken: oauthToken, hostURL: normalizedHost)
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CancellationError()
        }

        let metadata = GitHubCopilotAccountMetadata(
            username: username,
            hostURL: normalizedHost.absoluteString,
            oauthClientID: resolvedClientID,
            plan: session.plan,
            sku: session.sku,
            connectedAt: nowProvider()
        )
        authGeneration &+= 1
        inflightTokenTask?.cancel()
        inflightTokenTask = nil
        inflightTokenID = nil
        inflightTokenGeneration = nil
        try authStore.saveAccount(metadata: metadata, oauthToken: oauthToken)
        cachedSessionToken = session
        return metadata
    }

    /// Forces a fresh Copilot session token exchange and updates persisted plan/sku metadata.
    public func verifyConnection() async throws -> GitHubCopilotAccountMetadata {
        let expectedGeneration = authGeneration
        guard let existing = try authStore.loadAccount() else {
            throw CopilotAuthError.notAuthenticated
        }
        let session = try await obtainSessionToken(forceRefresh: true, failedToken: nil)
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CopilotAuthError.notAuthenticated
        }
        let updated = GitHubCopilotAccountMetadata(
            username: existing.username,
            hostURL: existing.hostURL,
            oauthClientID: existing.oauthClientID,
            plan: session.plan,
            sku: session.sku,
            connectedAt: existing.connectedAt
        )
        try authStore.updateMetadata(updated)
        return updated
    }

    /// Cancels any in-flight token refresh, clears cached session state, and removes stored credentials.
    public func signOut() async throws {
        authGeneration &+= 1
        inflightTokenTask?.cancel()
        inflightTokenTask = nil
        inflightTokenID = nil
        inflightTokenGeneration = nil
        cachedSessionToken = nil
        try authStore.clearAccount()
    }

    // MARK: - Inline Completions

    /// Requests an inline completion from the Copilot proxy endpoint, handling single-flight
    /// token refresh, 401 retry-once, `gpt-41-copilot` -> `gpt-4o-copilot` fallback,
    /// SSE/JSON parsing, completion sanitization, and secret-free audit logging.
    public func fetchInlineCompletion(_ request: CopilotCompletionRequest) async throws -> CopilotCompletionResult? {
        try Task.checkCancellation()

        let expectedGeneration = authGeneration
        var session = try await obtainSessionToken(forceRefresh: false, failedToken: nil)
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CopilotAuthError.notAuthenticated
        }

        let requestedEngine = request.modelEngine.trimmingCharacters(in: .whitespacesAndNewlines)
        var activeEngine = requestedEngine.isEmpty ? Self.defaultPrimaryEngine : requestedEngine
        var hasRetriedAuth = false
        var hasUsedEngineFallback = false

        while true {
            try Task.checkCancellation()
            guard authGeneration == expectedGeneration else {
                throw CopilotAuthError.notAuthenticated
            }

            let (data, httpResponse) = try await sendCompletionRequest(
                request,
                engine: activeEngine,
                session: session
            )
            try Task.checkCancellation()
            guard authGeneration == expectedGeneration else {
                throw CopilotAuthError.notAuthenticated
            }

            if httpResponse.isSuccessStatusCode {
                let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")
                let rawText = CopilotSSEParser.parseCompletionText(from: data, contentType: contentType)
                let sanitized = CopilotFIMPromptBuilder.sanitizeCompletion(
                    rawText,
                    prefix: request.prefix,
                    suffix: request.suffix
                )
                guard !sanitized.isEmpty else {
                    return nil
                }
                return CopilotCompletionResult(
                    text: sanitized,
                    engineUsed: activeEngine,
                    choiceIndex: 0
                )
            }

            if httpResponse.statusCode == 401, !hasRetriedAuth {
                hasRetriedAuth = true
                let failedToken = session.token
                if cachedSessionToken?.token == failedToken {
                    cachedSessionToken = nil
                }
                session = try await obtainSessionToken(forceRefresh: false, failedToken: failedToken)
                continue
            }

            let errorMessage = Self.cappedErrorMessage(from: data)
            if !hasUsedEngineFallback,
               activeEngine == Self.defaultPrimaryEngine,
               Self.shouldFallbackToGPT4o(statusCode: httpResponse.statusCode, message: errorMessage) {
                hasUsedEngineFallback = true
                activeEngine = Self.fallbackEngine
                continue
            }

            throw CopilotAuthError.httpError(statusCode: httpResponse.statusCode, message: errorMessage)
        }
    }

    // MARK: - Single-Flight Session Token Management

    private func obtainSessionToken(
        forceRefresh: Bool,
        failedToken: String?
    ) async throws -> CopilotSessionToken {
        let expectedGeneration = authGeneration
        if !forceRefresh,
           let cached = cachedSessionToken,
           cached.token != failedToken,
           !isTokenExpiringSoon(cached)
        {
            return cached
        }

        if let existingTask = inflightTokenTask,
           inflightTokenGeneration == expectedGeneration
        {
            let session = try await existingTask.value
            try Task.checkCancellation()
            guard authGeneration == expectedGeneration else {
                throw CopilotAuthError.notAuthenticated
            }
            return session
        }

        if forceRefresh || cachedSessionToken?.token == failedToken {
            cachedSessionToken = nil
        }

        guard let account = try authStore.loadAccount(),
              let oauthToken = try authStore.loadOAuthToken(),
              !oauthToken.isEmpty
        else {
            throw CopilotAuthError.notAuthenticated
        }

        let hostURL = try GitHubCopilotAuthStore.normalizeAndValidateHostURL(account.hostURL)
        let refreshID = UUID()

        // Unstructured Task ensures cancelling one keystroke caller does not cancel the shared refresh.
        let task = Task<CopilotSessionToken, Error> {
            try await self.performSessionTokenRefresh(
                oauthToken: oauthToken,
                hostURL: hostURL,
                refreshID: refreshID,
                expectedGeneration: expectedGeneration
            )
        }
        inflightTokenTask = task
        inflightTokenID = refreshID
        inflightTokenGeneration = expectedGeneration
        let session = try await task.value
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CopilotAuthError.notAuthenticated
        }
        return session
    }

    private func performSessionTokenRefresh(
        oauthToken: String,
        hostURL: URL,
        refreshID: UUID,
        expectedGeneration: UInt64
    ) async throws -> CopilotSessionToken {
        defer {
            if inflightTokenID == refreshID {
                inflightTokenTask = nil
                inflightTokenID = nil
                inflightTokenGeneration = nil
            }
        }
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CopilotAuthError.notAuthenticated
        }
        let session = try await exchangeSessionToken(oauthToken: oauthToken, hostURL: hostURL)
        try Task.checkCancellation()
        guard authGeneration == expectedGeneration else {
            throw CopilotAuthError.notAuthenticated
        }
        cachedSessionToken = session
        return session
    }

    private func isTokenExpiringSoon(_ session: CopilotSessionToken) -> Bool {
        session.expiresAt.timeIntervalSince(nowProvider()) <= Self.proactiveRefreshWindowSeconds
    }

    private func exchangeSessionToken(
        oauthToken: String,
        hostURL: URL
    ) async throws -> CopilotSessionToken {
        let apiBase = GitHubCopilotAuthStore.apiBaseURL(forHost: hostURL)
        let endpoint = apiBase.appendingPathComponent("copilot_internal/v2/token")

        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("token \(oauthToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(Self.editorVersion, forHTTPHeaderField: "Editor-Version")
        urlRequest.setValue(Self.editorPluginVersion, forHTTPHeaderField: "Editor-Plugin-Version")
        urlRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, httpResponse) = try await sendAudited(urlRequest)

        if httpResponse.statusCode == 401 {
            cachedSessionToken = nil
            throw CopilotAuthError.tokenRevoked
        }
        if httpResponse.statusCode == 403 || httpResponse.statusCode == 404 {
            let message = Self.cappedErrorMessage(from: data)
            throw CopilotAuthError.noCopilotSubscription(statusCode: httpResponse.statusCode, message: message)
        }
        guard httpResponse.isSuccessStatusCode else {
            let message = Self.cappedErrorMessage(from: data)
            throw CopilotAuthError.httpError(statusCode: httpResponse.statusCode, message: message)
        }

        let payload: CopilotTokenExchangePayload
        do {
            payload = try JSONDecoder().decode(CopilotTokenExchangePayload.self, from: data)
        } catch {
            throw CopilotAuthError.decodingError(error.localizedDescription)
        }

        let token = payload.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw CopilotAuthError.decodingError("Copilot session token is empty.")
        }

        let proxyEndpoint = try resolveProxyEndpoint(
            rawProxy: payload.endpoints?.proxy,
            hostURL: hostURL
        )
        let apiEndpoint = try resolveOptionalHTTPSURL(
            rawURL: payload.endpoints?.api,
            label: "API"
        )

        let now = nowProvider()
        let expiresAt: Date
        if let rawExpiresAt = payload.expiresAt {
            expiresAt = Date(timeIntervalSince1970: rawExpiresAt)
        } else {
            expiresAt = now.addingTimeInterval(TimeInterval(max(0, payload.refreshIn ?? 1500)))
        }
        let refreshInSeconds = payload.refreshIn ?? max(0, Int(expiresAt.timeIntervalSince(now)))

        return CopilotSessionToken(
            token: token,
            expiresAt: expiresAt,
            refreshInSeconds: refreshInSeconds,
            proxyEndpoint: proxyEndpoint,
            apiEndpoint: apiEndpoint,
            plan: payload.plan,
            sku: payload.sku
        )
    }

    // MARK: - HTTP Execution & Audit Logging

    private func sendCompletionRequest(
        _ completionRequest: CopilotCompletionRequest,
        engine: String,
        session: CopilotSessionToken
    ) async throws -> (Data, HTTPURLResponse) {
        guard session.proxyEndpoint.scheme?.lowercased() == "https",
              let host = session.proxyEndpoint.host,
              !host.isEmpty
        else {
            throw CopilotAuthError.insecureEndpoint("Copilot proxy endpoint must use https://.")
        }

        let endpoint = session.proxyEndpoint
            .appendingPathComponent("v1/engines")
            .appendingPathComponent(engine)
            .appendingPathComponent("completions")

        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = Self.completionTimeoutSeconds
        urlRequest.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(Self.editorVersion, forHTTPHeaderField: "Editor-Version")
        urlRequest.setValue(Self.editorPluginVersion, forHTTPHeaderField: "Editor-Plugin-Version")
        urlRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("copilot-ghost", forHTTPHeaderField: "Openai-Intent")
        urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")

        let body = CompletionRequestBody(
            prompt: completionRequest.prefix,
            suffix: completionRequest.suffix,
            maxTokens: completionRequest.maxTokens,
            temperature: completionRequest.temperature,
            topP: 1,
            n: 1,
            stream: true,
            stop: ["\n\n\n"],
            extra: ["language": completionRequest.languageID]
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)

        return try await sendAudited(urlRequest)
    }

    private func sendAudited(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let clock = ContinuousClock()
        let start = clock.now
        let method = request.httpMethod ?? "GET"
        let endpointString = request.url?.absoluteString ?? ""
        let host = request.url?.host?.lowercased() ?? ""

        do {
            let (data, response) = try await transport.send(request)
            let durationMs = Self.elapsedMilliseconds(since: start, clock: clock)
            let isSuccess = response.isSuccessStatusCode

            auditLog.record(
                tool: "copilot_inline",
                method: method,
                url: endpointString,
                host: host,
                decision: .approved,
                httpStatus: response.statusCode,
                bytesReceived: data.count,
                durationMs: durationMs,
                errorSummary: isSuccess ? nil : "HTTP \(response.statusCode)"
            )
            return (data, response)
        } catch {
            let durationMs = Self.elapsedMilliseconds(since: start, clock: clock)
            let nsError = error as NSError
            let summary = (error is CancellationError)
                ? "Cancelled"
                : "Transport error (\(nsError.domain): \(nsError.code))"
            auditLog.record(
                tool: "copilot_inline",
                method: method,
                url: endpointString,
                host: host,
                decision: .approved,
                httpStatus: nil,
                bytesReceived: 0,
                durationMs: durationMs,
                errorSummary: summary
            )
            throw error
        }
    }

    // MARK: - Helpers

    private func resolveProxyEndpoint(rawProxy: String?, hostURL: URL) throws -> URL {
        if let rawProxy {
            let trimmed = rawProxy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return try validateHTTPSEndpoint(trimmed, label: "proxy")
            }
        }
        if hostURL.host?.lowercased() == "github.com" {
            return Self.defaultProxyBaseURL
        }
        throw CopilotAuthError.invalidResponse
    }

    private func resolveOptionalHTTPSURL(rawURL: String?, label: String) throws -> URL? {
        guard let rawURL else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try validateHTTPSEndpoint(trimmed, label: label)
    }

    private func validateHTTPSEndpoint(_ raw: String, label: String) throws -> URL {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let url = components.url
        else {
            throw CopilotAuthError.insecureEndpoint(
                "Copilot \(label) endpoint must use a valid https:// URL without embedded credentials, query parameters, or fragments."
            )
        }
        return url
    }

    private static func cappedErrorMessage(from data: Data, limit: Int = 240) -> String {
        let message = ForgeJSONCoding.extractErrorMessage(from: data)
        if message.count <= limit {
            return message
        }
        return String(message.prefix(limit)) + "…"
    }

    private static func resolveClientID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? GitHubCopilotAuthStore.defaultOAuthClientID : trimmed
    }

    private static func shouldFallbackToGPT4o(statusCode: Int, message: String) -> Bool {
        if statusCode == 404 {
            return true
        }
        guard statusCode == 400 else {
            return false
        }
        let lower = message.lowercased()
        let mentionsTarget = lower.contains("engine") || lower.contains("model")
        let mentionsUnsupported = lower.contains("unknown")
            || lower.contains("unsupported")
            || lower.contains("not supported")
            || lower.contains("not found")
            || lower.contains("does not exist")
            || lower.contains("invalid")
            || lower.contains("unavailable")
        return mentionsTarget && mentionsUnsupported
    }

    private static func elapsedMilliseconds(
        since start: ContinuousClock.Instant,
        clock: ContinuousClock
    ) -> Int {
        let duration = start.duration(to: clock.now)
        let components = duration.components
        let msFromSeconds = Int(components.seconds) * 1_000
        let msFromAttoseconds = Int(components.attoseconds / 1_000_000_000_000_000)
        return max(0, msFromSeconds + msFromAttoseconds)
    }
}

// MARK: - Private Wire DTOs

private struct CopilotTokenExchangePayload: Decodable {
    struct Endpoints: Decodable {
        let api: String?
        let proxy: String?
    }

    let token: String
    let expiresAt: Double?
    let refreshIn: Int?
    let plan: String?
    let sku: String?
    let endpoints: Endpoints?

    enum CodingKeys: String, CodingKey {
        case token
        case expiresAt = "expires_at"
        case refreshIn = "refresh_in"
        case plan
        case sku
        case endpoints
    }
}

private struct CompletionRequestBody: Encodable {
    let prompt: String
    let suffix: String
    let maxTokens: Int
    let temperature: Double
    let topP: Int
    let n: Int
    let stream: Bool
    let stop: [String]
    let extra: [String: String]

    enum CodingKeys: String, CodingKey {
        case prompt
        case suffix
        case maxTokens = "max_tokens"
        case temperature
        case topP = "top_p"
        case n
        case stream
        case stop
        case extra
    }
}
