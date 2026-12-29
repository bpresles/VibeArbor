#if DEBUG && os(iOS)
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M10SmokeRunner` for automated `--auto-m10-smoke` verification.
@MainActor
struct M10SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let preferencesStore: AppPreferencesStore
    let backgroundRunGuardian: BackgroundRunGuardian
    let memoryGovernor: MemoryGovernor
    let telemetryStore: MetricKitTelemetryStore
    let rtkFilter: any RTKOutputFiltering
    let ompHost: OmpWebKitHost
    let restoreProviders: @MainActor () async -> Void
    let getSelectedSection: @MainActor () -> RootIDEView.SectionDestination
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let getSelectedWorkspacePath: @MainActor () -> String
    let getWorkspaceLayout: @MainActor () -> WorkspaceLayoutState
    let setIsShowingSettingsSheet: @MainActor (Bool) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M10 Simulator smoke verification suite (`--auto-m10-smoke`).
enum M10SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m10-smoke")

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
    static func runIfRequested(context: M10SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m10-smoke") else {
            return
        }

        logger.notice("Starting --auto-m10-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            // Check 1: Modal Settings presentation preserves active workspace & section state
            try await runCheck1WorkspaceStatePreservation(context: context)

            // Check 2: AppPreferencesStore round-trip + clamping + BackgroundRunGuardian sync
            try await runCheck2PreferencesRoundTrip(context: context)

            // Check 3: KnownHostsStore list, remove single (preserving 3+ token lines), clear all
            try runCheck3KnownHostsLifecycle(internalRoot: layout.internalRoot)

            // Check 4: MCPServerStore validation, secret-free mcp.json mirror, Keychain cleanup
            try runCheck4MCPServerStoreAndMirror(internalRoot: layout.internalRoot)

            // Check 5: RuntimeMaintenanceService cache measure/purge + anonymized diagnostics JSON
            try await runCheck5RuntimeMaintenanceAndDiagnostics(context: context, internalRoot: layout.internalRoot)

            // Check 6: Dynamic ProviderModelCatalogService + empty defaultModel + JS modelRegistryShim sync
            try await runCheck6DynamicModelCatalog(context: context, internalRoot: layout.internalRoot)

            context.setActiveSmokeStatus("M10_SMOKE_ALL_PASS")
            logger.notice("M10_SMOKE_ALL_PASS (6/6 checks)")
        } catch {
            let message = "M10_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - Check 1: Workspace State Preservation

    @MainActor
    private static func runCheck1WorkspaceStatePreservation(context: M10SmokeContext) async throws {
        context.setSelectedSection(.agent)
        try? await Task.sleep(for: .milliseconds(100))

        let recordedWorkspacePath = context.getSelectedWorkspacePath()
        let layoutBefore = context.getWorkspaceLayout()
        context.setIsShowingSettingsSheet(true)
        try? await Task.sleep(for: .milliseconds(300))

        context.setIsShowingSettingsSheet(false)
        try? await Task.sleep(for: .milliseconds(200))

        let sectionAfter = context.getSelectedSection()
        let workspacePathAfter = context.getSelectedWorkspacePath()
        let layoutAfter = context.getWorkspaceLayout()
        guard sectionAfter == .agent else {
            throw SmokeError.failed(
                "Check 1 failed: expected selectedSection == .agent after Settings modal dismiss, got \(sectionAfter.rawValue)"
            )
        }
        guard workspacePathAfter == recordedWorkspacePath else {
            throw SmokeError.failed(
                "Check 1 failed: selectedWorkspacePath changed across Settings modal ('\(recordedWorkspacePath)' -> '\(workspacePathAfter)')"
            )
        }
        guard layoutAfter.activeTabID == layoutBefore.activeTabID,
              layoutAfter.sidebar == layoutBefore.sidebar
        else {
            throw SmokeError.failed(
                "Check 1 failed: workspaceLayout changed across Settings modal (activeTabID/sidebar mismatch)"
            )
        }

        logger.notice("Check 1/6 OK: Modal Settings sheet preserves active section (.agent), workspace path, and workspaceLayout")
    }

    // MARK: - Check 2: AppPreferencesStore Round-Trip

    @MainActor
    private static func runCheck2PreferencesRoundTrip(context: M10SmokeContext) async throws {
        let store = context.preferencesStore
        let original = store.snapshot()
        defer {
            store.appearanceMode = original.appearanceMode
            store.keepAwakeDuringAgentRuns = original.keepAwakeDuringAgentRuns
            store.terminalFont = original.terminalFont
            store.terminalFontSize = original.terminalFontSize
            store.editorFontSize = original.editorFontSize
            store.defaultDevServerAllowLAN = original.defaultDevServerAllowLAN
            store.ompStatuslineEnabled = original.ompStatuslineEnabled
            store.ompShowThinkingBlocks = original.ompShowThinkingBlocks
            store.ompSessionMaxCostUSD = original.ompSessionMaxCostUSD
            store.ompSessionWarnCostUSD = original.ompSessionWarnCostUSD
            store.gitUserName = original.gitUserName
            store.gitUserEmail = original.gitUserEmail
        }

        store.appearanceMode = .dark
        store.terminalFont = .sfMono
        store.terminalFontSize = 17.0
        store.editorFontSize = 15.5
        store.keepAwakeDuringAgentRuns = false
        store.gitUserName = "M10 Smoke User"
        store.gitUserEmail = "m10-smoke@vibearbor.app"

        // Verify warn <= max clamping in both directions
        store.ompSessionMaxCostUSD = 10.0
        store.ompSessionWarnCostUSD = 15.0
        guard store.ompSessionWarnCostUSD <= store.ompSessionMaxCostUSD,
              store.ompSessionWarnCostUSD == 10.0
        else {
            throw SmokeError.failed(
                "Check 2 failed: expected warnCostUSD clamped to maxCostUSD (10.0), got warn=\(store.ompSessionWarnCostUSD) max=\(store.ompSessionMaxCostUSD)"
            )
        }

        store.ompSessionMaxCostUSD = 4.0
        guard store.ompSessionMaxCostUSD == 4.0,
              store.ompSessionWarnCostUSD <= store.ompSessionMaxCostUSD,
              store.ompSessionWarnCostUSD == 4.0
        else {
            throw SmokeError.failed(
                "Check 2 failed: expected warnCostUSD synced down to maxCostUSD (4.0), got warn=\(store.ompSessionWarnCostUSD) max=\(store.ompSessionMaxCostUSD)"
            )
        }

        // Allow .onChange(of: preferencesStore.keepAwakeDuringAgentRuns) to propagate
        try? await Task.sleep(for: .milliseconds(100))
        guard context.backgroundRunGuardian.keepAwakeDuringAgentRuns == false else {
            throw SmokeError.failed(
                "Check 2 failed: BackgroundRunGuardian.keepAwakeDuringAgentRuns did not sync from AppPreferencesStore"
            )
        }

        // Verify persistence across a second AppPreferencesStore instance backed by UserDefaults.standard
        let reloaded = AppPreferencesStore()
        guard reloaded.appearanceMode == .dark,
              reloaded.terminalFont == .sfMono,
              reloaded.terminalFontSize == 17.0,
              reloaded.editorFontSize == 15.5,
              reloaded.keepAwakeDuringAgentRuns == false,
              reloaded.gitUserName == "M10 Smoke User",
              reloaded.gitUserEmail == "m10-smoke@vibearbor.app",
              reloaded.ompSessionMaxCostUSD == 4.0,
              reloaded.ompSessionWarnCostUSD == 4.0
        else {
            throw SmokeError.failed("Check 2 failed: second AppPreferencesStore instance did not read persisted values")
        }

        logger.notice("Check 2/6 OK: AppPreferencesStore round-trip, warn<=max clamping, and BackgroundRunGuardian sync verified")
    }

    // MARK: - Check 3: KnownHostsStore

    private static func runCheck3KnownHostsLifecycle(internalRoot: URL) throws {
        let tempDir = internalRoot.appendingPathComponent("m10-smoke-known-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("known_hosts", isDirectory: false)
        let store = KnownHostsStore(fileURL: fileURL)

        let rawContent = """
        # VibeArbor known hosts smoke test

        github.com SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s
          # trailing comment line
        gitlab.com SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ ssh-ed25519 preserved-comment-token

        """
        try rawContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let entries = try store.listEntries()
        guard entries.count == 2,
              entries[0] == KnownHostEntry(host: "github.com", fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s"),
              entries[1] == KnownHostEntry(host: "gitlab.com", fingerprint: "SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ")
        else {
            throw SmokeError.failed("Check 3 failed: unexpected known_hosts entries \(entries)")
        }

        try store.removeEntry(entries[0])
        let afterRemove = try store.listEntries()
        guard afterRemove == [entries[1]] else {
            throw SmokeError.failed("Check 3 failed: removeEntry did not leave only gitlab.com entry")
        }

        let updatedRaw = try String(contentsOf: fileURL, encoding: .utf8)
        guard updatedRaw.contains("gitlab.com SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ ssh-ed25519 preserved-comment-token"),
              updatedRaw.contains("# VibeArbor known hosts smoke test"),
              !updatedRaw.contains("github.com")
        else {
            throw SmokeError.failed("Check 3 failed: removeEntry failed to preserve 3+ token line or comments")
        }

        try store.clearAll()
        let afterClear = try store.listEntries()
        guard afterClear.isEmpty else {
            throw SmokeError.failed("Check 3 failed: clearAll left \(afterClear.count) entries")
        }

        logger.notice("Check 3/6 OK: KnownHostsStore list, single-entry removal (preserving 3+ tokens), and clearAll verified")
    }

    // MARK: - Check 4: MCPServerStore & Secret-Free Mirror

    private static func runCheck4MCPServerStoreAndMirror(internalRoot: URL) throws {
        let tempDir = internalRoot.appendingPathComponent("m10-smoke-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let metadataURL = tempDir.appendingPathComponent("db/mcp-servers.json", isDirectory: false)
        let ompRoot = tempDir.appendingPathComponent("omp", isDirectory: true)
        let smokeKeychainService = "app.vibearbor.ios.m10smoke.\(UUID().uuidString)"
        let keychain = SecurityKeychainStore(service: smokeKeychainService)
        let serverID = UUID()
        let expectedTag = MCPServerStore.keychainTag(for: serverID, headerName: "Authorization")

        defer {
            try? keychain.deleteData(forTag: expectedTag)
        }

        let store = MCPServerStore(keychain: keychain, metadataFileURL: metadataURL, ompConfigRoot: ompRoot)

        // 1. Assert stdio transport rejected with OmpMCPClient.stdioUnavailableMessage
        do {
            _ = try store.saveServer(
                MCPServerRecord(name: "local-stdio", transport: "stdio", url: "https://mcp.example.com/mcp"),
                authHeaderValue: nil
            )
            throw SmokeError.failed("Check 4 failed: stdio MCP server was unexpectedly accepted")
        } catch let error as MCPServerStore.StoreError {
            guard error == .stdioUnavailable(OmpMCPClient.stdioUnavailableMessage) else {
                throw SmokeError.failed("Check 4 failed: unexpected StoreError for stdio: \(error.localizedDescription)")
            }
        }

        // 2. Save enabled HTTP server + secret header
        let secretValue = "Bearer m10_smoke_mcp_secret_token_9988"
        let targetURL = "https://mcp.example.com/v1/mcp"
        let saved = try store.saveServer(
            MCPServerRecord(
                id: serverID,
                name: "SmokeHTTP",
                transport: "http",
                url: targetURL,
                enabled: true,
                authHeaderName: "Authorization"
            ),
            authHeaderValue: secretValue
        )

        guard saved.authHeaderKeychainTag == expectedTag,
              store.hasStoredSecret(for: saved),
              try keychain.getData(forTag: expectedTag) == Data(secretValue.utf8)
        else {
            throw SmokeError.failed("Check 4 failed: Keychain secret was not stored under expected tag")
        }

        // 3. Verify mcp.json mirror contains server URL and ZERO secret string
        let mirrorText = try String(contentsOf: store.mirrorFileURL, encoding: .utf8)
        guard mirrorText.contains(targetURL),
              mirrorText.contains("SmokeHTTP"),
              !mirrorText.contains(secretValue),
              !mirrorText.contains("m10_smoke_mcp_secret_token_9988"),
              !mirrorText.contains("Authorization"),
              !mirrorText.contains(OmpMCPClient.keychainTagPrefix)
        else {
            throw SmokeError.failed("Check 4 failed: mcp.json mirror missing URL or leaked secret/header metadata")
        }

        // 4. Delete server and verify Keychain secret deleted
        try store.deleteServer(id: serverID)
        let afterDeleteSecret = try keychain.getData(forTag: expectedTag)
        guard afterDeleteSecret == nil,
              !store.hasStoredSecret(for: saved),
              (try store.listServers()).isEmpty
        else {
            throw SmokeError.failed("Check 4 failed: Keychain secret or server record remained after deleteServer")
        }

        logger.notice("Check 4/6 OK: MCPServerStore stdio rejection, secret-free mcp.json mirror, and Keychain cleanup verified")
    }

    // MARK: - Check 5: RuntimeMaintenanceService & Anonymized Diagnostics

    @MainActor
    private static func runCheck5RuntimeMaintenanceAndDiagnostics(
        context: M10SmokeContext,
        internalRoot: URL
    ) async throws {
        let tempRoot = internalRoot
            .appendingPathComponent("m10-smoke-maint-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot)
        let layout = try container.prepareDirectoryLayout()

        // Populate bunInstallCache, pglite, and repos
        let bunSampleFile = layout.bunInstallCache.appendingPathComponent("smoke-pkg.tgz", isDirectory: false)
        try Data(repeating: 0x11, count: 256).write(to: bunSampleFile)

        let pgliteDir = layout.internalRoot.appendingPathComponent("pglite", isDirectory: true)
        try FileManager.default.createDirectory(at: pgliteDir, withIntermediateDirectories: true)
        let pgliteSampleFile = pgliteDir.appendingPathComponent("pgdata.bin", isDirectory: false)
        try Data(repeating: 0x22, count: 512).write(to: pgliteSampleFile)

        let repoSentinelDir = layout.repos.appendingPathComponent("smoke-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoSentinelDir, withIntermediateDirectories: true)
        let repoSentinelFile = repoSentinelDir.appendingPathComponent("README.md", isDirectory: false)
        try Data("# Smoke Repo\n".utf8).write(to: repoSentinelFile)

        let service = RuntimeMaintenanceService(appGroupContainer: container)
        let beforeSummary = service.computeCacheSummary()
        guard beforeSummary.bunCacheBytes == 256,
              beforeSummary.bunCacheFileCount == 1,
              beforeSummary.pgliteDataBytes == 512,
              beforeSummary.pgliteDirectoryCount == 1
        else {
            throw SmokeError.failed("Check 5 failed: unexpected computeCacheSummary \(beforeSummary)")
        }

        let freedBun = try service.purgeBunCache()
        let freedPGlite = try service.purgePGliteData()
        guard freedBun == 256, freedPGlite == 512 else {
            throw SmokeError.failed("Check 5 failed: expected freedBun=256 freedPGlite=512, got \(freedBun)/\(freedPGlite)")
        }

        let afterSummary = service.computeCacheSummary()
        guard afterSummary.bunCacheBytes == 0,
              afterSummary.pgliteDataBytes == 0,
              FileManager.default.fileExists(atPath: repoSentinelFile.path)
        else {
            throw SmokeError.failed("Check 5 failed: caches not purged or repos sentinel file touched")
        }

        // Verify anonymized diagnostics JSON contains zero secrets/tokens/local repo paths
        let smokeAuditLog = NetworkAuditLog()
        let secretQueryToken = "m10_secret_query_token_xyz"
        let secretRepoPath = "/Users/smoke/private-client-repo/secret.swift"
        smokeAuditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: "https://api.github.com/user?access_token=\(secretQueryToken)",
            decision: .approved,
            httpStatus: 200
        )
        smokeAuditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: secretRepoPath,
            host: "/Users/smoke/private-client-repo",
            decision: .denied
        )

        let payload = await service.buildAnonymizedDiagnosticsReport(
            memoryGovernor: context.memoryGovernor,
            telemetryStore: context.telemetryStore,
            rtkFilter: context.rtkFilter,
            networkAuditLog: smokeAuditLog,
            activeDevServerCount: 0
        )
        let jsonData = try service.encodeDiagnosticsJSON(payload)
        guard let jsonString = String(data: jsonData, encoding: .utf8), !jsonString.isEmpty else {
            throw SmokeError.failed("Check 5 failed: diagnostics JSON encoding returned empty data")
        }

        guard !jsonString.contains(secretQueryToken),
              !jsonString.contains(secretRepoPath),
              !jsonString.contains("private-client-repo"),
              !jsonString.contains("/Users/smoke"),
              !jsonString.contains(tempRoot.path),
              jsonString.contains("api.github.com")
        else {
            throw SmokeError.failed("Check 5 failed: anonymized diagnostics JSON leaked secret or local path")
        }

        logger.notice("Check 5/6 OK: RuntimeMaintenanceService cache purge (repos untouched) & anonymized diagnostics JSON verified")
    }

    // MARK: - Check 6: Dynamic Provider Model Catalog & Empty Default Model

    @MainActor
    private static func runCheck6DynamicModelCatalog(
        context: M10SmokeContext,
        internalRoot: URL
    ) async throws {
        let ready = await context.ompHost.waitUntilReady(timeoutSeconds: 20)
        guard ready else {
            throw SmokeError.failed(
                "Check 6 failed: ompHost.waitUntilReady(20) returned false (\(context.ompHost.lastError ?? "unknown"))"
            )
        }
        // Let any initial .onChange(of: ompHost.isReady) sync settle before pushing the isolated test catalog.
        try? await Task.sleep(for: .milliseconds(400))

        let tempDir = internalRoot
            .appendingPathComponent("m10-smoke-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = InMemoryKeychainStore()
        let metadataURL = tempDir.appendingPathComponent("llm-providers.json", isDirectory: false)
        let cacheURL = tempDir.appendingPathComponent("provider-model-catalogs.json", isDirectory: false)

        let providerStore = LLMProviderStore(keychain: keychain, metadataFileURL: metadataURL)
        let catalogService = ProviderModelCatalogService(cacheFileURL: cacheURL)

        let secretKey = "sk-or-m10-smoke-secret-99887766"
        let providerID = UUID()
        let savedProvider = try providerStore.saveProvider(
            LLMProviderConfig(
                id: providerID,
                kind: .openRouter,
                displayName: "Smoke OpenRouter",
                baseURL: LLMProviderConfig.defaultBaseURL(for: .openRouter),
                defaultModel: "",
                isLANEndpoint: false,
                keychainTag: "\(LLMProviderStore.keyTagPrefix)\(providerID.uuidString)"
            ),
            apiKey: secretKey
        )

        guard savedProvider.defaultModel.isEmpty,
              providerStore.hasStoredAPIKey(for: savedProvider)
        else {
            throw SmokeError.failed("Check 6 failed: OpenRouter provider with empty defaultModel did not persist cleanly")
        }

        let deepseekID = "deepseek/deepseek-v4.1-flash-1214"
        let catalog = CachedProviderModelCatalog(
            providerID: savedProvider.id,
            models: [
                DiscoveredModelMetadata(
                    id: deepseekID,
                    name: "DeepSeek V4.1 Flash",
                    contextWindow: 1_000_000,
                    maxOutputTokens: 65_536,
                    supportsReasoning: true,
                    supportsVision: true,
                    inputCostPerMillionUSD: 0.14,
                    outputCostPerMillionUSD: 0.28
                ),
                DiscoveredModelMetadata(
                    id: "anthropic/claude-sonnet-4.5",
                    name: "Claude Sonnet 4.5",
                    contextWindow: 200_000,
                    maxOutputTokens: 16_384,
                    supportsReasoning: true,
                    supportsVision: true,
                    inputCostPerMillionUSD: 3.0,
                    outputCostPerMillionUSD: 15.0
                ),
            ]
        )
        try catalogService.saveCatalog(catalog)

        guard let reloadedCatalog = catalogService.cachedCatalog(for: savedProvider.id),
              reloadedCatalog.models.count == 2
        else {
            throw SmokeError.failed("Check 6 failed: ProviderModelCatalogService did not persist 2 models offline")
        }

        let descriptor = RootIDEView.buildOmpProviderDescriptor(
            for: savedProvider,
            hasKey: true,
            cachedModels: reloadedCatalog.models
        )

        do {
            await context.ompHost.syncProviders([descriptor], selectedProviderID: savedProvider.id.uuidString)

            let rawResult = try await context.ompHost.webView.callAsyncJavaScript(
                """
                const shim = window.__vaOmp?.modelRegistryShim;
                if (!shim) return null;
                const models = shim.getAvailableModels();
                const providers = shim.getProviders();
                return {
                    models,
                    serialized: JSON.stringify({ models, providers })
                };
                """,
                arguments: [:],
                in: nil,
                contentWorld: .page
            ) as? [String: Any]

            guard let result = rawResult,
                  let models = result["models"] as? [[String: Any]],
                  let serialized = result["serialized"] as? String
            else {
                throw SmokeError.failed("Check 6 failed: window.__vaOmp.modelRegistryShim.getAvailableModels() returned invalid payload")
            }

            guard models.count == 2 else {
                throw SmokeError.failed("Check 6 failed: expected 2 available models in modelRegistryShim, got \(models.count)")
            }

            guard let deepseek = models.first(where: { ($0["id"] as? String) == deepseekID }) else {
                throw SmokeError.failed("Check 6 failed: \(deepseekID) missing from getAvailableModels()")
            }

            let contextWindow = (deepseek["contextWindow"] as? NSNumber)?.intValue
            let maxTokens = (deepseek["maxTokens"] as? NSNumber)?.intValue
            let reasoning = deepseek["reasoning"] as? Bool
            guard contextWindow == 1_000_000,
                  maxTokens == 65_536,
                  reasoning == true
            else {
                throw SmokeError.failed(
                    "Check 6 failed: unexpected metadata for \(deepseekID): contextWindow=\(String(describing: contextWindow)) maxTokens=\(String(describing: maxTokens)) reasoning=\(String(describing: reasoning))"
                )
            }

            guard !serialized.contains(secretKey) else {
                throw SmokeError.failed("Check 6 failed: raw API key leaked into JS modelRegistryShim state")
            }
        } catch {
            await context.restoreProviders()
            throw error
        }

        await context.restoreProviders()
        logger.notice("Check 6/6 OK: Dynamic provider model catalog (empty defaultModel, metadata sync, zero secret leak) verified")
    }
}
#endif
