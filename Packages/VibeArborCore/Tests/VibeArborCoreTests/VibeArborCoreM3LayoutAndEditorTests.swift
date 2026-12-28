import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M3-C SplitPaneTree & TypeScript Diagnostics")
struct VibeArborCoreM3LayoutAndEditorTests {
    // MARK: - SplitPaneTreeEngine

    @Test("SplitPaneTreeEngine initialLayout and split create row/column binary trees")
    func initialLayoutAndSplitDirections() throws {
        let workspaceID = UUID()
        let firstPane = PaneDescriptor(kind: .terminal, title: "Shell 1")
        let initial = SplitPaneTreeEngine.initialLayout(workspaceID: workspaceID, initialPane: firstPane)

        #expect(initial.workspaceID == workspaceID)
        #expect(initial.tabs.count == 1)
        #expect(initial.activeTabID == initial.tabs[0].id)
        #expect(initial.tabs[0].layout == .pane(paneID: firstPane.id))
        #expect(SplitPaneTreeEngine.allPanes(in: initial) == [firstPane])

        let rightPane = PaneDescriptor(kind: .editor, title: "app.ts", filePath: "/repo/app.ts")
        let afterRight = SplitPaneTreeEngine.split(
            in: initial,
            paneID: firstPane.id,
            direction: .right,
            newPane: rightPane
        )
        #expect(
            afterRight.tabs[0].layout == .split(
                direction: .row,
                ratio: 0.5,
                first: .pane(paneID: firstPane.id),
                second: .pane(paneID: rightPane.id)
            )
        )

        let topPane = PaneDescriptor(kind: .chatACP, title: "Chat")
        let afterUp = SplitPaneTreeEngine.split(
            in: afterRight,
            paneID: rightPane.id,
            direction: .up,
            newPane: topPane
        )
        if case let .split(rootDir, _, leftNode, rightNode) = afterUp.tabs[0].layout {
            #expect(rootDir == .row)
            #expect(leftNode == .pane(paneID: firstPane.id))
            #expect(
                rightNode == .split(
                    direction: .column,
                    ratio: 0.5,
                    first: .pane(paneID: topPane.id),
                    second: .pane(paneID: rightPane.id)
                )
            )
        } else {
            Issue.record("Expected nested split node after splitting up")
        }
        #expect(SplitPaneTreeEngine.allPanes(in: afterUp).count == 3)
        #expect(SplitPaneTreeEngine.findPane(in: afterUp, paneID: topPane.id) == topPane)
    }

    @Test("SplitPaneTreeEngine resize clamps ratio to 0.05...0.95 and equalize resets to 0.5")
    func resizeClampingAndEqualize() {
        let p1 = PaneDescriptor(kind: .terminal, title: "T1")
        let p2 = PaneDescriptor(kind: .editor, title: "E1")
        let p3 = PaneDescriptor(kind: .changes, title: "C1")

        var state = SplitPaneTreeEngine.initialLayout(workspaceID: UUID(), initialPane: p1)
        state = SplitPaneTreeEngine.split(in: state, paneID: p1.id, direction: .right, newPane: p2)
        state = SplitPaneTreeEngine.split(in: state, paneID: p2.id, direction: .down, newPane: p3)

        // Clamp upper bound to 0.95
        let clampedHigh = SplitPaneTreeEngine.resize(in: state, paneID: p1.id, ratio: 1.8)
        if case let .split(_, outerRatio, _, _) = clampedHigh.tabs[0].layout {
            #expect(outerRatio == 0.95)
        } else {
            Issue.record("Expected outer split")
        }

        // Clamp lower bound to 0.05 on inner split
        let clampedLow = SplitPaneTreeEngine.resize(in: clampedHigh, paneID: p3.id, ratio: -0.25)
        if case let .split(_, outerRatio, _, innerNode) = clampedLow.tabs[0].layout,
           case let .split(_, innerRatio, _, _) = innerNode
        {
            #expect(outerRatio == 0.95)
            #expect(innerRatio == 0.05)
        } else {
            Issue.record("Expected nested splits")
        }

        // Equalize target tab resets all splits to 0.5
        let equalized = SplitPaneTreeEngine.equalize(in: clampedLow, tabID: clampedLow.tabs[0].id)
        if case let .split(_, outerRatio, _, innerNode) = equalized.tabs[0].layout,
           case let .split(_, innerRatio, _, _) = innerNode
        {
            #expect(outerRatio == 0.5)
            #expect(innerRatio == 0.5)
        } else {
            Issue.record("Expected equalized nested splits")
        }
    }

    @Test("SplitPaneTreeEngine swap works across tabs and between main and sidebar")
    func swapAcrossMainAndSidebar() {
        let mainPane = PaneDescriptor(kind: .terminal, title: "Main Shell")
        var state = SplitPaneTreeEngine.initialLayout(workspaceID: UUID(), initialPane: mainPane)

        let sidebarResult = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .changes,
            title: "Changes"
        )
        state = sidebarResult.state
        let sidebarPaneID = sidebarResult.paneID

        let swapped = SplitPaneTreeEngine.swap(in: state, paneA: mainPane.id, paneB: sidebarPaneID)

        #expect(swapped.tabs[0].layout == .pane(paneID: sidebarPaneID))
        #expect(swapped.tabs[0].panes.map(\.id) == [sidebarPaneID])
        #expect(swapped.sidebar.tabs[0].layout == .pane(paneID: mainPane.id))
        #expect(swapped.sidebar.tabs[0].panes.map(\.id) == [mainPane.id])
        #expect(SplitPaneTreeEngine.findPane(in: swapped, paneID: mainPane.id)?.title == "Main Shell")
        #expect(SplitPaneTreeEngine.findPane(in: swapped, paneID: sidebarPaneID)?.title == "Changes")
    }

    @Test("SplitPaneTreeEngine close collapses parent split, removes empty tab, and hides empty sidebar")
    func closeCollapsesSplitsAndHidesSidebar() {
        let p1 = PaneDescriptor(kind: .terminal, title: "P1")
        let p2 = PaneDescriptor(kind: .editor, title: "P2")
        var state = SplitPaneTreeEngine.initialLayout(workspaceID: UUID(), initialPane: p1)
        state = SplitPaneTreeEngine.split(in: state, paneID: p1.id, direction: .right, newPane: p2)

        let sidebarOpen = SplitPaneTreeEngine.openSidebarPane(in: state, kind: .changes, title: "Changes")
        state = SplitPaneTreeEngine.setSidebar(in: sidebarOpen.state, open: true, fullScreen: true)

        // Closing p1 collapses main split to single leaf p2
        let afterCloseP1 = SplitPaneTreeEngine.close(in: state, paneID: p1.id)
        #expect(afterCloseP1.tabs.count == 1)
        #expect(afterCloseP1.tabs[0].layout == .pane(paneID: p2.id))
        #expect(afterCloseP1.tabs[0].panes == [p2])

        // Closing last sidebar pane removes the tab and hides + exits fullscreen on sidebar
        let afterCloseSidebar = SplitPaneTreeEngine.close(in: afterCloseP1, paneID: sidebarOpen.paneID)
        #expect(afterCloseSidebar.sidebar.tabs.isEmpty)
        #expect(afterCloseSidebar.sidebar.open == false)
        #expect(afterCloseSidebar.sidebar.fullScreen == false)
        #expect(afterCloseSidebar.sidebar.activeTabID == nil)

        // Closing last main pane removes empty tab cleanly
        let afterCloseP2 = SplitPaneTreeEngine.close(in: afterCloseSidebar, paneID: p2.id)
        #expect(afterCloseP2.tabs.isEmpty)
        #expect(afterCloseP2.activeTabID == nil)
    }

    @Test("SplitPaneTreeEngine openSidebarPane reuses Changes/Editor/Pages and always creates new tab for browser")
    func openSidebarPaneReuseAndBrowserBehavior() {
        let mainPane = PaneDescriptor(kind: .terminal, title: "Shell")
        var state = SplitPaneTreeEngine.initialLayout(workspaceID: UUID(), initialPane: mainPane)

        // Changes reuses existing tab
        let c1 = SplitPaneTreeEngine.openSidebarPane(in: state, kind: .changes, title: "Changes")
        state = c1.state
        let c2 = SplitPaneTreeEngine.openSidebarPane(in: state, kind: .changes, title: "Changes")
        state = c2.state
        #expect(c1.paneID == c2.paneID)
        #expect(state.sidebar.tabs.count == 1)

        // Editor reuses same filePath, creates new tab for different filePath
        let e1 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .editor,
            title: "index.ts",
            filePath: "/repo/index.ts"
        )
        state = e1.state
        let e1Again = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .editor,
            title: "index.ts",
            filePath: "/repo/index.ts"
        )
        state = e1Again.state
        #expect(e1.paneID == e1Again.paneID)
        #expect(state.sidebar.tabs.count == 2)

        let e2 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .editor,
            title: "other.ts",
            filePath: "/repo/other.ts"
        )
        state = e2.state
        #expect(e2.paneID != e1.paneID)
        #expect(state.sidebar.tabs.count == 3)

        // Pages reuses same pageSlug
        let pg1 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .pages,
            title: "Report",
            pageSlug: "report"
        )
        state = pg1.state
        let pg2 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .pages,
            title: "Report",
            pageSlug: "report"
        )
        state = pg2.state
        #expect(pg1.paneID == pg2.paneID)
        #expect(state.sidebar.tabs.count == 4)

        // Browser ALWAYS creates a new tab even with identical URL
        let b1 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .browser,
            title: "Docs",
            urlString: "https://example.com"
        )
        state = b1.state
        let b2 = SplitPaneTreeEngine.openSidebarPane(
            in: state,
            kind: .browser,
            title: "Docs",
            urlString: "https://example.com"
        )
        state = b2.state
        #expect(b1.paneID != b2.paneID)
        #expect(state.sidebar.tabs.count == 6)

        // Focus main pane activates main tab without hiding sidebar
        let focused = SplitPaneTreeEngine.focus(in: state, paneID: mainPane.id)
        #expect(focused.activeTabID == focused.tabs[0].id)
    }

    // MARK: - TypeScriptDiagnosticsService

    @Test("TypeScriptDiagnosticsService returns no diagnostics for valid TypeScript")
    func validTypeScriptReturnsEmptyDiagnostics() {
        let service = TypeScriptDiagnosticsService()
        let source = """
        import type { Widget } from "./widget";
        export interface User {
            id: number;
            name: string;
        }
        export type UserRole = "admin" | "member";

        // Comment with unmatched '{' and '(' ignored
        export function greet(user: User, role: UserRole = "member"): string {
            const label: string = (user.name as string);
            return `${label} [${role}]`;
        }
        """

        let diagnostics = service.analyze(filePath: "/workspace/user.ts", content: source)
        #expect(diagnostics.isEmpty)
    }

    @Test("TypeScriptDiagnosticsService catches unbalanced braces and JS syntax errors with line numbers")
    func catchesUnbalancedBracesAndJSSyntaxErrors() {
        let service = TypeScriptDiagnosticsService()

        let unbalanced = """
        function demo() {
            const list = [1, 2, 3];
            if (list.length > 0) {
                return list[0];
        }
        """
        let braceDiags = service.analyze(filePath: "/workspace/unbalanced.ts", content: unbalanced)
        #expect(!braceDiags.isEmpty)
        #expect(braceDiags.first?.severity == .error)
        #expect(braceDiags.first?.line == 1)

        let jsSyntaxError = """
        interface Config {
            port: number;
        }
        const broken = ;
        """
        let syntaxDiags = service.analyze(filePath: "/workspace/syntax.ts", content: jsSyntaxError)
        #expect(syntaxDiags.count == 1)
        #expect(syntaxDiags.first?.severity == .error)
        #expect(syntaxDiags.first?.line == 4)
    }

    @Test("TypeScriptDiagnosticsService validates JSON and catches invalid JSON syntax")
    func jsonValidation() {
        let service = TypeScriptDiagnosticsService()

        let validJSON = """
        {
          "name": "vibearbor",
          "private": true
        }
        """
        #expect(service.analyze(filePath: "/workspace/package.json", content: validJSON).isEmpty)

        let invalidJSON = """
        {
          "name": "vibearbor",
          "broken":
        }
        """
        let invalidDiags = service.analyze(filePath: "/workspace/package.json", content: invalidJSON)
        #expect(!invalidDiags.isEmpty)
        #expect(invalidDiags.first?.severity == .error)
    }

    @Test("TypeScriptDiagnosticsService completions returns keywords and document identifiers")
    func completionsKeywordsAndIdentifiers() {
        let service = TypeScriptDiagnosticsService()
        let source = """
        const computeWorkspaceScore = (inputValue: number): number => {
            const computedBaseline = inputValue * 2;
            return computedBaseline;
        };
        """

        let items = service.completions(for: "comp", in: source, filePath: "/workspace/score.ts")
        let labels = items.map(\.label)
        #expect(labels.contains("computeWorkspaceScore"))
        #expect(labels.contains("computedBaseline"))

        let keywordItems = service.completions(for: "fun", in: source, filePath: "/workspace/score.ts")
        #expect(keywordItems.contains(where: { $0.label == "function" && $0.kind == "keyword" }))
    }

    @Test("TypeScriptDiagnosticsService searchWorkspace finds matches, skips node_modules, and blocks outside symlinks")
    func searchWorkspaceSandboxingAndExclusions() throws {
        let service = TypeScriptDiagnosticsService()
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m3c-search-\(UUID().uuidString)", isDirectory: true)
        let workspaceDir = rootDir.appendingPathComponent("workspace", isDirectory: true)
        let outsideDir = rootDir.appendingPathComponent("outside", isDirectory: true)
        let nodeModulesDir = workspaceDir.appendingPathComponent("node_modules/pkg", isDirectory: true)

        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModulesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let targetFile = workspaceDir.appendingPathComponent("src.ts")
        try """
        const alpha = 1;
        const TargetNeedle = "hello";
        """.write(to: targetFile, atomically: true, encoding: .utf8)

        let ignoredDependencyFile = nodeModulesDir.appendingPathComponent("dep.ts")
        try "const TargetNeedle = 'ignored';\n".write(to: ignoredDependencyFile, atomically: true, encoding: .utf8)

        let outsideSecretFile = outsideDir.appendingPathComponent("secret.ts")
        try "const TargetNeedle = 'outside';\n".write(to: outsideSecretFile, atomically: true, encoding: .utf8)

        let symlinkEscape = workspaceDir.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideDir)

        let matches = service.searchWorkspace(rootPath: workspaceDir.path, query: "targetneedle")
        #expect(matches.count == 1)
        let match = try #require(matches.first)
        #expect(match.filePath.hasSuffix("src.ts"))
        #expect(match.line == 2)
        #expect(match.preview == #"const TargetNeedle = "hello";"#)
    }
}
