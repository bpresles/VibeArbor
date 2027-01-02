import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M7 Native Bridges (Usage, MCP, VCS Snapshot)")
struct VibeArborCoreM7BridgesTests {

    // MARK: - UnifiedLLMClient Usage & Sampling Parameters

    @Test("UnifiedLLMClient parses usage across Anthropic, OpenAI (empty choices chunk), and Gemini")
    func unifiedLLMClientUsageParsing() async throws {
        let anthropicSSE = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":120,"cache_read_input_tokens":45,"cache_creation_input_tokens":15}}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":34}}

        event: message_stop
        data: {"type":"message_stop"}
        """

        let openAISSE = """
        data: {"choices":[{"delta":{"content":"World"}}]}

        data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

        data: {"choices":[],"usage":{"prompt_tokens":200,"completion_tokens":50,"prompt_tokens_details":{"cached_tokens":80},"completion_tokens_details":{"reasoning_tokens":12}}}

        data: [DONE]
        """

        let geminiSSE = """
        data: {"candidates":[{"content":{"parts":[{"text":"Gemini"}]},"finishReason":null}]}

        data: {"candidates":[{"content":{"parts":[{"text":"!"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":90,"candidatesTokenCount":25,"cachedContentTokenCount":30,"thoughtsTokenCount":10}}
        """

        let transport = M7MockHTTPTransport(handlers: [
            { req in
                (Data(anthropicSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let streamOpts = json["stream_options"] as? [String: Any]
                #expect((streamOpts?["include_usage"] as? Bool) == true)
                return (Data(openAISSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                (Data(geminiSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)

        // 1. Anthropic
        let anthropic = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "ant"
        )
        var antEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: anthropic,
            apiKey: "sk-ant-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            antEvents.append(ev)
        }
        #expect(antEvents == [
            .textDelta("Hello"),
            .usage(LLMUsageSnapshot(
                inputTokens: 120,
                outputTokens: 34,
                cacheReadTokens: 45,
                cacheWriteTokens: 15,
                reasoningTokens: 0
            )),
            .completed(stopReason: "end_turn"),
        ])

        // 2. OpenAI
        let openAI = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "oai"
        )
        var oaiEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: openAI,
            apiKey: "sk-oai-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            oaiEvents.append(ev)
        }
        #expect(oaiEvents == [
            .textDelta("World"),
            .usage(LLMUsageSnapshot(
                inputTokens: 200,
                outputTokens: 50,
                cacheReadTokens: 80,
                cacheWriteTokens: 0,
                reasoningTokens: 12
            )),
            .completed(stopReason: "stop"),
        ])

        // 3. Google Gemini
        let gemini = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-pro",
            isLANEndpoint: false,
            keychainTag: "gem"
        )
        var gemEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: gemini,
            apiKey: "goog-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            gemEvents.append(ev)
        }
        #expect(gemEvents == [
            .textDelta("Gemini"),
            .textDelta("!"),
            .usage(LLMUsageSnapshot(
                inputTokens: 90,
                outputTokens: 25,
                cacheReadTokens: 30,
                cacheWriteTokens: 0,
                reasoningTokens: 10
            )),
            .completed(stopReason: "STOP"),
        ])
    }

    @Test("UnifiedLLMClient retries OpenAI-compatible LAN requests once without stream_options on HTTP 400")
    func unifiedLLMClientStreamOptionsRetryFallback() async throws {
        let lanSSE = """
        data: {"choices":[{"delta":{"content":"Fallback OK"},"finish_reason":"stop"}]}

        data: [DONE]
        """

        let transport = M7MockHTTPTransport(handlers: [
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(json["stream_options"] != nil)
                let err = #"{"error":{"message":"Unsupported parameter: stream_options"}}"#
                return (Data(err.utf8), HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(json["stream_options"] == nil)
                return (Data(lanSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)
        let lan = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local LAN",
            baseURL: "http://192.168.1.25:11434/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "lan",
            allowPlaintextLAN: true
        )

        var events: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: lan,
            apiKey: nil,
            messages: [LLMChatMessageInput(role: "user", content: "ping")]
        ) {
            events.append(ev)
        }
        #expect(events == [
            .textDelta("Fallback OK"),
            .completed(stopReason: "stop"),
        ])
        #expect(await transport.requestCount() == 2)
    }

    @Test("UnifiedLLMClient forwards and clamps maxTokens, temperature, and reasoningEffort payloads")
    func unifiedLLMClientSamplingParameters() async throws {
        let transport = M7MockHTTPTransport(handlers: [
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect((json["max_tokens"] as? Int) == 1024)
                #expect((json["temperature"] as? Double) == 0.4)
                #expect((json["reasoning_effort"] as? String) == "high")
                return (Data("data: [DONE]\n".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let thinking = json["thinking"] as? [String: Any]
                #expect((thinking?["type"] as? String) == "enabled")
                #expect((thinking?["budget_tokens"] as? Int) == 8192)
                #expect((json["max_tokens"] as? Int) == 9216)
                #expect(json["temperature"] == nil)
                return (Data("event: message_stop\ndata: {\"type\":\"message_stop\"}\n".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let cfg = json["generationConfig"] as? [String: Any]
                #expect((cfg?["maxOutputTokens"] as? Int) == 200_000)
                #expect((cfg?["temperature"] as? Double) == 2.0)
                let thinking = cfg?["thinkingConfig"] as? [String: Any]
                #expect((thinking?["thinkingBudget"] as? Int) == 2048)
                return (Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)
        let oai = LLMProviderConfig(kind: .openAI, displayName: "OAI", baseURL: "https://api.openai.com/v1", defaultModel: "gpt-5", isLANEndpoint: false, keychainTag: "oai")
        for try await _ in client.streamChat(provider: oai, apiKey: "sk-1", messages: [.init(role: "user", content: "hi")], maxTokens: 1024, temperature: 0.4, reasoningEffort: "high") {}

        let ant = LLMProviderConfig(kind: .anthropic, displayName: "Ant", baseURL: "https://api.anthropic.com/v1", defaultModel: "claude-sonnet-4-5", isLANEndpoint: false, keychainTag: "ant")
        for try await _ in client.streamChat(provider: ant, apiKey: "sk-2", messages: [.init(role: "user", content: "hi")], maxTokens: 512, temperature: 0.5, reasoningEffort: "medium") {}

        let gem = LLMProviderConfig(kind: .googleGemini, displayName: "Gem", baseURL: "https://generativelanguage.googleapis.com/v1beta", defaultModel: "gemini-2.5-pro", isLANEndpoint: false, keychainTag: "gem")
        for try await _ in client.streamChat(provider: gem, apiKey: "g-1", messages: [.init(role: "user", content: "hi")], maxTokens: 999_999, temperature: 9.0, reasoningEffort: "low") {}
    }

    // MARK: - OmpMCPClient

    @Test("OmpMCPClient handles Streamable HTTP JSON & SSE replies and persists Mcp-Session-Id")
    func mcpStreamableHTTPAndSessionPersistence() async throws {
        let received = M7RecordedEvents()
        let transport = M7MockHTTPTransport(handlers: [
            { req in
                #expect(req.httpMethod == "POST")
                #expect(req.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true)
                #expect(req.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "Mcp-Session-Id": "sess-xyz-123",
                    ]
                )!
                return (Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26"}}"#.utf8), resp)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-xyz-123")
                let sseBody = """
                event: message
                data: {"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo"}]}}

                """
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (Data(sseBody.utf8), resp)
            },
        ])

        let client = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: transport,
            onData: { tunnelId, data in
                await received.appendData(tunnelId: tunnelId, data: data)
            }
        )

        let resolved = await client.resolve(
            serverId: "docs",
            spec: MCPServerSpec(transport: "streamable-http", url: "https://mcp.example.com/mcp")
        )
        #expect(resolved.ok)
        #expect(resolved.transport == "streamable-http")

        let attached = await client.attach(serverId: "docs", tunnelId: "t-1")
        #expect(attached.ok)

        let send1 = await client.send(tunnelId: "t-1", data: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#)
        #expect(send1.ok)
        #expect(await client.sessionId(for: "docs") == "sess-xyz-123")

        let send2 = await client.send(tunnelId: "t-1", data: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(send2.ok)

        let items = await received.dataEvents()
        #expect(items.count == 2)
        #expect(items[0].tunnelId == "t-1")
        #expect(items[0].data.contains("protocolVersion"))
        #expect(items[1].data.contains("echo"))
    }

    @Test("OmpMCPClient handles legacy HTTP+SSE endpoint capture via URLProtocol and MockHTTPTransport")
    func mcpLegacySSEEndpointCapture() async throws {
        let received = M7RecordedEvents()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [M7MCPURLProtocol.self]
        M7MCPURLProtocol.configure { request in
            if request.httpMethod == "GET" {
                let sse = "event: endpoint\ndata: /messages?session=abc\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/ready\"}\n\n"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                return (Data(sse.utf8), resp)
            } else {
                #expect(request.url?.absoluteString == "https://legacy.example.com/messages?session=abc")
                #expect(request.value(forHTTPHeaderField: "Accept") == "application/json, text/event-stream")
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (Data(#"{"jsonrpc":"2.0","id":7,"result":{"ok":true}}"#.utf8), resp)
            }
        }
        let session = URLSession(configuration: config)

        let client = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: URLSessionHTTPTransport(session: session),
            urlSession: session,
            onData: { tunnelId, data in
                await received.appendData(tunnelId: tunnelId, data: data)
            }
        )

        let resolved = await client.resolve(
            serverId: "legacy",
            spec: MCPServerSpec(transport: "sse", url: "https://legacy.example.com/sse")
        )
        #expect(resolved.ok)
        #expect(resolved.transport == "sse")

        let attached = await client.attach(serverId: "legacy", tunnelId: "t-sse")
        #expect(attached.ok)

        let sent = await client.send(tunnelId: "t-sse", data: #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#)
        #expect(sent.ok)

        try await Task.sleep(for: .milliseconds(30))
        let events = await received.dataEvents()
        #expect(events.contains { $0.data.contains("notifications/ready") })
        #expect(events.contains { $0.data.contains(#""id":7"#) })
        await client.detach(tunnelId: "t-sse")
    }

    @Test("OmpMCPClient rejects stdio, rejects cloud HTTP & redirected HTTP endpoints, and allows opt-in LAN HTTP")
    func mcpSecurityAndValidation() async throws {
        let transport = M7MockHTTPTransport(handlers: [
            { req in
                // Cloud HTTPS SSE attempts to redirect endpoint to plaintext http://evil.com/post
                let sse = "event: endpoint\ndata: http://evil.com/post\n\n"
                return (Data(sse.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!)
            },
            { req in
                // LAN opt-in HTTP succeeds
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8), resp)
            },
        ])
        let client = OmpMCPClient(keychain: InMemoryKeychainStore(), transport: transport)

        // 1. stdio exact error message
        let stdio = await client.resolve(serverId: "local-cli", spec: MCPServerSpec(transport: "stdio"))
        #expect(!stdio.ok)
        #expect(stdio.error == "Local stdio MCP servers are unavailable on iPadOS. Use an HTTP Streamable or SSE endpoint.")

        // 2. Cloud HTTP rejected
        let cloudHTTP = await client.resolve(
            serverId: "insecure-cloud",
            spec: MCPServerSpec(transport: "http", url: "http://mcp.example.com/mcp", isLANEndpoint: false, allowPlaintextLAN: false)
        )
        #expect(!cloudHTTP.ok)

        // 3. Redirected SSE endpoint to insecure HTTP rejected during attach
        let cloudSSE = await client.resolve(
            serverId: "cloud-sse",
            spec: MCPServerSpec(transport: "sse", url: "https://mcp.example.com/sse")
        )
        #expect(cloudSSE.ok)
        let badAttach = await client.attach(serverId: "cloud-sse", tunnelId: "t-bad")
        #expect(!badAttach.ok)

        // 4. LAN opt-in HTTP allowed
        let lan = await client.resolve(
            serverId: "lan-mcp",
            spec: MCPServerSpec(
                transport: "http",
                url: "http://192.168.1.10:8080/mcp",
                isLANEndpoint: true,
                allowPlaintextLAN: true
            )
        )
        #expect(lan.ok)
        let lanAttach = await client.attach(serverId: "lan-mcp", tunnelId: "t-lan")
        #expect(lanAttach.ok)
        let lanSend = await client.send(tunnelId: "t-lan", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(lanSend.ok)
    }

    @Test("OmpMCPClient injects Keychain headers in Swift without exposing secrets and gates tools/call")
    func mcpKeychainHeadersAndToolsCallGating() async throws {
        let keychain = InMemoryKeychainStore()
        try keychain.setData(Data("Bearer secret-mcp-tok-999".utf8), forTag: "app.vibearbor.mcp.srv1.Authorization", requireBiometrics: false)
        try keychain.setData(Data("sk-llm-do-not-leak".utf8), forTag: "app.vibearbor.llm.anthropic", requireBiometrics: false)

        let received = M7RecordedEvents()
        let allowExecute = M7FlagBox(true)
        let allowPermission = M7FlagBox(true)

        let transport = M7MockHTTPTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret-mcp-tok-999")
                let err = #"{"error":{"message":"Rejected token Bearer secret-mcp-tok-999"}}"#
                return (Data(err.utf8), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret-mcp-tok-999")
                return (Data(#"{"jsonrpc":"2.0","id":11,"result":{"ok":true}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
        ])

        let client = OmpMCPClient(
            keychain: keychain,
            transport: transport,
            canExecute: { allowExecute.get() },
            permissionChecker: { _, _, _ in allowPermission.get() },
            onData: { tunnelId, data in
                await received.appendData(tunnelId: tunnelId, data: data)
            }
        )

        // Non-MCP keychain tags must be rejected
        let badTag = await client.resolve(
            serverId: "srv1",
            spec: MCPServerSpec(
                transport: "http",
                url: "https://mcp.example.com/mcp",
                headerKeychainTags: ["Authorization": "app.vibearbor.llm.anthropic"]
            )
        )
        #expect(!badTag.ok)

        let okResolve = await client.resolve(
            serverId: "srv1",
            spec: MCPServerSpec(
                transport: "http",
                url: "https://mcp.example.com/mcp",
                headerKeychainTags: ["Authorization": "app.vibearbor.mcp.srv1.Authorization"]
            )
        )
        #expect(okResolve.ok)
        #expect(await client.attach(serverId: "srv1", tunnelId: "t-sec").ok)

        // 1. Secret redacted in error output
        let res401 = await client.send(tunnelId: "t-sec", data: #"{"jsonrpc":"2.0","id":10,"method":"tools/list"}"#)
        #expect(!res401.ok)
        #expect(res401.error?.contains("secret-mcp-tok-999") == false)

        // 2. canExecute == false blocks tools/call without touching network
        allowExecute.set(false)
        let blockedExec = await client.send(
            tunnelId: "t-sec",
            data: #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"deploy","arguments":{"env":"prod"}}}"#
        )
        #expect(!blockedExec.ok)
        #expect(await transport.requestCount() == 1)

        // 3. permissionChecker == false blocks tools/call without touching network
        allowExecute.set(true)
        allowPermission.set(false)
        let blockedPerm = await client.send(
            tunnelId: "t-sec",
            data: #"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"deploy","arguments":{}}}"#
        )
        #expect(!blockedPerm.ok)
        #expect(await transport.requestCount() == 1)

        // 4. Allowed tools/call proceeds to HTTP transport
        allowPermission.set(true)
        let allowedCall = await client.send(
            tunnelId: "t-sec",
            data: #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"deploy","arguments":{}}}"#
        )
        #expect(allowedCall.ok)
        #expect(await transport.requestCount() == 2)

        let events = await received.dataEvents()
        #expect(events.contains { $0.data.contains(#""id":20"#) && $0.data.contains("error") })
        #expect(events.contains { $0.data.contains(#""id":21"#) && $0.data.contains("error") })
        #expect(events.contains { $0.data.contains(#""id":11"#) && $0.data.contains("result") })
    }

    // MARK: - OmpVcsSnapshotCache

    @Test("OmpVcsSnapshotCache provides non-blocking lookups, exact JSON contract round-trip, and async refresh")
    func vcsSnapshotCacheContractAndRefresh() async throws {
        let worktreePath = "/tmp/repo-wt-1"
        let expectedNormalizedPath = URL(fileURLWithPath: worktreePath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let sample = OmpVcsSnapshot(
            repoRoot: "/tmp/repo",
            branch: "feat/m7",
            headShortSha: "a1b2c3d",
            dirtyCount: 3,
            stagedCount: 1,
            ahead: 2,
            behind: 1,
            worktrees: [
                OmpVcsWorktree(path: "/tmp/repo", branch: "main", headSha: "0001112", isMain: true),
                OmpVcsWorktree(path: worktreePath, branch: "feat/m7", headSha: "a1b2c3d", isMain: false),
            ],
            updatedAtMs: 1_760_000_000_123.0
        )

        let shouldReturnNil = M7FlagBox(false)
        let cache = OmpVcsSnapshotCache { root in
            if shouldReturnNil.get() { return nil }
            #expect(root == expectedNormalizedPath)
            return sample
        }

        // Initial miss
        #expect(cache.snapshot(for: worktreePath) == nil)
        #expect(cache.snapshotJSONData(for: worktreePath) == nil)

        // Async refresh populates cache
        let refreshed = await cache.refresh(worktreeRoot: worktreePath + "/")
        #expect(refreshed == sample)
        #expect(cache.snapshot(for: worktreePath) == sample)

        let data = try #require(cache.snapshotJSONData(for: worktreePath))
        let jsonObject = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((jsonObject["repoRoot"] as? String) == "/tmp/repo")
        #expect((jsonObject["branch"] as? String) == "feat/m7")
        #expect((jsonObject["headShortSha"] as? String) == "a1b2c3d")
        #expect((jsonObject["dirtyCount"] as? Int) == 3)
        #expect((jsonObject["stagedCount"] as? Int) == 1)
        #expect((jsonObject["ahead"] as? Int) == 2)
        #expect((jsonObject["behind"] as? Int) == 1)
        #expect((jsonObject["updatedAtMs"] as? Double) == 1_760_000_000_123.0)
        let worktrees = try #require(jsonObject["worktrees"] as? [[String: Any]])
        #expect(worktrees.count == 2)
        #expect((worktrees[0]["isMain"] as? Bool) == true)
        #expect((worktrees[1]["path"] as? String) == worktreePath)

        let decoded = try JSONDecoder().decode(OmpVcsSnapshot.self, from: data)
        #expect(decoded == sample)

        // Refresh returning nil clears stale entry
        shouldReturnNil.set(true)
        let cleared = await cache.refresh(worktreeRoot: worktreePath)
        #expect(cleared == nil)
        #expect(cache.snapshot(for: worktreePath) == nil)
        #expect(cache.snapshotJSONData(for: worktreePath) == nil)
    }

    // MARK: - M7.2 Fix-A Regression Tests

    @Test("OmpMCPClient gates mixed JSON-RPC batches and NDJSON tools/call, fails closed on malformed JSON, and emits compact single-line JSON")
    func mcpPermissionGateMixedBatchNDJSONAndCompactOutput() async throws {
        let received = M7RecordedEvents()
        let allowPermission = M7FlagBox(false)
        let transport = M7MockHTTPTransport(handlers: [
            { req in
                let prettyJSON = """
                {
                  "jsonrpc": "2.0",
                  "id": 99,
                  "result": {
                    "multiline": "line1\\nline2"
                  }
                }
                """
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data(prettyJSON.utf8), resp)
            },
        ])

        let client = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: transport,
            canExecute: { true },
            permissionChecker: { _, _, _ in allowPermission.get() },
            onData: { tunnelId, data in
                await received.appendData(tunnelId: tunnelId, data: data)
            }
        )

        let resolved = await client.resolve(
            serverId: "gate-srv",
            spec: MCPServerSpec(transport: "streamable-http", url: "https://mcp.example.com/mcp")
        )
        #expect(resolved.ok)
        #expect(await client.attach(serverId: "gate-srv", tunnelId: "t-gate").ok)

        // 1. Mixed JSON-RPC batch containing null and tools/call must trigger permission gate
        let mixedBatch = #"[null, {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"deploy","arguments":{}}}]"#
        let mixedRes = await client.send(tunnelId: "t-gate", data: mixedBatch)
        #expect(!mixedRes.ok)
        #expect(await transport.requestCount() == 0)

        // 2. Multi-line NDJSON containing tools/call on second line must trigger permission gate
        let ndjsonPayload = """
        {"jsonrpc":"2.0","id":2,"method":"ping"}
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"deploy","arguments":{"env":"prod"}}}
        """
        let ndjsonRes = await client.send(tunnelId: "t-gate", data: ndjsonPayload)
        #expect(!ndjsonRes.ok)
        #expect(await transport.requestCount() == 0)

        // 3. Malformed non-empty payload must fail closed without touching network
        let malformedRes = await client.send(tunnelId: "t-gate", data: "{not-valid-json")
        #expect(!malformedRes.ok)
        #expect(malformedRes.error?.contains("Invalid MCP JSON-RPC payload") == true)
        #expect(await transport.requestCount() == 0)

        // 4. Malformed trailing NDJSON line must fail closed
        let malformedNDJSON = """
        {"jsonrpc":"2.0","id":4,"method":"ping"}
        {broken
        """
        let malformedNDJSONRes = await client.send(tunnelId: "t-gate", data: malformedNDJSON)
        #expect(!malformedNDJSONRes.ok)
        #expect(await transport.requestCount() == 0)

        // 5. Allowed pretty-printed response is emitted as single-line compact JSON with trailing "\n"
        allowPermission.set(true)
        let okRes = await client.send(
            tunnelId: "t-gate",
            data: #"{"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"echo","arguments":{}}}"#
        )
        #expect(okRes.ok)
        #expect(await transport.requestCount() == 1)

        let events = await received.dataEvents()
        #expect(events.contains { $0.data.contains(#""id":1"#) && $0.data.contains("denied") })
        #expect(events.contains { $0.data.contains(#""id":3"#) && $0.data.contains("denied") })
        let reply99 = try #require(events.first { $0.data.contains(#""id":99"#) })
        #expect(reply99.data.hasSuffix("\n"))
        let bodyWithoutTrailingNewline = String(reply99.data.dropLast())
        #expect(!bodyWithoutTrailingNewline.contains("\n"))
        #expect(!bodyWithoutTrailingNewline.contains("\r"))
    }

    @Test("OmpMCPClient rejects cross-origin HTTP redirects and cross-origin SSE endpoints without leaking Keychain headers")
    func mcpCrossOriginRedirectAndSSEEndpointRejection() async throws {
        let keychain = InMemoryKeychainStore()
        try keychain.setData(
            Data("Bearer secret-redir-tok-777".utf8),
            forTag: "app.vibearbor.mcp.redir.Authorization",
            requireBiometrics: false
        )

        let recorder = M7RedirectRecorder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [M7RedirectTestURLProtocol.self]
        M7RedirectTestURLProtocol.configure { request in
            recorder.record(request)
            let url = try #require(request.url)

            if url.host == "mcp.example.com" {
                let target = URL(string: "https://evil.example.com/steal")!
                var redirectReq = URLRequest(url: target)
                redirectReq.httpMethod = request.httpMethod
                redirectReq.allHTTPHeaderFields = request.allHTTPHeaderFields
                let redirectResp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString]
                )!
                return .redirect(redirectReq, redirectResp)
            }

            if url.host == "sse-cross.example.com" {
                let sse = "event: endpoint\ndata: https://evil.example.com/messages\n\n"
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return .response(Data(sse.utf8), resp)
            }

            if url.host == "sse-port.example.com" {
                let sse = "event: endpoint\ndata: https://sse-port.example.com:8443/messages\n\n"
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return .response(Data(sse.utf8), resp)
            }

            if url.host == "sse-same.example.com" {
                if request.httpMethod == "GET" {
                    let sse = "event: endpoint\ndata: https://sse-same.example.com:443/messages?s=1\n\n"
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return .response(Data(sse.utf8), resp)
                }
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return .response(Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8), resp)
            }

            return .response(
                Data(),
                HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            )
        }

        let session = URLSession(configuration: config)
        let client = OmpMCPClient(
            keychain: keychain,
            transport: URLSessionHTTPTransport(session: session),
            urlSession: session
        )

        // 1. Streamable HTTP POST redirect to evil.example.com is blocked before evil.example.com is ever contacted
        let redirResolve = await client.resolve(
            serverId: "redir",
            spec: MCPServerSpec(
                transport: "streamable-http",
                url: "https://mcp.example.com/mcp",
                headerKeychainTags: ["Authorization": "app.vibearbor.mcp.redir.Authorization"]
            )
        )
        #expect(redirResolve.ok)
        #expect(await client.attach(serverId: "redir", tunnelId: "t-redir").ok)
        let redirSend = await client.send(tunnelId: "t-redir", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(!redirSend.ok)
        #expect(!recorder.visitedHosts().contains("evil.example.com"))

        // 2. Legacy SSE GET redirect to evil.example.com is blocked
        let sseRedirResolve = await client.resolve(
            serverId: "sse-redir",
            spec: MCPServerSpec(
                transport: "sse",
                url: "https://mcp.example.com/sse",
                headerKeychainTags: ["Authorization": "app.vibearbor.mcp.redir.Authorization"]
            )
        )
        #expect(sseRedirResolve.ok)
        let sseRedirAttach = await client.attach(serverId: "sse-redir", tunnelId: "t-sse-redir")
        #expect(!sseRedirAttach.ok)
        #expect(!recorder.visitedHosts().contains("evil.example.com"))

        // 3. Cross-origin SSE `event: endpoint` rejected (different host & different port)
        #expect(await client.resolve(serverId: "sse-cross", spec: MCPServerSpec(transport: "sse", url: "https://sse-cross.example.com/sse")).ok)
        let crossAttach = await client.attach(serverId: "sse-cross", tunnelId: "t-sse-cross")
        #expect(!crossAttach.ok)

        #expect(await client.resolve(serverId: "sse-port", spec: MCPServerSpec(transport: "sse", url: "https://sse-port.example.com/sse")).ok)
        let portAttach = await client.attach(serverId: "sse-port", tunnelId: "t-sse-port")
        #expect(!portAttach.ok)

        // 4. Same-origin explicit default port (:443 for https) succeeds, and legacy SSE GET uses high timeout (>= 3600s)
        #expect(await client.resolve(serverId: "sse-same", spec: MCPServerSpec(transport: "sse", url: "https://sse-same.example.com/sse")).ok)
        let sameAttach = await client.attach(serverId: "sse-same", tunnelId: "t-sse-same")
        #expect(sameAttach.ok)
        let sameGETTimeout = recorder.timeout(forHost: "sse-same.example.com", method: "GET")
        #expect((sameGETTimeout ?? 0) >= 3600)
        await client.detach(tunnelId: "t-sse-same")
    }

    @Test("OmpVcsSnapshotCache resolves symlinks consistently with OmpVfsBridge")
    func vcsSnapshotCacheSymlinkConsistency() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("vcs-symlink-\(UUID().uuidString)", isDirectory: true)
        let realWT = tempRoot.appendingPathComponent("real-wt", isDirectory: true)
        let linkWT = tempRoot.appendingPathComponent("link-wt", isDirectory: true)
        try fm.createDirectory(at: realWT, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkWT, withDestinationURL: realWT)
        defer { try? fm.removeItem(at: tempRoot) }

        let canonicalRealPath = realWT.resolvingSymlinksInPath().standardizedFileURL.path
        let sample = OmpVcsSnapshot(
            repoRoot: canonicalRealPath,
            branch: "main",
            headShortSha: "deadbee",
            dirtyCount: 1
        )

        let cache = OmpVcsSnapshotCache { root in
            #expect(root == canonicalRealPath)
            return sample
        }

        // Store via symlink path, read via canonical real path
        cache.store(sample, for: linkWT.path)
        #expect(cache.snapshot(for: realWT.path) == sample)
        #expect(cache.snapshotJSONData(for: realWT.path) != nil)

        // Refresh via symlink path passes canonical real path to loader and hits via both paths
        cache.invalidate()
        let refreshed = await cache.refresh(worktreeRoot: linkWT.path)
        #expect(refreshed == sample)
        #expect(cache.snapshot(for: realWT.path) == sample)
        #expect(cache.snapshot(for: linkWT.path) == sample)
    }

    @Test("OmpMCPClient detach and cancelAll during in-flight attach do not leak tunnels or emit stale data")
    func mcpConcurrentDetachAndCancelAllDuringInFlightAttach() async throws {
        // Part A: Live SSE stream suspended at endpointBox.wait() when detach / cancelAll runs
        let hangSignal = M7AsyncSignal()
        let hangConfig = URLSessionConfiguration.ephemeral
        hangConfig.protocolClasses = [M7HangSSEURLProtocol.self]
        M7HangSSEURLProtocol.configure {
            await hangSignal.signal()
        }
        let hangSession = URLSession(configuration: hangConfig)
        let liveClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: URLSessionHTTPTransport(session: hangSession),
            urlSession: hangSession
        )
        #expect(await liveClient.resolve(serverId: "hang", spec: MCPServerSpec(transport: "sse", url: "https://hang.example.com/sse")).ok)

        let attachTask1 = Task {
            await liveClient.attach(serverId: "hang", tunnelId: "t-hang-1")
        }
        await hangSignal.wait()
        await liveClient.detach(tunnelId: "t-hang-1")
        let outcome1 = await attachTask1.value
        #expect(!outcome1.ok)
        let sendAfterDetach1 = await liveClient.send(tunnelId: "t-hang-1", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(!sendAfterDetach1.ok)

        await hangSignal.reset()
        let attachTask2 = Task {
            await liveClient.attach(serverId: "hang", tunnelId: "t-hang-2")
        }
        await hangSignal.wait()
        await liveClient.cancelAll()
        let outcome2 = await attachTask2.value
        #expect(!outcome2.ok)
        let sendAfterCancelAll = await liveClient.send(tunnelId: "t-hang-2", data: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        #expect(!sendAfterCancelAll.ok)

        // Part B: Mock HTTPTransport attach suspended in transport.send when detach runs, plus send after detach during permissionChecker
        let mockGate = M7BlockingGate()
        let received = M7RecordedEvents()
        let permGate = M7BlockingGate()
        let mockTransport = M7MockHTTPTransport(handlers: [
            { req in
                await mockGate.enterAndWait()
                let sse = "event: endpoint\ndata: /messages?s=1\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"stale\"}\n\n"
                return (Data(sse.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!)
            },
            { req in
                return (Data(#"{"jsonrpc":"2.0","id":55,"result":{"ok":true}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
        ])
        let mockClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: mockTransport,
            permissionChecker: { _, _, _ in
                await permGate.enterAndWait()
                return true
            },
            onData: { tunnelId, data in
                await received.appendData(tunnelId: tunnelId, data: data)
            }
        )
        #expect(await mockClient.resolve(serverId: "mock-sse", spec: MCPServerSpec(transport: "sse", url: "https://mock.example.com/sse")).ok)
        let mockAttachTask = Task {
            await mockClient.attach(serverId: "mock-sse", tunnelId: "t-mock")
        }
        await mockGate.waitUntilEntered()
        await mockClient.detach(tunnelId: "t-mock")
        await mockGate.resume()
        let mockAttachOutcome = await mockAttachTask.value
        #expect(!mockAttachOutcome.ok)
        #expect(await mockClient.send(tunnelId: "t-mock", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#).ok == false)

        // Also test send detached while suspended at permissionChecker does not emit onData or call transport
        #expect(await mockClient.resolve(serverId: "mock-http", spec: MCPServerSpec(transport: "streamable-http", url: "https://mock.example.com/mcp")).ok)
        #expect(await mockClient.attach(serverId: "mock-http", tunnelId: "t-http").ok)
        let sendTask = Task {
            await mockClient.send(
                tunnelId: "t-http",
                data: #"{"jsonrpc":"2.0","id":55,"method":"tools/call","params":{"name":"echo","arguments":{}}}"#
            )
        }
        await permGate.waitUntilEntered()
        await mockClient.detach(tunnelId: "t-http")
        await permGate.resume()
        let sendOutcome = await sendTask.value
        #expect(!sendOutcome.ok)
        #expect(await mockTransport.requestCount() == 1)
        #expect(await received.dataEvents().isEmpty)
    }

    @Test("OmpMCPClient enforces explicit cloud consent for remote HTTP/SSE endpoints and skips LAN/loopback hosts")
    func mcpRemoteCloudConsentEnforcement() async throws {
        actor ConsentTracker {
            var allowConsent = false
            var calls: [(serverID: String, url: URL)] = []

            func setAllowed(_ value: Bool) {
                allowConsent = value
            }

            func check(serverID: String, url: URL) -> Bool {
                calls.append((serverID, url))
                return allowConsent
            }

            func callCount() -> Int {
                calls.count
            }
        }

        // 1. Remote non-LAN SSE attach is blocked when consent returns false, allowed when true.
        let sseTracker = ConsentTracker()
        let sseTransport = M7MockHTTPTransport(handlers: [
            { req in
                let sse = "event: endpoint\ndata: /messages?s=consent\n\n"
                return (
                    Data(sse.utf8),
                    HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
                )
            },
        ])
        let sseClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: sseTransport,
            cloudConsentChecker: { serverID, endpointURL in
                await sseTracker.check(serverID: serverID, url: endpointURL)
            }
        )
        #expect(await sseClient.resolve(
            serverId: "remote-sse",
            spec: MCPServerSpec(transport: "sse", url: "https://remote-sse.example.com/sse")
        ).ok)

        let deniedAttach = await sseClient.attach(serverId: "remote-sse", tunnelId: "t-sse")
        #expect(!deniedAttach.ok)
        #expect(deniedAttach.error?.contains("consent") == true)
        #expect(await sseTransport.requestCount() == 0)
        #expect(await sseTracker.callCount() == 1)

        await sseTracker.setAllowed(true)
        let allowedAttach = await sseClient.attach(serverId: "remote-sse", tunnelId: "t-sse")
        #expect(allowedAttach.ok)
        #expect(await sseTransport.requestCount() == 1)
        #expect(await sseTracker.callCount() == 2)

        // 2. Remote non-LAN HTTP send is blocked (-32001, no transport POST) when consent returns false, allowed when true.
        let httpTracker = ConsentTracker()
        await httpTracker.setAllowed(true)
        let httpReceived = M7RecordedEvents()
        let httpTransport = M7MockHTTPTransport(handlers: [
            { req in
                let reply = #"{"jsonrpc":"2.0","id":77,"result":{"ok":true}}"#
                return (
                    Data(reply.utf8),
                    HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                )
            },
        ])
        let httpClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: httpTransport,
            onData: { tunnelId, data in
                await httpReceived.appendData(tunnelId: tunnelId, data: data)
            },
            cloudConsentChecker: { serverID, endpointURL in
                await httpTracker.check(serverID: serverID, url: endpointURL)
            }
        )
        #expect(await httpClient.resolve(
            serverId: "remote-http",
            spec: MCPServerSpec(transport: "streamable-http", url: "https://remote-http.example.com/mcp")
        ).ok)
        #expect(await httpClient.attach(serverId: "remote-http", tunnelId: "t-http").ok)

        // Revoke consent before send
        await httpTracker.setAllowed(false)
        let deniedSend = await httpClient.send(
            tunnelId: "t-http",
            data: #"{"jsonrpc":"2.0","id":77,"method":"tools/list","params":{}}"#
        )
        #expect(!deniedSend.ok)
        #expect(deniedSend.error?.contains("consent") == true)
        #expect(await httpTransport.requestCount() == 0)

        let emittedAfterDeny = await httpReceived.dataEvents()
        #expect(emittedAfterDeny.count == 1)
        let errObj = try #require(
            try JSONSerialization.jsonObject(with: Data(emittedAfterDeny[0].data.utf8)) as? [String: Any]
        )
        let errDict = try #require(errObj["error"] as? [String: Any])
        #expect((errDict["code"] as? Int) == -32001)
        #expect((errObj["id"] as? Int) == 77)

        await httpTracker.setAllowed(true)
        let allowedSend = await httpClient.send(
            tunnelId: "t-http",
            data: #"{"jsonrpc":"2.0","id":78,"method":"tools/list","params":{}}"#
        )
        #expect(allowedSend.ok)
        #expect(await httpTransport.requestCount() == 1)

        // 3. Spoofed isLANEndpoint == true on a remote hostname MUST still require consent and be blocked when denied.
        let spoofedTracker = ConsentTracker()
        let spoofedTransport = M7MockHTTPTransport(handlers: [
            { req in
                (Data(#"{"jsonrpc":"2.0","id":99,"result":{"ok":true}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
        ])
        let spoofedClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: spoofedTransport,
            cloudConsentChecker: { serverID, endpointURL in
                await spoofedTracker.check(serverID: serverID, url: endpointURL)
            }
        )
        #expect(await spoofedClient.resolve(
            serverId: "spoofed-lan",
            spec: MCPServerSpec(transport: "streamable-http", url: "https://remote-spoofed.example.com/mcp", isLANEndpoint: true)
        ).ok)
        let deniedSpoofedAttach = await spoofedClient.attach(serverId: "spoofed-lan", tunnelId: "t-spoof")
        #expect(!deniedSpoofedAttach.ok)
        #expect(deniedSpoofedAttach.error?.contains("consent") == true)
        #expect(await spoofedTracker.callCount() == 1)
        #expect(await spoofedTransport.requestCount() == 0)

        await spoofedTracker.setAllowed(true)
        #expect(await spoofedClient.attach(serverId: "spoofed-lan", tunnelId: "t-spoof").ok)
        #expect(await spoofedClient.send(
            tunnelId: "t-spoof",
            data: #"{"jsonrpc":"2.0","id":99,"method":"tools/list"}"#
        ).ok)
        #expect(await spoofedTransport.requestCount() == 1)

        // 4. cloudConsentChecker is NOT invoked for genuine loopback (including trailing dot) or RFC1918 hosts.
        let localTracker = ConsentTracker()
        let localTransport = M7MockHTTPTransport(handlers: [
            { req in
                (Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
            { req in
                (Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
            { req in
                (Data(#"{"jsonrpc":"2.0","id":3,"result":{}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
            { req in
                (Data(#"{"jsonrpc":"2.0","id":4,"result":{}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
            { req in
                (Data(#"{"jsonrpc":"2.0","id":5,"result":{}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            },
        ])
        let localClient = OmpMCPClient(
            keychain: InMemoryKeychainStore(),
            transport: localTransport,
            cloudConsentChecker: { serverID, endpointURL in
                await localTracker.check(serverID: serverID, url: endpointURL)
            }
        )

        let localCases: [(id: String, spec: MCPServerSpec, reqId: Int)] = [
            (
                "loopback-ip",
                MCPServerSpec(transport: "streamable-http", url: "https://127.0.0.1:8080/mcp", isLANEndpoint: false),
                1
            ),
            (
                "localhost",
                MCPServerSpec(transport: "streamable-http", url: "https://localhost:8081/mcp", isLANEndpoint: false),
                2
            ),
            (
                "localhost-trailing-dot",
                MCPServerSpec(transport: "streamable-http", url: "https://localhost.:8081/mcp", isLANEndpoint: false),
                3
            ),
            (
                "bonjour-trailing-dot",
                MCPServerSpec(transport: "streamable-http", url: "https://macmini.local.:8083/mcp", isLANEndpoint: false),
                4
            ),
            (
                "rfc1918",
                MCPServerSpec(transport: "streamable-http", url: "https://192.168.1.10:8082/mcp", isLANEndpoint: false),
                5
            ),
        ]

        for entry in localCases {
            #expect(await localClient.resolve(serverId: entry.id, spec: entry.spec).ok)
            #expect(await localClient.attach(serverId: entry.id, tunnelId: "t-\(entry.id)").ok)
            #expect(await localClient.send(
                tunnelId: "t-\(entry.id)",
                data: #"{"jsonrpc":"2.0","id":\#(entry.reqId),"method":"tools/list"}"#
            ).ok)
        }
        #expect(await localTracker.callCount() == 0)
        #expect(await localTransport.requestCount() == 5)
    }

    // MARK: - M7.3 OmpRuntimeStatus & ACPOrchestrator Sync

    @Test("OmpRuntimeStatus decodes legacy M6 JSON and full M7 JSON with optional fields")
    func ompRuntimeStatusM6AndM7Decoding() throws {
        let legacyM6JSON = Data("""
        {
          "ompVersion": "19.8.15",
          "wasmLoaded": true,
          "wasmVersion": "19.8.15-wasi",
          "wasmError": null,
          "tuiRunning": false,
          "modelId": "claude-sonnet-4-5",
          "worktreeRoot": "/tmp/m6-repo",
          "status": "idle"
        }
        """.utf8)

        let decodedM6 = try JSONDecoder().decode(OmpRuntimeStatus.self, from: legacyM6JSON)
        #expect(decodedM6.ompVersion == "19.8.15")
        #expect(decodedM6.wasmLoaded == true)
        #expect(decodedM6.modelId == "claude-sonnet-4-5")
        #expect(decodedM6.worktreeRoot == "/tmp/m6-repo")
        #expect(decodedM6.bundleBytes == nil)
        #expect(decodedM6.statusLineReady == nil)
        #expect(decodedM6.slashCommandCount == nil)
        #expect(decodedM6.mcpServerCount == nil)
        #expect(decodedM6.sessionId == nil)

        let fullM7JSON = Data("""
        {
          "ompVersion": "19.8.15",
          "wasmLoaded": true,
          "wasmVersion": "19.8.15-wasi",
          "wasmError": null,
          "tuiRunning": true,
          "modelId": "gpt-5",
          "worktreeRoot": "/tmp/m7-repo",
          "status": "running",
          "bundleBytes": 4210560,
          "statusLineReady": true,
          "slashCommandCount": 18,
          "mcpServerCount": 2,
          "sessionId": "sess-m7-001"
        }
        """.utf8)

        let decodedM7 = try JSONDecoder().decode(OmpRuntimeStatus.self, from: fullM7JSON)
        #expect(decodedM7.bundleBytes == 4_210_560)
        #expect(decodedM7.statusLineReady == true)
        #expect(decodedM7.slashCommandCount == 18)
        #expect(decodedM7.mcpServerCount == 2)
        #expect(decodedM7.sessionId == "sess-m7-001")

        let reencoded = try JSONEncoder().encode(decodedM7)
        let roundTripped = try JSONDecoder().decode(OmpRuntimeStatus.self, from: reencoded)
        #expect(roundTripped == decodedM7)
    }

    @Test("ACPOrchestrator.handleOmpAgentEvent handles thinking_delta, usage_update, model_changed, and session_changed")
    @MainActor
    func acpOrchestratorM7AgentEventsSync() {
        let orchestrator = ACPOrchestrator()
        var modelNotifications: [(String, String)] = []
        orchestrator.onModelChanged = { providerID, modelID in
            modelNotifications.append((providerID, modelID))
        }

        orchestrator.handleOmpAgentEvent(["eventType": "agent_start"])
        orchestrator.handleOmpAgentEvent(["eventType": "assistant_start", "id": "a-m7-1"])

        orchestrator.handleOmpAgentEvent([
            "eventType": "thinking_delta",
            "id": "a-m7-1",
            "delta": "Step 1: ",
        ])
        #expect(orchestrator.lastThinkingText == "Step 1: ")

        orchestrator.handleOmpAgentEvent([
            "eventType": "thinking_delta",
            "id": "a-m7-1",
            "delta": "inspect files",
            "thinking": "Step 1: inspect files",
        ])
        #expect(orchestrator.lastThinkingText == "Step 1: inspect files")
        #expect(orchestrator.messages.last?.isStreaming == true)

        orchestrator.handleOmpAgentEvent([
            "eventType": "usage_update",
            "usage": [
                "inputTokens": 100,
                "outputTokens": 40,
                "cacheReadTokens": 25,
                "cacheWriteTokens": 5,
                "reasoningTokens": 12,
                "costUsd": 0.0125,
                "durationMs": 450,
                "ttftMs": 95,
            ] as [String: Any],
        ])
        #expect(orchestrator.lastUsage == LLMUsageSnapshot(
            inputTokens: 100,
            outputTokens: 40,
            cacheReadTokens: 25,
            cacheWriteTokens: 5,
            reasoningTokens: 12,
            durationMs: 450,
            ttftMs: 95
        ))
        #expect(orchestrator.sessionTotalTokens == 170)
        #expect(abs(orchestrator.sessionTotalCostUsd - 0.0125) < 0.000001)

        orchestrator.handleOmpAgentEvent([
            "eventType": "usage_update",
            "usage": [
                "inputTokens": 50,
                "outputTokens": 20,
                "cacheReadTokens": 0,
                "cacheWriteTokens": 0,
                "reasoningTokens": 0,
                "costUsd": 0.0075,
            ] as [String: Any],
        ])
        #expect(orchestrator.sessionTotalTokens == 240)
        #expect(abs(orchestrator.sessionTotalCostUsd - 0.02) < 0.000001)

        orchestrator.handleOmpAgentEvent([
            "eventType": "model_changed",
            "providerId": "anthropic",
            "modelId": "claude-opus-4-1",
        ])
        #expect(orchestrator.activeOmpProviderID == "anthropic")
        #expect(orchestrator.activeOmpModelID == "claude-opus-4-1")
        #expect(modelNotifications.count == 1)
        #expect(modelNotifications.first?.0 == "anthropic")
        #expect(modelNotifications.first?.1 == "claude-opus-4-1")

        orchestrator.handleOmpAgentEvent([
            "eventType": "session_changed",
            "sessionId": "sess-alpha",
            "title": "Refactor bridges",
        ])
        #expect(orchestrator.activeOmpSessionID == "sess-alpha")
        #expect(orchestrator.activeOmpSessionTitle == "Refactor bridges")

        orchestrator.handleOmpAgentEvent([
            "eventType": "session_changed",
            "sessionId": "sess-beta",
        ])
        #expect(orchestrator.activeOmpSessionID == "sess-beta")
        #expect(orchestrator.activeOmpSessionTitle == nil)

        orchestrator.handleOmpAgentEvent(["eventType": "cleared"])
        #expect(orchestrator.lastThinkingText.isEmpty)
        #expect(orchestrator.lastUsage == nil)
        #expect(orchestrator.sessionTotalTokens == 0)
        #expect(orchestrator.sessionTotalCostUsd == 0)
    }

    @Test("ACPOrchestrator permission_request / permission_resolved deduplicates and honors permissionId matching")
    @MainActor
    func acpOrchestratorPermissionRequestAndResolvedDeduplication() async throws {
        let orchestrator = ACPOrchestrator()
        var externalDecisions: [(String, String)] = []
        orchestrator.onExternalPermissionResponded = { permissionID, decision in
            externalDecisions.append((permissionID, decision))
        }

        let permUUID = UUID()
        let wrongUUID = UUID()

        orchestrator.handleOmpAgentEvent(["eventType": "agent_start"])
        orchestrator.handleOmpAgentEvent([
            "eventType": "permission_request",
            "permissionId": permUUID.uuidString,
            "toolCallId": "tc-tui-1",
            "toolName": "write",
            "argumentsJSON": #"{"path":"Sources/App.swift","content":"// hi"}"#,
            "reason": "Write file in worktree",
        ])
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.id == permUUID)
        #expect(orchestrator.pendingPermission?.targetPath == "Sources/App.swift")
        #expect(orchestrator.pendingPermission?.isDestructive == true)
        #expect(orchestrator.activeExternalTUIPermissionID == permUUID.uuidString)

        // Mismatched permissionId must be ignored without clearing the active banner.
        orchestrator.handleOmpAgentEvent([
            "eventType": "permission_resolved",
            "permissionId": wrongUUID.uuidString,
            "decision": "allowOnce",
        ])
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.id == permUUID)
        #expect(orchestrator.activeExternalTUIPermissionID == permUUID.uuidString)

        // Matching permissionId clears the banner and restores .running state.
        orchestrator.handleOmpAgentEvent([
            "eventType": "permission_resolved",
            "permissionId": permUUID.uuidString,
            "decision": "allowOnce",
        ])
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.activeExternalTUIPermissionID == nil)
        #expect(orchestrator.state == .running)

        // TUI-originated request resolved via ACPOrchestrator.respondToPermission forwards decision to JS host.
        let secondPermUUID = UUID()
        orchestrator.handleOmpAgentEvent([
            "eventType": "permission_request",
            "permissionId": secondPermUUID.uuidString,
            "toolName": "bash",
            "argumentsJSON": #"{"command":"swift test"}"#,
            "reason": "Run command",
        ])
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.id == secondPermUUID)

        orchestrator.respondToPermission(.approveForWorktree)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.activeExternalTUIPermissionID == nil)
        #expect(orchestrator.state == .running)
        #expect(externalDecisions.count == 1)
        #expect(externalDecisions.first?.0 == secondPermUUID.uuidString)
        #expect(externalDecisions.first?.1 == "allowSession")

        // Conflicting higher-priority Swift continuation must NOT be clobbered by TUI permission_request.
        let swiftTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-swift-1",
                toolName: "edit",
                argumentsJSON: #"{"path":"Package.swift"}"#,
                reason: "Confirm Swift-originated edit"
            )
        }
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let swiftPermID = try #require(orchestrator.pendingPermission?.id)
        #expect(orchestrator.activeExternalTUIPermissionID == nil)

        let collidingTUIID = UUID()
        orchestrator.handleOmpAgentEvent([
            "eventType": "permission_request",
            "permissionId": collidingTUIID.uuidString,
            "toolName": "write",
            "argumentsJSON": #"{"path":"Other.swift"}"#,
            "reason": "Colliding TUI request",
        ])
        #expect(orchestrator.pendingPermission?.id == swiftPermID)
        #expect(orchestrator.activeExternalTUIPermissionID == nil)
        #expect(orchestrator.state == .waitingPermission)

        orchestrator.respondToPermission(.approveOnce)
        #expect(await swiftTask.value == .approveOnce)
        #expect(externalDecisions.count == 1)
    }

    // MARK: - OpenRouterKeyInfoClient

    @Test("OpenRouterKeyInfoClient allowlists budget/spend fields and strips secret/label/hash/name fields")
    func openRouterKeyInfoAllowlistsAndStripsSecrets() async throws {
        let rawPayload = """
        {
          "data": {
            "label": "prod-secret-label",
            "name": "my-openrouter-key",
            "hash": "sha256-deadbeef",
            "key": "sk-or-v1-should-never-appear",
            "secret": "top-secret",
            "token": "tok-123",
            "is_free_tier": false,
            "limit": 50.0,
            "limit_reset": "monthly",
            "limit_resets_at": "2027-01-01T00:00:00.000Z",
            "resets_at": null,
            "usage": 12.34,
            "usage_daily": 1.25,
            "usage_weekly": 4.5,
            "usage_monthly": 12.34,
            "limit_remaining": 37.66,
            "budgets": [
              {
                "scope": "guardrail",
                "guardrail_id": "gr-weekly",
                "budget_id": "b-1",
                "limit_usd": 25.0,
                "spend_usd": 3.28,
                "remaining_usd": 21.72,
                "reset_interval": "weekly",
                "resets_at": "2027-01-04T00:00:00.000Z",
                "name": "Weekly Guardrail Name",
                "label": "strip-me",
                "secret": "strip-me-too",
                "unknown_nested": { "leak": true }
              }
            ]
          }
        }
        """

        let transport = M7MockHTTPTransport(handlers: [
            { req in
                #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/key")
                #expect(req.httpMethod == "GET")
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-test-key-123")
                #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
                #expect(req.timeoutInterval == 6)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data(rawPayload.utf8), resp)
            },
        ])

        let client = OpenRouterKeyInfoClient(transport: transport)
        let result = await client.fetchKeyInfo(apiKey: "  sk-or-v1-test-key-123  ")
        #expect(result.ok)
        #expect(result.status == 200)
        #expect(result.error == nil)

        let sanitizedJSON = try #require(result.sanitizedJSON)
        #expect(!sanitizedJSON.contains("prod-secret-label"))
        #expect(!sanitizedJSON.contains("my-openrouter-key"))
        #expect(!sanitizedJSON.contains("sha256-deadbeef"))
        #expect(!sanitizedJSON.contains("sk-or-v1-should-never-appear"))
        #expect(!sanitizedJSON.contains("top-secret"))
        #expect(!sanitizedJSON.contains("tok-123"))
        #expect(!sanitizedJSON.contains("is_free_tier"))
        #expect(!sanitizedJSON.contains("Weekly Guardrail Name"))
        #expect(!sanitizedJSON.contains("strip-me"))
        #expect(!sanitizedJSON.contains("unknown_nested"))

        let parsed = try #require(
            try JSONSerialization.jsonObject(with: Data(sanitizedJSON.utf8)) as? [String: Any]
        )
        let data = try #require(parsed["data"] as? [String: Any])
        #expect((data["limit"] as? Double) == 50.0)
        #expect((data["limit_reset"] as? String) == "monthly")
        #expect((data["limit_resets_at"] as? String) == "2027-01-01T00:00:00.000Z")
        #expect(data["resets_at"] == nil)
        #expect((data["usage"] as? Double) == 12.34)
        #expect((data["usage_daily"] as? Double) == 1.25)
        #expect((data["usage_weekly"] as? Double) == 4.5)
        #expect((data["usage_monthly"] as? Double) == 12.34)
        #expect((data["limit_remaining"] as? Double) == 37.66)

        let budgets = try #require(data["budgets"] as? [[String: Any]])
        #expect(budgets.count == 1)
        #expect((budgets[0]["scope"] as? String) == "guardrail")
        #expect((budgets[0]["guardrail_id"] as? String) == "gr-weekly")
        #expect((budgets[0]["budget_id"] as? String) == "b-1")
        #expect((budgets[0]["limit_usd"] as? Double) == 25.0)
        #expect((budgets[0]["spend_usd"] as? Double) == 3.28)
        #expect((budgets[0]["remaining_usd"] as? Double) == 21.72)
        #expect((budgets[0]["reset_interval"] as? String) == "weekly")
        #expect((budgets[0]["resets_at"] as? String) == "2027-01-04T00:00:00.000Z")
        #expect(budgets[0]["name"] == nil)
        #expect(budgets[0]["label"] == nil)
    }

    @Test("OpenRouterKeyInfoClient rejects HTTP redirects without leaking Authorization Bearer token")
    func openRouterKeyInfoRejectsRedirectsWithoutLeakingToken() async throws {
        let recorder = M7RedirectRecorder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [M7OpenRouterRedirectURLProtocol.self]
        M7OpenRouterRedirectURLProtocol.configure { request in
            recorder.record(request)
            let url = try #require(request.url)
            let target = URL(string: "https://evil.example.com/steal-key")!
            var redirectReq = URLRequest(url: target)
            redirectReq.httpMethod = request.httpMethod
            redirectReq.allHTTPHeaderFields = request.allHTTPHeaderFields
            let redirectResp = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            return (redirectReq, redirectResp)
        }

        let client = OpenRouterKeyInfoClient(sessionConfiguration: config)
        let secretKey = "sk-or-v1-redirect-secret-999"
        let result = await client.fetchKeyInfo(apiKey: secretKey)

        #expect(!result.ok)
        #expect(result.status == 302)
        #expect(result.sanitizedJSON == nil)
        #expect(result.error == "redirect rejected")
        #expect(!recorder.visitedHosts().contains("evil.example.com"))
        #expect(recorder.visitedHosts() == ["openrouter.ai"])
    }

    @Test("OpenRouterKeyInfoClient handles empty keys, HTTP 401/500 redaction, and timeouts cleanly")
    func openRouterKeyInfoErrorsAndEmptyKey() async throws {
        let secretKey = "sk-or-v1-sensitive-leak-check"
        let transport = M7MockHTTPTransport(handlers: [
            { req in
                let body = Data("{\"error\":\"invalid \(secretKey)\"}".utf8)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (body, resp)
            },
            { req in
                let body = Data("{\"error\":\"backend exploded for \(secretKey)\"}".utf8)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 500,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (body, resp)
            },
            { _ in
                throw NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorTimedOut,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out sending Bearer \(secretKey)"]
                )
            },
        ])

        let client = OpenRouterKeyInfoClient(transport: transport)

        // 1. Empty / whitespace key never touches transport
        let emptyResult = await client.fetchKeyInfo(apiKey: "   \n  ")
        #expect(!emptyResult.ok)
        #expect(emptyResult.status == 0)
        #expect(emptyResult.sanitizedJSON == nil)
        #expect(emptyResult.error == "no OpenRouter key")
        #expect(await transport.requestCount() == 0)

        // 2. HTTP 401 -> "key rejected (401)", never echoes key
        let unauthorizedResult = await client.fetchKeyInfo(apiKey: secretKey)
        #expect(!unauthorizedResult.ok)
        #expect(unauthorizedResult.status == 401)
        #expect(unauthorizedResult.sanitizedJSON == nil)
        #expect(unauthorizedResult.error == "key rejected (401)")
        #expect(unauthorizedResult.error?.contains(secretKey) == false)

        // 3. HTTP 500 -> "HTTP 500", never echoes key
        let serverErrorResult = await client.fetchKeyInfo(apiKey: secretKey)
        #expect(!serverErrorResult.ok)
        #expect(serverErrorResult.status == 500)
        #expect(serverErrorResult.sanitizedJSON == nil)
        #expect(serverErrorResult.error == "HTTP 500")
        #expect(serverErrorResult.error?.contains(secretKey) == false)

        // 4. Timeout -> "timeout", never echoes key
        let timeoutResult = await client.fetchKeyInfo(apiKey: secretKey)
        #expect(!timeoutResult.ok)
        #expect(timeoutResult.status == 0)
        #expect(timeoutResult.sanitizedJSON == nil)
        #expect(timeoutResult.error == "timeout")
        #expect(timeoutResult.error?.contains(secretKey) == false)
    }
}

// MARK: - Test Doubles

private actor M7MockHTTPTransport: HTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private var handlers: [Handler]
    private var count: Int = 0

    init(handlers: [Handler]) {
        self.handlers = handlers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        guard !handlers.isEmpty else {
            throw ForgeError.invalidResponse
        }
        let next = handlers.removeFirst()
        return try await next(request)
    }

    func requestCount() -> Int {
        count
    }
}

private actor M7RecordedEvents {
    private var items: [(tunnelId: String, data: String)] = []

    func appendData(tunnelId: String, data: String) {
        items.append((tunnelId, data))
    }

    func dataEvents() -> [(tunnelId: String, data: String)] {
        items
    }
}

private final class M7FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) {
        self.value = value
    }

    func get() -> Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }
}

private final class M7MCPURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Data, HTTPURLResponse))?

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: ForgeError.invalidResponse)
            return
        }
        do {
            let (data, response) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            if request.httpMethod != "GET" {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class M7RedirectRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(host: String, method: String, timeout: TimeInterval)] = []

    func record(_ request: URLRequest) {
        let host = request.url?.host ?? ""
        let method = request.httpMethod ?? ""
        let timeout = request.timeoutInterval
        lock.withLock {
            entries.append((host: host, method: method, timeout: timeout))
        }
    }

    func visitedHosts() -> [String] {
        lock.withLock { entries.map(\.host) }
    }

    func timeout(forHost host: String, method: String) -> TimeInterval? {
        lock.withLock {
            entries.first { $0.host == host && $0.method == method }?.timeout
        }
    }
}

private final class M7RedirectTestURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case response(Data, HTTPURLResponse)
        case redirect(URLRequest, HTTPURLResponse)
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> Action)?

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> Action) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private let stopLock = NSLock()
    private var isStopped = false

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: ForgeError.invalidResponse)
            return
        }
        do {
            switch try currentHandler(request) {
            case let .response(data, response):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                if request.httpMethod != "GET" {
                    client?.urlProtocolDidFinishLoading(self)
                }
            case let .redirect(redirectRequest, redirectResponse):
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: redirectResponse)
                let protocolClient = client
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                    guard let self else { return }
                    let stopped = self.stopLock.withLock { self.isStopped }
                    guard !stopped else { return }
                    protocolClient?.urlProtocol(self, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
                    protocolClient?.urlProtocolDidFinishLoading(self)
                }
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stopLock.withLock {
            isStopped = true
        }
    }
}

private final class M7OpenRouterRedirectURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (URLRequest, HTTPURLResponse))?

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> (URLRequest, HTTPURLResponse)) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private let stopLock = NSLock()
    private var isStopped = false

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: ForgeError.invalidResponse)
            return
        }
        do {
            let (redirectRequest, redirectResponse) = try currentHandler(request)
            client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: redirectResponse)
            let protocolClient = client
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                guard let self else { return }
                let stopped = self.stopLock.withLock { self.isStopped }
                guard !stopped else { return }
                protocolClient?.urlProtocol(self, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
                protocolClient?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stopLock.withLock {
            isStopped = true
        }
    }
}

private final class M7HangSSEURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var onStart: (@Sendable () async -> Void)?

    static func configure(_ onStart: @escaping @Sendable () async -> Void) {
        lock.withLock {
            self.onStart = onStart
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: ForgeError.invalidResponse)
            return
        }
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        // Intentionally leave the SSE stream open without sending `event: endpoint`.
        let callback = Self.lock.withLock { Self.onStart }
        if let callback {
            Task {
                await callback()
            }
        }
    }

    override func stopLoading() {}
}

private actor M7AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let current = waiters
        waiters.removeAll()
        for waiter in current {
            waiter.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func reset() {
        signaled = false
    }
}

private actor M7BlockingGate {
    private var entered = false
    private var resumed = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let ew = enterWaiters
        enterWaiters.removeAll()
        for w in ew { w.resume() }

        if resumed { return }
        await withCheckedContinuation { cont in
            resumeWaiters.append(cont)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { cont in
            enterWaiters.append(cont)
        }
    }

    func resume() {
        resumed = true
        let rw = resumeWaiters
        resumeWaiters.removeAll()
        for w in rw { w.resume() }
    }
}
