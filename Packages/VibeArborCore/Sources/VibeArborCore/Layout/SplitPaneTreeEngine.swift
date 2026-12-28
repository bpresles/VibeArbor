import Foundation
import VibeArborContracts

/// Pure functional operations over `WorkspaceLayoutState` matching `paradev-panes` semantics.
public struct SplitPaneTreeEngine: Sendable {
    public static let minimumSplitRatio: Double = 0.05
    public static let maximumSplitRatio: Double = 0.95

    public init() {}

    /// Creates an initial workspace layout containing a single tab with `initialPane`
    /// (or a default terminal pane when `initialPane` is omitted).
    public static func initialLayout(
        workspaceID: UUID,
        initialPane: PaneDescriptor? = nil
    ) -> WorkspaceLayoutState {
        let pane = initialPane ?? PaneDescriptor(kind: .terminal, title: "Terminal")
        let tab = WorkspaceTabState(
            title: pane.title,
            layout: .pane(paneID: pane.id),
            panes: [pane]
        )
        return WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: tab.id,
            tabs: [tab],
            sidebar: SidebarLayoutState()
        )
    }

    /// Splits the leaf node matching `paneID` in the given `direction`, inserting `newPane`.
    public static func split(
        in state: WorkspaceLayoutState,
        paneID: UUID,
        direction: SplitInsertionDirection,
        newPane: PaneDescriptor
    ) -> WorkspaceLayoutState {
        let splitDirection: SplitDirection
        let newPaneFirst: Bool
        switch direction {
        case .left:
            splitDirection = .row
            newPaneFirst = true
        case .right:
            splitDirection = .row
            newPaneFirst = false
        case .up:
            splitDirection = .column
            newPaneFirst = true
        case .down:
            splitDirection = .column
            newPaneFirst = false
        }

        let updatedMainTabs = state.tabs.map { tab in
            splitInTab(
                tab,
                targetPaneID: paneID,
                splitDirection: splitDirection,
                newPaneFirst: newPaneFirst,
                newPane: newPane
            )
        }
        let updatedSidebarTabs = state.sidebar.tabs.map { tab in
            splitInTab(
                tab,
                targetPaneID: paneID,
                splitDirection: splitDirection,
                newPaneFirst: newPaneFirst,
                newPane: newPane
            )
        }

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: updatedMainTabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: updatedSidebarTabs
            )
        )
    }

    /// Appends a new tab hosting `pane` to either the main workspace or the right sidebar.
    public static func newTab(
        in state: WorkspaceLayoutState,
        pane: PaneDescriptor,
        title: String? = nil,
        inSidebar: Bool = false
    ) -> (state: WorkspaceLayoutState, tabID: UUID) {
        let tab = WorkspaceTabState(
            title: title ?? pane.title,
            layout: .pane(paneID: pane.id),
            panes: [pane]
        )

        if inSidebar {
            let sidebar = SidebarLayoutState(
                open: true,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: tab.id,
                tabs: state.sidebar.tabs + [tab]
            )
            let updated = WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: state.activeTabID,
                tabs: state.tabs,
                sidebar: sidebar
            )
            return (updated, tab.id)
        } else {
            let updated = WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: tab.id,
                tabs: state.tabs + [tab],
                sidebar: state.sidebar
            )
            return (updated, tab.id)
        }
    }

    /// Clamps `ratio` to `0.05...0.95` and updates the immediate parent split holding `paneID`.
    public static func resize(
        in state: WorkspaceLayoutState,
        paneID: UUID,
        ratio: Double
    ) -> WorkspaceLayoutState {
        guard ratio.isFinite else { return state }
        let clamped = clampRatio(ratio)

        let updatedMainTabs = state.tabs.map { tab -> WorkspaceTabState in
            let result = resizeNode(tab.layout, paneID: paneID, ratio: clamped)
            guard result.updated else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: result.node,
                panes: tab.panes
            )
        }

        let updatedSidebarTabs = state.sidebar.tabs.map { tab -> WorkspaceTabState in
            let result = resizeNode(tab.layout, paneID: paneID, ratio: clamped)
            guard result.updated else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: result.node,
                panes: tab.panes
            )
        }

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: updatedMainTabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: updatedSidebarTabs
            )
        )
    }

    /// Updates a split node's ratio at a binary child path (`false` = first, `true` = second) inside `tabID`.
    /// Used by interactive divider dragging when both children of a split are themselves split subtrees.
    public static func resizeSplitAtPath(
        in state: WorkspaceLayoutState,
        tabID: UUID,
        path: [Bool],
        ratio: Double
    ) -> WorkspaceLayoutState {
        guard ratio.isFinite else { return state }
        let clamped = clampRatio(ratio)

        let updatedMainTabs = state.tabs.map { tab -> WorkspaceTabState in
            guard tab.id == tabID else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: setSplitRatio(in: tab.layout, path: ArraySlice(path), ratio: clamped),
                panes: tab.panes
            )
        }

        let updatedSidebarTabs = state.sidebar.tabs.map { tab -> WorkspaceTabState in
            guard tab.id == tabID else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: setSplitRatio(in: tab.layout, path: ArraySlice(path), ratio: clamped),
                panes: tab.panes
            )
        }

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: updatedMainTabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: updatedSidebarTabs
            )
        )
    }

    /// Resets every split ratio in `tabID` (or all tabs across main and sidebar when `tabID` is nil) to `0.5`.
    public static func equalize(
        in state: WorkspaceLayoutState,
        tabID: UUID? = nil
    ) -> WorkspaceLayoutState {
        let updatedMainTabs = state.tabs.map { tab -> WorkspaceTabState in
            guard tabID == nil || tab.id == tabID else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: equalizeNode(tab.layout),
                panes: tab.panes
            )
        }

        let updatedSidebarTabs = state.sidebar.tabs.map { tab -> WorkspaceTabState in
            guard tabID == nil || tab.id == tabID else { return tab }
            return WorkspaceTabState(
                id: tab.id,
                title: tab.title,
                layout: equalizeNode(tab.layout),
                panes: tab.panes
            )
        }

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: updatedMainTabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: updatedSidebarTabs
            )
        )
    }

    /// Swaps two panes anywhere in the workspace, including across tabs and between main and sidebar.
    public static func swap(
        in state: WorkspaceLayoutState,
        paneA: UUID,
        paneB: UUID
    ) -> WorkspaceLayoutState {
        guard paneA != paneB,
              let descriptorA = findPane(in: state, paneID: paneA),
              let descriptorB = findPane(in: state, paneID: paneB)
        else {
            return state
        }

        let updatedMainTabs = state.tabs.map { tab in
            swapInTab(tab, paneA: descriptorA, paneB: descriptorB)
        }
        let updatedSidebarTabs = state.sidebar.tabs.map { tab in
            swapInTab(tab, paneA: descriptorA, paneB: descriptorB)
        }

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: updatedMainTabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: updatedSidebarTabs
            )
        )
    }

    /// Closes `paneID`, collapsing its parent split, removing empty tabs, and hiding the sidebar when empty.
    public static func close(
        in state: WorkspaceLayoutState,
        paneID: UUID
    ) -> WorkspaceLayoutState {
        let mainResult = closeInTabList(
            tabs: state.tabs,
            activeTabID: state.activeTabID,
            paneID: paneID
        )
        let sidebarResult = closeInTabList(
            tabs: state.sidebar.tabs,
            activeTabID: state.sidebar.activeTabID,
            paneID: paneID
        )

        let sidebarHasTabs = !sidebarResult.tabs.isEmpty
        let updatedSidebar = SidebarLayoutState(
            open: sidebarHasTabs ? state.sidebar.open : false,
            fullScreen: sidebarHasTabs ? state.sidebar.fullScreen : false,
            activeTabID: sidebarResult.activeTabID,
            tabs: sidebarResult.tabs
        )

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: mainResult.activeTabID,
            tabs: mainResult.tabs,
            sidebar: updatedSidebar
        )
    }

    /// Opens or focuses a pane in the right sidebar.
    /// Reuses an existing matching Changes/Editor/Pages tab; always creates a new tab for `.browser`.
    public static func openSidebarPane(
        in state: WorkspaceLayoutState,
        kind: PaneKind,
        title: String,
        filePath: String? = nil,
        urlString: String? = nil,
        pageSlug: String? = nil,
        paneID: UUID = UUID(),
        allowLAN: Bool = false,
        background: Bool = false
    ) -> (state: WorkspaceLayoutState, paneID: UUID) {
        if kind != .browser {
            for tab in state.sidebar.tabs {
                if let matched = tab.panes.first(where: {
                    matchesSidebarPane($0, kind: kind, filePath: filePath, pageSlug: pageSlug)
                }) {
                    let sidebar = SidebarLayoutState(
                        open: background ? state.sidebar.open : true,
                        fullScreen: state.sidebar.fullScreen,
                        activeTabID: background ? (state.sidebar.activeTabID ?? tab.id) : tab.id,
                        tabs: state.sidebar.tabs
                    )
                    let updated = WorkspaceLayoutState(
                        workspaceID: state.workspaceID,
                        activeTabID: state.activeTabID,
                        tabs: state.tabs,
                        sidebar: sidebar
                    )
                    return (updated, matched.id)
                }
            }
        }

        let pane = PaneDescriptor(
            id: paneID,
            kind: kind,
            title: title,
            filePath: filePath,
            urlString: urlString,
            pageSlug: pageSlug,
            allowLAN: allowLAN
        )
        let tab = WorkspaceTabState(
            title: title,
            layout: .pane(paneID: pane.id),
            panes: [pane]
        )
        let sidebar = SidebarLayoutState(
            open: background ? state.sidebar.open : true,
            fullScreen: state.sidebar.fullScreen,
            activeTabID: background ? (state.sidebar.activeTabID ?? tab.id) : tab.id,
            tabs: state.sidebar.tabs + [tab]
        )
        let updated = WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: state.tabs,
            sidebar: sidebar
        )
        return (updated, pane.id)
    }

    /// Activates the tab containing `paneID` (opening the sidebar if `paneID` resides there).
    public static func focus(
        in state: WorkspaceLayoutState,
        paneID: UUID
    ) -> WorkspaceLayoutState {
        if let mainTab = state.tabs.first(where: { tabContainsPane($0, paneID: paneID) }) {
            return WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: mainTab.id,
                tabs: state.tabs,
                sidebar: state.sidebar
            )
        }

        if let sidebarTab = state.sidebar.tabs.first(where: { tabContainsPane($0, paneID: paneID) }) {
            return WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: state.activeTabID,
                tabs: state.tabs,
                sidebar: SidebarLayoutState(
                    open: true,
                    fullScreen: state.sidebar.fullScreen,
                    activeTabID: sidebarTab.id,
                    tabs: state.sidebar.tabs
                )
            )
        }

        return state
    }

    /// Sets sidebar visibility and optional fullscreen state.
    public static func setSidebar(
        in state: WorkspaceLayoutState,
        open: Bool,
        fullScreen: Bool? = nil
    ) -> WorkspaceLayoutState {
        let resolvedFullScreen: Bool
        if let fullScreen {
            resolvedFullScreen = open ? fullScreen : false
        } else {
            resolvedFullScreen = open ? state.sidebar.fullScreen : false
        }

        let resolvedActiveTab = state.sidebar.activeTabID ?? state.sidebar.tabs.first?.id
        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: state.tabs,
            sidebar: SidebarLayoutState(
                open: open,
                fullScreen: resolvedFullScreen,
                activeTabID: resolvedActiveTab,
                tabs: state.sidebar.tabs
            )
        )
    }

    /// Returns all pane descriptors across main tabs followed by sidebar tabs.
    public static func allPanes(in state: WorkspaceLayoutState) -> [PaneDescriptor] {
        state.tabs.flatMap(\.panes) + state.sidebar.tabs.flatMap(\.panes)
    }

    /// Looks up a pane descriptor by ID across main and sidebar tabs.
    public static func findPane(
        in state: WorkspaceLayoutState,
        paneID: UUID
    ) -> PaneDescriptor? {
        for tab in state.tabs {
            if let found = tab.panes.first(where: { $0.id == paneID }) {
                return found
            }
        }
        for tab in state.sidebar.tabs {
            if let found = tab.panes.first(where: { $0.id == paneID }) {
                return found
            }
        }
        return nil
    }

    // MARK: - Private Tree Helpers

    private static func clampRatio(_ ratio: Double) -> Double {
        min(maximumSplitRatio, max(minimumSplitRatio, ratio))
    }

    private static func tabContainsPane(_ tab: WorkspaceTabState, paneID: UUID) -> Bool {
        tab.panes.contains(where: { $0.id == paneID }) || nodeContainsPane(tab.layout, paneID: paneID)
    }

    private static func nodeContainsPane(_ node: SplitNode, paneID: UUID) -> Bool {
        switch node {
        case let .pane(id):
            return id == paneID
        case let .split(_, _, first, second):
            return nodeContainsPane(first, paneID: paneID) || nodeContainsPane(second, paneID: paneID)
        }
    }

    private static func splitInTab(
        _ tab: WorkspaceTabState,
        targetPaneID: UUID,
        splitDirection: SplitDirection,
        newPaneFirst: Bool,
        newPane: PaneDescriptor
    ) -> WorkspaceTabState {
        let splitResult = splitNode(
            tab.layout,
            targetPaneID: targetPaneID,
            splitDirection: splitDirection,
            newPaneFirst: newPaneFirst,
            newPaneID: newPane.id
        )
        guard splitResult.replaced else { return tab }
        var updatedPanes = tab.panes
        if !updatedPanes.contains(where: { $0.id == newPane.id }) {
            updatedPanes.append(newPane)
        }
        return WorkspaceTabState(
            id: tab.id,
            title: tab.title,
            layout: splitResult.node,
            panes: updatedPanes
        )
    }

    private static func splitNode(
        _ node: SplitNode,
        targetPaneID: UUID,
        splitDirection: SplitDirection,
        newPaneFirst: Bool,
        newPaneID: UUID
    ) -> (node: SplitNode, replaced: Bool) {
        switch node {
        case let .pane(id):
            guard id == targetPaneID else { return (node, false) }
            let targetLeaf = SplitNode.pane(paneID: targetPaneID)
            let newLeaf = SplitNode.pane(paneID: newPaneID)
            let split = SplitNode.split(
                direction: splitDirection,
                ratio: 0.5,
                first: newPaneFirst ? newLeaf : targetLeaf,
                second: newPaneFirst ? targetLeaf : newLeaf
            )
            return (split, true)

        case let .split(direction, ratio, first, second):
            let left = splitNode(
                first,
                targetPaneID: targetPaneID,
                splitDirection: splitDirection,
                newPaneFirst: newPaneFirst,
                newPaneID: newPaneID
            )
            if left.replaced {
                return (.split(direction: direction, ratio: ratio, first: left.node, second: second), true)
            }
            let right = splitNode(
                second,
                targetPaneID: targetPaneID,
                splitDirection: splitDirection,
                newPaneFirst: newPaneFirst,
                newPaneID: newPaneID
            )
            if right.replaced {
                return (.split(direction: direction, ratio: ratio, first: first, second: right.node), true)
            }
            return (node, false)
        }
    }

    private static func resizeNode(
        _ node: SplitNode,
        paneID: UUID,
        ratio: Double
    ) -> (node: SplitNode, updated: Bool) {
        switch node {
        case .pane:
            return (node, false)

        case let .split(direction, currentRatio, first, second):
            if case let .pane(id) = first, id == paneID {
                return (.split(direction: direction, ratio: ratio, first: first, second: second), true)
            }
            if case let .pane(id) = second, id == paneID {
                return (.split(direction: direction, ratio: ratio, first: first, second: second), true)
            }

            let left = resizeNode(first, paneID: paneID, ratio: ratio)
            if left.updated {
                return (.split(direction: direction, ratio: currentRatio, first: left.node, second: second), true)
            }
            let right = resizeNode(second, paneID: paneID, ratio: ratio)
            if right.updated {
                return (.split(direction: direction, ratio: currentRatio, first: first, second: right.node), true)
            }
            return (node, false)
        }
    }

    private static func setSplitRatio(
        in node: SplitNode,
        path: ArraySlice<Bool>,
        ratio: Double
    ) -> SplitNode {
        switch node {
        case .pane:
            return node
        case let .split(direction, currentRatio, first, second):
            guard let step = path.first else {
                return .split(direction: direction, ratio: ratio, first: first, second: second)
            }
            let remaining = path.dropFirst()
            if !step {
                return .split(
                    direction: direction,
                    ratio: currentRatio,
                    first: setSplitRatio(in: first, path: remaining, ratio: ratio),
                    second: second
                )
            } else {
                return .split(
                    direction: direction,
                    ratio: currentRatio,
                    first: first,
                    second: setSplitRatio(in: second, path: remaining, ratio: ratio)
                )
            }
        }
    }

    private static func equalizeNode(_ node: SplitNode) -> SplitNode {
        switch node {
        case .pane:
            return node
        case let .split(direction, _, first, second):
            return .split(
                direction: direction,
                ratio: 0.5,
                first: equalizeNode(first),
                second: equalizeNode(second)
            )
        }
    }

    private static func swapInTab(
        _ tab: WorkspaceTabState,
        paneA: PaneDescriptor,
        paneB: PaneDescriptor
    ) -> WorkspaceTabState {
        let swappedLayout = swapInNode(tab.layout, idA: paneA.id, idB: paneB.id)
        let swappedPanes = tab.panes.map { descriptor -> PaneDescriptor in
            if descriptor.id == paneA.id {
                return paneB
            } else if descriptor.id == paneB.id {
                return paneA
            } else {
                return descriptor
            }
        }
        return WorkspaceTabState(
            id: tab.id,
            title: tab.title,
            layout: swappedLayout,
            panes: swappedPanes
        )
    }

    private static func swapInNode(_ node: SplitNode, idA: UUID, idB: UUID) -> SplitNode {
        switch node {
        case let .pane(id):
            if id == idA { return .pane(paneID: idB) }
            if id == idB { return .pane(paneID: idA) }
            return node
        case let .split(direction, ratio, first, second):
            return .split(
                direction: direction,
                ratio: ratio,
                first: swapInNode(first, idA: idA, idB: idB),
                second: swapInNode(second, idA: idA, idB: idB)
            )
        }
    }

    private static func closeInTabList(
        tabs: [WorkspaceTabState],
        activeTabID: UUID?,
        paneID: UUID
    ) -> (tabs: [WorkspaceTabState], activeTabID: UUID?) {
        var remainingTabs: [WorkspaceTabState] = []
        var removedActiveIndex: Int?

        for (index, tab) in tabs.enumerated() {
            let containsInPanes = tab.panes.contains(where: { $0.id == paneID })
            let updatedNode = removePaneFromNode(tab.layout, paneID: paneID)

            guard containsInPanes || nodeContainsPane(tab.layout, paneID: paneID) else {
                remainingTabs.append(tab)
                continue
            }

            let remainingPanes = tab.panes.filter { $0.id != paneID }
            if let updatedNode, !remainingPanes.isEmpty {
                remainingTabs.append(
                    WorkspaceTabState(
                        id: tab.id,
                        title: tab.title,
                        layout: updatedNode,
                        panes: remainingPanes
                    )
                )
            } else if tab.id == activeTabID {
                removedActiveIndex = index
            }
        }

        let resolvedActiveTabID: UUID?
        if let activeTabID, remainingTabs.contains(where: { $0.id == activeTabID }) {
            resolvedActiveTabID = activeTabID
        } else if let removedActiveIndex, !remainingTabs.isEmpty {
            let clampedIndex = min(removedActiveIndex, remainingTabs.count - 1)
            resolvedActiveTabID = remainingTabs[clampedIndex].id
        } else {
            resolvedActiveTabID = remainingTabs.first?.id
        }

        return (remainingTabs, resolvedActiveTabID)
    }

    private static func removePaneFromNode(_ node: SplitNode, paneID: UUID) -> SplitNode? {
        switch node {
        case let .pane(id):
            return id == paneID ? nil : node
        case let .split(direction, ratio, first, second):
            let updatedFirst = removePaneFromNode(first, paneID: paneID)
            let updatedSecond = removePaneFromNode(second, paneID: paneID)
            switch (updatedFirst, updatedSecond) {
            case (nil, nil):
                return nil
            case let (nil, .some(right)):
                return right
            case let (.some(left), nil):
                return left
            case let (.some(left), .some(right)):
                return .split(direction: direction, ratio: ratio, first: left, second: right)
            }
        }
    }

    private static func matchesSidebarPane(
        _ pane: PaneDescriptor,
        kind: PaneKind,
        filePath: String?,
        pageSlug: String?
    ) -> Bool {
        guard pane.kind == kind else { return false }
        switch kind {
        case .changes:
            return true
        case .editor:
            if let filePath {
                return pane.filePath == filePath
            }
            return true
        case .pages:
            if let pageSlug {
                return pane.pageSlug == pageSlug
            }
            return true
        case .terminal, .chatACP:
            if let filePath {
                return pane.filePath == filePath
            }
            return true
        case .browser:
            return false
        }
    }
}
