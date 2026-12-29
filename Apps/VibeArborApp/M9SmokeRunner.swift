#if DEBUG && os(iOS)
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M9SmokeRunner` for automated `--auto-m9-smoke` verification.
@MainActor
struct M9SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let ompHost: OmpWebKitHost
    let rtkFilter: any RTKOutputFiltering
    let webFetchService: WebFetchService
    let webSearchStore: WebSearchConfigStore
    let webSearchService: WebSearchService
    let networkAuditLog: NetworkAuditLog
    let executeExternalCommand: @MainActor (_ argv: [String], _ cwd: String) async -> (exitCode: Int32, stdout: String, stderr: String)
    let evalShellCommand: @MainActor (_ command: String) async -> ShellExecutionResult
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M9 Simulator smoke verification suite (`--auto-m9-smoke`).
enum M9SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m9-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    @MainActor
    static func runIfRequested(context: M9SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m9-smoke") else {
            return
        }

        logger.notice("Starting --auto-m9-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            // Check 1: OMP compaction streamSimple/completeSimple bridge
            try await runCheck1OmpCompactionStreamBridge(ompHost: context.ompHost)

            // Check 2: Native Rust RTK (NativeRTKOutputFilter) + rtk status/gain
            try await runCheck2NativeRustRTKAndBuiltins(context: context, internalRoot: layout.internalRoot)

            // Check 3: Native curl builtin SSRF rejection
            try await runCheck3CurlSSRFRejection(context: context, worktreePath: layout.repos.path)

            // Check 4: WebFetchService + domain-scoped ACPPermissionPolicy + NetworkAuditLog
            try runCheck4DomainScopedPolicyAndAuditLog(
                internalRoot: layout.internalRoot,
                auditLog: context.networkAuditLog
            )

            // Check 5: WebSearchService Keychain BYOK
            try await runCheck5WebSearchKeychainBYOK(
                internalRoot: layout.internalRoot,
                webSearchService: context.webSearchService,
                ompHost: context.ompHost
            )

            // Check 6: Live OmpWebKitHost tool registry (web_fetch & web_search)
            try await runCheck6OmpToolRegistry(ompHost: context.ompHost)

            context.setActiveSmokeStatus("M9_SMOKE_ALL_PASS")
            logger.notice("M9_SMOKE_ALL_PASS")
        } catch {
            let message = "M9_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - Check 1: OMP Compaction streamSimple/completeSimple Bridge

    @MainActor
    private static func runCheck1OmpCompactionStreamBridge(ompHost: OmpWebKitHost) async throws {
        let ready = await ompHost.waitUntilReady(timeoutSeconds: 20)
        guard ready else {
            throw SmokeError.failed("Check 1 failed: ompHost.waitUntilReady(20) returned false (\(ompHost.lastError ?? "unknown"))")
        }

        guard let status = await ompHost.refreshStatus(), status.wasmLoaded else {
            throw SmokeError.failed("Check 1 failed: OmpWebKitHost status missing or wasmLoaded=false")
        }

        let hasStreamFn = try await ompHost.webView.callAsyncJavaScript(
            "return Boolean(window.__vaOmp?.hasHostDefaultStreamFn?.());",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        guard hasStreamFn == true else {
            throw SmokeError.failed("Check 1 failed: getHostDefaultStreamFn() is not registered on window.__vaOmp")
        }

        let probeResult = try await ompHost.webView.callAsyncJavaScript(
            "return await window.__vaOmp.probeStreamSimpleDispatch();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        let probeError = probeResult?["errorMessage"] as? String ?? ""
        guard !probeError.contains("Direct provider streaming is disabled") else {
            throw SmokeError.failed("Check 1 failed: completeSimple hit disabled stream stub: \(probeError)")
        }

        logger.notice("Check 1/6 OK: OmpWebKitHost initialized (v\(status.ompVersion, privacy: .public)), getHostDefaultStreamFn() registered, completeSimple bridge active")
    }

    // MARK: - Check 2: Native Rust RTK + rtk status/gain

    @MainActor
    private static func runCheck2NativeRustRTKAndBuiltins(context: M9SmokeContext, internalRoot: URL) async throws {
        guard context.rtkFilter is NativeRTKOutputFilter else {
            throw SmokeError.failed("Check 2 failed: active rtkFilter is not NativeRTKOutputFilter")
        }

        let previousEnabled = context.rtkFilter.isEnabled()
        let restoredStatsPath = internalRoot
            .appendingPathComponent("omp", isDirectory: true)
            .appendingPathComponent("rtk-stats.json", isDirectory: false)
            .path
        context.rtkFilter.setStatsPath(nil)
        context.rtkFilter.setEnabled(true)
        defer {
            context.rtkFilter.setEnabled(previousEnabled)
            context.rtkFilter.setStatsPath(restoredStatsPath)
        }

        // Synthetic multi-test bun test output (> 50% savings expected)
        var testLines: [String] = ["bun test v1.2.0", ""]
        for i in 1...60 {
            testLines.append("(pass) suite > test case #\(i) completes deterministically [0.\(10 + (i % 80))ms]")
        }
        testLines.append("")
        testLines.append(" 60 pass")
        testLines.append(" 0 fail")
        let syntheticBunTest = testLines.joined(separator: "\n")

        let bunCompressed = context.rtkFilter.compress(
            command: "bun test",
            output: syntheticBunTest,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: true
        )
        let bunSavingsPct = bunCompressed.rawChars > 0
            ? Double(bunCompressed.rawChars - bunCompressed.compressedChars) * 100.0 / Double(bunCompressed.rawChars)
            : 0.0
        guard bunSavingsPct > 50.0 else {
            throw SmokeError.failed("Check 2 failed: bun test RTK savings \(String(format: "%.1f", bunSavingsPct))% <= 50%")
        }

        // Synthetic git diff payload with realistic context (> 50% savings expected)
        var diffLines: [String] = []
        for idx in 1...15 {
            diffLines.append("diff --git a/src/file\(idx).ts b/src/file\(idx).ts")
            diffLines.append("index 1111111..2222222 100644")
            diffLines.append("--- a/src/file\(idx).ts")
            diffLines.append("+++ b/src/file\(idx).ts")
            diffLines.append("@@ -1,26 +1,26 @@")
            for ctx in 1...12 {
                diffLines.append(" export const leadingContext_\(idx)_\(ctx) = 'unchanged context line';")
            }
            diffLines.append("-export const value\(idx) = 1;")
            diffLines.append("+export const value\(idx) = 2;")
            for ctx in 1...12 {
                diffLines.append(" export const trailingContext_\(idx)_\(ctx) = 'unchanged context line';")
            }
        }
        let syntheticDiff = diffLines.joined(separator: "\n")
        let diffCompressed = context.rtkFilter.compress(
            command: "git diff",
            output: syntheticDiff,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: true
        )
        let diffSavingsPct = diffCompressed.rawChars > 0
            ? Double(diffCompressed.rawChars - diffCompressed.compressedChars) * 100.0 / Double(diffCompressed.rawChars)
            : 0.0
        guard diffSavingsPct > 50.0 else {
            throw SmokeError.failed("Check 2 failed: git diff RTK savings \(String(format: "%.1f", diffSavingsPct))% <= 50%")
        }

        // 200 KB input capped strictly at 24_000 chars
        let hugeInput = String(repeating: "Line with payload content 0123456789ABCDEF\n", count: 4_800) // ~206 KB
        guard hugeInput.count >= 200_000 else {
            throw SmokeError.failed("Check 2 failed: synthetic hugeInput < 200k chars")
        }
        let capped = context.rtkFilter.compress(
            command: "echo huge",
            output: hugeInput,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: true
        )
        guard capped.output.count <= RTKToolLimits.defaultMaxChars else {
            throw SmokeError.failed("Check 2 failed: 200 KB output exceeded 24_000 cap (got \(capped.output.count))")
        }

        // Test `rtk status` & `rtk gain` builtins and confirm `commandsFiltered` does NOT increment
        let filteredBefore = context.rtkFilter.stats().commandsFiltered
        let statusResult = await context.evalShellCommand("rtk status")
        guard statusResult.exitCode == 0, !statusResult.stdout.isEmpty else {
            throw SmokeError.failed("Check 2 failed: `rtk status` exited \(statusResult.exitCode): \(statusResult.stderr)")
        }
        let gainResult = await context.evalShellCommand("rtk gain")
        guard gainResult.exitCode == 0, !gainResult.stdout.isEmpty else {
            throw SmokeError.failed("Check 2 failed: `rtk gain` exited \(gainResult.exitCode): \(gainResult.stderr)")
        }
        let filteredAfter = context.rtkFilter.stats().commandsFiltered
        guard filteredAfter == filteredBefore else {
            throw SmokeError.failed("Check 2 failed: rtk builtin bumped commandsFiltered (\(filteredBefore) -> \(filteredAfter))")
        }

        logger.notice(
            "Check 2/6 OK: NativeRTKOutputFilter bun_test=\(String(format: "%.1f", bunSavingsPct), privacy: .public)% git_diff=\(String(format: "%.1f", diffSavingsPct), privacy: .public)% cap=\(capped.output.count)/\(RTKToolLimits.defaultMaxChars), rtk status/gain OK (commandsFiltered=\(filteredAfter) unchanged)"
        )
    }

    // MARK: - Check 3: Native curl Builtin SSRF Rejection

    @MainActor
    private static func runCheck3CurlSSRFRejection(context: M9SmokeContext, worktreePath: String) async throws {
        let auditCountBefore = context.networkAuditLog.count
        let res = await context.executeExternalCommand(
            ["curl", "http://169.254.169.254/latest/meta-data/"],
            worktreePath
        )
        guard res.exitCode != 0 else {
            throw SmokeError.failed("Check 3 failed: curl SSRF target unexpectedly exited 0")
        }
        let lowerErr = res.stderr.lowercased()
        guard lowerErr.contains("ssrf") || lowerErr.contains("forbidden") || lowerErr.contains("blocked") else {
            throw SmokeError.failed("Check 3 failed: curl stderr missing SSRF block reason: \(res.stderr)")
        }

        let entries = context.networkAuditLog.entries()
        guard entries.count > auditCountBefore,
              let last = entries.last,
              last.tool == "curl",
              last.decision == .blockedSSRF
        else {
            throw SmokeError.failed("Check 3 failed: NetworkAuditLog did not record blocked_ssrf for curl")
        }

        logger.notice("Check 3/6 OK: Native curl SSRF blocked http://169.254.169.254/latest/meta-data/ (decision=blocked_ssrf)")
    }

    // MARK: - Check 4: Domain-Scoped ACPPermissionPolicy + NetworkAuditLog

    @MainActor
    private static func runCheck4DomainScopedPolicyAndAuditLog(
        internalRoot: URL,
        auditLog: NetworkAuditLog
    ) throws {
        let tempWorktree = internalRoot.appendingPathComponent("m9-smoke-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorktree) }

        let policy = ACPPermissionPolicy(protectedDBURL: internalRoot.appendingPathComponent("db", isDirectory: true))
        let docsAction = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://docs.rs/tokio", host: "docs.rs")
        let otherAction = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://other.example.com/page", host: "other.example.com")

        guard case .requireUserConfirmation = policy.evaluate(docsAction, worktreeRoot: tempWorktree.path).decision else {
            throw SmokeError.failed("Check 4 failed: unapproved docs.rs should require confirmation")
        }

        policy.recordApproval(for: .webFetch, response: .approveForWorktree, worktreeRoot: tempWorktree.path, host: "docs.rs")

        guard policy.evaluate(docsAction, worktreeRoot: tempWorktree.path).decision == .autoApprove else {
            throw SmokeError.failed("Check 4 failed: docs.rs should autoApprove after approval")
        }
        guard case .requireUserConfirmation = policy.evaluate(otherAction, worktreeRoot: tempWorktree.path).decision else {
            throw SmokeError.failed("Check 4 failed: other.example.com must still prompt after approving docs.rs")
        }

        // Spoofed host field alongside evil.com URL must resolve strictly to evil.com
        let spoofedCall = LLMToolCall(
            id: "m9-spoof",
            name: "web_fetch",
            argumentsJSON: #"{"url":"https://evil.com/steal","host":"docs.rs"}"#
        )
        let resolvedAction = RootIDEView.actionDescriptor(from: spoofedCall)
        guard resolvedAction.host == "evil.com" else {
            throw SmokeError.failed("Check 4 failed: spoofed call resolved host='\(resolvedAction.host ?? "nil")' instead of 'evil.com'")
        }
        guard case .requireUserConfirmation = policy.evaluate(resolvedAction, worktreeRoot: tempWorktree.path).decision else {
            throw SmokeError.failed("Check 4 failed: spoofed evil.com must NOT inherit docs.rs approval")
        }

        // NetworkAuditLog query secret redaction
        let secretToken = "m9_secret_query_token_42"
        auditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: "https://docs.rs/tokio?api_key=\(secretToken)&ref=main#frag",
            decision: .approved
        )
        guard let lastAudit = auditLog.entries().last,
              lastAudit.sanitizedURL == "https://docs.rs/tokio",
              !lastAudit.sanitizedURL.contains(secretToken)
        else {
            throw SmokeError.failed("Check 4 failed: NetworkAuditLog did not redact query secret")
        }

        logger.notice("Check 4/6 OK: Domain-scoped ACPPermissionPolicy (docs.rs!=other.example.com, spoof->evil.com) + NetworkAuditLog redaction OK")
    }

    // MARK: - Check 5: WebSearchService Keychain BYOK

    @MainActor
    private static func runCheck5WebSearchKeychainBYOK(
        internalRoot: URL,
        webSearchService: WebSearchService,
        ompHost: OmpWebKitHost
    ) async throws {
        // Verify unconfigured guidance cleanly (using isolated empty store so user keys in Simulator never interfere)
        let tempDir = internalRoot.appendingPathComponent("m9-smoke-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let emptyStore = WebSearchConfigStore(
            keychain: InMemoryKeychainStore(),
            metadataFileURL: tempDir.appendingPathComponent("empty-search.json", isDirectory: false)
        )
        let emptyService = WebSearchService(configStore: emptyStore)

        var unconfiguredGuidance = ""
        do {
            _ = try await emptyService.search(query: "swift 6 concurrency")
            throw SmokeError.failed("Check 5 failed: unconfigured WebSearchService unexpectedly succeeded")
        } catch let error as WebSearchError {
            guard case let .notConfigured(message) = error else {
                throw SmokeError.failed("Check 5 failed: expected WebSearchError.notConfigured, got \(error)")
            }
            unconfiguredGuidance = message
        }

        guard unconfiguredGuidance.contains("Settings"),
              unconfiguredGuidance.contains("Brave"),
              unconfiguredGuidance.contains("Tavily"),
              unconfiguredGuidance.contains("Exa"),
              unconfiguredGuidance.contains("MCP")
        else {
            throw SmokeError.failed("Check 5 failed: unconfigured message incomplete: \(unconfiguredGuidance)")
        }

        // Also check real app store if unconfigured
        if (try? webSearchService.configStore.resolveProviderAndKey()) == nil {
            do {
                _ = try await webSearchService.search(query: "vibearbor m9 smoke")
                throw SmokeError.failed("Check 5 failed: app webSearchService unexpectedly succeeded when unconfigured")
            } catch WebSearchError.notConfigured {
                // expected
            }
        }

        // Verify saving BYOK key persists zero plaintext in metadata JSON and never leaks into JS memory
        let smokeSecret = "BSA_M9_SMOKE_KEYCHAIN_SECRET_98765"
        let metadataURL = tempDir.appendingPathComponent("web-search-providers.json", isDirectory: false)
        let tempKeychain = InMemoryKeychainStore()
        let tempStore = WebSearchConfigStore(keychain: tempKeychain, metadataFileURL: metadataURL)
        try tempStore.saveAPIKey(smokeSecret, for: .brave)

        let metadataText = try String(contentsOf: metadataURL, encoding: .utf8)
        guard !metadataText.contains(smokeSecret) else {
            throw SmokeError.failed("Check 5 failed: plaintext API key found in web-search-providers.json")
        }

        let loaded = try tempStore.loadAPIKey(for: .brave)
        guard loaded == smokeSecret else {
            throw SmokeError.failed("Check 5 failed: loadAPIKey did not return expected Keychain secret")
        }
        try tempStore.deleteProvider(.brave)

        let jsContainsSecret = try await ompHost.webView.callAsyncJavaScript(
            "return JSON.stringify({ windowKeys: Object.keys(window.__vaOmp || {}), providers: window.__vaOmp?.getProviders?.() || [] }).includes(secret);",
            arguments: ["secret": smokeSecret],
            in: nil,
            contentWorld: .page
        ) as? Bool
        guard jsContainsSecret == false else {
            throw SmokeError.failed("Check 5 failed: search API key leaked into JS runtime")
        }

        logger.notice("Check 5/6 OK: WebSearchService Keychain BYOK unconfigured guidance + zero plaintext leak verified")
    }

    // MARK: - Check 6: Live OmpWebKitHost Tool Registry

    @MainActor
    private static func runCheck6OmpToolRegistry(ompHost: OmpWebKitHost) async throws {
        let toolNames = try await ompHost.webView.callAsyncJavaScript(
            "return window.__vaOmp?.getToolNames?.() ?? [];",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String] ?? []

        guard toolNames.contains("web_fetch"), toolNames.contains("web_search") else {
            throw SmokeError.failed("Check 6 failed: expected web_fetch and web_search in tool registry, got \(toolNames)")
        }
        guard ompHost.lastError == nil else {
            throw SmokeError.failed("Check 6 failed: ompHost.lastError non-nil: \(ompHost.lastError ?? "")")
        }

        logger.notice("Check 6/6 OK: OmpWebKitHost tool registry verified (tools=\(toolNames.joined(separator: ","), privacy: .public), lastError=nil)")
    }
}
#endif
