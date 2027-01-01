import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("BYOK & LAN AI Inline Completion")
struct BYOKInlineCompletionTests {

    // MARK: - Helpers

    private func makeTempProviderStore() throws -> (LLMProviderStore, InMemoryKeychainStore, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("byok-inline-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keychain = InMemoryKeychainStore()
        let store = LLMProviderStore(
            keychain: keychain,
            metadataFileURL: dir.appendingPathComponent("llm-providers.json")
        )
        return (store, keychain, { try? FileManager.default.removeItem(at: dir) })
    }

    private static func sseResponse(statusCode: Int, url: URL, body: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        return (Data(body.utf8), response)
    }

    private static func jsonResponse(statusCode: Int, url: URL, json: [String: Any]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }

    // MARK: - CopilotSensitiveFileGuard

    @Test("CopilotSensitiveFileGuard blocks sensitive files and allows regular source files")
    func sensitiveFileGuard() {
        let blockedPaths = [
            ".env",
            "/repo/.env",
            "/repo/.env.local",
            "/repo/.ENV.production",
            "/repo/.env/.",
            "/repo/src/../.env",
            "/repo/.envrc",
            "/Users/dev/.ssh/id_rsa",
            "/Users/dev/.ssh/id_ed25519",
            "/Users/dev/.ssh/id_ecdsa",
            "/Users/dev/.ssh/id_dsa",
            "/Users/dev/.ssh/known_hosts",
            "/Users/dev/.ssh/authorized_keys",
            "/Users/dev/.ssh/config",
            "/repo/certs/server.key",
            "/repo/keys/AuthKey.p8",
            "/repo/certs/root.pem",
            "/repo/certs/app.p12",
            "/repo/certs/app.mobileprovision",
            "/repo/src/my-secret.ts",
            "/repo/src/API_SECRET_helper.swift",
            "/repo/credentials.json",
            "/repo/credentials",
            "/repo/user_private_key.txt",
            #"C:\repo\secrets\private_key.txt"#,
            "/repo/private-key.json",
            "/repo/.npmrc",
            "/repo/.pypirc",
            "/repo/.netrc",
            "/repo/.git-credentials",
            "/repo/secrets.yaml",
            "/repo/secrets.yml",
            "/repo/secrets.json",
            "/repo/htpasswd",
            "/repo/.htpasswd",
        ]

        for path in blockedPaths {
            #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: path), "Expected blocked: \(path)")
        }

        let allowedPaths = [
            "/repo/src/App.tsx",
            "/repo/src/index.ts",
            "/repo/Sources/Button.swift",
            "/repo/README.md",
            "/repo/package.json",
            "",
        ]

        for path in allowedPaths {
            #expect(!CopilotSensitiveFileGuard.isSensitiveFile(path: path), "Expected allowed: \(path)")
        }
    }

    // MARK: - CopilotFIMPromptBuilder

    @Test("CopilotFIMPromptBuilder slices UTF-16 safely around surrogate pairs and clears legacy auto model")
    func fimPromptBuilderUTF16Safety() {
        let emoji = "😀"
        let prefixPad = String(repeating: "a", count: CopilotFIMPromptBuilder.maxPrefixCharacters - 1)
        let suffixPad = String(repeating: "b", count: CopilotFIMPromptBuilder.maxSuffixCharacters - 1)
        let content = "X" + emoji + prefixPad + "|" + suffixPad + emoji + "Y"
        let nsContent = content as NSString
        let pipeRange = nsContent.range(of: "|")
        let cursorOffset = pipeRange.location + pipeRange.length

        let req = CopilotFIMPromptBuilder.buildRequest(
            content: content,
            cursorUTF16Offset: cursorOffset,
            filePath: "/repo/Sources/View.swift",
            modelSetting: "auto"
        )

        #expect(req.languageID == "swift")
        #expect(req.modelEngine == "")
        #expect(req.maxTokens == 128)
        #expect(req.prefix.utf16.count <= CopilotFIMPromptBuilder.maxPrefixCharacters)
        #expect(req.suffix.utf16.count <= CopilotFIMPromptBuilder.maxSuffixCharacters)
        #expect(req.prefix.hasSuffix("|"))
        #expect(req.suffix.hasPrefix("b"))
        #expect(String(decoding: Array(req.prefix.utf16), as: UTF16.self) == req.prefix)
        #expect(String(decoding: Array(req.suffix.utf16), as: UTF16.self) == req.suffix)

        let emojiContent = "let icon = \"😀\";"
        let emojiNS = emojiContent as NSString
        let insideEmojiOffset = emojiNS.range(of: "😀").location + 1
        let safeReq = CopilotFIMPromptBuilder.buildRequest(
            content: emojiContent,
            cursorUTF16Offset: insideEmojiOffset,
            filePath: "/repo/test.ts",
            modelSetting: "  gpt-4o-mini  "
        )
        #expect(safeReq.modelEngine == "gpt-4o-mini")
        #expect(safeReq.languageID == "typescript")
        #expect(safeReq.prefix == "let icon = \"")
        #expect(safeReq.suffix == "😀\";")
    }

    @Test("CopilotFIMPromptBuilder strips markdown code fences and sanitizes completions")
    func stripMarkdownCodeFencesAndSanitize() {
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("```swift\n    return value + 1\n```")
                == "    return value + 1"
        )
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("  ```\nconst x = 42;\n```\n")
                == "const x = 42;"
        )
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("```ts\nconsole.log(1);")
                == "console.log(1);"
        )
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("  let x = 1")
                == "  let x = 1"
        )
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("const fence = \"```\";")
                == "const fence = \"```\";"
        )
        #expect(
            CopilotFIMPromptBuilder.stripMarkdownCodeFences("```return x```")
                == "return x"
        )

        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "42;\r\n}",
                prefix: "const answer = ",
                suffix: ";\n}"
            ) == "42"
        )
        #expect(CopilotFIMPromptBuilder.sanitizeCompletion("  \r\n\t  ", prefix: "a", suffix: "b") == "")
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "const x = 10",
                prefix: "  const x = ",
                suffix: ""
            ) == "10"
        )
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "returnValue",
                prefix: "return ",
                suffix: ""
            ) == "returnValue"
        )
    }

    @Test("CopilotFIMPromptBuilder nextWordChunk and advanceGhostText handle words, symbols, newlines, and emoji")
    func wordChunkAndAdvanceHelpers() {
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "") == "")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "  helloWorld(123)") == "  helloWorld")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "(123)") == "(")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: " -> Int") == " ->")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "\n    return x") == "\n    ")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "   ") == "   ")
        #expect(!CopilotFIMPromptBuilder.nextWordChunk(in: "\t🚀launch(arg)").isEmpty)

        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "ret") == "urn true")
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "return true") == "")
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "") == nil)
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "false") == nil)
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "🚀launch()", insertedText: "🚀") == "launch()")
    }

    // MARK: - BYOKInlineCompletionClient

    @Test("BYOKInlineCompletionClient throws noProviderConfigured when store is empty")
    func noProviderConfigured() async throws {
        let (store, _, cleanup) = try makeTempProviderStore()
        defer { cleanup() }

        let client = BYOKInlineCompletionClient(providerStore: store)
        let request = CopilotCompletionRequest(
            filePath: "/repo/main.swift",
            prefix: "let x = ",
            suffix: "",
            languageID: "swift"
        )

        await #expect(throws: InlineAICompletionError.noProviderConfigured) {
            _ = try await client.fetchInlineCompletion(request)
        }
    }

    @Test("BYOKInlineCompletionClient enforces cloud consent and bypasses consent for LAN providers")
    func cloudConsentAndLANBypass() async throws {
        let (store, _, cleanup) = try makeTempProviderStore()
        defer { cleanup() }

        let cloudProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "OpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4o-mini",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.openai"
            ),
            apiKey: "sk-test-123"
        )
        let lanProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Local Ollama",
                baseURL: "http://192.168.1.50:11434/v1",
                defaultModel: "qwen2.5-coder:7b",
                isLANEndpoint: true,
                keychainTag: "app.vibearbor.llm.ollama",
                allowPlaintextLAN: true
            ),
            apiKey: nil
        )

        let transport = AsyncMockTransport { request, _ in
            let url = request.url ?? URL(string: "https://api.openai.com/v1/chat/completions")!
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"42\"}}]}\n\ndata: [DONE]\n\n"
            return Self.sseResponse(statusCode: 200, url: url, body: sse)
        }

        let blockedClient = BYOKInlineCompletionClient(
            llmClient: UnifiedLLMClient(transport: transport),
            providerStore: store,
            consentChecker: { _ in false }
        )

        let req = CopilotCompletionRequest(
            filePath: "/repo/app.ts",
            prefix: "const answer = ",
            suffix: "",
            languageID: "typescript"
        )

        // Primary cloud provider blocked when consent is false
        await #expect(throws: InlineAICompletionError.cloudConsentRequired(
            providerName: "OpenAI",
            host: "api.openai.com"
        )) {
            _ = try await blockedClient.fetchInlineCompletion(req)
        }

        // LAN provider succeeds without cloud consent
        let lanResult = try await blockedClient.fetchInlineCompletion(req, preferredProviderID: lanProvider.id)
        #expect(lanResult?.text == "42")
        #expect(lanResult?.engineUsed == "qwen2.5-coder:7b")

        // Consented cloud provider succeeds
        let consentedClient = BYOKInlineCompletionClient(
            llmClient: UnifiedLLMClient(transport: transport),
            providerStore: store,
            consentChecker: { provider in provider.id == cloudProvider.id }
        )
        let cloudResult = try await consentedClient.fetchInlineCompletion(req)
        #expect(cloudResult?.text == "42")
        #expect(cloudResult?.engineUsed == "gpt-4o-mini")
    }

    @Test("BYOKInlineCompletionClient selects preferred provider, handles missing model, and checks biometric key lock")
    func providerSelectionMissingModelAndBiometrics() async throws {
        let (store, _, cleanup) = try makeTempProviderStore()
        defer { cleanup() }

        let noModelProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "NoModel",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.nomodel"
            ),
            apiKey: "sk-nomodel"
        )
        let bioProvider = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "BioOpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4o-mini",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.bio"
            ),
            apiKey: "sk-bio-secret",
            requireBiometrics: true
        )

        let client = BYOKInlineCompletionClient(
            providerStore: store,
            consentChecker: { _ in true }
        )
        let req = CopilotCompletionRequest(
            filePath: "/repo/a.swift",
            prefix: "let a = ",
            suffix: "",
            languageID: "swift"
        )

        // Primary has no model and no override -> missingModel
        await #expect(throws: InlineAICompletionError.missingModel(providerName: "NoModel")) {
            _ = try await client.fetchInlineCompletion(req)
        }

        // Preferred provider has biometric-protected key -> biometricUnlockRequired
        await #expect(throws: InlineAICompletionError.biometricUnlockRequired(providerName: "BioOpenAI")) {
            _ = try await client.fetchInlineCompletion(req, preferredProviderID: bioProvider.id)
        }

        #expect(try await client.resolveProvider(preferredProviderID: bioProvider.id).id == bioProvider.id)
        #expect(try await client.resolveProvider(preferredProviderID: UUID()).id == noModelProvider.id)
    }

    @Test("BYOKInlineCompletionClient streams SSE, strips fences, caps output, sends zero spoofed headers, and supports testConnection")
    func sseStreamingZeroSpoofedHeadersAndTestConnection() async throws {
        let (store, _, cleanup) = try makeTempProviderStore()
        defer { cleanup() }

        _ = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "OpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4o-mini",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.oai"
            ),
            apiKey: "sk-oai-test"
        )

        let capturedRequests = LockedRequests()
        let transport = AsyncMockTransport { request, index in
            capturedRequests.append(request)
            let url = request.url ?? URL(string: "https://api.openai.com/v1/chat/completions")!

            if index == 1 {
                // Fenced completion with suffix overlap ("\n}")
                let sse = [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"```swift\\n\"}}]}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"return x + 1\"}}]}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"\\n}\\n```\"}}]}",
                    "data: [DONE]",
                    "",
                ].joined(separator: "\n")
                return Self.sseResponse(statusCode: 200, url: url, body: sse)
            } else if index == 2 {
                // testConnection probe
                let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\ndata: [DONE]\n\n"
                return Self.sseResponse(statusCode: 200, url: url, body: sse)
            } else {
                // HTTP error
                return Self.jsonResponse(statusCode: 401, url: url, json: ["error": ["message": "Invalid key sk-oai-test"]])
            }
        }

        let client = BYOKInlineCompletionClient(
            llmClient: UnifiedLLMClient(transport: transport),
            providerStore: store,
            consentChecker: { _ in true }
        )

        let req = CopilotCompletionRequest(
            filePath: "/repo/calc.swift",
            prefix: "func inc(_ x: Int) -> Int {\n    ",
            suffix: "\n}",
            languageID: "swift",
            maxTokens: 128
        )

        let result = try await client.fetchInlineCompletion(req, modelOverride: "gpt-4.1-mini")
        #expect(result?.text == "return x + 1")
        #expect(result?.engineUsed == "gpt-4.1-mini")

        let connectionStatus = try await client.testConnection()
        #expect(connectionStatus == "Connected to OpenAI (gpt-4o-mini)")

        do {
            _ = try await client.fetchInlineCompletion(req)
            Issue.record("Expected HTTP 401 error")
        } catch let error as InlineAICompletionError {
            if case let .httpError(statusCode, message) = error {
                #expect(statusCode == 401)
                #expect(!message.contains("sk-oai-test"))
            } else {
                Issue.record("Expected httpError, got \(error)")
            }
        }

        let requests = capturedRequests.all
        #expect(requests.count == 3)
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "Editor-Version") == nil)
            #expect(request.value(forHTTPHeaderField: "Editor-Plugin-Version") == nil)
            #expect(request.value(forHTTPHeaderField: "User-Agent") == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-oai-test")
        }
    }

    @Test("BYOKInlineCompletionClient handles task cancellation cleanly")
    func cancellationHandling() async throws {
        let (store, _, cleanup) = try makeTempProviderStore()
        defer { cleanup() }

        _ = try store.saveProvider(
            LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Local",
                baseURL: "http://127.0.0.1:11434/v1",
                defaultModel: "qwen2.5-coder:7b",
                isLANEndpoint: true,
                keychainTag: "app.vibearbor.llm.local",
                allowPlaintextLAN: true
            ),
            apiKey: nil
        )

        let gate = AsyncGate()
        let transport = AsyncMockTransport { request, _ in
            await gate.wait()
            try Task.checkCancellation()
            let url = request.url ?? URL(string: "http://127.0.0.1:11434/v1/chat/completions")!
            return Self.sseResponse(statusCode: 200, url: url, body: "data: [DONE]\n\n")
        }

        let client = BYOKInlineCompletionClient(
            llmClient: UnifiedLLMClient(transport: transport),
            providerStore: store
        )

        let req = CopilotCompletionRequest(
            filePath: "/repo/a.ts",
            prefix: "const x = ",
            suffix: "",
            languageID: "typescript"
        )

        let task = Task {
            try await client.fetchInlineCompletion(req)
        }
        task.cancel()
        await gate.open()

        do {
            _ = try await task.value
        } catch is CancellationError {
            // Expected
        }
    }
}

private final class AsyncMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var callIndex = 0
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = lock.withLock {
            callIndex += 1
            return callIndex
        }
        return try await handler(request, index)
    }
}

private final class LockedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URLRequest] = []

    var all: [URLRequest] {
        lock.withLock { items }
    }

    func append(_ request: URLRequest) {
        lock.withLock {
            items.append(request)
        }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
