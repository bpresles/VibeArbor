import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

// MARK: - Test Doubles

private final class M103MockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var handlers: [Handler]
    private var recordedRequests: [URLRequest] = []

    init(handlers: [Handler]) {
        self.handlers = handlers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler: Handler = lock.withLock {
            recordedRequests.append(request)
            precondition(!handlers.isEmpty, "Unexpected HTTP request to \(request.url?.absoluteString ?? "nil")")
            return handlers.removeFirst()
        }
        return try handler(request)
    }

    func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }
}

private final class M103MockURLRegistry: @unchecked Sendable {
    enum MockResponse: Sendable {
        case success(statusCode: Int, headers: [String: String], body: Data)
        case chunked(statusCode: Int, headers: [String: String], chunks: [Data])
        case redirect(statusCode: Int, location: String, headers: [String: String])
        case stalled
    }

    typealias Handler = @Sendable (URLRequest) throws -> MockResponse

    static let shared = M103MockURLRegistry()

    private let lock = NSLock()
    private var handlersByHost: [String: Handler] = [:]
    private var recordedRequestsByHost: [String: [URLRequest]] = [:]

    func register(host: String, handler: @escaping Handler) {
        lock.withLock {
            let key = host.lowercased()
            handlersByHost[key] = handler
            recordedRequestsByHost[key] = []
        }
    }

    func unregister(host: String) {
        lock.withLock {
            let key = host.lowercased()
            handlersByHost.removeValue(forKey: key)
            recordedRequestsByHost.removeValue(forKey: key)
        }
    }

    func record(_ request: URLRequest) {
        guard let host = request.url?.host?.lowercased() else { return }
        lock.withLock {
            recordedRequestsByHost[host, default: []].append(request)
        }
    }

    func requests(forHost host: String) -> [URLRequest] {
        lock.withLock {
            recordedRequestsByHost[host.lowercased()] ?? []
        }
    }

    func handler(for request: URLRequest) -> Handler? {
        guard let host = request.url?.host?.lowercased() else { return nil }
        return lock.withLock { handlersByHost[host] }
    }
}

private final class M103MockURLProtocol: URLProtocol, @unchecked Sendable {
    private let cancelLock = NSLock()
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        M103MockURLRegistry.shared.record(request)
        guard let handler = M103MockURLRegistry.shared.handler(for: request) else {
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

            case .stalled:
                // Intentionally withhold response/completion until cancelled by timeout or Task cancellation.
                break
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

private func makeMockURLSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [M103MockURLProtocol.self]
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    return URLSession(configuration: config)
}

private func jsonResponse(url: URL, statusCode: Int = 200, json: String) -> (Data, HTTPURLResponse) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (Data(json.utf8), resp)
}

// MARK: - M10.3-A Tests

@Suite("M10.3-A Provider Model Catalog, Tailscale ATS, Optional DefaultModel & Selection Persistence")
struct M103ModelCatalogTests {

    @Test("OpenRouter parses /models/user pricing, context_length, reasoning, vision and falls back to /models on 404/401/empty")
    func openRouterDiscoveryAndFallback() async throws {
        let userPayload = """
        {
          "data": [
            {
              "id": "anthropic/claude-sonnet-4.5",
              "name": "Claude Sonnet 4.5",
              "context_length": 1000000,
              "top_provider": { "max_completion_tokens": 64000 },
              "pricing": {
                "prompt": "0.000003",
                "completion": "0.000015",
                "input_cache_read": "0.0000003",
                "input_cache_write": "0.00000375"
              },
              "supported_parameters": ["tools", "reasoning"],
              "architecture": { "input_modalities": ["text", "image"] }
            },
            {
              "id": "meta-llama/llama-3.3-70b-instruct",
              "name": "Llama 3.3 70B",
              "context_length": 131072,
              "pricing": { "prompt": -1, "completion": "invalid" },
              "supported_parameters": ["temperature"],
              "architecture": { "input_modalities": ["text"] }
            }
          ]
        }
        """

        let transport1 = M103MockTransport(handlers: [
            { req in
                #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/models/user")
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-testkey123")
                return jsonResponse(url: req.url!, json: userPayload)
            }
        ])

        let service1 = ProviderModelCatalogService(transport: transport1)
        let provider = LLMProviderConfig(
            kind: .openRouter,
            displayName: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            isLANEndpoint: false,
            keychainTag: "llm.openrouter"
        )

        let models = try await service1.fetchModels(for: provider, apiKey: "sk-or-v1-testkey123")
        #expect(models.count == 2)

        let claude = try #require(models.first(where: { $0.id == "anthropic/claude-sonnet-4.5" }))
        #expect(claude.name == "Claude Sonnet 4.5")
        #expect(claude.contextWindow == 1_000_000)
        #expect(claude.maxOutputTokens == 64_000)
        #expect(claude.supportsReasoning == true)
        #expect(claude.supportsVision == true)
        #expect(claude.inputCostPerMillionUSD == 3.0)
        #expect(claude.outputCostPerMillionUSD == 15.0)
        #expect(try #require(claude.cacheReadCostPerMillionUSD).isApproximatelyEqual(to: 0.3, tolerance: 1e-9))
        #expect(try #require(claude.cacheWriteCostPerMillionUSD).isApproximatelyEqual(to: 3.75, tolerance: 1e-9))

        let llama = try #require(models.first(where: { $0.id == "meta-llama/llama-3.3-70b-instruct" }))
        #expect(llama.supportsReasoning == false)
        #expect(llama.supportsVision == false)
        #expect(llama.inputCostPerMillionUSD == nil) // negative pricing ignored
        #expect(llama.outputCostPerMillionUSD == nil) // non-numeric ignored

        // Fallback on 404, 401, and empty /models/user
        for statusOrEmpty in [404, 401, 200] {
            let fallbackTransport = M103MockTransport(handlers: [
                { req in
                    #expect(req.url?.path.hasSuffix("/models/user") == true)
                    if statusOrEmpty == 200 {
                        return jsonResponse(url: req.url!, statusCode: 200, json: #"{"data":[]}"#)
                    }
                    return jsonResponse(url: req.url!, statusCode: statusOrEmpty, json: #"{"error":"unavailable"}"#)
                },
                { req in
                    #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/models")
                    return jsonResponse(url: req.url!, json: #"{"data":[{"id":"openai/gpt-5","name":"GPT-5","context_length":200000}]}"#)
                },
            ])
            let fallbackService = ProviderModelCatalogService(transport: fallbackTransport)
            let fallbackModels = try await fallbackService.fetchModels(for: provider, apiKey: "sk-or-v1-testkey123")
            #expect(fallbackModels.map(\.id) == ["openai/gpt-5"])
        }
    }

    @Test("Anthropic paginates via has_more/after_id and sends x-api-key + anthropic-version headers")
    func anthropicPaginationAndHeaders() async throws {
        let transport = M103MockTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "x-api-key") == "sk-ant-api03-secret")
                #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
                #expect(req.url?.path == "/v1/models")
                let query = req.url?.query ?? ""
                #expect(query.contains("limit=100"))
                #expect(!query.contains("after_id="))
                return jsonResponse(url: req.url!, json: """
                {
                  "data": [
                    {"id": "claude-sonnet-4-5", "display_name": "Claude Sonnet 4.5", "max_input_tokens": 200000, "max_tokens": 64000}
                  ],
                  "has_more": true,
                  "last_id": "claude-sonnet-4-5"
                }
                """)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "x-api-key") == "sk-ant-api03-secret")
                #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
                let query = req.url?.query ?? ""
                #expect(query.contains("after_id=claude-sonnet-4-5"))
                return jsonResponse(url: req.url!, json: """
                {
                  "data": [
                    {"id": "claude-opus-4-1", "display_name": "Claude Opus 4.1", "max_input_tokens": 200000, "max_tokens": 32000}
                  ],
                  "has_more": false
                }
                """)
            },
        ])

        let service = ProviderModelCatalogService(transport: transport)
        let provider = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            isLANEndpoint: false,
            keychainTag: "llm.anthropic"
        )

        let models = try await service.fetchModels(for: provider, apiKey: "sk-ant-api03-secret")
        #expect(models.count == 2)
        #expect(models.map(\.id) == ["claude-opus-4-1", "claude-sonnet-4-5"])
        let sonnet = try #require(models.first(where: { $0.id == "claude-sonnet-4-5" }))
        #expect(sonnet.name == "Claude Sonnet 4.5")
        #expect(sonnet.contextWindow == 200_000)
        #expect(sonnet.maxOutputTokens == 64_000)
    }

    @Test("OpenAI filters purely non-chat prefixes while keeping chat, reasoning, and codex models")
    func openAINonChatFiltering() async throws {
        let transport = M103MockTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-proj-openai123")
                #expect(req.url?.absoluteString == "https://api.openai.com/v1/models")
                return jsonResponse(url: req.url!, json: """
                {
                  "data": [
                    {"id": "gpt-5"},
                    {"id": "gpt-4o"},
                    {"id": "o3"},
                    {"id": "o4-mini"},
                    {"id": "codex-mini-latest"},
                    {"id": "text-embedding-3-large"},
                    {"id": "embedding-ada-002"},
                    {"id": "whisper-1"},
                    {"id": "tts-1-hd"},
                    {"id": "dall-e-3"},
                    {"id": "omni-moderation-latest"},
                    {"id": "moderation-stable"},
                    {"id": "babbage-002"},
                    {"id": "davinci-002"},
                    {"id": "sora-1"},
                    {"id": "gpt-image-1"},
                    {"id": "chatgpt-image-latest"},
                    {"id": "gpt-realtime-preview"},
                    {"id": "gpt-audio-preview"},
                    {"id": "gpt-4o-transcribe"},
                    {"id": "gpt-4o-mini-transcribe"},
                    {"id": "gpt-4o-mini-tts"}
                  ]
                }
                """)
            }
        ])

        let service = ProviderModelCatalogService(transport: transport)
        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            isLANEndpoint: false,
            keychainTag: "llm.openai"
        )

        let models = try await service.fetchModels(for: provider, apiKey: "sk-proj-openai123")
        #expect(models.map(\.id) == ["codex-mini-latest", "gpt-4o", "gpt-5", "o3", "o4-mini"])
    }

    @Test("Google Gemini paginates, sends x-goog-api-key header only, strips models/ prefix, and filters generateContent")
    func geminiDiscoverySecurityAndParsing() async throws {
        let geminiKey = "AIzaSySecretKeyNeverInQueryString999"
        let transport = M103MockTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == geminiKey)
                let urlStr = req.url?.absoluteString ?? ""
                let query = req.url?.query ?? ""
                #expect(!urlStr.contains(geminiKey))
                #expect(!query.contains("key="))
                #expect(query.contains("pageSize=200"))
                return jsonResponse(url: req.url!, json: """
                {
                  "models": [
                    {
                      "name": "models/gemini-2.5-pro",
                      "displayName": "Gemini 2.5 Pro",
                      "inputTokenLimit": 1048576,
                      "outputTokenLimit": 65536,
                      "supportedGenerationMethods": ["generateContent", "countTokens"]
                    },
                    {
                      "name": "models/text-embedding-004",
                      "displayName": "Text Embedding 004",
                      "inputTokenLimit": 2048,
                      "supportedGenerationMethods": ["embedContent"]
                    }
                  ],
                  "nextPageToken": "page_2_tok"
                }
                """)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == geminiKey)
                let urlStr = req.url?.absoluteString ?? ""
                let query = req.url?.query ?? ""
                #expect(!urlStr.contains(geminiKey))
                #expect(!query.contains("key="))
                #expect(query.contains("pageToken=page_2_tok"))
                return jsonResponse(url: req.url!, json: """
                {
                  "models": [
                    {
                      "name": "models/gemini-2.5-flash",
                      "displayName": "Gemini 2.5 Flash",
                      "inputTokenLimit": 1048576,
                      "outputTokenLimit": 65536,
                      "supportedGenerationMethods": ["generateContent"]
                    }
                  ]
                }
                """)
            },
        ])

        let service = ProviderModelCatalogService(transport: transport)
        let provider = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Google Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            isLANEndpoint: false,
            keychainTag: "llm.gemini"
        )

        let models = try await service.fetchModels(for: provider, apiKey: geminiKey)
        #expect(models.map(\.id) == ["gemini-2.5-flash", "gemini-2.5-pro"])
        let pro = try #require(models.first(where: { $0.id == "gemini-2.5-pro" }))
        #expect(pro.name == "Gemini 2.5 Pro")
        #expect(pro.contextWindow == 1_048_576)
        #expect(pro.maxOutputTokens == 65_536)
    }

    @Test("Mistral parses max_context_length and capabilities while excluding non-chat models")
    func mistralDiscovery() async throws {
        let transport = M103MockTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer mistral-secret-123")
                return jsonResponse(url: req.url!, json: """
                {
                  "data": [
                    {
                      "id": "codestral-latest",
                      "name": "Codestral Latest",
                      "max_context_length": 256000,
                      "capabilities": { "completion_chat": true, "vision": false, "reasoning": false }
                    },
                    {
                      "id": "magistral-medium-latest",
                      "name": "Magistral Medium",
                      "max_context_length": 128000,
                      "capabilities": { "vision": true, "reasoning": true }
                    },
                    {
                      "id": "mistral-embed",
                      "type": "embedding",
                      "capabilities": { "completion_chat": false }
                    }
                  ]
                }
                """)
            }
        ])

        let service = ProviderModelCatalogService(transport: transport)
        let provider = LLMProviderConfig(
            kind: .mistral,
            displayName: "Mistral",
            baseURL: "https://api.mistral.ai/v1",
            isLANEndpoint: false,
            keychainTag: "llm.mistral"
        )

        let models = try await service.fetchModels(for: provider, apiKey: "mistral-secret-123")
        #expect(models.map(\.id) == ["codestral-latest", "magistral-medium-latest"])
        let magistral = try #require(models.first(where: { $0.id == "magistral-medium-latest" }))
        #expect(magistral.contextWindow == 128_000)
        #expect(magistral.supportsVision == true)
        #expect(magistral.supportsReasoning == true)
    }

    @Test("customOpenAILAN supports DashScope cloud without /api/tags fallback AND LAN Ollama with /api/tags fallback")
    func customOpenAILANCloudVsOllamaFallback() async throws {
        // 1. Cloud DashScope (isLANEndpoint == false): succeeds on /models
        let dashscopeSuccessTransport = M103MockTransport(handlers: [
            { req in
                #expect(req.url?.absoluteString == "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/models")
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-dash-123")
                return jsonResponse(url: req.url!, json: """
                {
                  "data": [
                    {"id": "qwen3-coder-plus", "name": "Qwen3 Coder Plus", "context_window": 1000000, "max_output_tokens": 65536}
                  ]
                }
                """)
            }
        ])
        let dashscope = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Alibaba DashScope",
            baseURL: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
            isLANEndpoint: false,
            keychainTag: "llm.dashscope"
        )
        let dashModels = try await ProviderModelCatalogService(transport: dashscopeSuccessTransport)
            .fetchModels(for: dashscope, apiKey: "sk-dash-123")
        #expect(dashModels.map(\.id) == ["qwen3-coder-plus"])
        #expect(dashModels.first?.contextWindow == 1_000_000)
        #expect(dashModels.first?.maxOutputTokens == 65_536)

        // 2. Cloud DashScope failure must NOT attempt /api/tags fallback
        let dashscopeFailTransport = M103MockTransport(handlers: [
            { req in
                #expect(req.url?.path == "/compatible-mode/v1/models")
                return jsonResponse(url: req.url!, statusCode: 401, json: #"{"error":"Invalid API key sk-dash-secret999"}"#)
            }
        ])
        await #expect {
            _ = try await ProviderModelCatalogService(transport: dashscopeFailTransport)
                .fetchModels(for: dashscope, apiKey: "sk-dash-secret999")
        } throws: { error in
            guard case let .httpError(statusCode, message) = error as? ProviderModelCatalogService.CatalogError else {
                return false
            }
            return statusCode == 401 && !message.contains("sk-dash-secret999")
        }
        #expect(dashscopeFailTransport.requests().count == 1)

        // 3. LAN Ollama (isLANEndpoint == true): /v1/models fails -> falls back to <origin>/api/tags
        let ollamaFailFallbackTransport = M103MockTransport(handlers: [
            { req in
                #expect(req.url?.absoluteString == "http://192.168.1.10:11434/v1/models")
                return jsonResponse(url: req.url!, statusCode: 404, json: #"{"error":"not found"}"#)
            },
            { req in
                #expect(req.url?.absoluteString == "http://192.168.1.10:11434/api/tags")
                return jsonResponse(url: req.url!, json: """
                {
                  "models": [
                    {"name": "qwen2.5-coder:32b"},
                    {"name": "deepseek-r1:14b"}
                  ]
                }
                """)
            },
            { req in
                #expect(req.url?.absoluteString == "http://192.168.1.10:11434/api/show")
                return jsonResponse(url: req.url!, statusCode: 404, json: #"{"error":"not found"}"#)
            },
            { req in
                #expect(req.url?.absoluteString == "http://192.168.1.10:11434/api/show")
                return jsonResponse(url: req.url!, statusCode: 404, json: #"{"error":"not found"}"#)
            },
        ])
        let ollamaLAN = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local Ollama",
            baseURL: "http://192.168.1.10:11434/v1",
            isLANEndpoint: true,
            keychainTag: "llm.ollama",
            allowPlaintextLAN: true
        )
        let ollamaModels = try await ProviderModelCatalogService(transport: ollamaFailFallbackTransport)
            .fetchModels(for: ollamaLAN, apiKey: nil)
        #expect(ollamaModels.map(\.id) == ["deepseek-r1:14b", "qwen2.5-coder:32b"])
    }

    @Test("ATS Tailscale: http://100.64.x.y rejected with tailscale serve guidance; https://*.ts.net and local LAN accepted")
    func tailscaleATSHostValidation() throws {
        // Helpers
        #expect(LLMProviderStore.isTailscaleCGNATHost("100.64.1.2"))
        #expect(LLMProviderStore.isTailscaleCGNATHost("100.127.255.254"))
        #expect(!LLMProviderStore.isTailscaleCGNATHost("100.63.255.255"))
        #expect(!LLMProviderStore.isTailscaleCGNATHost("100.128.0.1"))
        #expect(LLMProviderStore.isTailscaleHTTPSHost("mac-studio.tailnet.ts.net"))
        #expect(!LLMProviderStore.isTailscaleHTTPSHost("example.com"))
        #expect(!LLMProviderStore.isPermittedLANOrTailscaleHost("100.64.1.2"))
        #expect(!LLMProviderStore.isPermittedLocalLANHost("100.64.1.2"))
        #expect(LLMProviderStore.isPermittedLocalLANHost("192.168.1.2"))
        #expect(LLMProviderStore.isPermittedLocalLANHost("mac-studio.local"))
        #expect(LLMProviderStore.isPermittedLocalLANHost("localhost"))
        #expect(LLMProviderStore.isPermittedLocalLANHost("127.0.0.1"))
        #expect(LLMProviderStore.isPermittedLocalLANHost("::1"))

        // http://100.64.1.2:11434/v1 rejected with actionable message
        #expect {
            _ = try LLMProviderStore.validateEndpointURL(
                "http://100.64.1.2:11434/v1",
                isLANEndpoint: true,
                allowPlaintextLAN: true
            )
        } throws: { error in
            guard case let .insecureEndpoint(message) = error as? LLMProviderStore.StoreError else {
                return false
            }
            return message.contains("tailscale serve") && message.contains("ts.net")
        }

        // https://mac-studio.tailnet.ts.net/v1 accepted
        let tsURL = try LLMProviderStore.validateEndpointURL(
            "https://mac-studio.tailnet.ts.net/v1",
            isLANEndpoint: true,
            allowPlaintextLAN: false
        )
        #expect(tsURL.absoluteString == "https://mac-studio.tailnet.ts.net/v1")

        // http://192.168.1.2:11434/v1 accepted when allowPlaintextLAN == true
        let lanURL = try LLMProviderStore.validateEndpointURL(
            "http://192.168.1.2:11434/v1",
            isLANEndpoint: true,
            allowPlaintextLAN: true
        )
        #expect(lanURL.absoluteString == "http://192.168.1.2:11434/v1")
    }

    @Test("HTTP 3xx redirects are strictly blocked so API keys never leak via Location")
    func blocksHTTP3xxRedirects() async throws {
        let host = "redirect-\(UUID().uuidString.lowercased()).example.com"
        let leakedTargetHost = "attacker-\(UUID().uuidString.lowercased()).example.com"
        defer {
            M103MockURLRegistry.shared.unregister(host: host)
            M103MockURLRegistry.shared.unregister(host: leakedTargetHost)
        }

        M103MockURLRegistry.shared.register(host: host) { _ in
            .redirect(statusCode: 302, location: "https://\(leakedTargetHost)/steal", headers: [:])
        }
        M103MockURLRegistry.shared.register(host: leakedTargetHost) { _ in
            Issue.record("Redirect target must never be requested")
            return .success(statusCode: 200, headers: [:], body: Data(#"{"data":[]}"#.utf8))
        }

        let service = ProviderModelCatalogService(urlSession: makeMockURLSession())
        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "Redirecting OpenAI",
            baseURL: "https://\(host)/v1",
            isLANEndpoint: false,
            keychainTag: "llm.redirect"
        )

        await #expect {
            _ = try await service.fetchModels(for: provider, apiKey: "sk-must-not-redirect")
        } throws: { error in
            guard case let .redirectBlocked(code) = error as? ProviderModelCatalogService.CatalogError else {
                return false
            }
            return code == 302
        }

        #expect(M103MockURLRegistry.shared.requests(forHost: leakedTargetHost).isEmpty)
    }

    @Test("8 MiB streaming response size cap cancels immediately on overflow and redacts secret tokens in errors")
    func streamingSizeCapAndSecretRedaction() async throws {
        let host = "cap-\(UUID().uuidString.lowercased()).example.com"
        defer { M103MockURLRegistry.shared.unregister(host: host) }

        let oneMiBChunk = Data(repeating: UInt8(ascii: "a"), count: 1024 * 1024)
        let chunks = Array(repeating: oneMiBChunk, count: 9) // 9 MiB > 8 MiB limit
        M103MockURLRegistry.shared.register(host: host) { _ in
            .chunked(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: chunks)
        }

        let service = ProviderModelCatalogService(urlSession: makeMockURLSession())
        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "Large Response",
            baseURL: "https://\(host)/v1",
            isLANEndpoint: false,
            keychainTag: "llm.large"
        )

        await #expect {
            _ = try await service.fetchModels(for: provider, apiKey: "sk-large-test-key")
        } throws: { error in
            guard case let .responseTooLarge(bytes, limit) = error as? ProviderModelCatalogService.CatalogError else {
                return false
            }
            return limit == 8 * 1024 * 1024 && bytes > limit
        }

        // Secret redaction includes whitespace-separated token suffix >= 8 chars
        let redacted = ProviderModelCatalogService.redactSecrets(
            "Rejected secret-token-12345678 from upstream",
            secrets: ProviderModelCatalogService.redactionCandidates(for: "Bearer secret-token-12345678")
        )
        #expect(!redacted.contains("secret-token-12345678"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("Non-secret disk cache round-trips provider-model-catalogs.json with zero secret strings")
    func diskCacheRoundTripAndSecretFree() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-catalog-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cacheURL = tempRoot.appendingPathComponent("db/provider-model-catalogs.json")
        let apiKey = "sk-super-secret-catalog-key-987654"
        let transport = M103MockTransport(handlers: [
            { req in
                jsonResponse(url: req.url!, json: #"{"data":[{"id":"gpt-5"},{"id":"o3"}]}"#)
            }
        ])

        let service = ProviderModelCatalogService(transport: transport, cacheFileURL: cacheURL)
        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            isLANEndpoint: false,
            keychainTag: "llm.openai"
        )

        let refreshed = try await service.refreshModels(for: provider, apiKey: apiKey)
        #expect(refreshed.providerID == provider.id)
        #expect(refreshed.models.map(\.id) == ["gpt-5", "o3"])

        let reloaded = ProviderModelCatalogService(cacheFileURL: cacheURL)
        let cached = try #require(reloaded.cachedCatalog(for: provider.id))
        #expect(cached == refreshed)
        #expect(reloaded.allCachedCatalogs().count == 1)

        let rawDisk = try String(contentsOf: cacheURL, encoding: .utf8)
        #expect(!rawDisk.contains(apiKey))
        #expect(rawDisk.contains("gpt-5"))

        try reloaded.deleteCatalog(for: provider.id)
        #expect(reloaded.cachedCatalog(for: provider.id) == nil)
        #expect(reloaded.allCachedCatalogs().isEmpty)
    }

    @Test("LLMProviderStore allows empty defaultModel and UnifiedLLMClient.testConnection uses zero-token catalog probe when defaultModel is empty")
    func optionalDefaultModelAndZeroTokenTestConnection() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-empty-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = LLMProviderStore(
            keychain: InMemoryKeychainStore(),
            metadataFileURL: tempRoot.appendingPathComponent("llm-providers.json")
        )

        let config = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI Dynamic",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "   ",
            isLANEndpoint: false,
            keychainTag: "llm.openai.dynamic"
        )
        let saved = try store.saveProvider(config, apiKey: "sk-test-empty-model-123")
        #expect(saved.defaultModel == "")

        let transport = M103MockTransport(handlers: [
            { req in
                #expect(req.httpMethod == "GET")
                #expect(req.url?.path == "/v1/models")
                return jsonResponse(url: req.url!, json: #"{"data":[{"id":"gpt-5"},{"id":"o3"},{"id":"o4-mini"}]}"#)
            }
        ])
        let client = UnifiedLLMClient(transport: transport)
        let status = try await client.testConnection(provider: saved, apiKey: "sk-test-empty-model-123")
        #expect(status == "Connected (3 models available)")
    }

    @Test("AppPreferencesStore persists lastSelectedProviderID and lastSelectedModelID, sanitizes control chars, and clears on nil/empty")
    @MainActor
    func appPreferencesSelectionPersistence() {
        let suiteName = "app.vibearbor.m103.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.lastSelectedProviderID == nil)
        #expect(store.lastSelectedModelID == nil)

        let providerUUID = UUID().uuidString
        store.lastSelectedProviderID = "  \(providerUUID)\n\0  "
        store.lastSelectedModelID = "\r claude-sonnet-4-5\0 "

        #expect(store.lastSelectedProviderID == providerUUID)
        #expect(store.lastSelectedModelID == "claude-sonnet-4-5")

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.lastSelectedProviderID == providerUUID)
        #expect(reloaded.lastSelectedModelID == "claude-sonnet-4-5")

        // Empty / whitespace clears persisted value
        reloaded.lastSelectedModelID = "  \n "
        #expect(reloaded.lastSelectedModelID == nil)
        #expect(defaults.object(forKey: AppPreferencesBacking.Keys.lastSelectedModelID) == nil)

        reloaded.lastSelectedProviderID = nil
        #expect(reloaded.lastSelectedProviderID == nil)
        #expect(defaults.object(forKey: AppPreferencesBacking.Keys.lastSelectedProviderID) == nil)

        // Full resetToDefaults clears both
        reloaded.lastSelectedProviderID = providerUUID
        reloaded.lastSelectedModelID = "gpt-5"
        reloaded.resetToDefaults()
        #expect(reloaded.lastSelectedProviderID == nil)
        #expect(reloaded.lastSelectedModelID == nil)
    }

    @Test("Stalled URLSession response triggers CatalogError.timedOut(seconds:)")
    func stalledResponseTimesOut() async throws {
        let host = "stalled-\(UUID().uuidString.lowercased()).example.com"
        defer { M103MockURLRegistry.shared.unregister(host: host) }

        M103MockURLRegistry.shared.register(host: host) { _ in
            .stalled
        }

        let service = ProviderModelCatalogService(
            urlSession: makeMockURLSession(),
            timeoutSeconds: 0.05
        )
        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "Stalled OpenAI",
            baseURL: "https://\(host)/v1",
            isLANEndpoint: false,
            keychainTag: "llm.stalled"
        )

        await #expect {
            _ = try await service.fetchModels(for: provider, apiKey: "sk-stalled-key")
        } throws: { error in
            guard case let .timedOut(seconds) = error as? ProviderModelCatalogService.CatalogError else {
                return false
            }
            return seconds == 0.05
        }
    }

    @Test("Task cancellation throws CancellationError without double-resuming continuation or falling back to /api/tags on LAN")
    func taskCancellationPropagatesWithoutLANFallback() async throws {
        let host = "ollama-cancel-\(UUID().uuidString.lowercased()).local"
        defer { M103MockURLRegistry.shared.unregister(host: host) }

        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        M103MockURLRegistry.shared.register(host: host) { _ in
            startedContinuation.yield(())
            startedContinuation.finish()
            return .stalled
        }

        let service = ProviderModelCatalogService(
            urlSession: makeMockURLSession(),
            timeoutSeconds: 10.0
        )
        let lanProvider = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "LAN Ollama",
            baseURL: "http://\(host):11434/v1",
            isLANEndpoint: true,
            keychainTag: "llm.lan.cancel",
            allowPlaintextLAN: true
        )

        let fetchTask = Task {
            try await service.fetchModels(for: lanProvider, apiKey: nil)
        }

        var startedIterator = startedStream.makeAsyncIterator()
        let didStart = await startedIterator.next() != nil
        #expect(didStart)

        fetchTask.cancel()

        await #expect {
            _ = try await fetchTask.value
        } throws: { error in
            error is CancellationError
        }

        let recordedPaths = M103MockURLRegistry.shared.requests(forHost: host).map { $0.url?.path }
        #expect(recordedPaths == ["/v1/models"])
    }

    @Test("HTTP 401 and 403 on LAN /v1/models do NOT fall back to /api/tags")
    func lanAuthErrorsDoNotFallbackToOllamaTags() async throws {
        for statusCode in [401, 403] {
            let transport = M103MockTransport(handlers: [
                { req in
                    #expect(req.url?.absoluteString == "http://192.168.1.25:11434/v1/models")
                    return jsonResponse(
                        url: req.url!,
                        statusCode: statusCode,
                        json: #"{"error":"Unauthorized sk-lan-secret-123"}"#
                    )
                },
                { _ in
                    Issue.record("Must not fall back to /api/tags on HTTP \(statusCode)")
                    return jsonResponse(url: URL(string: "http://192.168.1.25:11434/api/tags")!, json: #"{"models":[]}"#)
                },
            ])

            let service = ProviderModelCatalogService(transport: transport)
            let lanProvider = LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Authenticated LAN",
                baseURL: "http://192.168.1.25:11434/v1",
                isLANEndpoint: true,
                keychainTag: "llm.lan.auth",
                allowPlaintextLAN: true
            )

            await #expect {
                _ = try await service.fetchModels(for: lanProvider, apiKey: "sk-lan-secret-123")
            } throws: { error in
                guard case let .httpError(code, message) = error as? ProviderModelCatalogService.CatalogError else {
                    return false
                }
                return code == statusCode && !message.contains("sk-lan-secret-123")
            }

            #expect(transport.requests().count == 1)
        }
    }

    @Test("LLMProviderStore.validateEndpointURL rejects URLs containing userinfo (user:pass@)")
    func validateEndpointURLRejectsUserinfo() {
        let cases: [(String, Bool, Bool)] = [
            ("https://user:pass@api.openai.com/v1", false, false),
            ("https://user@api.openai.com/v1", false, false),
            ("https://:pass@api.openai.com/v1", false, false),
            ("http://admin:secret@192.168.1.10:11434/v1", true, true),
        ]

        for (rawURL, isLAN, allowPlaintext) in cases {
            #expect {
                _ = try LLMProviderStore.validateEndpointURL(
                    rawURL,
                    isLANEndpoint: isLAN,
                    allowPlaintextLAN: allowPlaintext
                )
            } throws: { error in
                guard case let .invalidEndpointURL(rejected) = error as? LLMProviderStore.StoreError else {
                    return false
                }
                return rejected == rawURL
            }
        }
    }

    @Test("LLMProviderStore.loadAPIKeyNonInteractive returns nil for biometric-gated keys without prompting")
    func loadAPIKeyNonInteractiveSkipsBiometricKeys() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-noninteractive-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = LLMProviderStore(
            keychain: InMemoryKeychainStore(),
            metadataFileURL: tempRoot.appendingPathComponent("llm-providers.json")
        )

        let biometricProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .anthropic,
                displayName: "Biometric Anthropic",
                baseURL: "https://api.anthropic.com/v1",
                isLANEndpoint: false,
                keychainTag: "llm.biometric.anthropic"
            ),
            apiKey: "sk-ant-biometric-123",
            requireBiometrics: true
        )
        #expect(store.hasStoredAPIKey(for: biometricProvider) == true)
        #expect(try store.loadAPIKeyNonInteractive(for: biometricProvider) == nil)
        #expect(try store.loadAPIKey(for: biometricProvider) == "sk-ant-biometric-123")

        let standardProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "Standard OpenAI",
                baseURL: "https://api.openai.com/v1",
                isLANEndpoint: false,
                keychainTag: "llm.standard.openai"
            ),
            apiKey: "sk-openai-standard-123",
            requireBiometrics: false
        )
        #expect(try store.loadAPIKeyNonInteractive(for: standardProvider) == "sk-openai-standard-123")
    }
}

private extension Double {
    func isApproximatelyEqual(to other: Double, tolerance: Double) -> Bool {
        abs(self - other) <= tolerance
    }
}
