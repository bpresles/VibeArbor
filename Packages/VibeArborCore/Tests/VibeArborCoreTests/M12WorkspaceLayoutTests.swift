import CoreGraphics
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M12.1 Workspace Layout & Orchestrator Defaults")
struct M12WorkspaceLayoutTests {
    @Test("SplitPaneTreeEngine.defaultOmpWorkspaceLayout creates 1 Oh My Pi main tab and closed empty sidebar")
    func defaultOmpWorkspaceLayoutCreatesOhMyPiTabAndClosedSidebar() {
        let workspaceID = UUID()
        let layout = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: workspaceID)

        #expect(layout.workspaceID == workspaceID)
        #expect(layout.tabs.count == 1)
        #expect(layout.activeTabID == layout.tabs[0].id)
        #expect(layout.tabs[0].title == "Oh My Pi")
        #expect(layout.tabs[0].panes.count == 1)
        #expect(layout.tabs[0].panes[0].kind == .chatACP)
        #expect(layout.tabs[0].panes[0].title == "Oh My Pi")
        #expect(layout.tabs[0].layout == .pane(paneID: layout.tabs[0].panes[0].id))
        #expect(layout.sidebar.open == false)
        #expect(layout.sidebar.fullScreen == false)
        #expect(layout.sidebar.activeTabID == nil)
        #expect(layout.sidebar.tabs.isEmpty)
    }

    @Test("SplitPaneTreeEngine zone pane kinds match Paradev Desktop main vs right sidebar rules")
    func zonePaneKindsMatchDesktopRules() {
        #expect(SplitPaneTreeEngine.mainAreaPaneKinds == [.chatACP, .terminal, .browser, .editor, .changes, .pages])
        #expect(SplitPaneTreeEngine.rightSidebarPaneKinds == [.editor, .changes, .browser, .pages, .terminal])
    }

    @Test("Splitting default Oh My Pi main pane with .browser produces a main tab containing both .chatACP and .browser")
    func splitDefaultMainPaneWithBrowser() {
        let workspaceID = UUID()
        let initial = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: workspaceID)
        let rootPaneID = initial.tabs[0].panes[0].id
        let browserPane = PaneDescriptor(kind: .browser, title: "Browser", urlString: "http://127.0.0.1:3000")

        let updated = SplitPaneTreeEngine.split(
            in: initial,
            paneID: rootPaneID,
            direction: .right,
            newPane: browserPane
        )

        #expect(updated.tabs.count == 1)
        #expect(updated.tabs[0].panes.map(\.kind) == [.chatACP, .browser])
    }

    @Test("ACPOrchestrator defaults to .terminalTUI interaction mode")
    @MainActor
    func acpOrchestratorDefaultsToTerminalTUI() {
        let orchestrator = ACPOrchestrator()
        #expect(orchestrator.mode == .terminalTUI)
    }

    @Test("Opening secondary panes via openSidebarPane preserves the default Oh My Pi main tab")
    func openSidebarPanePreservesMainOhMyPiTab() {
        let workspaceID = UUID()
        let initial = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: workspaceID)
        let originalMainTab = initial.tabs[0]

        let afterEditor = SplitPaneTreeEngine.openSidebarPane(
            in: initial,
            kind: .editor,
            title: "Code Editor",
            filePath: "/tmp/repo/index.ts"
        )
        let afterChanges = SplitPaneTreeEngine.openSidebarPane(
            in: afterEditor.state,
            kind: .changes,
            title: "Changes"
        )

        #expect(afterChanges.state.tabs == [originalMainTab])
        #expect(afterChanges.state.activeTabID == originalMainTab.id)
        #expect(afterChanges.state.sidebar.open == true)
        #expect(afterChanges.state.sidebar.tabs.count == 2)
        #expect(afterChanges.state.sidebar.tabs[0].panes.first?.kind == .editor)
        #expect(afterChanges.state.sidebar.tabs[1].panes.first?.kind == .changes)
    }

    @Test("SplitPaneTreeEngine.computeSplitLayout preserves existing pane IDs and produces non-overlapping rects within bounds")
    func computeSplitLayoutPreservesExistingPaneIDsAndNonOverlappingRects() {
        let workspaceID = UUID()
        let initial = SplitPaneTreeEngine.defaultOmpWorkspaceLayout(workspaceID: workspaceID)
        let rootPaneID = initial.tabs[0].panes[0].id
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)

        let singleComputed = SplitPaneTreeEngine.computeSplitLayout(
            node: initial.tabs[0].layout,
            rect: bounds
        )
        #expect(singleComputed.paneRects.count == 1)
        #expect(singleComputed.paneRects[rootPaneID] == bounds)
        #expect(singleComputed.dividers.isEmpty)

        // Split right, then split the new pane down.
        let rightPane = PaneDescriptor(kind: .terminal, title: "Terminal")
        let afterRight = SplitPaneTreeEngine.split(
            in: initial,
            paneID: rootPaneID,
            direction: .right,
            newPane: rightPane
        )
        let bottomPane = PaneDescriptor(kind: .terminal, title: "Terminal 2")
        let afterDown = SplitPaneTreeEngine.split(
            in: afterRight,
            paneID: rightPane.id,
            direction: .down,
            newPane: bottomPane
        )

        let splitComputed = SplitPaneTreeEngine.computeSplitLayout(
            node: afterDown.tabs[0].layout,
            rect: bounds,
            dividerThickness: 8
        )
        #expect(Set(splitComputed.paneRects.keys) == Set([rootPaneID, rightPane.id, bottomPane.id]))
        #expect(splitComputed.dividers.count == 2)

        let rects = Array(splitComputed.paneRects.values)
        for rect in rects {
            #expect(rect.width > 0)
            #expect(rect.height > 0)
            #expect(bounds.contains(rect))
        }
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                #expect(!rects[i].intersects(rects[j]))
            }
        }
        for divider in splitComputed.dividers {
            #expect(bounds.contains(divider.rect))
            for rect in rects {
                #expect(!divider.rect.intersects(rect))
            }
        }

        // Closing the bottom sibling preserves the original Oh My Pi pane ID and restores full right-column height.
        let afterClose = SplitPaneTreeEngine.close(in: afterDown, paneID: bottomPane.id)
        let closedComputed = SplitPaneTreeEngine.computeSplitLayout(
            node: afterClose.tabs[0].layout,
            rect: bounds,
            dividerThickness: 8
        )
        #expect(Set(closedComputed.paneRects.keys) == Set([rootPaneID, rightPane.id]))
        #expect(closedComputed.dividers.count == 1)
        #expect(closedComputed.paneRects[rightPane.id]?.height == bounds.height)
    }
}
