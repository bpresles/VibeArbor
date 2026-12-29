import CoreGraphics
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M13 Touch Polish, Sidebar Resize & Changes Summary")
struct M13TouchPolishTests {
    // MARK: - Helpers

    private func makeIsolatedUserDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "app.vibearbor.m13tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    // MARK: - 1. SidebarLayoutState Codable

    @Test("SidebarLayoutState encodes and decodes widthFraction and decodes legacy JSON without widthFraction")
    func sidebarLayoutStateWidthFractionCodable() throws {
        let tabID = UUID()
        let paneID = UUID()
        let tab = WorkspaceTabState(
            id: tabID,
            title: "Changes",
            layout: .pane(paneID: paneID),
            panes: [PaneDescriptor(id: paneID, kind: .changes, title: "Changes")]
        )

        let modern = SidebarLayoutState(
            open: true,
            fullScreen: false,
            activeTabID: tabID,
            tabs: [tab],
            widthFraction: 0.44
        )
        let encoded = try JSONEncoder().encode(modern)
        let decoded = try JSONDecoder().decode(SidebarLayoutState.self, from: encoded)
        #expect(decoded == modern)
        #expect(decoded.widthFraction == 0.44)

        let legacyJSON = """
        {
          "open": true,
          "fullScreen": false,
          "activeTabID": "\(tabID.uuidString)",
          "tabs": [
            {
              "id": "\(tabID.uuidString)",
              "title": "Changes",
              "layout": {
                "pane": {
                  "paneID": "\(paneID.uuidString)"
                }
              },
              "panes": [
                {
                  "id": "\(paneID.uuidString)",
                  "kind": "changes",
                  "title": "Changes"
                }
              ]
            }
          ]
        }
        """
        let legacyDecoded = try JSONDecoder().decode(
            SidebarLayoutState.self,
            from: Data(legacyJSON.utf8)
        )
        #expect(legacyDecoded.open == true)
        #expect(legacyDecoded.fullScreen == false)
        #expect(legacyDecoded.activeTabID == tabID)
        #expect(legacyDecoded.tabs.count == 1)
        #expect(legacyDecoded.widthFraction == nil)
    }

    // MARK: - 2. SplitPaneTreeEngine.resizeSidebar & Preservation

    @Test("SplitPaneTreeEngine.resizeSidebar clamps bounds and guards non-finite values")
    func resizeSidebarClampingAndNonFiniteGuard() {
        let initial = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: UUID())
        #expect(initial.sidebar.widthFraction == nil)

        let valid = SplitPaneTreeEngine.resizeSidebar(in: initial, widthFraction: 0.45)
        #expect(valid.sidebar.widthFraction == 0.45)

        let clampedLow = SplitPaneTreeEngine.resizeSidebar(in: valid, widthFraction: 0.05)
        #expect(clampedLow.sidebar.widthFraction == SplitPaneTreeEngine.minimumSidebarWidthFraction)

        let clampedHigh = SplitPaneTreeEngine.resizeSidebar(in: valid, widthFraction: 0.92)
        #expect(clampedHigh.sidebar.widthFraction == SplitPaneTreeEngine.maximumSidebarWidthFraction)

        let nanIgnored = SplitPaneTreeEngine.resizeSidebar(in: valid, widthFraction: .nan)
        #expect(nanIgnored.sidebar.widthFraction == 0.45)

        let posInfIgnored = SplitPaneTreeEngine.resizeSidebar(in: valid, widthFraction: .infinity)
        #expect(posInfIgnored.sidebar.widthFraction == 0.45)

        let negInfIgnored = SplitPaneTreeEngine.resizeSidebar(in: valid, widthFraction: -.infinity)
        #expect(negInfIgnored.sidebar.widthFraction == 0.45)
    }

    @Test("SplitPaneTreeEngine preserves sidebar.widthFraction across all layout operations")
    func widthFractionPreservedAcrossAllOperations() {
        let fraction = 0.51
        var state = SplitPaneTreeEngine.resizeSidebar(
            in: SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: UUID()),
            widthFraction: fraction
        )
        let mainPaneID = state.tabs[0].panes[0].id

        // openSidebarPane
        let openedChanges = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .changes,
            title: "Changes"
        )
        state = openedChanges.state
        #expect(state.sidebar.widthFraction == fraction)

        // openOrFocusBrowserInSidebar
        let openedBrowser = SplitPaneTreeEngine.openOrFocusBrowserInSidebar(
            in: state,
            urlString: "http://127.0.0.1:3000"
        )
        state = openedBrowser.state
        #expect(state.sidebar.widthFraction == fraction)

        // split
        let splitPane = PaneDescriptor(kind: .terminal, title: "Terminal")
        state = SplitPaneTreeEngine.split(
            in: state,
            paneID: mainPaneID,
            direction: .right,
            newPane: splitPane
        )
        #expect(state.sidebar.widthFraction == fraction)

        // resize & resizeSplitAtPath & equalize
        state = SplitPaneTreeEngine.resize(in: state, paneID: mainPaneID, ratio: 0.6)
        #expect(state.sidebar.widthFraction == fraction)

        state = SplitPaneTreeEngine.resizeSplitAtPath(
            in: state,
            tabID: state.tabs[0].id,
            path: [],
            ratio: 0.4
        )
        #expect(state.sidebar.widthFraction == fraction)

        state = SplitPaneTreeEngine.equalize(in: state)
        #expect(state.sidebar.widthFraction == fraction)

        // newTab (both main and sidebar)
        let extraMain = PaneDescriptor(kind: .editor, title: "Editor")
        state = SplitPaneTreeEngine.newTab(in: state, pane: extraMain, inSidebar: false).state
        #expect(state.sidebar.widthFraction == fraction)

        let extraSidebar = PaneDescriptor(kind: .terminal, title: "Sidebar Shell")
        state = SplitPaneTreeEngine.newTab(in: state, pane: extraSidebar, inSidebar: true).state
        #expect(state.sidebar.widthFraction == fraction)

        // focus & swap
        state = SplitPaneTreeEngine.focus(in: state, paneID: openedChanges.paneID)
        #expect(state.sidebar.widthFraction == fraction)

        state = SplitPaneTreeEngine.swap(in: state, paneA: splitPane.id, paneB: extraSidebar.id)
        #expect(state.sidebar.widthFraction == fraction)

        // setSidebar
        state = SplitPaneTreeEngine.setSidebar(in: state, open: false)
        #expect(state.sidebar.widthFraction == fraction)
        state = SplitPaneTreeEngine.setSidebar(in: state, open: true, fullScreen: true)
        #expect(state.sidebar.widthFraction == fraction)

        // close all sidebar panes
        state = SplitPaneTreeEngine.close(in: state, paneID: openedChanges.paneID)
        #expect(state.sidebar.widthFraction == fraction)
        state = SplitPaneTreeEngine.close(in: state, paneID: openedBrowser.paneID)
        #expect(state.sidebar.widthFraction == fraction)
        state = SplitPaneTreeEngine.close(in: state, paneID: splitPane.id)
        #expect(state.sidebar.open == false)
        #expect(state.sidebar.widthFraction == fraction)
    }

    // MARK: - 3. SplitPaneTreeEngine.computeAreaWidths

    @Test("SplitPaneTreeEngine.computeAreaWidths satisfies width invariants across device sizes")
    func computeAreaWidthsAcrossSizes() {
        let divider: CGFloat = 10

        // Closed sidebar uses full width for main
        let closed = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 834,
            sidebarOpen: false,
            sidebarFullScreen: false,
            sidebarWidthFraction: 0.45,
            dividerThickness: divider
        )
        #expect(closed == SplitAreaWidths(showMain: true, mainWidth: 834, showSidebar: false, sidebarWidth: 0))

        // Fullscreen sidebar uses full width for sidebar
        let fullScreen = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 834,
            sidebarOpen: true,
            sidebarFullScreen: true,
            sidebarWidthFraction: 0.38,
            dividerThickness: divider
        )
        #expect(fullScreen == SplitAreaWidths(showMain: false, mainWidth: 0, showSidebar: true, sidebarWidth: 834))

        // Narrow (< 360 pt) collapses to sidebar-only when open
        let narrow = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 320,
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarWidthFraction: 0.38,
            dividerThickness: divider
        )
        #expect(narrow == SplitAreaWidths(showMain: false, mainWidth: 0, showSidebar: true, sidebarWidth: 320))

        // Compact split (500 pt): minMain = 120, minSidebar = 120
        let compact = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 500,
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarWidthFraction: 0.22,
            dividerThickness: divider
        )
        #expect(compact.showMain && compact.showSidebar)
        #expect(compact.mainWidth >= 120)
        #expect(compact.sidebarWidth >= 120)
        #expect(compact.mainWidth + compact.sidebarWidth + divider == 500)

        // Intermediate split (541 pt): minMain = 260, minSidebar = 260
        let intermediate = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 541,
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarWidthFraction: 0.22,
            dividerThickness: divider
        )
        #expect(intermediate.showMain && intermediate.showSidebar)
        #expect(intermediate.mainWidth >= 260)
        #expect(intermediate.sidebarWidth >= 260)
        #expect(intermediate.mainWidth + intermediate.sidebarWidth + divider == 541)

        // iPad 11" (834 pt): minMain = 260, minSidebar = 290
        for fraction in [nil, 0.1, 0.22, 0.38, 0.55, 0.65, 0.9, .nan] as [Double?] {
            let iPad11 = SplitPaneTreeEngine.computeAreaWidths(
                totalWidth: 834,
                sidebarOpen: true,
                sidebarFullScreen: false,
                sidebarWidthFraction: fraction,
                dividerThickness: divider
            )
            #expect(iPad11.showMain && iPad11.showSidebar)
            #expect(iPad11.mainWidth >= 260)
            #expect(iPad11.sidebarWidth >= 290)
            #expect(iPad11.mainWidth + iPad11.sidebarWidth + divider == 834)
        }

        // iPad 13" (1366 pt)
        let iPad13 = SplitPaneTreeEngine.computeAreaWidths(
            totalWidth: 1366,
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarWidthFraction: 0.5,
            dividerThickness: divider
        )
        #expect(iPad13.showMain && iPad13.showSidebar)
        #expect(iPad13.mainWidth >= 260)
        #expect(iPad13.sidebarWidth >= 290)
        #expect(iPad13.mainWidth + iPad13.sidebarWidth + divider == 1366)
    }

    // MARK: - 4. SplitPaneTreeEngine.openOrFocusMainTab

    @Test("openOrFocusMainTab creates main tab once, focuses on repeat calls, and ignores sidebar tabs")
    func openOrFocusMainTabBehavior() {
        var state = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: UUID())
        let ompTabID = state.tabs[0].id

        // Put a .changes pane in the right sidebar first to confirm independence.
        let sidebarChanges = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .changes,
            title: "Changes"
        )
        state = sidebarChanges.state
        #expect(state.tabs.count == 1)
        #expect(state.sidebar.tabs.count == 1)

        // First call creates a main .changes tab without touching the sidebar tab.
        let firstMainChangesID = UUID()
        let first = SplitPaneTreeEngine.openOrFocusMainTab(
            in: state,
            kind: .changes,
            title: "Changes",
            paneID: firstMainChangesID
        )
        #expect(first.paneID == firstMainChangesID)
        #expect(first.state.tabs.count == 2)
        #expect(first.state.activeTabID == first.state.tabs[1].id)
        #expect(first.state.sidebar.tabs.count == 1)
        #expect(first.paneID != sidebarChanges.paneID)

        // Switch back to the Oh My Pi main tab.
        let switchedBack = WorkspaceLayoutState(
            workspaceID: first.state.workspaceID,
            activeTabID: ompTabID,
            tabs: first.state.tabs,
            sidebar: first.state.sidebar
        )

        // Second call focuses the existing main .changes tab without duplicating.
        let second = SplitPaneTreeEngine.openOrFocusMainTab(
            in: switchedBack,
            kind: .changes,
            title: "Changes"
        )
        #expect(second.paneID == firstMainChangesID)
        #expect(second.state.tabs.count == 2)
        #expect(second.state.activeTabID == first.state.tabs[1].id)
    }

    // MARK: - 5. AppPreferencesStore.rightSidebarWidthFraction

    @Test("AppPreferencesStore persists, clamps, and resets rightSidebarWidthFraction")
    @MainActor
    func appPreferencesStoreRightSidebarWidthFraction() {
        let (defaults, suiteName) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.rightSidebarWidthFraction == SplitPaneTreeEngine.defaultSidebarWidthFraction)

        store.rightSidebarWidthFraction = 0.52
        #expect(store.rightSidebarWidthFraction == 0.52)

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.rightSidebarWidthFraction == 0.52)

        reloaded.rightSidebarWidthFraction = 0.05
        #expect(reloaded.rightSidebarWidthFraction == SplitPaneTreeEngine.minimumSidebarWidthFraction)

        reloaded.rightSidebarWidthFraction = 0.99
        #expect(reloaded.rightSidebarWidthFraction == SplitPaneTreeEngine.maximumSidebarWidthFraction)

        reloaded.rightSidebarWidthFraction = .nan
        #expect(reloaded.rightSidebarWidthFraction == SplitPaneTreeEngine.defaultSidebarWidthFraction)

        reloaded.rightSidebarWidthFraction = .infinity
        #expect(reloaded.rightSidebarWidthFraction == SplitPaneTreeEngine.defaultSidebarWidthFraction)

        reloaded.rightSidebarWidthFraction = 0.48
        reloaded.resetToDefaults()
        #expect(reloaded.rightSidebarWidthFraction == SplitPaneTreeEngine.defaultSidebarWidthFraction)

        let afterReset = AppPreferencesStore(defaults: defaults)
        #expect(afterReset.rightSidebarWidthFraction == SplitPaneTreeEngine.defaultSidebarWidthFraction)
    }

    // MARK: - 6. GitUntrackedDiffBuilder.summarize

    @Test("GitUntrackedDiffBuilder.summarize computes clean, modified-only, and tracked+untracked summaries")
    func summarizeGitDiffs() {
        // Clean
        let clean = GitUntrackedDiffBuilder.summarize(
            status: GitRepoStatus(branch: "main", changes: []),
            diffs: []
        )
        #expect(clean == .zero)
        #expect(clean.hasChanges == false)

        // Modified only (including staged + unstaged duplicate path in status)
        let modifiedStatus = GitRepoStatus(
            branch: "feat/m13",
            changes: [
                GitFileChange(path: "Sources/A.swift", status: .modified, staged: true),
                GitFileChange(path: "Sources/A.swift", status: .modified, staged: false),
                GitFileChange(path: "Sources/B.swift", status: .deleted, staged: false),
            ]
        )
        let modifiedDiffs = [
            GitDiffEntry(path: "Sources/A.swift", patch: "...", additions: 12, deletions: 4),
            GitDiffEntry(path: "Sources/B.swift", patch: "...", additions: 0, deletions: 9),
        ]
        let modifiedSummary = GitUntrackedDiffBuilder.summarize(status: modifiedStatus, diffs: modifiedDiffs)
        #expect(modifiedSummary == GitDiffSummary(changedFileCount: 2, additions: 12, deletions: 13))
        #expect(modifiedSummary.hasChanges == true)

        // Tracked + untracked + negative-count guard + status-nil fallback
        let mixedStatus = GitRepoStatus(
            branch: "feat/m13",
            changes: [
                GitFileChange(path: "Sources/A.swift", status: .modified, staged: false),
                GitFileChange(path: "README.md", status: .untracked, staged: false),
                GitFileChange(path: "Empty.txt", status: .untracked, staged: false),
            ]
        )
        let mixedDiffs = [
            GitDiffEntry(path: "Sources/A.swift", patch: "...", additions: 5, deletions: 2),
            GitDiffEntry(path: "README.md", patch: "...", additions: 18, deletions: 0),
            GitDiffEntry(path: "Extra.swift", patch: "...", additions: -3, deletions: 1),
        ]
        let mixedSummary = GitUntrackedDiffBuilder.summarize(status: mixedStatus, diffs: mixedDiffs)
        #expect(mixedSummary == GitDiffSummary(changedFileCount: 4, additions: 23, deletions: 3))

        let nilStatusSummary = GitUntrackedDiffBuilder.summarize(status: nil, diffs: mixedDiffs)
        #expect(nilStatusSummary == GitDiffSummary(changedFileCount: 3, additions: 23, deletions: 3))
    }

    // MARK: - 7. Left Sidebar Split Layout & Width Persistence

    @Test("SplitPaneTreeEngine.computeLeftSidebarLayout handles closed, overlay, and side-by-side clamping")
    func computeLeftSidebarLayoutBehavior() {
        let divider: CGFloat = 10

        // Closed sidebar uses full width for detail
        let closed = SplitPaneTreeEngine.computeLeftSidebarLayout(
            totalWidth: 1194,
            sidebarOpen: false,
            requestedWidth: 320,
            dividerThickness: divider
        )
        #expect(closed.showSidebar == false)
        #expect(closed.useOverlay == false)
        #expect(closed.sidebarWidth == 0)
        #expect(closed.detailWidth == 1194)

        // Narrow widths (< 610 pt) use overlay drawer while keeping full detail width
        for narrowWidth in [375, 590, 609] as [CGFloat] {
            let overlay = SplitPaneTreeEngine.computeLeftSidebarLayout(
                totalWidth: narrowWidth,
                sidebarOpen: true,
                requestedWidth: 320,
                dividerThickness: divider
            )
            #expect(overlay.showSidebar == true)
            #expect(overlay.useOverlay == true)
            #expect(overlay.detailWidth == narrowWidth)
            #expect(overlay.sidebarWidth == min(280, floor(narrowWidth * 0.82)))
            #expect(overlay.maxAllowedSidebarWidth == overlay.sidebarWidth)
        }

        // Exact side-by-side threshold (610 pt = 240 + 360 + 10)
        let threshold = SplitPaneTreeEngine.computeLeftSidebarLayout(
            totalWidth: 610,
            sidebarOpen: true,
            requestedWidth: 320,
            dividerThickness: divider
        )
        #expect(threshold.showSidebar == true)
        #expect(threshold.useOverlay == false)
        #expect(threshold.sidebarWidth == 240)
        #expect(threshold.detailWidth == 360)

        // Standard iPad sizes clamp requestedWidth cleanly and guarantee detailWidth >= 360
        for totalWidth in [834, 1194, 1366] as [CGFloat] {
            for requested in [-100, 100, 240, 280, 360, 460, 999, .nan, .infinity, -.infinity] as [CGFloat] {
                let layout = SplitPaneTreeEngine.computeLeftSidebarLayout(
                    totalWidth: totalWidth,
                    sidebarOpen: true,
                    requestedWidth: requested,
                    dividerThickness: divider
                )
                #expect(layout.showSidebar == true)
                #expect(layout.useOverlay == false)
                #expect(layout.sidebarWidth >= SplitPaneTreeEngine.minimumLeftSidebarWidth)
                #expect(layout.sidebarWidth <= layout.maxAllowedSidebarWidth)
                #expect(layout.maxAllowedSidebarWidth <= SplitPaneTreeEngine.maximumLeftSidebarWidth)
                #expect(layout.detailWidth >= SplitPaneTreeEngine.minimumDetailWidthWithLeftSidebar)
                #expect(layout.sidebarWidth + divider + layout.detailWidth == totalWidth)
            }
        }
    }

    @Test("AppPreferencesStore persists, clamps, and resets leftSidebarWidth")
    @MainActor
    func appPreferencesStoreLeftSidebarWidth() {
        let (defaults, suiteName) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.leftSidebarWidth == Double(SplitPaneTreeEngine.defaultLeftSidebarWidth))

        store.leftSidebarWidth = 340
        #expect(store.leftSidebarWidth == 340)

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.leftSidebarWidth == 340)

        reloaded.leftSidebarWidth = 100
        #expect(reloaded.leftSidebarWidth == Double(SplitPaneTreeEngine.minimumLeftSidebarWidth))

        reloaded.leftSidebarWidth = 900
        #expect(reloaded.leftSidebarWidth == Double(SplitPaneTreeEngine.maximumLeftSidebarWidth))

        reloaded.leftSidebarWidth = .nan
        #expect(reloaded.leftSidebarWidth == Double(SplitPaneTreeEngine.defaultLeftSidebarWidth))

        reloaded.leftSidebarWidth = .infinity
        #expect(reloaded.leftSidebarWidth == Double(SplitPaneTreeEngine.defaultLeftSidebarWidth))

        reloaded.leftSidebarWidth = 350
        reloaded.resetToDefaults()
        #expect(reloaded.leftSidebarWidth == Double(SplitPaneTreeEngine.defaultLeftSidebarWidth))

        let afterReset = AppPreferencesStore(defaults: defaults)
        #expect(afterReset.leftSidebarWidth == Double(SplitPaneTreeEngine.defaultLeftSidebarWidth))
    }

    // MARK: - 8. PackageScriptParser Discovery & Shell Quoting

    @Test("PackageScriptParser.orderedPackageScripts prioritizes primary scripts, filters invalid names, and handles missing/invalid JSON")
    func orderedPackageScriptsBehavior() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-pkgscripts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Missing package.json
        #expect(PackageScriptParser.orderedPackageScripts(at: tempDir.path).isEmpty)

        // Invalid JSON
        let pkgURL = tempDir.appendingPathComponent("package.json")
        try Data("{not json".utf8).write(to: pkgURL)
        #expect(PackageScriptParser.orderedPackageScripts(at: tempDir.path).isEmpty)

        // Valid JSON with primary + custom + newline-injected script names
        let pkgObject: [String: Any] = [
            "name": "demo",
            "scripts": [
                "z-deploy": "echo deploy",
                "alpha": "echo alpha",
                "test": "vitest run",
                "build": "vite build",
                "dev": "vite",
                "bad\nscript": "rm -rf /",
                "bad\rscript": "echo nope",
                "": "echo empty",
            ],
        ]
        let pkgData = try JSONSerialization.data(withJSONObject: pkgObject, options: [])
        try pkgData.write(to: pkgURL)

        let ordered = PackageScriptParser.orderedPackageScripts(at: tempDir.path)
        #expect(ordered == [
            PackageScriptItem(name: "dev", command: "vite"),
            PackageScriptItem(name: "build", command: "vite build"),
            PackageScriptItem(name: "test", command: "vitest run"),
            PackageScriptItem(name: "alpha", command: "echo alpha"),
            PackageScriptItem(name: "z-deploy", command: "echo deploy"),
        ])
    }

    @Test("PackageScriptParser.shellCommand formats safe unquoted names, single-quotes metacharacters, and rejects control characters")
    func shellCommandQuotingBehavior() {
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev") == "bun run dev")
        #expect(PackageScriptParser.shellCommand(forScriptName: "test:unit") == "bun run test:unit")
        #expect(PackageScriptParser.shellCommand(forScriptName: "@scope/run") == "bun run @scope/run")

        #expect(
            PackageScriptParser.shellCommand(forScriptName: "build && rm -rf /")
                == "bun run 'build && rm -rf /'"
        )
        #expect(
            PackageScriptParser.shellCommand(forScriptName: "dev's")
                == "bun run 'dev'\\''s'"
        )

        #expect(PackageScriptParser.shellCommand(forScriptName: "") == nil)
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev\nrm") == nil)
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev\rrm") == nil)
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev\0rm") == nil)
    }
}
