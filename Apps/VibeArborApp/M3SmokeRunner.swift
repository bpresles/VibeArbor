#if DEBUG
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M3SmokeRunner` for automated `--auto-m3-smoke` verification.
@MainActor
struct M3SmokeContext {
    let appGroupContainer: AppGroupContainer
    let bunWorkerHost: BunWorkerHost
    let entitlementGate: EntitlementGate
    let browserBridge: BrowserBridge
    let diagnosticsService: TypeScriptDiagnosticsService
    let workspaceExporter: WorkspaceExporter
    let localPageStore: LocalPageStore
    let internalCLIRouter: InternalCLIRouter?
    let activeWorkspaceID: UUID
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M3 Simulator smoke verification suite (`--auto-m3-smoke`).
enum M3SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m3-smoke")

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
    static func runIfRequested(context: M3SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m3-smoke") else {
            return
        }

        logger.notice("Starting --auto-m3-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            try await verifyDatabaseWALCRUD(layout: layout)
            try await verifyConfigTomlAndWorkspaceSetup(layout: layout)
            try await verifyEntitlementGateTransitions(entitlementGate: context.entitlementGate)
            try verifyDiagnosticsAndWorkspaceExporter(
                diagnosticsService: context.diagnosticsService,
                workspaceExporter: context.workspaceExporter,
                layout: layout
            )
            try await verifyBrowserBridgeAndLiveWebView(context: context)
            try verifyLocalPageStoreContainment(
                localPageStore: context.localPageStore,
                workspaceID: context.activeWorkspaceID
            )
            try verifyFileProviderPathFilter(layout: layout)
            try await verifyInternalCLIRouterM3Verbs(
                router: context.internalCLIRouter,
                layout: layout,
                entitlementGate: context.entitlementGate
            )

            context.setSelectedSection(.browser)
            context.setActiveSmokeStatus("M3_SMOKE_ALL_PASS")
            logger.notice("M3_SMOKE_ALL_PASS")
        } catch {
            let message = "M3_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - 1. VibeArborDatabase WAL CRUD

    private static func verifyDatabaseWALCRUD(layout: AppGroupContainer.LayoutURLs) async throws {
        let fileManager = FileManager.default
        let dbURL = layout.db.appendingPathComponent("m3-smoke.sqlite", isDirectory: false)
        let cleanupPaths = [
            dbURL,
            URL(fileURLWithPath: dbURL.path + "-wal"),
            URL(fileURLWithPath: dbURL.path + "-shm"),
        ]
        for url in cleanupPaths {
            try? fileManager.removeItem(at: url)
        }

        let db = try VibeArborDatabase(databaseURL: dbURL)
        var didClose = false
        defer {
            if !didClose {
                Task {
                    await db.close()
                    for url in cleanupPaths {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
        }

        let mode = await db.journalMode().lowercased()
        guard mode == "wal" else {
            throw SmokeError.failed("Expected WAL journal mode, got '\(mode)'")
        }

        let project = ProjectRecord(
            name: "m3-smoke-project",
            rootPath: layout.repos.appendingPathComponent("m3-smoke-project").path,
            forgeKind: "github",
            remoteURL: "https://github.com/vibearbor/smoke.git"
        )
        try await db.upsertProject(project)
        guard let fetchedProject = try await db.fetchProject(id: project.id),
              fetchedProject.name == project.name
        else {
            throw SmokeError.failed("ProjectRecord round-trip failed")
        }

        let workspace = WorkspaceRecord(
            projectID: project.id,
            name: "wt-smoke",
            branch: "feat/m3",
            worktreePath: layout.worktrees.appendingPathComponent("wt-smoke").path
        )
        try await db.upsertWorkspace(workspace)
        guard let fetchedWorkspace = try await db.fetchWorkspace(id: workspace.id),
              fetchedWorkspace.branch == "feat/m3"
        else {
            throw SmokeError.failed("WorkspaceRecord round-trip failed")
        }

        let task = TaskRecord(
            projectID: project.id,
            workspaceID: workspace.id,
            title: "Verify M3 WAL CRUD",
            description: "Smoke test task",
            status: .inProgress
        )
        try await db.upsertTask(task)
        guard let fetchedTask = try await db.fetchTask(id: task.id),
              fetchedTask.status == .inProgress
        else {
            throw SmokeError.failed("TaskRecord round-trip failed")
        }

        let page = LocalPageRecord(
            slug: "m3-db-page",
            workspaceID: workspace.id,
            title: "DB Smoke Page",
            directoryPath: layout.internalRoot.appendingPathComponent("pages/m3-db-page").path
        )
        try await db.upsertLocalPage(page)
        guard let fetchedPage = try await db.fetchLocalPage(slug: page.slug),
              fetchedPage.id == page.id
        else {
            throw SmokeError.failed("LocalPageRecord round-trip failed")
        }

        let scene = SceneLayoutRecord(
            sceneID: "m3-smoke-scene",
            activeWorkspaceID: workspace.id,
            mainTabsJSON: "[{\"title\":\"Main\"}]",
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarTabsJSON: "[]"
        )
        try await db.upsertSceneLayout(scene)
        guard let fetchedScene = try await db.fetchSceneLayout(sceneID: scene.sceneID),
              fetchedScene.sidebarOpen
        else {
            throw SmokeError.failed("SceneLayoutRecord round-trip failed")
        }

        await db.close()
        didClose = true
        for url in cleanupPaths {
            try? fileManager.removeItem(at: url)
        }
        logger.notice("Check 1/8 OK: VibeArborDatabase WAL CRUD verified")
    }

    // MARK: - 2. ConfigTomlParser + WorkspaceSetupRunner

    private static func verifyConfigTomlAndWorkspaceSetup(layout: AppGroupContainer.LayoutURLs) async throws {
        let fileManager = FileManager.default
        let tempRepo = layout.run.appendingPathComponent("m3-config-smoke-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let paradevDir = tempRepo.appendingPathComponent(".paradev", isDirectory: true)
        try fileManager.createDirectory(at: paradevDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempRepo) }

        let baseToml = """
        [install]
        run = ["echo install-base"]

        [setup]
        run = ["docker compose up -d", "echo setup-ok"]

        [ports.web]
        default = 3000
        label = "Web"
        preview = true
        """

        let localToml = """
        [install]
        run = ["echo install-local"]

        [ports.web]
        default = 4321
        label = "Web Local"
        preview = true
        """

        try Data(baseToml.utf8).write(to: paradevDir.appendingPathComponent("config.toml"))
        try Data(localToml.utf8).write(to: paradevDir.appendingPathComponent("config.local.toml"))

        guard let config = try ConfigTomlParser.load(from: tempRepo) else {
            throw SmokeError.failed("ConfigTomlParser.load returned nil")
        }
        guard config.source == .paradev else {
            throw SmokeError.failed("Expected .paradev config source, got \(config.source.rawValue)")
        }
        guard config.install?.run == ["echo install-local"], config.ports["web"]?.defaultPort == 4321 else {
            throw SmokeError.failed("config.local.toml override did not apply as expected")
        }

        let captured = CapturedCommandBox()
        let runner = WorkspaceSetupRunner { command, cwd, env in
            await captured.record(command: command, cwd: cwd, env: env)
            return (0, "ok\n", "")
        }

        let setupContext = WorkspaceSetupContext(
            workspaceID: UUID(),
            workspaceName: "m3-smoke-wt",
            rootPath: tempRepo.path,
            worktreePath: tempRepo.path
        )
        let result = try await runner.run(config: config, context: setupContext)
        guard result.succeeded else {
            throw SmokeError.failed("WorkspaceSetupRunner failed unexpectedly")
        }
        guard result.warnings.contains(WorkspaceSetupRunner.dockerNeutralizationWarning) else {
            throw SmokeError.failed("Missing expected docker compose neutralization warning")
        }

        let executed = await captured.snapshot()
        guard executed.count == 2 else {
            throw SmokeError.failed("Expected 2 non-neutralized commands, got \(executed.count)")
        }
        for entry in executed {
            guard entry.env["VIBEARBOR_WORKSPACE_NAME"] == "m3-smoke-wt",
                  entry.env["SUPERSET_WORKSPACE_NAME"] == "m3-smoke-wt",
                  entry.env["VIBEARBOR_ROOT_PATH"] == tempRepo.path,
                  entry.env["SUPERSET_ROOT_PATH"] == tempRepo.path,
                  entry.env["VIBEARBOR_ENV"] == "local",
                  entry.env["SUPERSET_ENV"] == "local"
            else {
                throw SmokeError.failed("Missing dual VIBEARBOR_*/SUPERSET_* environment variables")
            }
        }

        logger.notice("Check 2/8 OK: ConfigTomlParser (.paradev + config.local.toml) + WorkspaceSetupRunner verified")
    }

    // MARK: - 3. EntitlementGate Transitions

    @MainActor
    private static func verifyEntitlementGateTransitions(entitlementGate: EntitlementGate) async throws {
        let freshStatus = EntitlementResolver.resolve(snapshots: [])
        guard case .readAndExportOnly(reason: .trialNotStarted) = freshStatus, !freshStatus.canMutate else {
            throw SmokeError.failed("Fresh entitlement status did not resolve to .readAndExportOnly(.trialNotStarted)")
        }
        entitlementGate.setDebugOverrideStatus(freshStatus)
        guard entitlementGate.isReadOnly, !entitlementGate.canMutate else {
            throw SmokeError.failed("EntitlementGate failed fresh ReadOnly override")
        }

        let futureDate = Date().addingTimeInterval(14 * 24 * 3600)
        let trialSnapshot = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: true,
            expirationDate: futureDate,
            willAutoRenew: false
        )
        let activeTrialStatus = EntitlementResolver.resolve(snapshots: [trialSnapshot])
        guard case let .activeTrial(_, _, willAutoRenew) = activeTrialStatus,
              !willAutoRenew,
              activeTrialStatus.canMutate
        else {
            throw SmokeError.failed("Active 14d trial with willAutoRenew=false did not resolve to .activeTrial(canMutate: true)")
        }
        entitlementGate.setDebugOverrideStatus(activeTrialStatus)
        guard entitlementGate.canMutate, !entitlementGate.isReadOnly else {
            throw SmokeError.failed("EntitlementGate failed activeTrial override")
        }

        let pastDate = Date().addingTimeInterval(-60)
        let expiredSnapshot = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: true,
            expirationDate: pastDate,
            willAutoRenew: false
        )
        let expiredStatus = EntitlementResolver.resolve(snapshots: [expiredSnapshot])
        guard case .readAndExportOnly(reason: .subscriptionExpired) = expiredStatus, !expiredStatus.canMutate else {
            throw SmokeError.failed("Expired trial did not resolve to .readAndExportOnly(.subscriptionExpired)")
        }
        entitlementGate.setDebugOverrideStatus(expiredStatus)
        guard !entitlementGate.canMutate, entitlementGate.isReadOnly else {
            throw SmokeError.failed("EntitlementGate failed expired override")
        }

        let lifetimeSnapshot = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.lifetime.rawValue,
            isRevoked: false,
            isVerified: true
        )
        let lifetimeStatus = EntitlementResolver.resolve(snapshots: [lifetimeSnapshot])
        guard lifetimeStatus == .lifetimeUnlocked, lifetimeStatus.canMutate else {
            throw SmokeError.failed("Lifetime snapshot did not resolve to .lifetimeUnlocked")
        }
        entitlementGate.setDebugOverrideStatus(lifetimeStatus)
        guard entitlementGate.canMutate, entitlementGate.canExecute, !entitlementGate.isReadOnly else {
            throw SmokeError.failed("EntitlementGate failed lifetimeUnlocked override")
        }

        // Keep lifetimeUnlocked active for Checks 4-8; runIfRequested resets override via defer.
        logger.notice("Check 3/8 OK: EntitlementGate transitions verified")
    }

    // MARK: - 4. TypeScriptDiagnosticsService + WorkspaceExporter

    private static func verifyDiagnosticsAndWorkspaceExporter(
        diagnosticsService: TypeScriptDiagnosticsService,
        workspaceExporter: WorkspaceExporter,
        layout: AppGroupContainer.LayoutURLs
    ) throws {
        let badDiags = diagnosticsService.analyze(filePath: "broken.ts", content: "export const broken = (;")
        guard !badDiags.isEmpty else {
            throw SmokeError.failed("Expected diagnostics for invalid TypeScript, got 0")
        }

        let cleanDiags = diagnosticsService.analyze(
            filePath: "clean.ts",
            content: "export const greeting: string = \"VibeArbor\";\n"
        )
        guard cleanDiags.isEmpty else {
            throw SmokeError.failed("Expected 0 diagnostics for clean TypeScript, got \(cleanDiags.count)")
        }

        let fileManager = FileManager.default
        let tempWorkspace = layout.run.appendingPathComponent("m3-export-src-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let tempOutDir = layout.run.appendingPathComponent("m3-export-out-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fileManager.createDirectory(at: tempWorkspace.appendingPathComponent("src"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: tempWorkspace.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: tempOutDir, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempWorkspace)
            try? fileManager.removeItem(at: tempOutDir)
        }

        try Data("export const ok = true;\n".utf8)
            .write(to: tempWorkspace.appendingPathComponent("src/index.ts"))
        try Data("module.exports = {};\n".utf8)
            .write(to: tempWorkspace.appendingPathComponent("node_modules/pkg/index.js"))

        let zipURL = try workspaceExporter.exportWorkspaceToZIP(
            workspaceURL: tempWorkspace,
            outputDirectory: tempOutDir
        )
        let zipData = try Data(contentsOf: zipURL)
        guard zipData.count >= 4,
              zipData[0] == 0x50,
              zipData[1] == 0x4B,
              zipData[2] == 0x03,
              zipData[3] == 0x04
        else {
            throw SmokeError.failed("Exported archive missing PK\\x03\\x04 magic bytes")
        }

        guard zipData.range(of: Data("src/index.ts".utf8)) != nil else {
            throw SmokeError.failed("Exported ZIP missing src/index.ts")
        }
        guard zipData.range(of: Data("node_modules".utf8)) == nil else {
            throw SmokeError.failed("Exported ZIP failed to exclude node_modules")
        }

        logger.notice("Check 4/8 OK: TypeScriptDiagnosticsService + WorkspaceExporter verified")
    }

    // MARK: - 5. BrowserBridge + EnhancedBrowserPaneView Live WKWebView

    @MainActor
    private static func verifyBrowserBridgeAndLiveWebView(context: M3SmokeContext) async throws {
        do {
            _ = try BrowserURLPolicy.validateAndNormalize("file:///etc/passwd")
            throw SmokeError.failed("BrowserURLPolicy failed to reject file:///etc/passwd")
        } catch BrowserBridgeError.disallowedScheme("file") {
            // Expected
        }

        do {
            _ = try BrowserURLPolicy.validateAndNormalize("javascript:alert(1)")
            throw SmokeError.failed("BrowserURLPolicy failed to reject javascript:alert(1)")
        } catch BrowserBridgeError.disallowedScheme("javascript") {
            // Expected
        }

        await context.bunWorkerHost.ensureWorkerRunning()
        await context.bunWorkerHost.startDevServer(rootPath: "", port: 0, allowLAN: false)
        guard let port = context.bunWorkerHost.boundServerPort else {
            throw SmokeError.failed("BunWorkerHost failed to bind loopback HTTP server port")
        }

        let targetURL = "http://127.0.0.1:\(port)/"
        context.setSelectedSection(.browser)

        // Wait up to 5s for EnhancedBrowserPaneView's WKWebView to register with BrowserBridge
        var activePane: BrowserPaneSummary?
        for _ in 0..<50 {
            if let first = context.browserBridge.listPanes(workspaceID: context.activeWorkspaceID).first {
                activePane = first
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        guard let pane = activePane else {
            throw SmokeError.failed("Timed out waiting for EnhancedBrowserPaneView WKWebView to register with BrowserBridge")
        }

        if pane.currentURL != targetURL {
            try context.browserBridge.navigate(
                workspaceID: context.activeWorkspaceID,
                paneID: pane.paneID,
                urlString: targetURL
            )
        }

        // Wait up to 5s for WKWebView to finish loading targetURL and report document.title
        var loadedTitle = ""
        for _ in 0..<50 {
            if let readyState = try? await context.browserBridge.evaluateJS(
                workspaceID: context.activeWorkspaceID,
                paneID: pane.paneID,
                code: "document.readyState"
            ),
               readyState == "complete" || readyState == "interactive",
               let title = try? await context.browserBridge.evaluateJS(
                   workspaceID: context.activeWorkspaceID,
                   paneID: pane.paneID,
                   code: "document.title"
               ),
               !title.isEmpty
            {
                loadedTitle = title
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        guard !loadedTitle.isEmpty else {
            throw SmokeError.failed("Timed out waiting for live WKWebView document.title on \(targetURL)")
        }

        // Inject console.log("M3_CONSOLE_OK") and fetch("/health") inside live WKWebView
        _ = try await context.browserBridge.evaluateJS(
            workspaceID: context.activeWorkspaceID,
            paneID: pane.paneID,
            code: "(function(){ console.log('M3_CONSOLE_OK'); fetch('/health'); return 'injected'; })()",
            enforceAutomatedPolicy: false
        )

        var capturedConsole = false
        var capturedNetwork = false
        for _ in 0..<50 {
            let consoles = context.browserBridge.consoleLogs(
                workspaceID: context.activeWorkspaceID,
                paneID: pane.paneID
            )
            let networks = context.browserBridge.networkLogs(
                workspaceID: context.activeWorkspaceID,
                paneID: pane.paneID
            )
            capturedConsole = consoles.contains { $0.message.contains("M3_CONSOLE_OK") }
            capturedNetwork = networks.contains { $0.url.contains("/health") && $0.statusCode == 200 }
            if capturedConsole && capturedNetwork {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        guard capturedConsole else {
            throw SmokeError.failed("BrowserBridge did not capture M3_CONSOLE_OK console entry from WKWebView")
        }
        guard capturedNetwork else {
            throw SmokeError.failed("BrowserBridge did not capture /health fetch network entry from WKWebView")
        }

        logger.notice("Check 5/8 OK: BrowserBridge + live WKWebView (title='\(loadedTitle, privacy: .public)') verified")
    }

    // MARK: - 6. LocalPageStore Containment

    private static func verifyLocalPageStoreContainment(
        localPageStore: LocalPageStore,
        workspaceID: UUID
    ) throws {
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><title>M3 Smoke Page</title></head>
        <body><h1>VibeArbor M3 Smoke Page</h1><p>Sandboxed local report.</p></body>
        </html>
        """
        _ = try localPageStore.publish(
            slug: "m3-smoke",
            title: "M3 Smoke Report",
            htmlContent: html,
            workspaceID: workspaceID
        )

        let resolved = try localPageStore.resolveSafeEntryURL(for: "m3-smoke")
        let expectedDirSegment = "/pages/m3-smoke"
        guard resolved.directoryURL.path.hasSuffix(expectedDirSegment),
              resolved.entryURL.path.hasPrefix(resolved.directoryURL.path + "/")
        else {
            throw SmokeError.failed("LocalPageStore resolved entry escaped pages/m3-smoke/: \(resolved.entryURL.path)")
        }

        do {
            _ = try LocalPageStore.validateSlug("../escape")
            throw SmokeError.failed("LocalPageStore.validateSlug failed to reject '../escape'")
        } catch BrowserBridgeError.invalidPageSlug("../escape") {
            // Expected
        }

        logger.notice("Check 6/8 OK: LocalPageStore containment verified")
    }

    // MARK: - 7. FileProviderPathFilter Checks

    private static func verifyFileProviderPathFilter(layout: AppGroupContainer.LayoutURLs) throws {
        guard FileProviderPathFilter.isExcluded(relativePath: "repos/demo/node_modules/a.js") else {
            throw SmokeError.failed("FileProviderPathFilter failed to exclude node_modules")
        }
        guard FileProviderPathFilter.isExcluded(relativePath: "repos/demo/.git/objects/ab/cd") else {
            throw SmokeError.failed("FileProviderPathFilter failed to exclude .git/objects")
        }
        let resolvedEscape = FileProviderPathFilter.resolveSafeURL(
            relativePath: "../db/vibearbor.sqlite",
            inside: [layout.repos, layout.worktrees]
        )
        guard resolvedEscape == nil else {
            throw SmokeError.failed("FileProviderPathFilter failed to reject ../db/vibearbor.sqlite")
        }
        logger.notice("Check 7/8 OK: FileProviderPathFilter checks verified")
    }

    // MARK: - 8. InternalCLIRouter M3 Verbs

    @MainActor
    private static func verifyInternalCLIRouterM3Verbs(
        router: InternalCLIRouter?,
        layout: AppGroupContainer.LayoutURLs,
        entitlementGate: EntitlementGate
    ) async throws {
        guard let router else {
            throw SmokeError.failed("InternalCLIRouter was not initialized")
        }

        let cwd = layout.repos.path
        let commands: [[String]] = [
            ["varbor", "panes", "list"],
            ["paradev", "browser", "list"],
            ["superset", "tasks", "list"],
            ["varbor", "pages", "list"],
        ]

        for argv in commands {
            let result = await router.execute(argv: argv, cwd: cwd)
            guard result.exitCode == 0 else {
                throw SmokeError.failed(
                    "CLI command '\(argv.joined(separator: " "))' failed with exit \(result.exitCode): \(result.stderr)"
                )
            }
        }

        // Verify read-only enforcement refuses mutating/executing CLI verbs.
        entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .trialNotStarted))
        defer { entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked) }

        let blockedCommands: [[String]] = [
            ["varbor", "pages", "publish", "smoke-blocked", "<p>blocked</p>"],
            ["superset", "tasks", "create", "smoke-blocked"],
            ["paradev", "browser", "open", "http://127.0.0.1:3000"],
        ]
        for argv in blockedCommands {
            let result = await router.execute(argv: argv, cwd: cwd)
            guard result.exitCode != 0 else {
                throw SmokeError.failed(
                    "CLI command '\(argv.joined(separator: " "))' unexpectedly succeeded in Read & Export Only mode"
                )
            }
        }

        logger.notice("Check 8/8 OK: InternalCLIRouter M3 verbs + Read & Export Only CLI gating verified")
    }
}

private actor CapturedCommandBox {
    struct Entry {
        let command: String
        let cwd: String
        let env: [String: String]
    }

    private var entries: [Entry] = []

    func record(command: String, cwd: String, env: [String: String]) {
        entries.append(Entry(command: command, cwd: cwd, env: env))
    }

    func snapshot() -> [Entry] {
        entries
    }
}
#endif
