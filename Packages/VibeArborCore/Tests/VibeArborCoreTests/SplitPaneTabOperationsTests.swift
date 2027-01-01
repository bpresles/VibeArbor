import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("SplitPaneTreeEngine Tab Operations & Drag Contracts")
struct SplitPaneTabOperationsTests {
    // MARK: - Helpers

    private func makeTab(title: String, kind: PaneKind = .terminal) -> WorkspaceTabState {
        let pane = PaneDescriptor(kind: kind, title: title)
        return WorkspaceTabState(
            title: title,
            layout: .pane(paneID: pane.id),
            panes: [pane]
        )
    }

    private func makeSplitTab(title: String) -> WorkspaceTabState {
        let paneA = PaneDescriptor(kind: .omp, title: "\(title)-A")
        let paneB = PaneDescriptor(kind: .editor, title: "\(title)-B", filePath: "/tmp/file.swift")
        let paneC = PaneDescriptor(kind: .terminal, title: "\(title)-C")
        let nestedLayout = SplitNode.split(
            direction: .row,
            ratio: 0.35,
            first: .pane(paneID: paneA.id),
            second: .split(
                direction: .column,
                ratio: 0.6,
                first: .pane(paneID: paneB.id),
                second: .pane(paneID: paneC.id)
            )
        )
        return WorkspaceTabState(
            title: title,
            layout: nestedLayout,
            panes: [paneA, paneB, paneC]
        )
    }

    // MARK: - moveTabToMain

    @Test("moveTabToMain appends when insertionIndex is nil and sets activeTabID")
    func moveTabToMainAppendsAtEnd() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1", kind: .omp)
        let main2 = makeTab(title: "Main 2", kind: .terminal)
        let side1 = makeTab(title: "Side 1", kind: .editor)
        let side2 = makeTab(title: "Side 2", kind: .changes)

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1, main2],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side2.id,
                tabs: [side1, side2]
            )
        )

        let updated = SplitPaneTreeEngine.moveTabToMain(in: state, tabID: side1.id)

        #expect(updated.tabs.map(\.id) == [main1.id, main2.id, side1.id])
        #expect(updated.activeTabID == side1.id)
        #expect(updated.sidebar.open == true)
        #expect(updated.sidebar.fullScreen == false)
        #expect(updated.sidebar.tabs.map(\.id) == [side2.id])
        #expect(updated.sidebar.activeTabID == side2.id)
    }

    @Test("moveTabToMain supports index 0, middle, and clamped out-of-bounds insertions")
    func moveTabToMainInsertionIndices() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let main2 = makeTab(title: "Main 2")
        let sideA = makeTab(title: "Side A")
        let sideB = makeTab(title: "Side B")
        let sideC = makeTab(title: "Side C")
        let sideD = makeTab(title: "Side D")

        let initial = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1, main2],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: sideA.id,
                tabs: [sideA, sideB, sideC, sideD]
            )
        )

        let atZero = SplitPaneTreeEngine.moveTabToMain(in: initial, tabID: sideA.id, at: 0)
        #expect(atZero.tabs.map(\.id) == [sideA.id, main1.id, main2.id])

        let atMiddle = SplitPaneTreeEngine.moveTabToMain(in: atZero, tabID: sideB.id, at: 2)
        #expect(atMiddle.tabs.map(\.id) == [sideA.id, main1.id, sideB.id, main2.id])

        let clampedLow = SplitPaneTreeEngine.moveTabToMain(in: atMiddle, tabID: sideC.id, at: -10)
        #expect(clampedLow.tabs.map(\.id) == [sideC.id, sideA.id, main1.id, sideB.id, main2.id])

        let clampedHigh = SplitPaneTreeEngine.moveTabToMain(in: clampedLow, tabID: sideD.id, at: 99)
        #expect(clampedHigh.tabs.map(\.id) == [sideC.id, sideA.id, main1.id, sideB.id, main2.id, sideD.id])
    }

    @Test("moveTabToMain closes sidebar and exits fullScreen when last sidebar tab is moved")
    func moveTabToMainClosesEmptySidebarAndExitsFullScreen() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let side1 = makeTab(title: "Side 1", kind: .browser)

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: true,
                activeTabID: side1.id,
                tabs: [side1],
                widthFraction: 0.42
            )
        )

        let updated = SplitPaneTreeEngine.moveTabToMain(in: state, tabID: side1.id)

        #expect(updated.tabs.map(\.id) == [main1.id, side1.id])
        #expect(updated.activeTabID == side1.id)
        #expect(updated.sidebar.open == false)
        #expect(updated.sidebar.fullScreen == false)
        #expect(updated.sidebar.activeTabID == nil)
        #expect(updated.sidebar.tabs.isEmpty)
        #expect(updated.sidebar.widthFraction == 0.42)
    }

    @Test("moveTabToMain exits sidebar.fullScreen even when sidebar remains non-empty")
    func moveTabToMainExitsFullScreenWhenSidebarRemainsNonEmpty() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let side1 = makeTab(title: "Side 1")
        let side2 = makeTab(title: "Side 2")

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: true,
                activeTabID: side1.id,
                tabs: [side1, side2]
            )
        )

        let updated = SplitPaneTreeEngine.moveTabToMain(in: state, tabID: side1.id)

        #expect(updated.sidebar.open == true)
        #expect(updated.sidebar.fullScreen == false)
        #expect(updated.sidebar.activeTabID == side2.id)
        #expect(updated.activeTabID == side1.id)
    }

    @Test("moveTabToMain picks neighbor when moving active sidebar tab and preserves non-active sidebar.activeTabID")
    func moveTabToMainSidebarActiveTabSelection() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let side1 = makeTab(title: "Side 1")
        let side2 = makeTab(title: "Side 2")
        let side3 = makeTab(title: "Side 3")

        // Active is middle (side2) -> neighbor at min(1, 1) = side3
        let stateMiddleActive = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side2.id,
                tabs: [side1, side2, side3]
            )
        )
        let movedMiddle = SplitPaneTreeEngine.moveTabToMain(in: stateMiddleActive, tabID: side2.id)
        #expect(movedMiddle.sidebar.activeTabID == side3.id)

        // Active is last (side3) -> neighbor at min(2, 1) = side2
        let stateLastActive = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side3.id,
                tabs: [side1, side2, side3]
            )
        )
        let movedLast = SplitPaneTreeEngine.moveTabToMain(in: stateLastActive, tabID: side3.id)
        #expect(movedLast.sidebar.activeTabID == side2.id)

        // Active is side1, moving side3 preserves side1
        let stateNonActiveMoved = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side1.id,
                tabs: [side1, side2, side3]
            )
        )
        let movedNonActive = SplitPaneTreeEngine.moveTabToMain(in: stateNonActiveMoved, tabID: side3.id)
        #expect(movedNonActive.sidebar.activeTabID == side1.id)
    }

    @Test("moveTabToMain is a no-op for missing or main-zone tabID and preserves tab/pane IDs and split subtree")
    func moveTabToMainNoOpAndPreservesSubtree() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let splitSide = makeSplitTab(title: "Split Side")

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: splitSide.id,
                tabs: [splitSide]
            )
        )

        #expect(SplitPaneTreeEngine.moveTabToMain(in: state, tabID: UUID()) == state)
        #expect(SplitPaneTreeEngine.moveTabToMain(in: state, tabID: main1.id) == state)

        let moved = SplitPaneTreeEngine.moveTabToMain(in: state, tabID: splitSide.id)
        let movedTab = moved.tabs.first(where: { $0.id == splitSide.id })
        #expect(movedTab == splitSide)
        #expect(movedTab?.panes.map(\.id) == splitSide.panes.map(\.id))
        #expect(movedTab?.layout == splitSide.layout)
    }

    // MARK: - moveTabToSidebar

    @Test("moveTabToSidebar opens closed sidebar, appends when index is nil, and activates moved tab")
    func moveTabToSidebarOpensClosedSidebarAndAppends() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1", kind: .omp)
        let main2 = makeTab(title: "Main 2", kind: .editor)

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main2.id,
            tabs: [main1, main2],
            sidebar: SidebarLayoutState(open: false, fullScreen: false, activeTabID: nil, tabs: [])
        )

        let updated = SplitPaneTreeEngine.moveTabToSidebar(in: state, tabID: main2.id)

        #expect(updated.tabs.map(\.id) == [main1.id])
        #expect(updated.activeTabID == main1.id)
        #expect(updated.sidebar.open == true)
        #expect(updated.sidebar.fullScreen == false)
        #expect(updated.sidebar.activeTabID == main2.id)
        #expect(updated.sidebar.tabs.map(\.id) == [main2.id])
    }

    @Test("moveTabToSidebar supports index 0, middle, and clamped insertions")
    func moveTabToSidebarInsertionIndices() {
        let workspaceID = UUID()
        let mainA = makeTab(title: "Main A")
        let mainB = makeTab(title: "Main B")
        let mainC = makeTab(title: "Main C")
        let mainD = makeTab(title: "Main D")
        let side1 = makeTab(title: "Side 1")
        let side2 = makeTab(title: "Side 2")

        let initial = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: mainA.id,
            tabs: [mainA, mainB, mainC, mainD],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side1.id,
                tabs: [side1, side2]
            )
        )

        let atZero = SplitPaneTreeEngine.moveTabToSidebar(in: initial, tabID: mainA.id, at: 0)
        #expect(atZero.sidebar.tabs.map(\.id) == [mainA.id, side1.id, side2.id])

        let atMiddle = SplitPaneTreeEngine.moveTabToSidebar(in: atZero, tabID: mainB.id, at: 2)
        #expect(atMiddle.sidebar.tabs.map(\.id) == [mainA.id, side1.id, mainB.id, side2.id])

        let clampedLow = SplitPaneTreeEngine.moveTabToSidebar(in: atMiddle, tabID: mainC.id, at: -5)
        #expect(clampedLow.sidebar.tabs.map(\.id) == [mainC.id, mainA.id, side1.id, mainB.id, side2.id])

        let clampedHigh = SplitPaneTreeEngine.moveTabToSidebar(in: clampedLow, tabID: mainD.id, at: 42)
        #expect(clampedHigh.sidebar.tabs.map(\.id) == [mainC.id, mainA.id, side1.id, mainB.id, side2.id, mainD.id])
    }

    @Test("moveTabToSidebar handles main neighbor selection, non-active preservation, and emptying main")
    func moveTabToSidebarMainActiveTabBehavior() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let main2 = makeTab(title: "Main 2")
        let main3 = makeTab(title: "Main 3")

        // Moving active middle tab selects neighbor main3
        let middleActive = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main2.id,
            tabs: [main1, main2, main3],
            sidebar: SidebarLayoutState()
        )
        let afterMiddle = SplitPaneTreeEngine.moveTabToSidebar(in: middleActive, tabID: main2.id)
        #expect(afterMiddle.activeTabID == main3.id)

        // Moving non-active tab preserves activeTabID
        let nonActiveMoved = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1, main2, main3],
            sidebar: SidebarLayoutState()
        )
        let afterNonActive = SplitPaneTreeEngine.moveTabToSidebar(in: nonActiveMoved, tabID: main3.id)
        #expect(afterNonActive.activeTabID == main1.id)

        // Moving last main tab sets main.activeTabID = nil and tabs = []
        let singleMain = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(open: false, fullScreen: false, activeTabID: nil, tabs: [])
        )
        let emptiedMain = SplitPaneTreeEngine.moveTabToSidebar(in: singleMain, tabID: main1.id)
        #expect(emptiedMain.tabs.isEmpty)
        #expect(emptiedMain.activeTabID == nil)
        #expect(emptiedMain.sidebar.open == true)
        #expect(emptiedMain.sidebar.activeTabID == main1.id)
        #expect(emptiedMain.sidebar.tabs.map(\.id) == [main1.id])
    }

    @Test("moveTabToSidebar preserves fullScreen if sidebar was open in fullScreen and keeps split subtree intact")
    func moveTabToSidebarPreservesOpenFullScreenAndSubtree() {
        let workspaceID = UUID()
        let splitMain = makeSplitTab(title: "Split Main")
        let side1 = makeTab(title: "Side 1")

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: splitMain.id,
            tabs: [splitMain],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: true,
                activeTabID: side1.id,
                tabs: [side1]
            )
        )

        #expect(SplitPaneTreeEngine.moveTabToSidebar(in: state, tabID: UUID()) == state)
        #expect(SplitPaneTreeEngine.moveTabToSidebar(in: state, tabID: side1.id) == state)

        let moved = SplitPaneTreeEngine.moveTabToSidebar(in: state, tabID: splitMain.id)
        #expect(moved.sidebar.open == true)
        #expect(moved.sidebar.fullScreen == true)
        #expect(moved.sidebar.activeTabID == splitMain.id)

        let movedTab = moved.sidebar.tabs.first(where: { $0.id == splitMain.id })
        #expect(movedTab == splitMain)
        #expect(movedTab?.panes.map(\.id) == splitMain.panes.map(\.id))
        #expect(movedTab?.layout == splitMain.layout)
    }

    // MARK: - reorderTab

    @Test("reorderTab reorders left, right, same index, and clamps out-of-bounds in main")
    func reorderTabInMain() {
        let workspaceID = UUID()
        let tabA = makeTab(title: "A")
        let tabB = makeTab(title: "B")
        let tabC = makeTab(title: "C")
        let side1 = makeTab(title: "Side 1")

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: tabB.id,
            tabs: [tabA, tabB, tabC],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: side1.id,
                tabs: [side1]
            )
        )

        // Move right: A (0) -> 2 => [B, C, A]
        let movedRight = SplitPaneTreeEngine.reorderTab(in: state, tabID: tabA.id, toIndex: 2, inSidebar: false)
        #expect(movedRight.tabs.map(\.id) == [tabB.id, tabC.id, tabA.id])
        #expect(movedRight.activeTabID == tabB.id)
        #expect(movedRight.sidebar.activeTabID == side1.id)

        // Move left: A (2) -> 1 => [B, A, C]
        let movedLeft = SplitPaneTreeEngine.reorderTab(in: movedRight, tabID: tabA.id, toIndex: 1, inSidebar: false)
        #expect(movedLeft.tabs.map(\.id) == [tabB.id, tabA.id, tabC.id])
        #expect(movedLeft.activeTabID == tabB.id)

        // Same index is no-op
        let sameIndex = SplitPaneTreeEngine.reorderTab(in: movedLeft, tabID: tabA.id, toIndex: 1, inSidebar: false)
        #expect(sameIndex == movedLeft)

        // Negative clamping: C (2) -> -3 => [C, B, A]
        let clampedNegative = SplitPaneTreeEngine.reorderTab(in: movedLeft, tabID: tabC.id, toIndex: -3, inSidebar: false)
        #expect(clampedNegative.tabs.map(\.id) == [tabC.id, tabB.id, tabA.id])

        // Oversized clamping: C (0) -> 99 => [B, A, C]
        let clampedHigh = SplitPaneTreeEngine.reorderTab(in: clampedNegative, tabID: tabC.id, toIndex: 99, inSidebar: false)
        #expect(clampedHigh.tabs.map(\.id) == [tabB.id, tabA.id, tabC.id])

        // Missing or wrong-zone tabID is no-op
        #expect(SplitPaneTreeEngine.reorderTab(in: state, tabID: UUID(), toIndex: 0, inSidebar: false) == state)
        #expect(SplitPaneTreeEngine.reorderTab(in: state, tabID: side1.id, toIndex: 0, inSidebar: false) == state)
    }

    @Test("reorderTab reorders left, right, same index, and clamps out-of-bounds in sidebar")
    func reorderTabInSidebar() {
        let workspaceID = UUID()
        let main1 = makeTab(title: "Main 1")
        let sideA = makeTab(title: "Side A")
        let sideB = makeTab(title: "Side B")
        let sideC = makeTab(title: "Side C")

        let state = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: main1.id,
            tabs: [main1],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: sideA.id,
                tabs: [sideA, sideB, sideC]
            )
        )

        // Move right: sideA (0) -> 1 => [sideB, sideA, sideC]
        let movedRight = SplitPaneTreeEngine.reorderTab(in: state, tabID: sideA.id, toIndex: 1, inSidebar: true)
        #expect(movedRight.sidebar.tabs.map(\.id) == [sideB.id, sideA.id, sideC.id])
        #expect(movedRight.activeTabID == main1.id)
        #expect(movedRight.sidebar.activeTabID == sideA.id)

        // Move left: sideC (2) -> 0 => [sideC, sideB, sideA]
        let movedLeft = SplitPaneTreeEngine.reorderTab(in: movedRight, tabID: sideC.id, toIndex: 0, inSidebar: true)
        #expect(movedLeft.sidebar.tabs.map(\.id) == [sideC.id, sideB.id, sideA.id])
        #expect(movedLeft.sidebar.activeTabID == sideA.id)

        // Same index is no-op
        #expect(SplitPaneTreeEngine.reorderTab(in: movedLeft, tabID: sideB.id, toIndex: 1, inSidebar: true) == movedLeft)

        // Clamp negative and oversized
        let clampedNeg = SplitPaneTreeEngine.reorderTab(in: movedLeft, tabID: sideA.id, toIndex: -1, inSidebar: true)
        #expect(clampedNeg.sidebar.tabs.map(\.id) == [sideA.id, sideC.id, sideB.id])

        let clampedPos = SplitPaneTreeEngine.reorderTab(in: clampedNeg, tabID: sideA.id, toIndex: 50, inSidebar: true)
        #expect(clampedPos.sidebar.tabs.map(\.id) == [sideC.id, sideB.id, sideA.id])

        // Missing or wrong-zone tabID is no-op
        #expect(SplitPaneTreeEngine.reorderTab(in: state, tabID: UUID(), toIndex: 0, inSidebar: true) == state)
        #expect(SplitPaneTreeEngine.reorderTab(in: state, tabID: main1.id, toIndex: 0, inSidebar: true) == state)
    }

    // MARK: - Drag Payload Codable

    @Test("WorkspaceTabDragPayload round-trips through JSONEncoder and JSONDecoder")
    func workspaceTabDragPayloadCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let mainPayload = WorkspaceTabDragPayload(
            workspaceID: UUID(),
            tabID: UUID(),
            sourceZone: .main
        )
        let encodedMain = try encoder.encode(mainPayload)
        let decodedMain = try decoder.decode(WorkspaceTabDragPayload.self, from: encodedMain)
        #expect(decodedMain == mainPayload)

        let sidebarPayload = WorkspaceTabDragPayload(
            workspaceID: UUID(),
            tabID: UUID(),
            sourceZone: .sidebar
        )
        let encodedSidebar = try encoder.encode(sidebarPayload)
        let decodedSidebar = try decoder.decode(WorkspaceTabDragPayload.self, from: encodedSidebar)
        #expect(decodedSidebar == sidebarPayload)
    }
}
