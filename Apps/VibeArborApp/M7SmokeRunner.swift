#if DEBUG && os(iOS)
import Foundation
import OSLog
import UIKit
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M7SmokeRunner` for automated `--auto-m7-smoke` verification.
@MainActor
struct M7SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let acpOrchestrator: ACPOrchestrator
    let ompHost: OmpWebKitHost
    let restoreProviders: @MainActor () async -> Void
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M7 Simulator smoke verification suite (`--auto-m7-smoke`).
enum M7SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m7-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    private struct MockM7LLMTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url ?? URL(string: "https://api.openai.com/v1/chat/completions")!
            let sse = """
            data: {"id":"m7-smoke","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"M7_SMOKE_USAGE_OK"},"finish_reason":null}]}

            data: {"id":"m7-smoke","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

            data: {"id":"m7-smoke","object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":200,"prompt_tokens_details":{"cached_tokens":0},"completion_tokens_details":{"reasoning_tokens":0}}}

            data: [DONE]

            """
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (Data(sse.utf8), response)
        }
    }

    private actor MockM7MCPTransport: HTTPTransport {
        private var seenAuthHeaders: [String?] = []

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            seenAuthHeaders.append(request.value(forHTTPHeaderField: "Authorization"))
            let url = request.url ?? URL(string: "https://mcp.example.com/mcp")!
            let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let payload: String
            if bodyText.contains("tools/list") {
                payload = #"{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"m7_echo","description":"Echo"}]}}"#
            } else if bodyText.contains("tools/call") {
                payload = #"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"M7_MCP_OK"}]}}"#
            } else {
                payload = #"{"jsonrpc":"2.0","id":0,"result":{}}"#
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "Mcp-Session-Id": "m7-smoke-session",
                ]
            )!
            return (Data(payload.utf8), response)
        }

        func recordedAuthHeaders() -> [String?] {
            seenAuthHeaders
        }
    }

    private actor RecordedMCPFrames {
        private var frames: [(tunnelId: String, data: String)] = []

        func append(tunnelId: String, data: String) {
            frames.append((tunnelId, data))
        }

        func all() -> [(tunnelId: String, data: String)] {
            frames
        }
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool

        init(_ initial: Bool) {
            self.value = initial
        }

        func get() -> Bool {
            lock.withLock { value }
        }

        func set(_ next: Bool) {
            lock.withLock { value = next }
        }
    }

    @MainActor
    static func runIfRequested(context: M7SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m7-smoke") else {
            return
        }

        logger.notice("Starting --auto-m7-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()
            let smokeWorktree = layout.repos.appendingPathComponent("m7-smoke-wt-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: smokeWorktree, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: smokeWorktree)
            }

            try verifyOmpRuntimeAndFont()
            try await verifyOmpHostReady(ompHost: context.ompHost)
            try await verifyVfsRoundTripAndContainment(
                ompHost: context.ompHost,
                smokeWorktree: smokeWorktree,
                protectedDBURL: layout.db
            )
            try await verifyMockedLLMTurnWithUsage(
                context: context,
                worktreeRoot: smokeWorktree.path
            )
            try await verifyMCPBridge(ompHost: context.ompHost)
            try await verifyVcsSnapshotCache(
                ompHost: context.ompHost,
                worktreeRoot: smokeWorktree.path
            )
            try await verifyLiveInteractiveModeTUIAndSlashCommands(
                context: context,
                worktreeRoot: smokeWorktree.path
            )
            try verifyReadOnlyEntitlementGate(entitlementGate: context.entitlementGate)
            await context.restoreProviders()

            context.setActiveSmokeStatus("M7_SMOKE_ALL_PASS")
            logger.notice("M7_SMOKE_ALL_PASS")
        } catch {
            await context.restoreProviders()
            let message = "M7_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - 1. OmpRuntime Strictly 3 Files + HackNFM-Regular Font

    private static func verifyOmpRuntimeAndFont() throws {
        let ompDir = Bundle.main.url(forResource: "OmpRuntime", withExtension: nil)
            ?? Bundle.main.resourceURL?.appendingPathComponent("OmpRuntime", isDirectory: true)
        guard let ompDir else {
            throw SmokeError.failed("OmpRuntime directory missing from Bundle.main")
        }

        let entries = try FileManager.default.contentsOfDirectory(atPath: ompDir.path)
            .filter { $0 != ".DS_Store" }
        let expected: Set<String> = [
            "index.html",
            "omp-ios.bundle.js",
            "pi_natives.wasm32-wasip1.wasm",
        ]
        guard entries.count == 3, Set(entries) == expected else {
            throw SmokeError.failed("OmpRuntime must contain strictly 3 files \(expected.sorted()), found: \(entries.sorted())")
        }

        for name in expected {
            let fileURL = ompDir.appendingPathComponent(name, isDirectory: false)
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                throw SmokeError.failed("OmpRuntime/\(name) is empty (0 bytes)")
            }
        }

        guard UIFont(name: "HackNFM-Regular", size: 13.5) != nil else {
            throw SmokeError.failed("UIFont(name: \"HackNFM-Regular\", size: 13.5) returned nil")
        }

        logger.notice("Check 1/8 OK: OmpRuntime strictly 3 files + HackNFM-Regular font verified")
    }

    // MARK: - 2. OmpWebKitHost Ready & shellReservedCommandNames

    @MainActor
    private static func verifyOmpHostReady(ompHost: OmpWebKitHost) async throws {
        let ready = await ompHost.waitUntilReady(timeoutSeconds: 20)
        guard ready else {
            let detail = ompHost.lastError ?? "unknown error"
            throw SmokeError.failed("ompHost.waitUntilReady(20) returned false: \(detail)")
        }

        guard let status = await ompHost.refreshStatus() else {
            throw SmokeError.failed("refreshStatus() returned nil")
        }
        guard status.ompVersion == "19.8.15",
              status.wasmLoaded,
              status.statusLineReady == true,
              (status.slashCommandCount ?? 0) >= 90
        else {
            throw SmokeError.failed(
                "Unexpected OmpRuntimeStatus: ompVersion=\(status.ompVersion) wasmLoaded=\(status.wasmLoaded) statusLineReady=\(String(describing: status.statusLineReady)) slashCommandCount=\(String(describing: status.slashCommandCount))"
            )
        }

        let reservedResult = try await ompHost.webView.callAsyncJavaScript(
            "return window.__vaOmp?.shellReservedCommandNames?.() ?? null",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        guard let reserved = reservedResult as? [String],
              reserved.contains("if"),
              reserved.contains("cd")
        else {
            throw SmokeError.failed("shellReservedCommandNames() missing expected POSIX/Bash keywords in WKWebView")
        }

        logger.notice("Check 2/8 OK: OmpWebKitHost ready (19.8.15, wasmLoaded=true, statusLineReady=true, slashCommands=\(status.slashCommandCount ?? 0), shellReservedCommandNames OK)")
    }

    // MARK: - 3. VFS 3-Layer Round-Trip & Containment

    @MainActor
    private static func verifyVfsRoundTripAndContainment(
        ompHost: OmpWebKitHost,
        smokeWorktree: URL,
        protectedDBURL: URL
    ) async throws {
        let originalRootProvider = ompHost.currentWorktreeRootProvider
        let originalRoot = originalRootProvider?() ?? "/workspace"
        ompHost.currentWorktreeRootProvider = { smokeWorktree.path }
        defer {
            ompHost.currentWorktreeRootProvider = originalRootProvider
        }

        await ompHost.rehydrateWorkspace(worktreeRoot: smokeWorktree.path)

        let probeName = "m7_smoke_probe.txt"
        let probeContent = "M7_VFS_ROUNDTRIP_OK\n"
        let writeOK = try await ompHost.webView.callAsyncJavaScript(
            """
            const vfs = window.__vaOmpVfs?.vfsStore;
            if (!vfs) return { ok: false, error: "vfsStore missing" };
            vfs.writeFileSync("/workspace/" + name, content, "utf8");
            return { ok: true };
            """,
            arguments: ["name": probeName, "content": probeContent],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        guard writeOK?["ok"] as? Bool == true else {
            throw SmokeError.failed("JS vfsStore.writeFileSync failed: \(writeOK?["error"] ?? "unknown")")
        }

        await ompHost.flushVfsWrites()

        let persistedURL = smokeWorktree.appendingPathComponent(probeName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: persistedURL.path),
              let diskText = try? String(contentsOf: persistedURL, encoding: .utf8),
              diskText == probeContent
        else {
            throw SmokeError.failed("VFS write did not persist to real disk at \(persistedURL.path)")
        }

        // Verify traversal (../) and VibeArborInternal.noindex/db/ rejection (EACCES)
        let traversalReply = await ompHost.vfsBridge.handleAsyncOp(
            [
                "op": "write",
                "path": "../m7_traversal_escape.txt",
                "contentBase64": Data("blocked".utf8).base64EncodedString(),
            ],
            worktreeRoot: smokeWorktree.path,
            canMutateWorktree: true
        )
        guard traversalReply["ok"] as? Bool == false,
              traversalReply["code"] as? String == "EACCES",
              traversalReply["denied"] as? Bool == true
        else {
            throw SmokeError.failed("Expected EACCES for traversal write, got: \(traversalReply)")
        }

        let dbTargetPath = protectedDBURL.appendingPathComponent("m7_db_escape.sqlite").path
        let dbReply = await ompHost.vfsBridge.handleAsyncOp(
            [
                "op": "write",
                "path": dbTargetPath,
                "contentBase64": Data("blocked".utf8).base64EncodedString(),
            ],
            worktreeRoot: smokeWorktree.path,
            canMutateWorktree: true
        )
        guard dbReply["ok"] as? Bool == false,
              dbReply["code"] as? String == "EACCES",
              dbReply["denied"] as? Bool == true
        else {
            throw SmokeError.failed("Expected EACCES for VibeArborInternal.noindex/db write, got: \(dbReply)")
        }

        // Also confirm sync Layer 2 GET rejects traversal (../) and protected DB path with 403.
        let encodedTraversal = OmpVfsBridge.base64URLEncode(Data("../m7_traversal_escape.txt".utf8))
        let syncTraversal = ompHost.vfsBridge.handleSyncGet(
            op: "read",
            encodedPath: encodedTraversal,
            worktreeRoot: smokeWorktree.path
        )
        guard syncTraversal.status == 403 else {
            throw SmokeError.failed("Expected 403 for sync traversal read, got HTTP \(syncTraversal.status)")
        }

        let encodedDBPath = OmpVfsBridge.base64URLEncode(Data(dbTargetPath.utf8))
        let syncDB = ompHost.vfsBridge.handleSyncGet(
            op: "read",
            encodedPath: encodedDBPath,
            worktreeRoot: smokeWorktree.path
        )
        guard syncDB.status == 403 else {
            throw SmokeError.failed("Expected 403 for sync VibeArborInternal.noindex/db read, got HTTP \(syncDB.status)")
        }

        // Clean up probe file via VFS + disk and restore original workspace hydration
        _ = try? await ompHost.webView.callAsyncJavaScript(
            """
            try { window.__vaOmpVfs?.vfsStore?.unlinkSync("/workspace/" + name); } catch {}
            """,
            arguments: ["name": probeName],
            in: nil,
            contentWorld: .page
        )
        await ompHost.flushVfsWrites()
        try? FileManager.default.removeItem(at: persistedURL)
        ompHost.currentWorktreeRootProvider = originalRootProvider
        await ompHost.rehydrateWorkspace(worktreeRoot: originalRoot)

        logger.notice("Check 3/8 OK: VFS 3-layer round-trip + traversal & DB EACCES containment verified")
    }

    // MARK: - 4. Mocked LLM Turn Emitting Real LLMUsageSnapshot

    @MainActor
    private static func verifyMockedLLMTurnWithUsage(
        context: M7SmokeContext,
        worktreeRoot: String
    ) async throws {
        let ompHost = context.ompHost
        let orchestrator = context.acpOrchestrator

        let originalClient = ompHost.llmClient
        let originalResolver = ompHost.providerResolver
        let originalHostConsentChecker = ompHost.cloudConsentChecker
        let originalOrchestratorConsentChecker = orchestrator.cloudConsentChecker
        defer {
            ompHost.llmClient = originalClient
            ompHost.providerResolver = originalResolver
            ompHost.cloudConsentChecker = originalHostConsentChecker
            orchestrator.cloudConsentChecker = originalOrchestratorConsentChecker
        }

        let mockProvider = LLMProviderConfig(
            kind: .openAI,
            displayName: "M7 Smoke OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "app.vibearbor.smoke.m7"
        )
        ompHost.llmClient = UnifiedLLMClient(transport: MockM7LLMTransport())
        ompHost.providerResolver = { _ in (mockProvider, "sk-m7-smoke") }
        ompHost.cloudConsentChecker = { _ in true }
        orchestrator.cloudConsentChecker = { _ in true }

        await ompHost.syncProviders(
            [[
                "id": mockProvider.id.uuidString,
                "kind": mockProvider.kind.rawValue,
                "displayName": mockProvider.displayName,
                "baseURL": mockProvider.baseURL,
                "defaultModel": mockProvider.defaultModel,
                "models": ["gpt-5"],
                "isLANEndpoint": false,
                "hasKey": true,
            ]],
            selectedProviderID: mockProvider.id.uuidString
        )

        orchestrator.mode = .terminalTUI
        orchestrator.clearConversation()
        await ompHost.clear()

        orchestrator.sendPrompt(
            "Respond with M7_SMOKE_USAGE_OK",
            provider: mockProvider,
            apiKey: "sk-m7-smoke",
            worktreeRoot: worktreeRoot
        )

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let done = orchestrator.state != .running && orchestrator.state != .waitingPermission
            let hasResponse = orchestrator.messages.contains {
                $0.role == .assistant && $0.content.contains("M7_SMOKE_USAGE_OK") && !$0.isStreaming
            }
            if done && hasResponse {
                break
            }
            if orchestrator.state == .failed {
                throw SmokeError.failed("Mocked Agent turn failed: \(orchestrator.lastErrorMessage ?? "unknown")")
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        guard let usage = orchestrator.lastUsage,
              usage.inputTokens > 0,
              usage.outputTokens > 0,
              orchestrator.sessionTotalCostUsd > 0
        else {
            throw SmokeError.failed(
                "Expected LLMUsageSnapshot with inputTokens>0, outputTokens>0, sessionTotalCostUsd>0; got lastUsage=\(String(describing: orchestrator.lastUsage)) totalCost=\(orchestrator.sessionTotalCostUsd)"
            )
        }

        // Also verify orchestrator state is preserved across sidebar switch while populated.
        let countBeforeSwitch = orchestrator.messages.count
        context.setSelectedSection(.changes)
        try? await Task.sleep(for: .milliseconds(120))
        context.setSelectedSection(.agent)
        try? await Task.sleep(for: .milliseconds(120))
        guard orchestrator.messages.count == countBeforeSwitch, countBeforeSwitch > 0 else {
            throw SmokeError.failed("Agent messages lost across sidebar switch (before=\(countBeforeSwitch), after=\(orchestrator.messages.count))")
        }

        orchestrator.clearConversation()
        await ompHost.clear()
        await context.restoreProviders()

        logger.notice("Check 4/8 OK: Mocked LLM turn emitted LLMUsageSnapshot (in=\(usage.inputTokens), out=\(usage.outputTokens), totalCostUsd=\(orchestrator.sessionTotalCostUsd)) & agent state preserved")
    }

    // MARK: - 5. MCP Bridge Check (stdio rejected, Streamable HTTP + gated tools/call, zero Keychain leaks)

    @MainActor
    private static func verifyMCPBridge(ompHost: OmpWebKitHost) async throws {
        let keychain = InMemoryKeychainStore()
        let mcpSecret = "m7-secret-mcp-token-xyz"
        try keychain.setData(
            Data("Bearer \(mcpSecret)".utf8),
            forTag: "app.vibearbor.mcp.srv1.Authorization",
            requireBiometrics: false
        )

        let transport = MockM7MCPTransport()
        let recorded = RecordedMCPFrames()
        let allowPermission = FlagBox(true)

        let client = OmpMCPClient(
            keychain: keychain,
            transport: transport,
            canExecute: { true },
            permissionChecker: { _, _, _ in allowPermission.get() },
            onData: { tunnelId, data in
                await recorded.append(tunnelId: tunnelId, data: data)
            }
        )

        // 1. stdio must be rejected with exact message
        let stdioOutcome = await client.resolve(serverId: "local-stdio", spec: MCPServerSpec(transport: "stdio"))
        guard !stdioOutcome.ok,
              stdioOutcome.error == OmpMCPClient.stdioUnavailableMessage
        else {
            throw SmokeError.failed("Expected stdio rejection message, got: \(String(describing: stdioOutcome.error))")
        }

        // 2. Streamable HTTP resolve + attach + tools/list + gated tools/call
        let httpResolve = await client.resolve(
            serverId: "srv1",
            spec: MCPServerSpec(
                transport: "streamable-http",
                url: "https://mcp.example.com/mcp",
                headerKeychainTags: ["Authorization": "app.vibearbor.mcp.srv1.Authorization"]
            )
        )
        guard httpResolve.ok else {
            throw SmokeError.failed("Streamable HTTP MCP resolve failed: \(httpResolve.error ?? "unknown")")
        }

        let attachOutcome = await client.attach(serverId: "srv1", tunnelId: "t-m7")
        guard attachOutcome.ok else {
            throw SmokeError.failed("Streamable HTTP MCP attach failed: \(attachOutcome.error ?? "unknown")")
        }

        let listOutcome = await client.send(tunnelId: "t-m7", data: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        guard listOutcome.ok else {
            throw SmokeError.failed("MCP tools/list failed: \(listOutcome.error ?? "unknown")")
        }

        let callOutcome = await client.send(
            tunnelId: "t-m7",
            data: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"m7_echo","arguments":{}}}"#
        )
        guard callOutcome.ok else {
            throw SmokeError.failed("MCP tools/call failed: \(callOutcome.error ?? "unknown")")
        }

        // Verify gating denies tools/call when permissionChecker returns false
        allowPermission.set(false)
        _ = await client.send(
            tunnelId: "t-m7",
            data: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"m7_echo","arguments":{}}}"#
        )

        let frames = await recorded.all()
        guard frames.contains(where: { $0.data.contains("m7_echo") }),
              frames.contains(where: { $0.data.contains("M7_MCP_OK") }),
              frames.contains(where: { $0.data.contains(#""id":3"#) && $0.data.contains("error") })
        else {
            throw SmokeError.failed("Missing expected MCP frames (list, call, gated error)")
        }

        let authHeaders = await transport.recordedAuthHeaders()
        guard authHeaders.allSatisfy({ $0 == "Bearer \(mcpSecret)" }), authHeaders.count == 2 else {
            throw SmokeError.failed("Expected Swift Keychain header injected on 2 HTTP calls only (blocked call must not hit transport)")
        }

        // Verify zero raw Keychain secrets in JS runtime memory
        let jsProviders = try await ompHost.webView.callAsyncJavaScript(
            "return JSON.stringify(window.__vaOmp?.getProviders?.() ?? [])",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String ?? ""
        guard !jsProviders.contains(mcpSecret), !jsProviders.contains("sk-m7-smoke") else {
            throw SmokeError.failed("Raw Keychain secret leaked into JS runtime")
        }

        await client.cancelAll()
        logger.notice("Check 5/8 OK: OmpMCPClient stdio rejection, Streamable HTTP tools/list + gated tools/call, zero Keychain leaks verified")
    }

    // MARK: - 6. OmpVcsSnapshotCache Snapshot Retrieval

    @MainActor
    private static func verifyVcsSnapshotCache(
        ompHost: OmpWebKitHost,
        worktreeRoot: String
    ) async throws {
        let sample = OmpVcsSnapshot(
            repoRoot: worktreeRoot,
            branch: "feat/m7-4-smoke",
            headShortSha: "deadbee",
            dirtyCount: 2,
            stagedCount: 1,
            ahead: 0,
            behind: 0
        )
        ompHost.vcsSnapshotCache.store(sample, for: worktreeRoot)
        guard let cached = ompHost.vcsSnapshotCache.snapshot(for: worktreeRoot),
              cached.branch == "feat/m7-4-smoke",
              ompHost.vcsSnapshotCache.snapshotJSONData(for: worktreeRoot) != nil
        else {
            throw SmokeError.failed("OmpVcsSnapshotCache failed to store/retrieve snapshot for \(worktreeRoot)")
        }

        await ompHost.pushVcsSnapshot(cached)
        let jsSnap = try await ompHost.webView.callAsyncJavaScript(
            "return window.__vaOmp?.getVcsSnapshot?.(root) ?? null",
            arguments: ["root": worktreeRoot],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        guard jsSnap?["branch"] as? String == "feat/m7-4-smoke" else {
            throw SmokeError.failed("JS getVcsSnapshot did not reflect pushed snapshot: \(String(describing: jsSnap))")
        }
        ompHost.vcsSnapshotCache.invalidate(for: worktreeRoot)

        logger.notice("Check 6/8 OK: OmpVcsSnapshotCache snapshot retrieval & statusline sync verified")
    }

    // MARK: - 7. Live InteractiveMode TUI, ApprovalDialog ↓+Enter, Slash Commands, /exit

    @MainActor
    private static func verifyLiveInteractiveModeTUIAndSlashCommands(
        context: M7SmokeContext,
        worktreeRoot: String
    ) async throws {
        let ompHost = context.ompHost
        let errorBeforeTUI = ompHost.lastError

        context.setSelectedSection(.agent)
        context.acpOrchestrator.mode = .terminalTUI

        var tuiRunning = false
        for _ in 0..<40 {
            if let status = await ompHost.refreshStatus(), status.tuiRunning {
                tuiRunning = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard tuiRunning else {
            throw SmokeError.failed("InteractiveMode TUI did not reach tuiRunning=true within 4s")
        }

        // Keystroke input verification
        await ompHost.sendTUIInput("hello")
        var draftMatched = false
        var lastDraft = ""
        for _ in 0..<15 {
            let draft = await ompHost.tuiDraftText()
            lastDraft = draft
            if draft == "hello" {
                draftMatched = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        await ompHost.sendTUIInput("\u{15}")
        guard draftMatched else {
            throw SmokeError.failed("TUI draft did not receive 'hello' (got '\(lastDraft)')")
        }

        // Verify ApprovalDialog accepts ↓ + Enter approval
        let originalReplyHandler = ompHost.onTUIPermissionReply
        var capturedDecision: String?
        ompHost.onTUIPermissionReply = { decision in
            capturedDecision = decision
            originalReplyHandler?(decision)
        }
        defer {
            ompHost.onTUIPermissionReply = originalReplyHandler
        }

        await ompHost.setPermissionState("bash: m7 smoke approval check")
        try? await Task.sleep(for: .milliseconds(60))
        await ompHost.sendTUIInput("\u{1B}[B")
        try? await Task.sleep(for: .milliseconds(40))
        await ompHost.sendTUIInput("\r")
        for _ in 0..<15 where capturedDecision == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard capturedDecision == "allowSession" else {
            await ompHost.setPermissionState(nil)
            throw SmokeError.failed("ApprovalDialog ↓+Enter expected 'allowSession', got '\(capturedDecision ?? "nil")'")
        }

        // Exercise slash commands cleanly without JS errors
        let commands = ["/help", "/stats", "/usage", "/model", "/mcp", "/agents", "/compact", "/skills"]
        for cmd in commands {
            await ompHost.sendTUIInput("\(cmd)\r")
            try? await Task.sleep(for: .milliseconds(120))
            await ompHost.sendTUIInput("\u{1B}")
            try? await Task.sleep(for: .milliseconds(150))
        }

        // Dismiss any remaining overlay/popup and clear stray composer text before /exit
        await ompHost.sendTUIInput("\u{1B}")
        try? await Task.sleep(for: .milliseconds(200))
        await ompHost.sendTUIInput("\u{1B}")
        try? await Task.sleep(for: .milliseconds(200))
        await ompHost.sendTUIInput("\u{15}")
        try? await Task.sleep(for: .milliseconds(80))

        // Clean exit via /exit
        await ompHost.sendTUIInput("/exit\r")
        var exited = false
        for _ in 0..<25 {
            if let status = await ompHost.refreshStatus(), !status.tuiRunning {
                exited = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard exited else {
            let debugState = (try? await ompHost.webView.callAsyncJavaScript(
                "return window.__vaOmp?.getTUIDebugState?.() ?? null",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )) as? [String: Any]
            let draft: String
            if let debugDraft = debugState?["draft"] as? String {
                draft = debugDraft
            } else {
                draft = await ompHost.tuiDraftText()
            }
            let composerFocused = debugState?["composerFocused"].map { "\($0)" } ?? "unknown"
            await ompHost.stopTUI()
            throw SmokeError.failed("/exit did not stop TUI cleanly (composerFocused=\(composerFocused), draft='\(draft)')")
        }

        guard ompHost.lastError == errorBeforeTUI else {
            throw SmokeError.failed("JS runtime error observed during TUI/slash commands: \(ompHost.lastError ?? "unknown")")
        }

        logger.notice("Check 7/8 OK: InteractiveMode TUI keystrokes, ApprovalDialog ↓+Enter, slash commands, /exit verified")
    }

    // MARK: - 8. Read-Only Entitlement Gate

    @MainActor
    private static func verifyReadOnlyEntitlementGate(entitlementGate: EntitlementGate) throws {
        entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
        defer {
            entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        }
        guard entitlementGate.isReadOnly,
              !entitlementGate.canExecute,
              !entitlementGate.canMutate
        else {
            throw SmokeError.failed(
                "Expected Read-Only gate when expired (isReadOnly=\(entitlementGate.isReadOnly), canExecute=\(entitlementGate.canExecute), canMutate=\(entitlementGate.canMutate))"
            )
        }

        logger.notice("Check 8/8 OK: Read-Only entitlement gate verified")
    }
}
#endif
