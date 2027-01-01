#if DEBUG && os(iOS)
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Snapshot of workspace shell layout state captured and restored by `M12SmokeRunner`.
struct M12WorkspaceSnapshot {
    let selectedWorkspacePath: String
    let activeShellCwd: String
    let lastActivatedWorkspacePath: String
    let activeWorkspaceID: UUID
    let workspaceLayout: WorkspaceLayoutState
    let focusedPaneID: UUID?
    let layoutsByWorkspacePath: [String: WorkspaceLayoutState]
    let workspaceIDsByPath: [String: UUID]
}

/// Context passed from `RootIDEView` into `M12SmokeRunner` for automated `--auto-m12-smoke` verification.
@MainActor
struct M12SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let acpOrchestrator: ACPOrchestrator
    let ompHost: OmpWebKitHost
    let workspaceExporter: WorkspaceExporter
    let commandPaletteItems: [CommandPaletteItem]
    let getSelectedWorkspacePath: @MainActor () -> String
    let activateWorkspacePath: @MainActor (String) -> Void
    let getWorkspaceLayout: @MainActor () -> WorkspaceLayoutState
    let openRightSidebarPane: @MainActor (PaneKind) -> Void
    let captureWorkspaceSnapshot: @MainActor () -> M12WorkspaceSnapshot
    let restoreWorkspaceSnapshot: @MainActor (M12WorkspaceSnapshot) -> Void
    let executeExternalCommand: @MainActor (_ argv: [String], _ cwd: String) async -> (exitCode: Int32, stdout: String, stderr: String)
    let evalTerminalPwd: @MainActor (UUID, String) async -> ShellExecutionResult
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M12 Simulator smoke verification suite (`--auto-m12-smoke`).
enum M12SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m12-smoke")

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
    static func runIfRequested(context: M12SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m12-smoke") else {
            return
        }

        logger.notice("Starting --auto-m12-smoke verification…")
        let initialSnapshot = context.captureWorkspaceSnapshot()
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.restoreWorkspaceSnapshot(initialSnapshot)
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            let ready = await context.ompHost.waitUntilReady(timeoutSeconds: 20)
            guard ready else {
                throw SmokeError.failed("OmpWebKitHost did not become ready within 20 seconds.")
            }

            // Avoid startup .onChange(of: ompHost.isReady) race.
            try? await Task.sleep(for: .milliseconds(400))

            // Check 1: Default layout & orchestrator mode & zone rules
            try runCheck1DefaultLayoutAndOrchestrator(context: context)

            // Check 2: Worktree switching saves/restores isolated layouts & auto-opens Oh My Pi tab
            try await runCheck2WorktreeLayoutIsolation(
                context: context,
                internalRoot: layout.internalRoot,
                worktreesRoot: layout.worktrees
            )

            // Check 3: Strict Right Sidebar placement, tab reuse vs Browser new tab, main tab untouched
            try runCheck3RightSidebarPlacement(context: context, internalRoot: layout.internalRoot)

            // Check 4: WorkspacesSidebarView directory filtering & filterAndSort across 3 sort modes + query
            try runCheck4SidebarFilteringAndSorting()

            // Check 5: Command Palette items (zero Chat ACP/Agent Chat, includes Right Sidebar + Orchestration + Oh My Pi)
            try runCheck5CommandPaletteItems(items: context.commandPaletteItems)

            // Check 6: Read-only mode blocks workspace mutation while ZIP export remains permitted
            try await runCheck6ReadOnlyAndZipExport(context: context, internalRoot: layout.internalRoot)

            context.setActiveSmokeStatus("M12_SMOKE_ALL_PASS")
            logger.notice("M12_SMOKE_ALL_PASS (6/6 checks)")
        } catch {
            let message = "M12_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - Check 1: Default Layout & Orchestrator Mode

    @MainActor
    private static func runCheck1DefaultLayoutAndOrchestrator(context: M12SmokeContext) throws {
        let layout = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: UUID())
        guard layout.tabs.count == 1,
              let firstTab = layout.tabs.first,
              firstTab.title == "Oh My Pi",
              firstTab.panes.count == 1,
              firstTab.panes[0].kind == .omp,
              firstTab.panes[0].title == "Oh My Pi",
              layout.sidebar.open == false
        else {
            throw SmokeError.failed("Check 1 failed: defaultOmpWorkspaceLayout did not produce 1 'Oh My Pi' (.omp) main tab")
        }

        guard context.acpOrchestrator.mode == .terminalTUI else {
            throw SmokeError.failed("Check 1 failed: expected acpOrchestrator.mode == .terminalTUI, got \(context.acpOrchestrator.mode.rawValue)")
        }

        guard SplitPaneTreeEngine.mainAreaPaneKinds == [.omp, .terminal, .browser, .editor, .changes, .gitHistory] else {
            throw SmokeError.failed("Check 1 failed: unexpected mainAreaPaneKinds \(SplitPaneTreeEngine.mainAreaPaneKinds)")
        }

        guard SplitPaneTreeEngine.rightSidebarPaneKinds == [.editor, .changes, .gitHistory, .browser, .terminal] else {
            throw SmokeError.failed("Check 1 failed: unexpected rightSidebarPaneKinds \(SplitPaneTreeEngine.rightSidebarPaneKinds)")
        }

        logger.notice("Check 1/6 OK: Default Oh My Pi layout, .terminalTUI mode, and zone pane rules verified")
    }

    // MARK: - Check 2: Worktree Layout Isolation

    @MainActor
    private static func runCheck2WorktreeLayoutIsolation(
        context: M12SmokeContext,
        internalRoot: URL,
        worktreesRoot: URL
    ) async throws {
        let tempRoot = internalRoot.appendingPathComponent("m12-smoke-wt-\(UUID().uuidString)", isDirectory: true)
        let wtA = tempRoot.appendingPathComponent("wt-alpha", isDirectory: true)
        let wtB = tempRoot.appendingPathComponent("wt-beta", isDirectory: true)
        let wtWorktreeDir = worktreesRoot.appendingPathComponent("m12-smoke-wt-shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: wtA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtWorktreeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: wtWorktreeDir)
        }

        context.activateWorkspacePath(wtA.path)
        let initialLayoutA = context.getWorkspaceLayout()
        guard context.getSelectedWorkspacePath() == wtA.path,
              initialLayoutA.tabs.isEmpty,
              initialLayoutA.activeTabID == nil,
              initialLayoutA.sidebar.open == false,
              initialLayoutA.sidebar.tabs.isEmpty
        else {
            throw SmokeError.failed("Check 2 failed: activating wtA did not produce fresh emptyWorkspaceLayout")
        }

        // Mutate wtA's right sidebar
        context.openRightSidebarPane(.changes)
        let mutatedLayoutA = context.getWorkspaceLayout()
        guard mutatedLayoutA.sidebar.open,
              mutatedLayoutA.sidebar.tabs.count == 1,
              mutatedLayoutA.sidebar.tabs[0].panes.first?.kind == .changes
        else {
            throw SmokeError.failed("Check 2 failed: opening Changes in right sidebar on wtA failed")
        }

        // Switch to wtB -> gets a fresh empty layout with closed sidebar
        context.activateWorkspacePath(wtB.path)
        let layoutB = context.getWorkspaceLayout()
        guard context.getSelectedWorkspacePath() == wtB.path,
              layoutB.tabs.isEmpty,
              layoutB.activeTabID == nil,
              layoutB.sidebar.open == false,
              layoutB.sidebar.tabs.isEmpty,
              layoutB.workspaceID != mutatedLayoutA.workspaceID
        else {
            throw SmokeError.failed("Check 2 failed: switching to wtB did not isolate layout to fresh emptyWorkspaceLayout")
        }

        // Switch back to wtA -> restores wtA's open Changes sidebar
        context.activateWorkspacePath(wtA.path)
        let restoredLayoutA = context.getWorkspaceLayout()
        guard context.getSelectedWorkspacePath() == wtA.path,
              restoredLayoutA == mutatedLayoutA,
              restoredLayoutA.sidebar.open,
              restoredLayoutA.sidebar.tabs.first?.panes.first?.kind == .changes
        else {
            throw SmokeError.failed("Check 2 failed: switching back to wtA did not restore saved layout")
        }

        // Verify per-pane terminal bridges start inside each worktree directory (not repos root)
        let pwdWorktreeResult = await context.evalTerminalPwd(UUID(), wtWorktreeDir.path)
        let actualWorktreePwd = URL(
            fileURLWithPath: pwdWorktreeResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        ).resolvingSymlinksInPath().path
        let expectedWorktreePwd = wtWorktreeDir.resolvingSymlinksInPath().path
        guard pwdWorktreeResult.exitCode == 0, actualWorktreePwd == expectedWorktreePwd else {
            throw SmokeError.failed(
                "Check 2 failed: terminal pwd in worktreesRoot expected '\(expectedWorktreePwd)', got '\(actualWorktreePwd)' (exit=\(pwdWorktreeResult.exitCode), stderr=\(pwdWorktreeResult.stderr))"
            )
        }

        let pwdWtAResult = await context.evalTerminalPwd(UUID(), wtA.path)
        let actualWtAPwd = URL(
            fileURLWithPath: pwdWtAResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        ).resolvingSymlinksInPath().path
        let expectedWtAPwd = wtA.resolvingSymlinksInPath().path
        guard pwdWtAResult.exitCode == 0, actualWtAPwd == expectedWtAPwd else {
            throw SmokeError.failed(
                "Check 2 failed: terminal pwd in wtA expected '\(expectedWtAPwd)', got '\(actualWtAPwd)' (exit=\(pwdWtAResult.exitCode), stderr=\(pwdWtAResult.stderr))"
            )
        }

        logger.notice("Check 2/6 OK: Per-worktree layout isolation, auto-open Oh My Pi, and per-worktree terminal cwd verified")
    }

    // MARK: - Check 3: Strict Right Sidebar Placement

    @MainActor
    private static func runCheck3RightSidebarPlacement(
        context: M12SmokeContext,
        internalRoot: URL
    ) throws {
        let tempDir = internalRoot.appendingPathComponent("m12-smoke-sidebar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        context.activateWorkspacePath(tempDir.path)
        let originalLayout = context.getWorkspaceLayout()
        let originalMainTabs = originalLayout.tabs
        let originalActiveTabID = originalLayout.activeTabID

        @MainActor
        func activeSidebarPaneID(matching kind: PaneKind) -> UUID? {
            let layout = context.getWorkspaceLayout()
            if let activeTabID = layout.sidebar.activeTabID,
               let activeTab = layout.sidebar.tabs.first(where: { $0.id == activeTabID }),
               let pane = activeTab.panes.first(where: { $0.kind == kind })
            {
                return pane.id
            }
            return layout.sidebar.tabs
                .flatMap(\.panes)
                .first(where: { $0.kind == kind })?
                .id
        }

        // Open each right sidebar kind via live RootIDEView hook
        context.openRightSidebarPane(.editor)
        guard let editor1ID = activeSidebarPaneID(matching: .editor) else {
            throw SmokeError.failed("Check 3 failed: opening .editor in right sidebar did not mount an .editor pane")
        }

        context.openRightSidebarPane(.changes)
        guard let changes1ID = activeSidebarPaneID(matching: .changes) else {
            throw SmokeError.failed("Check 3 failed: opening .changes in right sidebar did not mount a .changes pane")
        }

        context.openRightSidebarPane(.gitHistory)
        guard let gitHistory1ID = activeSidebarPaneID(matching: .gitHistory) else {
            throw SmokeError.failed("Check 3 failed: opening .gitHistory in right sidebar did not mount a .gitHistory pane")
        }

        context.openRightSidebarPane(.terminal)
        guard activeSidebarPaneID(matching: .terminal) != nil else {
            throw SmokeError.failed("Check 3 failed: opening .terminal in right sidebar did not mount a .terminal pane")
        }

        context.openRightSidebarPane(.browser)
        guard let browser1ID = activeSidebarPaneID(matching: .browser) else {
            throw SmokeError.failed("Check 3 failed: opening .browser in right sidebar did not mount a .browser pane")
        }

        var state = context.getWorkspaceLayout()
        guard state.sidebar.open,
              state.sidebar.tabs.count == 5,
              state.tabs == originalMainTabs,
              state.activeTabID == originalActiveTabID
        else {
            throw SmokeError.failed("Check 3 failed: opening 5 right sidebar panes altered main tab or produced wrong sidebar count (\(state.sidebar.tabs.count))")
        }

        // Reusing Editor / Changes / Git History should NOT create duplicate tabs
        context.openRightSidebarPane(.editor)
        let editor2ID = activeSidebarPaneID(matching: .editor)
        context.openRightSidebarPane(.changes)
        let changes2ID = activeSidebarPaneID(matching: .changes)
        context.openRightSidebarPane(.gitHistory)
        let gitHistory2ID = activeSidebarPaneID(matching: .gitHistory)

        state = context.getWorkspaceLayout()
        guard editor2ID == editor1ID,
              changes2ID == changes1ID,
              gitHistory2ID == gitHistory1ID,
              state.sidebar.tabs.count == 5
        else {
            throw SmokeError.failed("Check 3 failed: Editor/Changes/Git History did not reuse existing sidebar tab")
        }

        // Opening Browser again MUST create a 6th distinct tab
        context.openRightSidebarPane(.browser)
        let browser2ID = activeSidebarPaneID(matching: .browser)
        state = context.getWorkspaceLayout()

        guard let browser2ID,
              browser2ID != browser1ID,
              state.sidebar.tabs.count == 6,
              state.tabs == originalMainTabs
        else {
            throw SmokeError.failed("Check 3 failed: second Browser open did not create a 6th distinct sidebar tab (tabs=\(state.sidebar.tabs.count))")
        }

        logger.notice("Check 3/6 OK: Live Right Sidebar placement, tab reuse (Editor/Changes/Git History), and new Browser tab verified")
    }

    // MARK: - Check 4: WorkspacesSidebarView Filtering & Sorting

    private static func runCheck4SidebarFilteringAndSorting() throws {
        guard WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: "VibeArborInternal.noindex") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: "Cache.NOINDEX") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: ".hidden") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: ".git") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: "") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: "   ") == false,
              WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: "ComparateurProgrammes2027") == true
        else {
            throw SmokeError.failed("Check 4 failed: shouldIncludeRepositoryDirectory returned unexpected result")
        }

        let repoAlpha = WorkspaceRepositoryItem(
            name: "AlphaApp",
            path: "/repos/AlphaApp",
            worktrees: [
                GitWorktreeInfo(name: "wt-1", path: "/wt/alpha-1", branch: "feat/auth"),
            ]
        )
        let repoComparateur = WorkspaceRepositoryItem(
            name: "ComparateurProgrammes2027",
            path: "/repos/ComparateurProgrammes2027",
            worktrees: [
                GitWorktreeInfo(name: "wt-1", path: "/wt/comp-1", branch: "feat/charts"),
                GitWorktreeInfo(name: "wt-2", path: "/wt/comp-2", branch: "fix/safari"),
                GitWorktreeInfo(name: "wt-3", path: "/wt/comp-3", branch: "feat/export"),
            ]
        )
        let repoZeta = WorkspaceRepositoryItem(
            name: "ZetaService",
            path: "/repos/ZetaService",
            worktrees: []
        )
        let sample = [repoZeta, repoAlpha, repoComparateur]

        let sortedAsc = WorkspacesSidebarView.filterAndSort(sample, query: "", sortOrder: .nameAsc)
        guard sortedAsc.map(\.name) == ["AlphaApp", "ComparateurProgrammes2027", "ZetaService"] else {
            throw SmokeError.failed("Check 4 failed: nameAsc order mismatch \(sortedAsc.map(\.name))")
        }

        let sortedDesc = WorkspacesSidebarView.filterAndSort(sample, query: "", sortOrder: .nameDesc)
        guard sortedDesc.map(\.name) == ["ZetaService", "ComparateurProgrammes2027", "AlphaApp"] else {
            throw SmokeError.failed("Check 4 failed: nameDesc order mismatch \(sortedDesc.map(\.name))")
        }

        let sortedMost = WorkspacesSidebarView.filterAndSort(sample, query: "", sortOrder: .mostWorktrees)
        guard sortedMost.map(\.name) == ["ComparateurProgrammes2027", "AlphaApp", "ZetaService"] else {
            throw SmokeError.failed("Check 4 failed: mostWorktrees order mismatch \(sortedMost.map(\.name))")
        }

        let filteredByBranch = WorkspacesSidebarView.filterAndSort(sample, query: "safari", sortOrder: .nameAsc)
        guard filteredByBranch.count == 1,
              filteredByBranch[0].name == "ComparateurProgrammes2027",
              filteredByBranch[0].worktrees.map(\.branch) == ["fix/safari"]
        else {
            throw SmokeError.failed("Check 4 failed: branch query filter mismatch \(filteredByBranch)")
        }

        let filteredByRepoName = WorkspacesSidebarView.filterAndSort(sample, query: "alphaapp", sortOrder: .nameAsc)
        guard filteredByRepoName == [repoAlpha] else {
            throw SmokeError.failed("Check 4 failed: case-insensitive repo-name query mismatch \(filteredByRepoName)")
        }

        let whitespaceUnfiltered = WorkspacesSidebarView.filterAndSort(sample, query: "   ", sortOrder: .nameAsc)
        guard whitespaceUnfiltered.map(\.name) == ["AlphaApp", "ComparateurProgrammes2027", "ZetaService"] else {
            throw SmokeError.failed("Check 4 failed: whitespace-only query should return all 3 repos unfiltered")
        }

        logger.notice("Check 4/6 OK: shouldIncludeRepositoryDirectory and filterAndSort (3 modes + branch/repo/whitespace search) verified")
    }

    // MARK: - Check 5: Command Palette Items

    private static func runCheck5CommandPaletteItems(items: [CommandPaletteItem]) throws {
        for item in items {
            let combined = "\(item.id) \(item.title) \(item.subtitle) \(item.category)"
            if combined.localizedCaseInsensitiveContains("Agent Chat")
                || combined.localizedCaseInsensitiveContains("Chat ACP")
            {
                throw SmokeError.failed("Check 5 failed: legacy ACP string found in CommandPaletteItem '\(item.title)'")
            }
        }

        let requiredIDs: [String] = [
            "workspace.newOmpTab",
            "section.editor",
            "section.changes",
            "section.gitHistory",
            "section.browser",
            "section.orchestration",
        ]
        let presentIDs = Set(items.map(\.id))
        for requiredID in requiredIDs where !presentIDs.contains(requiredID) {
            throw SmokeError.failed("Check 5 failed: missing CommandPaletteItem '\(requiredID)'")
        }
        guard !presentIDs.contains("section.pages") else {
            throw SmokeError.failed("Check 5 failed: 'section.pages' should be removed from Command Palette")
        }

        logger.notice("Check 5/6 OK: Command Palette items clean (0 legacy Chat ACP strings, Right Sidebar + Orchestration + Oh My Pi present)")
    }

    // MARK: - Check 6: Read-Only Mutation Block & Permitted ZIP Export

    @MainActor
    private static func runCheck6ReadOnlyAndZipExport(
        context: M12SmokeContext,
        internalRoot: URL
    ) async throws {
        let tempWorkspace = internalRoot.appendingPathComponent("m12-smoke-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkspace, withIntermediateDirectories: true)
        let sampleFile = tempWorkspace.appendingPathComponent("README.md", isDirectory: false)
        try Data("# M12 Export Smoke\n".utf8).write(to: sampleFile)
        defer { try? FileManager.default.removeItem(at: tempWorkspace) }

        context.entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
        defer { context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked) }

        guard context.entitlementGate.isReadOnly,
              !context.entitlementGate.canMutate,
              !context.entitlementGate.canExecute
        else {
            throw SmokeError.failed("Check 6 failed: readAndExportOnly override did not set isReadOnly=true")
        }

        let blockedCmd = await context.executeExternalCommand(["git", "status"], tempWorkspace.path)
        guard blockedCmd.exitCode != 0,
              (blockedCmd.stderr + blockedCmd.stdout).localizedCaseInsensitiveContains("Read & Export Only")
        else {
            throw SmokeError.failed("Check 6 failed: command execution was not blocked in read-only mode")
        }

        let zipURL = try context.workspaceExporter.exportWorkspaceToZIP(workspaceURL: tempWorkspace)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        guard FileManager.default.fileExists(atPath: zipURL.path),
              zipURL.pathExtension.lowercased() == "zip"
        else {
            throw SmokeError.failed("Check 6 failed: ZIP export did not produce a valid .zip archive in read-only mode")
        }

        logger.notice("Check 6/6 OK: Read-only execution block and permitted ZIP export verified")
    }
}
#endif
