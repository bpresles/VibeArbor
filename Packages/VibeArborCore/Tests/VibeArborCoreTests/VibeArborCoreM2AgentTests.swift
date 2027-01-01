import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M2 Agent & LLM")
struct VibeArborCoreM2AgentTests {

    // MARK: - ACPPermissionPolicy

    @Test("ACPPermissionPolicy auto-approves safe worktree tools and gates sensitive or destructive actions")
    func acpPermissionPolicyRules() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-policy-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/worktrees/app", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        // Auto-approved local tools inside worktree
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/index.ts"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "src/index.ts"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .bunCommand, commandLine: "bun test"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "rg hello src"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git status"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git commit -m feat"), worktreeRoot: worktreeDir.path).decision == .autoApprove)

        // Sensitive files require confirmation
        for sensitive in [".env", ".env.production", "certs/server.pem", "id_ed25519"] {
            let eval = policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: sensitive), worktreeRoot: worktreeDir.path)
            if case .requireUserConfirmation = eval.decision {
                // expected
            } else {
                Issue.record("Expected confirmation for sensitive file \(sensitive), got \(eval.decision)")
            }
        }

        // git push --force requires confirmation & isDestructive == true
        let forcePush = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push --force origin main"),
            worktreeRoot: worktreeDir.path
        )
        #expect(forcePush.isDestructive == true)
        if case .requireUserConfirmation = forcePush.decision {
            // expected
        } else {
            Issue.record("Expected confirmation for git push --force")
        }

        // Path traversal into db/ is denied
        let dbEscape = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "../../db/ssh-keys.json"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = dbEscape.decision {
            // expected
        } else {
            Issue.record("Expected deny for ../../db/ssh-keys.json, got \(dbEscape.decision)")
        }

        // Symlink escape outside worktree is denied
        let secretOutside = outsideDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secretOutside)
        let symlinkInside = worktreeDir.appendingPathComponent("escape-link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkInside, withDestinationURL: secretOutside)

        let symlinkEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "escape-link.txt"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = symlinkEval.decision {
            // expected
        } else {
            Issue.record("Expected symlink escape to be denied, got \(symlinkEval.decision)")
        }

        // Broken symlink and non-existent leaf under symlinked dir are also denied
        let brokenSymlink = worktreeDir.appendingPathComponent("broken-outside")
        try FileManager.default.createSymbolicLink(
            at: brokenSymlink,
            withDestinationURL: outsideDir.appendingPathComponent("does-not-exist-yet")
        )
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .writeFile, targetPath: "broken-outside/newfile.ts"),
            worktreeRoot: worktreeDir.path
        ).decision {
            // expected
        } else {
            Issue.record("Expected broken symlink pointing outside worktree to be denied")
        }

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "missing_dir/../../db/ssh-keys.json"),
            worktreeRoot: worktreeDir.path
        ).decision {
            // expected
        } else {
            Issue.record("Expected non-existent suffix traversal into db/ to be denied")
        }

        // Compound shell injection & absolute path escapes
        let compoundPush = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "ls && git push --force origin main"),
            worktreeRoot: worktreeDir.path
        )
        #expect(compoundPush.isDestructive == true)
        if case .requireUserConfirmation = compoundPush.decision {
            // expected
        } else {
            Issue.record("Expected compound shell `ls && git push --force` to require confirmation")
        }

        let absRead = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "cat /etc/passwd"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = absRead.decision {
            // expected
        } else {
            Issue.record("Expected `cat /etc/passwd` to be denied, got \(absRead.decision)")
        }

        for forceCmd in ["git push -uf origin main", "git push origin +main"] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: forceCmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(eval.isDestructive == true)
            if case .requireUserConfirmation = eval.decision {
                // expected
            } else {
                Issue.record("Expected destructive confirmation for `\(forceCmd)`")
            }
        }

        // Per-worktree allowlist caches approveForWorktree for webFetch
        let fetchAction = ACPActionDescriptor(toolKind: .webFetch, host: "bun.sh")
        if case .requireUserConfirmation = policy.evaluate(fetchAction, worktreeRoot: worktreeDir.path).decision {
            // expected initially
        } else {
            Issue.record("Expected webFetch confirmation before approval")
        }
        policy.recordApproval(for: .webFetch, response: .approveForWorktree, worktreeRoot: worktreeDir.path)
        #expect(policy.evaluate(fetchAction, worktreeRoot: worktreeDir.path).decision == .autoApprove)
    }

    @Test("ACPPermissionPolicy gates varbor workspaces delete/remove as destructive except in yolo or --help")
    func acpPermissionPolicyWorkspacesDeleteConfirmation() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-wsdel-\(UUID().uuidString)", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("worktrees/app", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: tempRoot.appendingPathComponent("db"))

        for mode in [OmpApprovalMode.write, OmpApprovalMode.alwaysAsk, OmpApprovalMode.alwaysAskCached] {
            policy.setApprovalMode(mode)
            for cmd in [
                "varbor workspaces delete test-ws",
                "varbor workspaces remove test-ws",
                "paradev workspaces delete test-ws",
                "superset workspaces delete test-ws",
                "./varbor workspaces delete test-ws",
                "varbor workspaces delete ws -- --help",
                "varbor workspaces delete -- --help",
            ] {
                let eval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                    worktreeRoot: worktreeDir.path
                )
                #expect(eval.isDestructive == true)
                if case .requireUserConfirmation = eval.decision {
                    // expected
                } else {
                    Issue.record("Expected destructive confirmation for `\(cmd)` in mode \(mode.rawValue), got \(eval.decision)")
                }
            }

            let absPathEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "/usr/local/bin/varbor workspaces delete test-ws"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = absPathEval.decision {
                // Absolute path outside worktree is blocked by path-escape guard
            } else {
                Issue.record("Expected .deny for absolute path /usr/local/bin/varbor in mode \(mode.rawValue), got \(absPathEval.decision)")
            }
        }

        // --help does NOT require destructive confirmation
        policy.setApprovalMode(.write)
        let helpEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "varbor workspaces delete --help"),
            worktreeRoot: worktreeDir.path
        )
        #expect(helpEval.isDestructive == false)
        #expect(helpEval.decision == .autoApprove)

        // .yolo auto-approves
        policy.setApprovalMode(.yolo)
        let yoloEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "varbor workspaces delete test-ws"),
            worktreeRoot: worktreeDir.path
        )
        #expect(yoloEval.isDestructive == false)
        #expect(yoloEval.decision == .autoApprove)
    }

    // MARK: - LLMProviderStore

    @Test("LLMProviderStore enforces HTTPS for cloud & Tailscale and permits local LAN HTTP only with opt-in")
    func llmProviderStoreEndpointValidationAndPersistence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-llm-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let keychain = InMemoryKeychainStore()
        let metadataFile = tempRoot.appendingPathComponent("llm-providers.json")
        let store = LLMProviderStore(keychain: keychain, metadataFileURL: metadataFile)

        // Cloud HTTP rejected
        let badCloud = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI Insecure",
            baseURL: "http://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "llm.bad"
        )
        #expect(throws: LLMProviderStore.StoreError.self) {
            _ = try store.saveProvider(badCloud, apiKey: "sk-123")
        }

        // Public HTTP rejected even when LAN flags set
        let badPublicLAN = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Public HTTP",
            baseURL: "http://example.com:11434/v1",
            defaultModel: "llama3",
            isLANEndpoint: true,
            keychainTag: "llm.pub",
            allowPlaintextLAN: true
        )
        #expect(throws: LLMProviderStore.StoreError.self) {
            _ = try store.saveProvider(badPublicLAN, apiKey: nil)
        }

        // Plaintext HTTP to Tailscale CGNAT (100.64.0.0/10) is blocked by iOS ATS and must guide to tailscale serve / .ts.net
        let badTailscaleHTTP = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Mac Studio Tailscale HTTP",
            baseURL: "http://100.64.0.5:11434/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "llm.tailscale.http",
            allowPlaintextLAN: true
        )
        #expect {
            _ = try store.saveProvider(badTailscaleHTTP, apiKey: nil)
        } throws: { error in
            guard case let .insecureEndpoint(message) = error as? LLMProviderStore.StoreError else {
                return false
            }
            return message.contains("tailscale serve") && message.contains("ts.net")
        }

        // Tailscale HTTPS (*.ts.net) is allowed without plaintext LAN opt-in
        let tailscaleHTTPS = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Mac Studio Tailscale HTTPS",
            baseURL: "https://mac-studio.tailnet.ts.net/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "llm.tailscale",
            allowPlaintextLAN: false
        )
        let saved = try store.saveProvider(tailscaleHTTPS, apiKey: "lan-secret-xyz")
        #expect(saved.baseURL == "https://mac-studio.tailnet.ts.net/v1")
        #expect(try store.loadAPIKey(for: saved) == "lan-secret-xyz")

        // RFC 1918 and .local HTTP remain allowed when isLANEndpoint && allowPlaintextLAN
        let lan192 = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local 192.168",
            baseURL: "http://192.168.1.10:11434/v1",
            defaultModel: "qwen2.5-coder:7b",
            isLANEndpoint: true,
            keychainTag: "llm.lan192",
            allowPlaintextLAN: true
        )
        let saved192 = try store.saveProvider(lan192, apiKey: nil)
        #expect(saved192.baseURL == "http://192.168.1.10:11434/v1")

        let lanBonjour = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local Bonjour",
            baseURL: "http://mac-studio.local:11434/v1",
            defaultModel: "qwen2.5-coder:7b",
            isLANEndpoint: true,
            keychainTag: "llm.bonjour",
            allowPlaintextLAN: true
        )
        let savedBonjour = try store.saveProvider(lanBonjour, apiKey: nil)
        #expect(savedBonjour.baseURL == "http://mac-studio.local:11434/v1")

        // Domain-prefix spoofing of private/CGNAT IPs must be rejected
        for spoofed in [
            "http://10.0.0.1.attacker.com/v1",
            "http://100.64.0.1.evil.org/v1",
            "http://10.0.0.+1/v1",
        ] {
            let spoofConfig = LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Spoof",
                baseURL: spoofed,
                defaultModel: "llama3",
                isLANEndpoint: true,
                keychainTag: "llm.spoof",
                allowPlaintextLAN: true
            )
            #expect(throws: LLMProviderStore.StoreError.self) {
                _ = try store.saveProvider(spoofConfig, apiKey: nil)
            }
        }

        // Verify API key is not written to disk JSON
        let jsonOnDisk = try String(contentsOf: metadataFile, encoding: .utf8)
        #expect(!jsonOnDisk.contains("lan-secret-xyz"))
    }

    // MARK: - UnifiedLLMClient SSE

    @Test("UnifiedLLMClient streams Anthropic, OpenAI/LAN Ollama, and Google Gemini SSE payloads")
    func unifiedLLMClientStreamsAllThreeFormats() async throws {
        // 1. Anthropic
        let anthropicSSE = """
        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello "}}

        event: content_block_start
        data: {"type":"content_block_start","content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\\"path\\":\\"index.ts\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop"}

        event: message_stop
        data: {"type":"message_stop"}
        """

        // 2. OpenAI / LAN Ollama (keyless)
        let openAISSE = """
        data: {"choices":[{"delta":{"content":"LAN OK"}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"bun_command","arguments":"{\\"command\\":\\"bun test\\"}"}}]}}]}

        data: [DONE]
        """

        // 3. Google Gemini
        let geminiSSE = """
        data: {"candidates":[{"content":{"parts":[{"text":"Gemini "}]},"finishReason":null}]}

        data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"git_command","args":{"command":"git status"}}}]},"finishReason":"STOP"}]}
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "x-api-key") == "sk-ant-1")
                #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
                #expect(req.url?.path.hasSuffix("/v1/messages") == true)
                return (Data(anthropicSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == nil) // keyless Ollama
                #expect(req.url?.path.hasSuffix("/v1/chat/completions") == true)
                return (Data(openAISSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "goog-key-1")
                #expect(req.url?.query?.contains("alt=sse") == true)
                return (Data(geminiSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)

        let anthropic = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "ant"
        )
        var antEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: anthropic,
            apiKey: "sk-ant-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            antEvents.append(event)
        }
        #expect(antEvents.contains(.textDelta("Hello ")))
        #expect(antEvents.contains(.toolCall(LLMToolCall(id: "toolu_1", name: "read_file", argumentsJSON: "{\"path\":\"index.ts\"}"))))

        let ollama = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Ollama",
            baseURL: "http://192.168.1.10:11434/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "ollama",
            allowPlaintextLAN: true
        )
        var oaiEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: ollama,
            apiKey: nil,
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            oaiEvents.append(event)
        }
        #expect(oaiEvents.contains(.textDelta("LAN OK")))
        #expect(oaiEvents.contains(.toolCall(LLMToolCall(id: "call_1", name: "bun_command", argumentsJSON: "{\"command\":\"bun test\"}"))))

        let gemini = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-pro",
            isLANEndpoint: false,
            keychainTag: "gem"
        )
        var gemEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: gemini,
            apiKey: "goog-key-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            gemEvents.append(event)
        }
        #expect(gemEvents.contains(.textDelta("Gemini ")))
        #expect(gemEvents.contains(where: {
            if case let .toolCall(tc) = $0 { return tc.name == "git_command" }
            return false
        }))
    }

    @Test("UnifiedLLMClient redacts API keys on HTTP errors, emits single Anthropic completed, and sends Gemini functionCall history")
    func unifiedLLMClientRedactionAndMultiTurnGemini() async throws {
        // Verify Anthropic emits exactly 1 .completed when both message_delta and message_stop are present
        let antDualStopSSE = """
        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

        event: message_stop
        data: {"type":"message_stop"}
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in
                (Data(antDualStopSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let errJSON = #"{"error":{"message":"Invalid key Bearer sk-ant-secret-999 and goog-secret"}}"#
                return (Data(errJSON.utf8), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                #expect(bodyStr.contains("\"functionCall\""))
                #expect(bodyStr.contains("\"functionResponse\""))
                let okSSE = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"All set\"}]},\"finishReason\":\"STOP\"}]}\n"
                return (Data(okSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)
        let antProvider = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "ant"
        )
        var antEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: antProvider,
            apiKey: "sk-ant-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            antEvents.append(ev)
        }
        let completedCount = antEvents.filter {
            if case .completed = $0 { return true }
            return false
        }.count
        #expect(completedCount == 1)
        #expect(antEvents.contains(.completed(stopReason: "end_turn")))

        // Error body redaction
        do {
            for try await _ in client.streamChat(
                provider: antProvider,
                apiKey: "goog-secret",
                messages: [LLMChatMessageInput(role: "user", content: "hi")]
            ) {}
            Issue.record("Expected HTTP 401 ForgeError")
        } catch let error as ForgeError {
            if case let .httpError(statusCode, msg) = error {
                #expect(statusCode == 401)
                #expect(!msg.contains("sk-ant-secret-999"))
                #expect(!msg.contains("goog-secret"))
            } else {
                Issue.record("Unexpected ForgeError: \(error)")
            }
        }

        // Multi-turn Gemini emits functionCall in model role
        let gemProvider = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-pro",
            isLANEndpoint: false,
            keychainTag: "gem"
        )
        var gemEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: gemProvider,
            apiKey: "goog-key",
            messages: [
                LLMChatMessageInput(role: "user", content: "check status"),
                LLMChatMessageInput(
                    role: "assistant",
                    content: "",
                    toolCalls: [LLMToolCall(id: "tc1", name: "git_command", argumentsJSON: "{\"command\":\"git status\"}")]
                ),
                LLMChatMessageInput(role: "tool", content: "clean", toolCallID: "tc1", toolName: "git_command"),
            ]
        ) {
            gemEvents.append(ev)
        }
        #expect(gemEvents.contains(.textDelta("All set")))
    }

    // MARK: - ACPOrchestrator

    @Test("ACPOrchestrator handles permission pause/resume, mid-turn steering, and cancellation")
    @MainActor
    func acpOrchestratorTurnPermissionAndSteer() async throws {
        let tempWorktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-orch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorktree) }

        // Round 1: model requests git push (triggers .waitingPermission)
        let round1SSE = """
        data: {"choices":[{"delta":{"content":"Pushing changes..."}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_push","function":{"name":"git_command","arguments":"{\\"command\\":\\"git push origin main\\"}"}}]}}]}

        data: [DONE]
        """
        // Round 2 (after tool completes): final assistant summary
        let round2SSE = """
        data: {"choices":[{"delta":{"content":"Done pushing."}}]}

        data: [DONE]
        """
        // Round 3 (drained from steer queue):
        let round3SSE = """
        data: {"choices":[{"delta":{"content":"Steered follow-up done."}}]}

        data: [DONE]
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in (Data(round1SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            { req in (Data(round2SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            { req in (Data(round3SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
        ])

        let orchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(transport: transport),
            permissionPolicy: ACPPermissionPolicy(protectedDBURL: tempWorktree.appendingPathComponent("db")),
            toolExecutor: { call, _ in
                ACPToolExecutionOutput(
                    toolKind: .gitCommand,
                    title: call.name,
                    outputSummary: "Pushed origin/main",
                    diffPatch: nil,
                    status: "completed"
                )
            }
        )

        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "oai"
        )

        orchestrator.sendPrompt("Push my branch", provider: provider, apiKey: "sk-test", worktreeRoot: tempWorktree.path)

        // Wait until orchestrator pauses for permission
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.toolKind == .gitCommand)

        // Queue a mid-turn steer while paused
        orchestrator.sendPrompt("Also verify status", provider: provider, apiKey: "sk-test", worktreeRoot: tempWorktree.path)
        #expect(orchestrator.queuedPrompts == ["Also verify status"])

        // Approve once -> resumes tool, completes turn 1, drains steered turn 2
        orchestrator.respondToPermission(.approveOnce)

        for _ in 0..<100 {
            if orchestrator.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .idle)
        #expect(orchestrator.queuedPrompts.isEmpty)
        #expect(orchestrator.messages.contains(where: { $0.role == .assistant && $0.content.contains("Done pushing.") }))
        #expect(orchestrator.messages.contains(where: { $0.role == .assistant && $0.content.contains("Steered follow-up done.") }))

        // Cancel clears state cleanly
        orchestrator.cancel()
        #expect(orchestrator.state == .cancelled)
    }
}

private final class M2MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var handlers: [Handler]

    init(handlers: [Handler]) {
        self.handlers = handlers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = lock.withLock {
            handlers.isEmpty ? nil : handlers.removeFirst()
        }
        guard let handler else {
            throw ForgeError.invalidResponse
        }
        return try handler(request)
    }
}
