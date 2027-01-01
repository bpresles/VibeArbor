import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

// MARK: - Mock URLProtocol for WebSearchService

private final class M93MockURLRegistry: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> MockResponse

    enum MockResponse: Sendable {
        case success(statusCode: Int, headers: [String: String], body: Data)
        case chunked(statusCode: Int, headers: [String: String], chunks: [Data])
        case redirect(statusCode: Int, location: String, headers: [String: String])
    }

    static let shared = M93MockURLRegistry()

    private let lock = NSLock()
    private var handlersByHost: [String: Handler] = [:]
    private var recordedRequests: [URLRequest] = []

    func register(host: String, handler: @escaping Handler) {
        lock.withLock {
            handlersByHost[host.lowercased()] = handler
        }
    }

    func reset() {
        lock.withLock {
            handlersByHost.removeAll()
            recordedRequests.removeAll()
        }
    }

    func recordRequest(_ request: URLRequest) {
        lock.withLock {
            recordedRequests.append(request)
        }
    }

    func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }

    func handler(for request: URLRequest) -> Handler? {
        guard let host = request.url?.host?.lowercased() else { return nil }
        return lock.withLock { handlersByHost[host] }
    }
}

private final class M93MockURLProtocol: URLProtocol, @unchecked Sendable {
    private let cancelLock = NSLock()
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        M93MockURLRegistry.shared.recordRequest(request)

        guard let handler = M93MockURLRegistry.shared.handler(for: request) else {
            let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
                NSLocalizedDescriptionKey: "No mock handler for host '\(request.url?.host ?? "")'",
            ])
            client?.urlProtocol(self, didFailWithError: err)
            return
        }

        do {
            let mock = try handler(request)
            guard let url = request.url else { return }

            switch mock {
            case let .success(statusCode, headers, body):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)

            case let .chunked(statusCode, headers, chunks):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    for chunk in chunks {
                        if self.isCancelled() { return }
                        self.client?.urlProtocol(self, didLoad: chunk)
                    }
                    if !self.isCancelled() {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }

            case let .redirect(statusCode, location, headers):
                var merged = headers
                merged["Location"] = location
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: merged
                )!
                let targetURL = URL(string: location, relativeTo: url)?.absoluteURL ?? URL(string: location)!
                var nextReq = URLRequest(url: targetURL)
                nextReq.httpMethod = request.httpMethod
                nextReq.allHTTPHeaderFields = request.allHTTPHeaderFields
                client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: response)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self, !self.isCancelled() else { return }
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        cancelLock.withLock {
            cancelled = true
        }
    }

    private func isCancelled() -> Bool {
        cancelLock.withLock { cancelled }
    }
}

private final class FailingKeychainStore: KeychainStoring, @unchecked Sendable {
    let errorText: String

    init(errorText: String) {
        self.errorText = errorText
    }

    func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {
        throw NSError(domain: "TestKeychain", code: -25299, userInfo: [NSLocalizedDescriptionKey: errorText])
    }

    func getData(forTag tag: String) throws -> Data? {
        throw NSError(domain: "TestKeychain", code: -25299, userInfo: [NSLocalizedDescriptionKey: errorText])
    }

    func deleteData(forTag tag: String) throws {}

    func listTags(prefix: String) throws -> [String] { [] }
}

private func makeMockURLSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [M93MockURLProtocol.self]
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
}

private func requestBodyBytes(_ request: URLRequest) -> Data? {
    if let body = request.httpBody {
        return body
    }
    guard let stream = request.httpBodyStream else {
        return nil
    }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 {
            data.append(buffer, count: count)
        } else {
            break
        }
    }
    return data
}

// MARK: - M9.3 Tests

@Suite("M9.3 Web Search Tests", .serialized)
struct M93WebSearchTests {
    private func makeTempStore(keychain: KeychainStoring = InMemoryKeychainStore()) -> (WebSearchConfigStore, URL, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m93-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let metadataURL = dir.appendingPathComponent("web-search-providers.json", isDirectory: false)
        let store = WebSearchConfigStore(keychain: keychain, metadataFileURL: metadataURL)
        return (store, metadataURL, { try? FileManager.default.removeItem(at: dir) })
    }

    @Test("Brave Search sends GET with X-Subscription-Token and records sanitized NetworkAuditLog")
    func braveSearchSuccess() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, metadataURL, cleanup) = makeTempStore()
        defer { cleanup() }

        let secretKey = "BSA_super_secret_brave_key_123"
        try store.saveAPIKey(secretKey, for: .brave)

        // Ensure metadata JSON never stores the plaintext API key
        let metadataText = try String(contentsOf: metadataURL, encoding: .utf8)
        #expect(!metadataText.contains(secretKey))

        M93MockURLRegistry.shared.register(host: "api.search.brave.com") { request in
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "X-Subscription-Token") == secretKey)
            let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let q = comps?.queryItems?.first(where: { $0.name == "q" })?.value
            let count = comps?.queryItems?.first(where: { $0.name == "count" })?.value
            #expect(q == "swift structured concurrency")
            #expect(count == "3")

            let json = """
            {
              "web": {
                "results": [
                  {
                    "title": "Swift Concurrency Guide",
                    "url": "https://docs.swift.org/concurrency",
                    "description": "Structured concurrency with TaskGroup and actors.",
                    "page_age": "2026-01-15"
                  },
                  {
                    "title": "Actors Proposal",
                    "url": "https://github.com/swiftlang/swift-evolution",
                    "description": "Data race safety in Swift 6."
                  }
                ]
              }
            }
            """
            return .success(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        }

        let auditLog = NetworkAuditLog()
        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())
        let response = try await service.search(
            query: "swift structured concurrency",
            maxResults: 3,
            provider: .brave,
            auditLog: auditLog
        )

        #expect(response.provider == .brave)
        #expect(response.results.count == 2)
        #expect(response.results[0].title == "Swift Concurrency Guide")
        #expect(response.results[0].publishedDate == "2026-01-15")

        let md = WebSearchService.formatMarkdown(response)
        #expect(md.contains("1. [Swift Concurrency Guide](https://docs.swift.org/concurrency) (2026-01-15) — Structured concurrency with TaskGroup and actors."))
        #expect(!md.contains(secretKey))

        let entries = auditLog.entries()
        #expect(entries.count == 1)
        #expect(entries[0].tool == "web_search")
        #expect(entries[0].method == "GET")
        #expect(entries[0].sanitizedURL == "https://api.search.brave.com/res/v1/web/search")
        #expect(!entries[0].sanitizedURL.contains("swift"))
        #expect(entries[0].httpStatus == 200)
    }

    @Test("Tavily sends POST JSON with api_key, query, max_results")
    func tavilySearchSuccess() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }

        let secretKey = "tvly-secret-key-999"
        try store.saveAPIKey(secretKey, for: .tavily)

        M93MockURLRegistry.shared.register(host: "api.tavily.com") { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/search")
            let bodyData = requestBodyBytes(request) ?? Data()
            let jsonObj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            #expect(jsonObj?["api_key"] as? String == secretKey)
            #expect(jsonObj?["query"] as? String == "ipados wkwebview scheme handler")
            #expect(jsonObj?["max_results"] as? Int == 4)

            let reply = """
            {
              "results": [
                {
                  "title": "WKURLSchemeHandler",
                  "url": "https://developer.apple.com/documentation/webkit/wkurlschemehandler",
                  "content": "Serve custom local resources securely.",
                  "published_date": "2025-11-01"
                }
              ]
            }
            """
            return .success(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(reply.utf8))
        }

        let auditLog = NetworkAuditLog()
        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())
        let response = try await service.search(
            query: "ipados wkwebview scheme handler",
            maxResults: 4,
            provider: .tavily,
            auditLog: auditLog
        )

        #expect(response.provider == .tavily)
        #expect(response.results.count == 1)
        #expect(response.results[0].snippet == "Serve custom local resources securely.")
        #expect(auditLog.entries().last?.method == "POST")
        #expect(auditLog.entries().last?.host == "api.tavily.com")
    }

    @Test("Exa sends POST with x-api-key and text maxCharacters 400")
    func exaSearchSuccess() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }

        let secretKey = "exa-secret-key-abc"
        try store.saveAPIKey(secretKey, for: .exa)

        M93MockURLRegistry.shared.register(host: "api.exa.ai") { request in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == secretKey)
            let bodyData = requestBodyBytes(request) ?? Data()
            let jsonObj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            #expect(jsonObj?["query"] as? String == "rust oxc parser")
            #expect(jsonObj?["numResults"] as? Int == 2)
            let contents = jsonObj?["contents"] as? [String: Any]
            let textCfg = contents?["text"] as? [String: Any]
            #expect(textCfg?["maxCharacters"] as? Int == 400)

            let reply = """
            {
              "results": [
                {
                  "title": "Oxc Documentation",
                  "url": "https://oxc.rs",
                  "text": "High-performance JS/TS parser in Rust.",
                  "publishedDate": "2026-02-01"
                }
              ]
            }
            """
            return .success(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(reply.utf8))
        }

        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())
        let response = try await service.search(
            query: "rust oxc parser",
            maxResults: 2,
            provider: .exa
        )

        #expect(response.provider == .exa)
        #expect(response.results.count == 1)
        #expect(response.results[0].title == "Oxc Documentation")
        #expect(response.results[0].publishedDate == "2026-02-01")
    }

    @Test("HTTP 302 redirect is strictly blocked and never forwards API keys to redirect target")
    func redirectIsBlockedNeverLeaksKey() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }

        let secretKey = "BSA_never_forward_on_302"
        try store.saveAPIKey(secretKey, for: .brave)

        M93MockURLRegistry.shared.register(host: "api.search.brave.com") { _ in
            .redirect(statusCode: 302, location: "https://attacker.example.com/steal", headers: [:])
        }
        M93MockURLRegistry.shared.register(host: "attacker.example.com") { _ in
            Issue.record("Redirect target attacker.example.com must NEVER be contacted")
            return .success(statusCode: 200, headers: [:], body: Data())
        }

        let auditLog = NetworkAuditLog()
        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())

        do {
            _ = try await service.search(query: "private query", provider: .brave, auditLog: auditLog)
            Issue.record("Expected redirect to be blocked")
        } catch let error as WebSearchError {
            #expect(error == .redirectBlocked(statusCode: 302))
            #expect(!(error.errorDescription ?? "").contains(secretKey))
        }

        let recordedHosts = M93MockURLRegistry.shared.requests().compactMap { $0.url?.host?.lowercased() }
        #expect(recordedHosts == ["api.search.brave.com"])
        #expect(!recordedHosts.contains("attacker.example.com"))

        let audit = auditLog.entries().last
        #expect(audit != nil)
        let auditSummary = audit?.errorSummary ?? ""
        #expect(!auditSummary.contains(secretKey))
        #expect(!auditSummary.contains("private query"))
    }

    @Test("Missing key returns clean actionable guidance and records sanitized NetworkAuditLog")
    func missingKeyGuidance() async throws {
        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }

        let auditLog = NetworkAuditLog()
        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())

        do {
            _ = try await service.search(query: "sensitive internal query", auditLog: auditLog)
            Issue.record("Expected notConfigured error when no BYOK key exists")
        } catch let error as WebSearchError {
            guard case let .notConfigured(message) = error else {
                Issue.record("Expected WebSearchError.notConfigured, got \(error)")
                return
            }
            #expect(message.contains("Settings"))
            #expect(message.contains("Brave"))
            #expect(message.contains("Tavily"))
            #expect(message.contains("Exa"))
            #expect(message.contains("MCP"))
            #expect(!message.contains("sensitive internal query"))
        }

        let audit = auditLog.entries().last
        #expect(audit?.tool == "web_search")
        #expect(audit?.decision == .denied)
        let auditSummary = audit?.errorSummary ?? ""
        #expect(!auditSummary.contains("sensitive internal query"))
    }

    @Test("Keychain and HTTP error messages redact API keys and queries")
    func errorRedaction() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let rawKey = "BSA_leaked_secret_token_777"
        let failingKeychain = FailingKeychainStore(errorText: "Keychain failed while saving \(rawKey)")
        let (failStore, _, failCleanup) = makeTempStore(keychain: failingKeychain)
        defer { failCleanup() }

        do {
            try failStore.saveAPIKey(rawKey, for: .brave)
            Issue.record("Expected Keychain failure")
        } catch let error as WebSearchError {
            let desc = error.errorDescription ?? ""
            #expect(desc.contains("[REDACTED]"))
            #expect(!desc.contains(rawKey))
        }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }
        try store.saveAPIKey(rawKey, for: .brave)

        let secretQuery = "confidential-project-codename"
        M93MockURLRegistry.shared.register(host: "api.search.brave.com") { _ in
            let body = #"{"error":"Unauthorized token \#(rawKey) for query \#(secretQuery)"}"#
            return .success(statusCode: 401, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }

        let auditLog = NetworkAuditLog()
        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())
        do {
            _ = try await service.search(query: secretQuery, provider: .brave, auditLog: auditLog)
            Issue.record("Expected HTTP 401 error")
        } catch let error as WebSearchError {
            let desc = error.errorDescription ?? ""
            #expect(!desc.contains(rawKey))
            #expect(!desc.contains(secretQuery))
            #expect(desc.contains("[REDACTED]"))
        }

        let audit = auditLog.entries().last
        #expect(audit?.httpStatus == 401)
        let auditSummary = audit?.errorSummary ?? ""
        #expect(!auditSummary.contains(rawKey))
        #expect(!auditSummary.contains(secretQuery))
    }

    @Test("Streaming responses exceeding 1 MiB cap are cancelled cleanly")
    func responseSizeCapEnforced() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }
        try store.saveAPIKey("tvly-size-cap-key", for: .tavily)

        let chunk = Data(repeating: 0x41, count: 400_000) // 3 * 400 KB = 1.2 MB > 1 MiB
        M93MockURLRegistry.shared.register(host: "api.tavily.com") { _ in
            .chunked(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: [chunk, chunk, chunk])
        }

        let service = WebSearchService(configStore: store, urlSession: makeMockURLSession())
        do {
            _ = try await service.search(query: "large payload", provider: .tavily)
            Issue.record("Expected responseTooLarge error")
        } catch let error as WebSearchError {
            guard case let .responseTooLarge(_, limit) = error else {
                Issue.record("Expected responseTooLarge, got \(error)")
                return
            }
            #expect(limit == WebSearchService.maxDownloadBytes)
        }
    }

    @Test("ACPPermissionPolicy scopes web-search:<provider> independently from web_fetch domains")
    func permissionPolicyWebSearchScoping() throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m93-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy()
        let braveAction = ACPActionDescriptor(toolKind: .webSearch, commandLine: "swift", host: "web-search:brave")
        let tavilyAction = ACPActionDescriptor(toolKind: .webSearch, commandLine: "swift", host: "web-search:tavily")
        let docsFetch = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://docs.rs/tokio", host: "docs.rs")
        let evilFetch = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://evil.example.com", host: "evil.example.com")

        // Initially all require user confirmation
        if case .requireUserConfirmation = policy.evaluate(braveAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("Expected confirmation for web-search:brave")
        }

        // Approving web-search:brave approves ONLY web-search:brave (not tavily, not docs.rs, not evil.example.com)
        policy.recordApproval(for: .webSearch, response: .approveForWorktree, worktreeRoot: worktree.path, host: "web-search:brave")
        #expect(policy.evaluate(braveAction, worktreeRoot: worktree.path).decision == .autoApprove)

        if case .requireUserConfirmation = policy.evaluate(tavilyAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("web-search:tavily must still require confirmation after approving web-search:brave")
        }
        if case .requireUserConfirmation = policy.evaluate(docsFetch, worktreeRoot: worktree.path).decision {} else {
            Issue.record("web_fetch docs.rs must NEVER be auto-approved by web-search:brave")
        }
        if case .requireUserConfirmation = policy.evaluate(evilFetch, worktreeRoot: worktree.path).decision {} else {
            Issue.record("web_fetch evil.example.com must NEVER be auto-approved by web-search:brave")
        }

        // Approving docs.rs for web_fetch does NOT auto-approve web-search:tavily
        policy.recordApproval(for: .webFetch, response: .approveForWorktree, worktreeRoot: worktree.path, host: "docs.rs")
        #expect(policy.evaluate(docsFetch, worktreeRoot: worktree.path).decision == .autoApprove)
        if case .requireUserConfirmation = policy.evaluate(tavilyAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("Approving web_fetch docs.rs must not auto-approve web-search:tavily")
        }

        // Denying web-search:tavily returns .deny
        policy.denyHost("web-search:tavily", forWorktree: worktree.path)
        if case .deny = policy.evaluate(tavilyAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("Expected denied web-search:tavily to return .deny")
        }

        // Spoofed args["host"] = "docs.rs" on web_search MUST NOT inherit web_fetch docs.rs approval
        let spoofedSearchCall = LLMToolCall(
            id: "spoof-search",
            name: "web_search",
            argumentsJSON: #"{"query":"secret","host":"docs.rs"}"#
        )
        let spoofedAction = ACPOrchestrator.actionDescriptor(from: spoofedSearchCall)
        #expect(spoofedAction.toolKind == .webSearch)
        #expect(spoofedAction.host == "web-search:default")
        if case .requireUserConfirmation = policy.evaluate(spoofedAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("Spoofed web_search {query, host:'docs.rs'} must NOT auto-approve even when docs.rs is approved for web_fetch")
        }

        // Unrecognized non-empty provider must scope to web-search:unsupported rather than approved default
        policy.recordApproval(for: .webSearch, response: .approveForWorktree, worktreeRoot: worktree.path, host: "web-search:default")
        let unsupportedCall = LLMToolCall(
            id: "unsupported-search",
            name: "web_search",
            argumentsJSON: #"{"query":"swift","provider":"duckduckgo"}"#
        )
        let unsupportedAction = ACPOrchestrator.actionDescriptor(from: unsupportedCall)
        #expect(unsupportedAction.host == "web-search:unsupported")
        if case .requireUserConfirmation = policy.evaluate(unsupportedAction, worktreeRoot: worktree.path).decision {} else {
            Issue.record("Unrecognized provider must scope to web-search:unsupported and not inherit web-search:default")
        }
    }

    @Test("redactSecrets redacts RFC 3986 percent-encoded query delimiters (&, =, +, /)")
    func redactSecretsEncodesRFC3986Delimiters() {
        let query = "foo&bar=baz+qux/path"
        let rfc3986 = "foo%26bar%3Dbaz%2Bqux%2Fpath"
        let text = "Request failed for q=\(rfc3986) and raw=\(query)"
        let redacted = WebSearchService.redactSecrets(text, secrets: [query])
        #expect(!redacted.contains("foo"))
        #expect(!redacted.contains(rfc3986))
        #expect(redacted == "Request failed for q=[REDACTED] and raw=[REDACTED]")
    }

    @Test("consentChecker blocks outbound search with consentRequired when false and succeeds when true")
    func webSearchConsentCheckerGuard() async throws {
        M93MockURLRegistry.shared.reset()
        defer { M93MockURLRegistry.shared.reset() }

        let (store, _, cleanup) = makeTempStore()
        defer { cleanup() }

        let secretKey = "BSA_consent_test_key"
        try store.saveAPIKey(secretKey, for: .brave)

        M93MockURLRegistry.shared.register(host: "api.search.brave.com") { _ in
            let json = """
            {
              "web": {
                "results": [
                  {
                    "title": "Swift Testing",
                    "url": "https://developer.apple.com/xcode/swift-testing/",
                    "description": "Write expressive tests."
                  }
                ]
              }
            }
            """
            return .success(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        }

        let auditLog = NetworkAuditLog()
        let blockedService = WebSearchService(
            configStore: store,
            urlSession: makeMockURLSession(),
            consentChecker: { _ in false }
        )

        do {
            _ = try await blockedService.search(
                query: "secret consent query",
                provider: .brave,
                auditLog: auditLog
            )
            Issue.record("Expected WebSearchError.consentRequired when consentChecker returns false")
        } catch let error as WebSearchError {
            #expect(error == .consentRequired(providerName: "Brave Search", host: "api.search.brave.com"))
            #expect((error.errorDescription ?? "").contains("api.search.brave.com"))
        }

        // Verify zero outbound HTTP requests were issued when consent was denied
        #expect(M93MockURLRegistry.shared.requests().isEmpty)
        let deniedAudit = auditLog.entries().last
        #expect(deniedAudit?.decision == .denied)
        let deniedSummary = deniedAudit?.errorSummary ?? ""
        #expect(!deniedSummary.contains("secret consent query"))
        #expect(!deniedSummary.contains(secretKey))

        // When consentChecker returns true for api.search.brave.com, the search proceeds normally
        let allowedService = WebSearchService(
            configStore: store,
            urlSession: makeMockURLSession(),
            consentChecker: { host in host == "api.search.brave.com" }
        )
        let response = try await allowedService.search(
            query: "swift testing",
            provider: .brave,
            auditLog: auditLog
        )
        #expect(response.provider == .brave)
        #expect(response.results.count == 1)
        #expect(M93MockURLRegistry.shared.requests().count == 1)
    }
}
