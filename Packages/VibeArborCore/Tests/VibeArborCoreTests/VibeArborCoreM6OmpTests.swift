import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M6 Omp Runtime & Shell Completion")
struct VibeArborCoreM6OmpTests {

    // MARK: - OmpStaticAssetResolver

    @Test("OmpStaticAssetResolver resolves allowlisted assets with exact MIME types and rejects traversal/unknown URLs")
    func ompStaticAssetResolverAllowlistAndRejections() {
        let indexResolved = OmpStaticAssetResolver.resolveFilename(
            for: URL(string: "vibearbor-omp://local/index.html")!
        )
        #expect(indexResolved?.filename == "index.html")
        #expect(indexResolved?.mimeType == "text/html; charset=utf-8")

        let bundleResolved = OmpStaticAssetResolver.resolveFilename(
            for: URL(string: "vibearbor-omp://local/omp-ios.bundle.js")!
        )
        #expect(bundleResolved?.filename == "omp-ios.bundle.js")
        #expect(bundleResolved?.mimeType == "text/javascript; charset=utf-8")

        let wasmResolved = OmpStaticAssetResolver.resolveFilename(
            for: URL(string: "vibearbor-omp://local/pi_natives.wasm32-wasip1.wasm")!
        )
        #expect(wasmResolved?.filename == "pi_natives.wasm32-wasip1.wasm")
        #expect(wasmResolved?.mimeType == "application/wasm")

        let disallowedURLStrings = [
            "vibearbor-omp://local/",
            "vibearbor-omp://local/unknown.js",
            "vibearbor-omp://local/../index.html",
            "vibearbor-omp://local/sub/index.html",
            "vibearbor-omp://local//index.html",
            "vibearbor-omp://local/%2e%2e/index.html",
            "vibearbor-omp://local/index.html?path=../etc/passwd",
            "vibearbor-omp://local/index.html#../foo",
            "vibearbor-omp://evil/index.html",
            "https://local/index.html",
            "vibearbor-omp://local:8080/index.html",
        ]
        for raw in disallowedURLStrings {
            if let url = URL(string: raw) {
                #expect(OmpStaticAssetResolver.resolveFilename(for: url) == nil, "Expected rejection for \(raw)")
            }
        }
        if let backslashURL = URL(string: "vibearbor-omp://local/..\\index.html".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") {
            #expect(OmpStaticAssetResolver.resolveFilename(for: backslashURL) == nil)
        }
    }

    // MARK: - OmpRuntimeContracts

    @Test("OmpRuntimeStatus and OmpSmokeCheckResult Codable round-trips preserve all fields")
    func ompRuntimeContractsCodableRoundTrip() throws {
        let status = OmpRuntimeStatus(
            ompVersion: "19.8.15",
            wasmLoaded: true,
            wasmVersion: "19.8.15-wasi",
            wasmError: nil,
            tuiRunning: true,
            modelId: "claude-sonnet-4-5",
            worktreeRoot: "/tmp/worktree",
            status: "running"
        )
        let encodedStatus = try JSONEncoder().encode(status)
        let decodedStatus = try JSONDecoder().decode(OmpRuntimeStatus.self, from: encodedStatus)
        #expect(decodedStatus == status)

        let statusWithError = OmpRuntimeStatus(
            ompVersion: "19.8.15",
            wasmLoaded: false,
            wasmVersion: "19.8.15",
            wasmError: "WASM instantiate failed",
            tuiRunning: false,
            modelId: "unconfigured",
            worktreeRoot: "/workspace",
            status: "idle"
        )
        let encodedErrStatus = try JSONEncoder().encode(statusWithError)
        let decodedErrStatus = try JSONDecoder().decode(OmpRuntimeStatus.self, from: encodedErrStatus)
        #expect(decodedErrStatus == statusWithError)

        let smoke = OmpSmokeCheckResult(
            ompVersion: "19.8.15",
            wasmLoaded: true,
            wasmTarget: "wasm32-wasip1",
            visibleWidth: 16,
            highlightLength: 42,
            highlightHasANSI: true,
            diffCount: 3,
            tuiOutputBytes: 512,
            tuiHasANSI: true,
            tuiContainsBrand: true
        )
        let encodedSmoke = try JSONEncoder().encode(smoke)
        let decodedSmoke = try JSONDecoder().decode(OmpSmokeCheckResult.self, from: encodedSmoke)
        #expect(decodedSmoke == smoke)
    }

    // MARK: - ACPOrchestrator.setToolExecutor

    @Test("ACPOrchestrator.setToolExecutor preserves existing messages and state")
    @MainActor
    func acpOrchestratorSetToolExecutorPreservesMessages() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m6-orch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let transport = M6MockHTTPTransport(responses: [
            .sse([
                "event: content_block_start\n" + #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tc_1","name":"read_file","input":{}}}"#,
                "event: content_block_delta\n" + #"data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"README.md\"}"}}"#,
                "event: content_block_stop\n" + #"data: {"type":"content_block_stop"}"#,
                "event: message_stop\n" + #"data: {"type":"message_stop"}"#,
            ]),
            .sse([
                "event: content_block_delta\n" + #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"First turn done."}}"#,
                "event: message_stop\n" + #"data: {"type":"message_stop"}"#,
            ]),
            .sse([
                "event: content_block_start\n" + #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tc_2","name":"read_file","input":{}}}"#,
                "event: content_block_delta\n" + #"data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"Package.swift\"}"}}"#,
                "event: content_block_stop\n" + #"data: {"type":"content_block_stop"}"#,
                "event: message_stop\n" + #"data: {"type":"message_stop"}"#,
            ]),
            .sse([
                "event: content_block_delta\n" + #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Second turn done."}}"#,
                "event: message_stop\n" + #"data: {"type":"message_stop"}"#,
            ]),
        ])

        let orchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(transport: transport),
            permissionPolicy: ACPPermissionPolicy(),
            toolExecutor: { toolCall, _ in
                ACPToolExecutionOutput(
                    toolKind: .readFile,
                    title: toolCall.name,
                    outputSummary: "Initial executor output",
                    status: "completed"
                )
            }
        )

        let provider = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "test.anthropic"
        )

        orchestrator.sendPrompt("Read README", provider: provider, apiKey: "sk-test", worktreeRoot: tempRoot.path)
        for _ in 0..<200 {
            if orchestrator.state == .idle && orchestrator.messages.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .idle)
        let savedMessages = orchestrator.messages
        #expect(savedMessages.contains { $0.role == .user && $0.content == "Read README" })
        #expect(savedMessages.contains { $0.role == .assistant && $0.content == "First turn done." })

        // Rewire live tool executor without clearing or resetting orchestrator
        orchestrator.setToolExecutor { toolCall, _ in
            ACPToolExecutionOutput(
                toolKind: .readFile,
                title: toolCall.name,
                outputSummary: "Live wired executor output",
                status: "completed"
            )
        }
        #expect(orchestrator.messages == savedMessages)
        #expect(orchestrator.state == .idle)

        orchestrator.sendPrompt("Read Package", provider: provider, apiKey: "sk-test", worktreeRoot: tempRoot.path)
        for _ in 0..<200 {
            if orchestrator.state == .idle && orchestrator.messages.contains(where: { $0.content == "Second turn done." }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(orchestrator.messages.count > savedMessages.count)
        let allToolRecords = orchestrator.messages.flatMap(\.toolCalls)
        #expect(allToolRecords.contains { $0.id == "tc_1" && $0.outputSummary == "Initial executor output" })
        #expect(allToolRecords.contains { $0.id == "tc_2" && $0.outputSummary == "Live wired executor output" })
    }

    #if os(iOS)
    @Test("ACPOrchestrator.handleOmpAgentEvent maps streaming text, tools, steers, and completion")
    @MainActor
    func acpOrchestratorHandleOmpAgentEvent() {
        let orchestrator = ACPOrchestrator()
        orchestrator.handleOmpAgentEvent(["eventType": "agent_start"])
        #expect(orchestrator.state == .running)

        orchestrator.handleOmpAgentEvent(["eventType": "assistant_start", "id": "a-1"])
        orchestrator.handleOmpAgentEvent(["eventType": "text_delta", "id": "a-1", "delta": "Hello", "text": "Hello"])
        #expect(orchestrator.messages.last?.isStreaming == true)
        #expect(orchestrator.messages.last?.content == "Hello")

        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_start",
            "toolCallId": "tc-99",
            "toolName": "git",
            "argsJSON": #"{"args":["status"]}"#,
        ])
        #expect(orchestrator.messages.last?.toolCalls.count == 1)
        #expect(orchestrator.messages.last?.toolCalls.first?.status == "running")
        #expect(orchestrator.messages.last?.toolCalls.first?.toolKind == .gitCommand)

        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_end",
            "toolCallId": "tc-99",
            "toolName": "git",
            "summary": "On branch main",
            "isError": false,
        ])
        #expect(orchestrator.messages.last?.toolCalls.first?.status == "completed")
        #expect(orchestrator.messages.last?.toolCalls.first?.outputSummary == "On branch main")

        orchestrator.handleOmpAgentEvent(["eventType": "queued_steer", "text": "Also check tests"])
        #expect(orchestrator.queuedPrompts == ["Also check tests"])

        orchestrator.handleOmpAgentEvent(["eventType": "assistant_end", "id": "a-1", "text": "Hello world"])
        #expect(orchestrator.messages.last?.isStreaming == false)
        #expect(orchestrator.messages.last?.content == "Hello world")

        orchestrator.handleOmpAgentEvent(["eventType": "agent_end"])
        #expect(orchestrator.state == .idle)
        #expect(orchestrator.queuedPrompts.isEmpty)
    }

    @Test("ACPOrchestrator.handleOmpAgentEvent handles duplicate tool_start and tool_end updates cleanly")
    @MainActor
    func acpOrchestratorDuplicateToolEvents() {
        let orchestrator = ACPOrchestrator()
        orchestrator.handleOmpAgentEvent(["eventType": "agent_start"])
        orchestrator.handleOmpAgentEvent(["eventType": "assistant_start", "id": "a-dup"])

        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_start",
            "toolCallId": "tc-dup",
            "toolName": "find",
            "argsJSON": #"{"query":"*.swift"}"#,
        ])
        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_start",
            "toolCallId": "tc-dup",
            "toolName": "find",
            "argsJSON": #"{"query":"*.swift"}"#,
        ])
        #expect(orchestrator.messages.last?.toolCalls.count == 1)
        #expect(orchestrator.messages.last?.toolCalls.first?.toolKind == .searchFiles)

        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_end",
            "toolCallId": "tc-dup",
            "toolName": "find",
            "summary": "Found 3 files",
            "isError": false,
        ])
        orchestrator.handleOmpAgentEvent([
            "eventType": "tool_end",
            "toolCallId": "tc-dup",
            "toolName": "find",
            "summary": "Found 3 files (final)",
            "isError": false,
        ])
        #expect(orchestrator.messages.last?.toolCalls.count == 1)
        #expect(orchestrator.messages.last?.toolCalls.first?.status == "completed")
        #expect(orchestrator.messages.last?.toolCalls.first?.outputSummary == "Found 3 files (final)")
    }

    @Test("ACPOrchestrator.handleOmpAgentEvent cancelled and cleared deny pending permission")
    @MainActor
    func acpOrchestratorExternalPermissionCancelledAndClearedByOmpEvents() async throws {
        let orchestrator = ACPOrchestrator()

        let cancelTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-cancel-evt",
                toolName: "write",
                argumentsJSON: #"{"path":"a.txt","content":"x"}"#,
                reason: "Confirm write"
            )
        }
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(orchestrator.pendingPermission != nil)
        orchestrator.handleOmpAgentEvent(["eventType": "cancelled"])
        #expect(await cancelTask.value == .deny)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .cancelled)

        let clearTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-clear-evt",
                toolName: "write",
                argumentsJSON: #"{"path":"b.txt","content":"y"}"#,
                reason: "Confirm write"
            )
        }
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(orchestrator.pendingPermission != nil)
        orchestrator.handleOmpAgentEvent(["eventType": "cleared"])
        #expect(await clearTask.value == .deny)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .idle)
    }
    #endif

    @Test("ACPOrchestrator.requestExternalPermission handles approval and mid-wait cancellation")
    @MainActor
    func acpOrchestratorRequestExternalPermission() async throws {
        let orchestrator = ACPOrchestrator()

        let approveTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-ext-1",
                toolName: "write",
                argumentsJSON: #"{"path":"src/app.ts","content":"hello"}"#,
                reason: "Write outside auto-approve policy"
            )
        }

        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.toolKind == .writeFile)
        #expect(orchestrator.pendingPermission?.targetPath == "src/app.ts")
        #expect(orchestrator.pendingPermission?.isDestructive == true)

        orchestrator.respondToPermission(.approveOnce)
        let approvedResponse = await approveTask.value
        #expect(approvedResponse == .approveOnce)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .running)

        let cancelTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-ext-2",
                toolName: "bash",
                argumentsJSON: #"{"command":"rm -rf tmp"}"#,
                reason: "Shell command requires confirmation"
            )
        }

        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.toolKind == .runShell)

        orchestrator.cancel()
        let cancelledResponse = await cancelTask.value
        #expect(cancelledResponse == .deny)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .cancelled)
    }

    @Test("ACPPermissionPolicy honors approveForWorktree on shell redirections and /dev/null while keeping destructive/escape guards")
    func acpPermissionPolicyShellRedirectionSessionApproval() throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-policy-redir-\(UUID().uuidString)", isDirectory: true)
        let dbDir = worktree.appendingPathComponent("protected-db", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)
        let cmdNoSpace = ACPActionDescriptor(toolKind: .runShell, commandLine: "cloc --version 2>/dev/null")
        let cmdWithSpace = ACPActionDescriptor(toolKind: .runShell, commandLine: "cloc --version 2> /dev/null")

        // Initially requires confirmation
        if case .requireUserConfirmation = policy.evaluate(cmdNoSpace, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected initial confirmation for redirection command")
        }

        // After session approval ([S]), both variants auto-approve
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktree.path)
        #expect(policy.evaluate(cmdNoSpace, worktreeRoot: worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(cmdWithSpace, worktreeRoot: worktree.path).decision == .autoApprove)

        // Destructive commands with redirection still require confirmation
        let destructive = ACPActionDescriptor(toolKind: .runShell, commandLine: "rm -rf build && echo ok > log.txt")
        let destructiveEval = policy.evaluate(destructive, worktreeRoot: worktree.path)
        #expect(destructiveEval.isDestructive == true)
        if case .requireUserConfirmation = destructiveEval.decision {
            // expected
        } else {
            Issue.record("Expected destructive rm -rf with redirection to still require confirmation")
        }

        // Path escape with redirection (spaced and unspaced) is still denied
        for escapeCmd in ["cat /etc/passwd > out.txt", "echo x >/etc/passwd", "echo x>/etc/passwd", "cat</etc/passwd"] {
            let escape = ACPActionDescriptor(toolKind: .runShell, commandLine: escapeCmd)
            if case .deny = policy.evaluate(escape, worktreeRoot: worktree.path).decision {
                // expected
            } else {
                Issue.record("Expected `\(escapeCmd)` to be denied")
            }
        }

        // Subshells / command substitutions always require confirmation even after `.runShell` session approval
        for subshellCmd in ["$(rm -rf tmp)", "`git push --force`", "echo $(git reset --hard)"] {
            let subEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: subshellCmd),
                worktreeRoot: worktree.path
            )
            if case .requireUserConfirmation = subEval.decision {
                // expected
            } else {
                Issue.record("Expected `\(subshellCmd)` to still require confirmation after .runShell approval")
            }
        }
    }

    @Test("ACPOrchestrator serializes concurrent external permissions, rechecks session approval, and cancels queued waiters")
    @MainActor
    func acpOrchestratorConcurrentExternalPermissions() async throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-conc-perm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy(protectedDBURL: worktree.appendingPathComponent("db"))
        let orchestrator = ACPOrchestrator(permissionPolicy: policy)
        let action1 = ACPActionDescriptor(toolKind: .runShell, commandLine: "cloc --version 2>/dev/null")
        let action2 = ACPActionDescriptor(toolKind: .runShell, commandLine: "find src -name '*.ts' 2> /dev/null")

        let firstTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-conc-1",
                toolName: "bash",
                argumentsJSON: #"{"command":"cloc --version 2>/dev/null"}"#,
                reason: "Redirection requires confirmation",
                recheckAutoApproved: { policy.evaluate(action1, worktreeRoot: worktree.path).decision == .autoApprove },
                onDecision: { response in
                    if response == .approveForWorktree {
                        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktree.path)
                    }
                }
            )
        }
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission && orchestrator.pendingPermission != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(orchestrator.pendingPermission?.detail.contains("cloc") == true)

        let secondTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-conc-2",
                toolName: "bash",
                argumentsJSON: #"{"command":"find src -name '*.ts' 2> /dev/null"}"#,
                reason: "Redirection requires confirmation",
                recheckAutoApproved: { policy.evaluate(action2, worktreeRoot: worktree.path).decision == .autoApprove },
                onDecision: { response in
                    if response == .approveForWorktree {
                        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktree.path)
                    }
                }
            )
        }
        try await Task.sleep(for: .milliseconds(25))

        // First prompt must still be active (never auto-denied by second request).
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.detail.contains("cloc") == true)

        orchestrator.respondToPermission(.approveForWorktree)
        #expect(await firstTask.value == .approveForWorktree)
        // Second call auto-approves via recheckAutoApproved without showing another prompt.
        #expect(await secondTask.value == .approveForWorktree)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .running)

        // Cancel while one request is active and another is queued -> both return .deny.
        let c1 = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-q-1",
                toolName: "write",
                argumentsJSON: #"{"path":"a.ts"}"#,
                reason: "Confirm write"
            )
        }
        for _ in 0..<50 {
            if orchestrator.pendingPermission?.targetPath == "a.ts" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let c2 = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-q-2",
                toolName: "write",
                argumentsJSON: #"{"path":"b.ts"}"#,
                reason: "Confirm write"
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        orchestrator.cancel()
        #expect(await c1.value == .deny)
        #expect(await c2.value == .deny)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.state == .cancelled)
    }

    @Test("ACPOrchestrator.handleOmpRuntimeTerminated transitions running turn to failed and clears streaming")
    @MainActor
    func acpOrchestratorHandleOmpRuntimeTerminated() async throws {
        let orchestrator = ACPOrchestrator()
        #if os(iOS)
        orchestrator.handleOmpAgentEvent(["eventType": "agent_start"])
        orchestrator.handleOmpAgentEvent(["eventType": "assistant_start", "id": "a-term"])
        orchestrator.handleOmpAgentEvent(["eventType": "text_delta", "id": "a-term", "delta": "Partial", "text": "Partial"])
        #expect(orchestrator.state == .running)
        #expect(orchestrator.messages.contains(where: \.isStreaming))
        #endif

        let permissionTask = Task { @MainActor in
            await orchestrator.requestExternalPermission(
                toolCallID: "tc-term-1",
                toolName: "edit",
                argumentsJSON: #"{"path":"README.md"}"#,
                reason: "Edit confirmation"
            )
        }
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        orchestrator.handleOmpRuntimeTerminated()
        let permissionResponse = await permissionTask.value
        #expect(permissionResponse == .deny)
        #expect(orchestrator.state == .failed)
        #expect(orchestrator.pendingPermission == nil)
        #expect(orchestrator.messages.allSatisfy { !$0.isStreaming })
        #expect(orchestrator.lastErrorMessage == "Oh My Pi WebContent process terminated unexpectedly. Restarting runtime…")
    }

    @Test("ACPOrchestrator.inferToolKind maps all bundled omp tool names accurately")
    func acpOrchestratorInferToolKind() {
        #expect(ACPOrchestrator.inferToolKind(from: "write") == .writeFile)
        #expect(ACPOrchestrator.inferToolKind(from: "edit") == .editFileHashline)
        #expect(ACPOrchestrator.inferToolKind(from: "grep") == .searchFiles)
        #expect(ACPOrchestrator.inferToolKind(from: "find") == .searchFiles)
        #expect(ACPOrchestrator.inferToolKind(from: "read") == .readFile)
        #expect(ACPOrchestrator.inferToolKind(from: "git") == .gitCommand)
        #expect(ACPOrchestrator.inferToolKind(from: "bash") == .runShell)
        #expect(ACPOrchestrator.inferToolKind(from: "varbor") == .runShell)
    }

    // MARK: - ShellTabCompleter

    @Test("ShellTabCompleter completes token-0 commands and subcommands")
    func shellTabCompleterCommandsAndSubcommands() {
        let cwd = FileManager.default.temporaryDirectory.path

        // Unique command completion
        let varbor = ShellTabCompleter.complete(line: "varb", cursorOffset: 4, cwd: cwd)
        #expect(varbor.replacementStart == 0)
        #expect(varbor.replacementEnd == 4)
        #expect(varbor.candidates == ["varbor"])
        #expect(varbor.commonPrefix == "varbor")
        #expect(varbor.insertedText == "varbor ")
        #expect(varbor.isUniqueMatch == true)

        // Multiple command matches share prefix
        let gMatches = ShellTabCompleter.complete(line: "g", cursorOffset: 1, cwd: cwd)
        #expect(gMatches.candidates == ["git", "grep"])
        #expect(gMatches.commonPrefix == "g")
        #expect(gMatches.isUniqueMatch == false)

        // Git subcommands
        let gitMulti = ShellTabCompleter.complete(line: "git sta", cursorOffset: 7, cwd: cwd)
        #expect(gitMulti.replacementStart == 4)
        #expect(gitMulti.replacementEnd == 7)
        #expect(gitMulti.candidates == ["stash", "status"])
        #expect(gitMulti.commonPrefix == "sta")
        #expect(gitMulti.isUniqueMatch == false)

        let gitUnique = ShellTabCompleter.complete(line: "git stat", cursorOffset: 8, cwd: cwd)
        #expect(gitUnique.candidates == ["status"])
        #expect(gitUnique.insertedText == "status ")
        #expect(gitUnique.isUniqueMatch == true)

        // Varbor subcommands
        let varborSub = ShellTabCompleter.complete(line: "varbor pa", cursorOffset: 9, cwd: cwd)
        #expect(varborSub.candidates == ["panes"])
        #expect(varborSub.insertedText == "panes ")
        #expect(varborSub.isUniqueMatch == true)

        // Omp subcommands
        let ompSub = ShellTabCompleter.complete(line: "omp t", cursorOffset: 5, cwd: cwd)
        #expect(ompSub.candidates == ["tui"])
        #expect(ompSub.insertedText == "tui ")
        #expect(ompSub.isUniqueMatch == true)

        // Pager commands (`less` and `more`)
        let lessMatch = ShellTabCompleter.complete(line: "les", cursorOffset: 3, cwd: cwd)
        #expect(lessMatch.candidates == ["less"])
        #expect(lessMatch.insertedText == "less ")
        #expect(lessMatch.isUniqueMatch == true)

        let moreMatch = ShellTabCompleter.complete(line: "mor", cursorOffset: 3, cwd: cwd)
        #expect(moreMatch.candidates == ["more"])
        #expect(moreMatch.insertedText == "more ")
        #expect(moreMatch.isUniqueMatch == true)
    }

    @Test("ShellTabCompleter completes nested paths, directories, dotfiles, escaped spaces, and missing dirs safely")
    func shellTabCompleterFilesystemAndHistory() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-shell-comp-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try Data("a".utf8).write(to: srcDir.appendingPathComponent("index.ts"))
        try Data("b".utf8).write(to: srcDir.appendingPathComponent("input.ts"))
        try Data("env".utf8).write(to: tempRoot.appendingPathComponent(".env"))
        try Data("readme".utf8).write(to: tempRoot.appendingPathComponent("README.md"))
        try Data("space".utf8).write(to: tempRoot.appendingPathComponent("my file.txt"))

        // Directory appends "/" without trailing space
        let dirMatch = ShellTabCompleter.complete(line: "cd sr", cursorOffset: 5, cwd: tempRoot.path)
        #expect(dirMatch.candidates == ["src/"])
        #expect(dirMatch.commonPrefix == "src/")
        #expect(dirMatch.insertedText == "src/")
        #expect(dirMatch.isUniqueMatch == true)

        // Nested path common prefix
        let nested = ShellTabCompleter.complete(line: "cat src/i", cursorOffset: 9, cwd: tempRoot.path)
        #expect(nested.replacementStart == 4)
        #expect(nested.replacementEnd == 9)
        #expect(nested.candidates == ["src/index.ts", "src/input.ts"])
        #expect(nested.commonPrefix == "src/in")
        #expect(nested.insertedText == "src/in")
        #expect(nested.isUniqueMatch == false)

        // Unique file adds trailing space
        let uniqueFile = ShellTabCompleter.complete(line: "cat READ", cursorOffset: 8, cwd: tempRoot.path)
        #expect(uniqueFile.candidates == ["README.md"])
        #expect(uniqueFile.insertedText == "README.md ")
        #expect(uniqueFile.isUniqueMatch == true)

        // Hidden dotfile gating
        let noDot = ShellTabCompleter.complete(line: "cat ", cursorOffset: 4, cwd: tempRoot.path)
        #expect(!noDot.candidates.contains(".env"))
        #expect(noDot.candidates.contains("README.md"))

        let withDot = ShellTabCompleter.complete(line: "cat .", cursorOffset: 5, cwd: tempRoot.path)
        #expect(withDot.candidates == [".env"])
        #expect(withDot.insertedText == ".env ")

        // Escaped space completion
        let spaceFile = ShellTabCompleter.complete(line: "cat my", cursorOffset: 6, cwd: tempRoot.path)
        #expect(spaceFile.candidates == ["my\\ file.txt"])
        #expect(spaceFile.insertedText == "my\\ file.txt ")

        // Quoted space completion (double & single quotes, plus open directory quote)
        let myDir = tempRoot.appendingPathComponent("my dir", isDirectory: true)
        try FileManager.default.createDirectory(at: myDir, withIntermediateDirectories: true)

        let dqFile = ShellTabCompleter.complete(line: "cat \"my f", cursorOffset: 9, cwd: tempRoot.path)
        #expect(dqFile.candidates == ["\"my file.txt\""])
        #expect(dqFile.insertedText == "\"my file.txt\" ")
        #expect(dqFile.replacementStart == 4)

        let sqFile = ShellTabCompleter.complete(line: "cat 'my f", cursorOffset: 9, cwd: tempRoot.path)
        #expect(sqFile.candidates == ["'my file.txt'"])
        #expect(sqFile.insertedText == "'my file.txt' ")

        let dqDir = ShellTabCompleter.complete(line: "cd \"my d", cursorOffset: 8, cwd: tempRoot.path)
        #expect(dqDir.candidates == ["\"my dir/"])
        #expect(dqDir.insertedText == "\"my dir/")

        let afterClosedQuote = ShellTabCompleter.complete(line: "cp \"my file.txt\" RE", cursorOffset: 19, cwd: tempRoot.path)
        #expect(afterClosedQuote.candidates == ["README.md"])
        #expect(afterClosedQuote.insertedText == "README.md ")
        #expect(afterClosedQuote.replacementStart == 17)

        // Fallback to path on git token-1 when explicit path prefix or unknown subcommand
        let gitPath = ShellTabCompleter.complete(line: "git ./READ", cursorOffset: 10, cwd: tempRoot.path)
        #expect(gitPath.candidates == ["./README.md"])
        #expect(gitPath.isUniqueMatch == true)

        // Unreadable/missing directory is safe
        let missing = ShellTabCompleter.complete(line: "cat nope/foo", cursorOffset: 12, cwd: tempRoot.path)
        #expect(missing.candidates.isEmpty)
        #expect(missing.commonPrefix == "")
        #expect(missing.isUniqueMatch == false)

        // History autosuggestion
        let history = ["git status", "git checkout main", "git check-ignore -v foo"]
        #expect(ShellTabCompleter.historyAutosuggestion(line: "git ch", history: history) == "eck-ignore -v foo")
        #expect(ShellTabCompleter.historyAutosuggestion(line: "git status", history: history) == nil)
        #expect(ShellTabCompleter.historyAutosuggestion(line: "", history: history) == nil)
        #expect(ShellTabCompleter.historyAutosuggestion(line: "bun", history: history) == nil)
    }
}

private actor M6MockHTTPTransport: HTTPTransport {
    enum ScriptedResponse: Sendable {
        case sse([String])
    }

    private var queue: [ScriptedResponse]

    init(responses: [ScriptedResponse]) {
        self.queue = responses
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let next = queue.isEmpty ? ScriptedResponse.sse([]) : queue.removeFirst()
        let lines: [String]
        switch next {
        case let .sse(items):
            lines = items
        }
        return (Data((lines.joined(separator: "\n\n") + "\n\n").utf8), response)
    }
}
