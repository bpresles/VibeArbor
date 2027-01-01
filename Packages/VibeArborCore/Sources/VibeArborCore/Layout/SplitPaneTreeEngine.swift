import CoreGraphics
import Foundation
import VibeArborContracts

/// Describes a computed split divider rect and its tree path for interactive resizing.
public struct SplitDividerSpec: Sendable, Equatable, Identifiable {
    public let id: String
    public let path: [Bool]
    public let direction: SplitDirection
    public let ratio: Double
    public let totalExtent: CGFloat
    public let rect: CGRect

    public init(
        path: [Bool],
        direction: SplitDirection,
        ratio: Double,
        totalExtent: CGFloat,
        rect: CGRect
    ) {
        self.id = "split-" + path.map { $0 ? "1" : "0" }.joined(separator: ".")
        self.path = path
        self.direction = direction
        self.ratio = ratio
        self.totalExtent = totalExtent
        self.rect = rect
    }
}

/// Deterministic leaf pane rectangles and divider specs computed for a split tree.
public struct ComputedSplitLayout: Sendable, Equatable {
    public let paneRects: [UUID: CGRect]
    public let dividers: [SplitDividerSpec]

    public init(paneRects: [UUID: CGRect], dividers: [SplitDividerSpec]) {
        self.paneRects = paneRects
        self.dividers = dividers
    }
}

/// Computed main and right-sidebar widths for a split-pane container.
public struct SplitAreaWidths: Sendable, Equatable {
    public let showMain: Bool
    public let mainWidth: CGFloat
    public let showSidebar: Bool
    public let sidebarWidth: CGFloat

    public init(
        showMain: Bool,
        mainWidth: CGFloat,
        showSidebar: Bool,
        sidebarWidth: CGFloat
    ) {
        self.showMain = showMain
        self.mainWidth = mainWidth
        self.showSidebar = showSidebar
        self.sidebarWidth = sidebarWidth
    }
}

/// Computed left-sidebar and detail widths for the custom root split container.
public struct LeftSidebarSplitLayout: Sendable, Equatable {
    public let showSidebar: Bool
    public let useOverlay: Bool
    public let sidebarWidth: CGFloat
    public let detailWidth: CGFloat
    public let maxAllowedSidebarWidth: CGFloat

    public init(
        showSidebar: Bool,
        useOverlay: Bool,
        sidebarWidth: CGFloat,
        detailWidth: CGFloat,
        maxAllowedSidebarWidth: CGFloat
    ) {
        self.showSidebar = showSidebar
        self.useOverlay = useOverlay
        self.sidebarWidth = sidebarWidth
        self.detailWidth = detailWidth
        self.maxAllowedSidebarWidth = maxAllowedSidebarWidth
    }
}

/// Pure functional operations over `WorkspaceLayoutState` matching `paradev-panes` semantics.
public struct SplitPaneTreeEngine: Sendable {
    public static let minimumSplitRatio: Double = 0.05
    public static let maximumSplitRatio: Double = 0.95
    public static let defaultSidebarWidthFraction: Double = 0.38
    public static let minimumSidebarWidthFraction: Double = 0.22
    public static let maximumSidebarWidthFraction: Double = 0.65
    public static let defaultLeftSidebarWidth: CGFloat = 280
    public static let minimumLeftSidebarWidth: CGFloat = 240
    public static let maximumLeftSidebarWidth: CGFloat = 460
    public static let minimumDetailWidthWithLeftSidebar: CGFloat = 360

    /// Pane kinds allowed in the primary split area. Defaults to Oh My Pi on new worktrees while
    /// allowing users to split/open any workspace component, with the Right Sidebar serving as the
    /// 1-tap host for secondary panes.
    public static let mainAreaPaneKinds: [PaneKind] = [.omp, .terminal, .browser, .editor, .changes, .gitHistory]

    /// Pane kinds allowed in the right sidebar area.
    public static let rightSidebarPaneKinds: [PaneKind] = [.editor, .changes, .gitHistory, .browser, .terminal]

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

    /// Creates the default Paradev Desktop workspace layout: one main tab running Oh My Pi
    /// and a closed right sidebar.
    public static func defaultOmpWorkspaceLayout(workspaceID: UUID) -> WorkspaceLayoutState {
        initialLayout(
            workspaceID: workspaceID,
            initialPane: PaneDescriptor(kind: .omp, title: "Oh My Pi")
        )
    }

    /// Creates an empty workspace layout (no open main tabs, closed empty right sidebar)
    /// so the user chooses which pane to open when selecting or creating a worktree.
    public static func emptyWorkspaceLayout(workspaceID: UUID) -> WorkspaceLayoutState {
        WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: nil,
            tabs: [],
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
                tabs: updatedSidebarTabs,
                widthFraction: state.sidebar.widthFraction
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
                tabs: state.sidebar.tabs + [tab],
                widthFraction: state.sidebar.widthFraction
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
                tabs: updatedSidebarTabs,
                widthFraction: state.sidebar.widthFraction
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
                tabs: updatedSidebarTabs,
                widthFraction: state.sidebar.widthFraction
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
                tabs: updatedSidebarTabs,
                widthFraction: state.sidebar.widthFraction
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
                tabs: updatedSidebarTabs,
                widthFraction: state.sidebar.widthFraction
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
            tabs: sidebarResult.tabs,
            widthFraction: state.sidebar.widthFraction
        )

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: mainResult.activeTabID,
            tabs: mainResult.tabs,
            sidebar: updatedSidebar
        )
    }

    /// Opens or focuses a pane in the right sidebar.
    /// Reuses an existing matching tab in the right sidebar OR central workspace (exiting
    /// `sidebar.fullScreen` when focusing a central tab); always creates a new tab for `.browser`.
    public static func openSidebarPane(
        in state: WorkspaceLayoutState,
        kind: PaneKind,
        title: String,
        filePath: String? = nil,
        urlString: String? = nil,
        paneID: UUID = UUID(),
        allowLAN: Bool = false,
        background: Bool = false
    ) -> (state: WorkspaceLayoutState, paneID: UUID) {
        if kind != .browser {
            for tab in state.tabs {
                if let matched = tab.panes.first(where: {
                    matchesCentralWorkspacePane($0, kind: kind, filePath: filePath)
                }) {
                    let sidebar = SidebarLayoutState(
                        open: state.sidebar.open,
                        fullScreen: background ? state.sidebar.fullScreen : false,
                        activeTabID: state.sidebar.activeTabID,
                        tabs: state.sidebar.tabs,
                        widthFraction: state.sidebar.widthFraction
                    )
                    let updated = WorkspaceLayoutState(
                        workspaceID: state.workspaceID,
                        activeTabID: background ? (state.activeTabID ?? tab.id) : tab.id,
                        tabs: state.tabs,
                        sidebar: sidebar
                    )
                    return (updated, matched.id)
                }
            }

            for tab in state.sidebar.tabs {
                if let matched = tab.panes.first(where: {
                    matchesSidebarPane($0, kind: kind, filePath: filePath)
                }) {
                    let sidebar = SidebarLayoutState(
                        open: background ? state.sidebar.open : true,
                        fullScreen: state.sidebar.fullScreen,
                        activeTabID: background ? (state.sidebar.activeTabID ?? tab.id) : tab.id,
                        tabs: state.sidebar.tabs,
                        widthFraction: state.sidebar.widthFraction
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
            tabs: state.sidebar.tabs + [tab],
            widthFraction: state.sidebar.widthFraction
        )
        let updated = WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: state.tabs,
            sidebar: sidebar
        )
        return (updated, pane.id)
    }

    /// Opens or focuses a `.browser` pane in the right sidebar, reusing an existing sidebar `.browser`
    /// pane when present (updating its `urlString`) or creating a new browser tab otherwise.
    public static func openOrFocusBrowserInSidebar(
        in state: WorkspaceLayoutState,
        urlString: String,
        title: String = "Browser",
        defaultPaneID: UUID = UUID(),
        allowLAN: Bool = false
    ) -> (state: WorkspaceLayoutState, paneID: UUID, reusedExisting: Bool) {
        let candidateTabs: [WorkspaceTabState] = {
            if let activeID = state.sidebar.activeTabID,
               let activeTab = state.sidebar.tabs.first(where: { $0.id == activeID })
            {
                return [activeTab] + state.sidebar.tabs.filter { $0.id != activeID }
            }
            return state.sidebar.tabs
        }()

        for matchedTab in candidateTabs {
            if let matchedPane = matchedTab.panes.first(where: { $0.kind == .browser }) {
                let updatedPane = PaneDescriptor(
                    id: matchedPane.id,
                    kind: matchedPane.kind,
                    title: matchedPane.title,
                    filePath: matchedPane.filePath,
                    urlString: urlString,
                    allowLAN: matchedPane.allowLAN
                )
                let updatedTabs = state.sidebar.tabs.map { tab -> WorkspaceTabState in
                    guard tab.id == matchedTab.id else { return tab }
                    return WorkspaceTabState(
                        id: tab.id,
                        title: tab.title,
                        layout: tab.layout,
                        panes: tab.panes.map { $0.id == matchedPane.id ? updatedPane : $0 }
                    )
                }
                let updatedSidebar = SidebarLayoutState(
                    open: true,
                    fullScreen: state.sidebar.fullScreen,
                    activeTabID: matchedTab.id,
                    tabs: updatedTabs,
                    widthFraction: state.sidebar.widthFraction
                )
                let updatedState = WorkspaceLayoutState(
                    workspaceID: state.workspaceID,
                    activeTabID: state.activeTabID,
                    tabs: state.tabs,
                    sidebar: updatedSidebar
                )
                return (updatedState, matchedPane.id, true)
            }
        }

        let created = openSidebarPane(
            in: state,
            kind: .browser,
            title: title,
            urlString: urlString,
            paneID: defaultPaneID,
            allowLAN: allowLAN
        )
        return (created.state, created.paneID, false)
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
                    tabs: state.sidebar.tabs,
                    widthFraction: state.sidebar.widthFraction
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
                tabs: state.sidebar.tabs,
                widthFraction: state.sidebar.widthFraction
            )
        )
    }

    /// Clamps `widthFraction` to `minimumSidebarWidthFraction...maximumSidebarWidthFraction`
    /// and stores it on `state.sidebar.widthFraction`.
    public static func resizeSidebar(
        in state: WorkspaceLayoutState,
        widthFraction: Double
    ) -> WorkspaceLayoutState {
        guard widthFraction.isFinite else { return state }
        let clamped = min(
            maximumSidebarWidthFraction,
            max(minimumSidebarWidthFraction, widthFraction)
        )
        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: state.activeTabID,
            tabs: state.tabs,
            sidebar: SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: state.sidebar.tabs,
                widthFraction: clamped
            )
        )
    }

    /// Computes main and right-sidebar widths for a given container width and sidebar state.
    public static func computeAreaWidths(
        totalWidth: CGFloat,
        sidebarOpen: Bool,
        sidebarFullScreen: Bool,
        sidebarWidthFraction: Double?,
        dividerThickness: CGFloat = 10
    ) -> SplitAreaWidths {
        let width = max(0, totalWidth)
        guard sidebarOpen else {
            return SplitAreaWidths(showMain: true, mainWidth: width, showSidebar: false, sidebarWidth: 0)
        }
        if sidebarFullScreen || width < 360 {
            return SplitAreaWidths(showMain: false, mainWidth: 0, showSidebar: true, sidebarWidth: width)
        }

        let effectiveDivider = max(0, dividerThickness)
        let available = max(0, width - effectiveDivider)
        let minMain: CGFloat = width >= 541 ? 260 : 120
        let minSidebar: CGFloat = width >= 600 ? 290 : (width >= 541 ? 260 : 120)
        let rawFraction = sidebarWidthFraction ?? defaultSidebarWidthFraction
        let fraction = rawFraction.isFinite
            ? min(maximumSidebarWidthFraction, max(minimumSidebarWidthFraction, rawFraction))
            : defaultSidebarWidthFraction
        let rawSidebar = floor(available * CGFloat(fraction))
        let clampedSidebar = min(max(rawSidebar, minSidebar), max(minSidebar, available - minMain))
        let sidebarWidth = min(available, clampedSidebar)
        let mainWidth = max(0, available - sidebarWidth)
        return SplitAreaWidths(
            showMain: true,
            mainWidth: mainWidth,
            showSidebar: true,
            sidebarWidth: sidebarWidth
        )
    }

    /// Computes left-sidebar and detail widths (or overlay drawer geometry on narrow windows).
    public static func computeLeftSidebarLayout(
        totalWidth: CGFloat,
        sidebarOpen: Bool,
        requestedWidth: CGFloat,
        dividerThickness: CGFloat = 10
    ) -> LeftSidebarSplitLayout {
        let safeTotal = max(0, totalWidth)
        guard sidebarOpen else {
            return LeftSidebarSplitLayout(
                showSidebar: false,
                useOverlay: false,
                sidebarWidth: 0,
                detailWidth: safeTotal,
                maxAllowedSidebarWidth: maximumLeftSidebarWidth
            )
        }

        let safeDivider = max(0, dividerThickness)
        let minSideBySideTotal = minimumLeftSidebarWidth + minimumDetailWidthWithLeftSidebar + safeDivider
        if safeTotal < minSideBySideTotal {
            let overlayWidth = min(defaultLeftSidebarWidth, floor(safeTotal * 0.82))
            return LeftSidebarSplitLayout(
                showSidebar: true,
                useOverlay: true,
                sidebarWidth: overlayWidth,
                detailWidth: safeTotal,
                maxAllowedSidebarWidth: overlayWidth
            )
        }

        let available = max(0, safeTotal - safeDivider)
        let maxAllowed = min(
            maximumLeftSidebarWidth,
            max(
                minimumLeftSidebarWidth,
                min(floor(available * 0.48), available - minimumDetailWidthWithLeftSidebar)
            )
        )
        let normalizedRequest = requestedWidth.isFinite ? requestedWidth : defaultLeftSidebarWidth
        let clamped = floor(min(maxAllowed, max(minimumLeftSidebarWidth, normalizedRequest)))
        let detailWidth = max(0, available - clamped)
        return LeftSidebarSplitLayout(
            showSidebar: true,
            useOverlay: false,
            sidebarWidth: clamped,
            detailWidth: detailWidth,
            maxAllowedSidebarWidth: maxAllowed
        )
    }

    /// Focuses an existing main-area tab containing a pane of `kind`, or opens a new main tab if absent.
    /// Does not inspect or modify right-sidebar tabs.
    public static func openOrFocusMainTab(
        in state: WorkspaceLayoutState,
        kind: PaneKind,
        title: String,
        paneID: UUID = UUID()
    ) -> (state: WorkspaceLayoutState, paneID: UUID) {
        if let matchedTab = state.tabs.first(where: { $0.panes.contains(where: { $0.kind == kind }) }),
           let matchedPane = matchedTab.panes.first(where: { $0.kind == kind })
        {
            let updated = WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: matchedTab.id,
                tabs: state.tabs,
                sidebar: state.sidebar
            )
            return (updated, matchedPane.id)
        }

        let created = newTab(
            in: state,
            pane: PaneDescriptor(id: paneID, kind: kind, title: title),
            title: title,
            inSidebar: false
        )
        return (created.state, paneID)
    }

    /// Moves `tabID` from the right sidebar into the central workspace (at `insertionIndex` or end).
    /// Sets `activeTabID = tabID`, exits `sidebar.fullScreen`, and closes the sidebar if it becomes empty.
    public static func moveTabToMain(
        in state: WorkspaceLayoutState,
        tabID: UUID,
        at insertionIndex: Int? = nil
    ) -> WorkspaceLayoutState {
        guard let removedIndex = state.sidebar.tabs.firstIndex(where: { $0.id == tabID }) else {
            return state
        }

        var remainingSidebarTabs = state.sidebar.tabs
        let movedTab = remainingSidebarTabs.remove(at: removedIndex)

        var updatedMainTabs = state.tabs
        let targetIndex = clampedInsertionIndex(insertionIndex, count: updatedMainTabs.count)
        updatedMainTabs.insert(movedTab, at: targetIndex)

        let sidebarHasTabs = !remainingSidebarTabs.isEmpty
        let nextSidebarActiveTabID: UUID?
        if !sidebarHasTabs {
            nextSidebarActiveTabID = nil
        } else if state.sidebar.activeTabID == tabID {
            nextSidebarActiveTabID = neighborTabID(in: remainingSidebarTabs, removedIndex: removedIndex)
        } else {
            nextSidebarActiveTabID = state.sidebar.activeTabID
        }

        let updatedSidebar = SidebarLayoutState(
            open: sidebarHasTabs ? state.sidebar.open : false,
            fullScreen: false,
            activeTabID: nextSidebarActiveTabID,
            tabs: remainingSidebarTabs,
            widthFraction: state.sidebar.widthFraction
        )

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: tabID,
            tabs: updatedMainTabs,
            sidebar: updatedSidebar
        )
    }

    /// Moves `tabID` from the central workspace into the right sidebar (at `insertionIndex` or end).
    /// Sets `sidebar.open = true` and `sidebar.activeTabID = tabID`, selecting a neighbor tab in main (or `nil` if main becomes empty).
    public static func moveTabToSidebar(
        in state: WorkspaceLayoutState,
        tabID: UUID,
        at insertionIndex: Int? = nil
    ) -> WorkspaceLayoutState {
        guard let removedIndex = state.tabs.firstIndex(where: { $0.id == tabID }) else {
            return state
        }

        var remainingMainTabs = state.tabs
        let movedTab = remainingMainTabs.remove(at: removedIndex)

        var updatedSidebarTabs = state.sidebar.tabs
        let targetIndex = clampedInsertionIndex(insertionIndex, count: updatedSidebarTabs.count)
        updatedSidebarTabs.insert(movedTab, at: targetIndex)

        let nextMainActiveTabID: UUID?
        if remainingMainTabs.isEmpty {
            nextMainActiveTabID = nil
        } else if state.activeTabID == tabID {
            nextMainActiveTabID = neighborTabID(in: remainingMainTabs, removedIndex: removedIndex)
        } else {
            nextMainActiveTabID = state.activeTabID
        }

        let updatedSidebar = SidebarLayoutState(
            open: true,
            fullScreen: state.sidebar.open ? state.sidebar.fullScreen : false,
            activeTabID: tabID,
            tabs: updatedSidebarTabs,
            widthFraction: state.sidebar.widthFraction
        )

        return WorkspaceLayoutState(
            workspaceID: state.workspaceID,
            activeTabID: nextMainActiveTabID,
            tabs: remainingMainTabs,
            sidebar: updatedSidebar
        )
    }

    /// Reorders `tabID` to final index `targetIndex` (clamped to `0..<tabs.count`) inside `main` or `sidebar`.
    /// Preserves `activeTabID` and `sidebar.activeTabID`.
    public static func reorderTab(
        in state: WorkspaceLayoutState,
        tabID: UUID,
        toIndex targetIndex: Int,
        inSidebar: Bool
    ) -> WorkspaceLayoutState {
        let sourceTabs = inSidebar ? state.sidebar.tabs : state.tabs
        guard let sourceIndex = sourceTabs.firstIndex(where: { $0.id == tabID }) else {
            return state
        }

        let clampedTargetIndex = min(max(0, targetIndex), sourceTabs.count - 1)
        guard clampedTargetIndex != sourceIndex else {
            return state
        }

        var reorderedTabs = sourceTabs
        let movedTab = reorderedTabs.remove(at: sourceIndex)
        reorderedTabs.insert(movedTab, at: clampedTargetIndex)

        if inSidebar {
            let updatedSidebar = SidebarLayoutState(
                open: state.sidebar.open,
                fullScreen: state.sidebar.fullScreen,
                activeTabID: state.sidebar.activeTabID,
                tabs: reorderedTabs,
                widthFraction: state.sidebar.widthFraction
            )
            return WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: state.activeTabID,
                tabs: state.tabs,
                sidebar: updatedSidebar
            )
        } else {
            return WorkspaceLayoutState(
                workspaceID: state.workspaceID,
                activeTabID: state.activeTabID,
                tabs: reorderedTabs,
                sidebar: state.sidebar
            )
        }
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

    /// Computes non-overlapping leaf pane frames and divider specs inside `rect`.
    /// Used by `SplitPaneTreeView` to render panes in a flat `ForEach` so splitting or closing
    /// sibling panes never tears down existing pane view identities.
    public static func computeSplitLayout(
        node: SplitNode,
        rect: CGRect,
        path: [Bool] = [],
        dividerThickness: CGFloat = 8,
        minInteractiveRatio: Double = 0.1,
        maxInteractiveRatio: Double = 0.9
    ) -> ComputedSplitLayout {
        var paneRects: [UUID: CGRect] = [:]
        var dividers: [SplitDividerSpec] = []
        collectSplitLayout(
            node: node,
            rect: CGRect(
                x: rect.minX,
                y: rect.minY,
                width: max(0, rect.width),
                height: max(0, rect.height)
            ),
            path: path,
            dividerThickness: max(0, dividerThickness),
            minInteractiveRatio: minInteractiveRatio,
            maxInteractiveRatio: maxInteractiveRatio,
            paneRects: &paneRects,
            dividers: &dividers
        )
        return ComputedSplitLayout(paneRects: paneRects, dividers: dividers)
    }

    private static func collectSplitLayout(
        node: SplitNode,
        rect: CGRect,
        path: [Bool],
        dividerThickness: CGFloat,
        minInteractiveRatio: Double,
        maxInteractiveRatio: Double,
        paneRects: inout [UUID: CGRect],
        dividers: inout [SplitDividerSpec]
    ) {
        switch node {
        case let .pane(paneID):
            paneRects[paneID] = rect

        case let .split(direction, ratio, first, second):
            let clampedRatio = min(maxInteractiveRatio, max(minInteractiveRatio, ratio))
            let firstRect: CGRect
            let dividerRect: CGRect
            let secondRect: CGRect
            let totalExtent: CGFloat

            switch direction {
            case .row:
                let effectiveDivider = min(dividerThickness, rect.width)
                let availableWidth = max(0, rect.width - effectiveDivider)
                let firstWidth = availableWidth * clampedRatio
                let secondWidth = max(0, availableWidth - firstWidth)
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: firstWidth, height: rect.height)
                dividerRect = CGRect(
                    x: rect.minX + firstWidth,
                    y: rect.minY,
                    width: effectiveDivider,
                    height: rect.height
                )
                secondRect = CGRect(
                    x: rect.minX + firstWidth + effectiveDivider,
                    y: rect.minY,
                    width: secondWidth,
                    height: rect.height
                )
                totalExtent = availableWidth

            case .column:
                let effectiveDivider = min(dividerThickness, rect.height)
                let availableHeight = max(0, rect.height - effectiveDivider)
                let firstHeight = availableHeight * clampedRatio
                let secondHeight = max(0, availableHeight - firstHeight)
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstHeight)
                dividerRect = CGRect(
                    x: rect.minX,
                    y: rect.minY + firstHeight,
                    width: rect.width,
                    height: effectiveDivider
                )
                secondRect = CGRect(
                    x: rect.minX,
                    y: rect.minY + firstHeight + effectiveDivider,
                    width: rect.width,
                    height: secondHeight
                )
                totalExtent = availableHeight
            }

            dividers.append(
                SplitDividerSpec(
                    path: path,
                    direction: direction,
                    ratio: clampedRatio,
                    totalExtent: totalExtent,
                    rect: dividerRect
                )
            )
            collectSplitLayout(
                node: first,
                rect: firstRect,
                path: path + [false],
                dividerThickness: dividerThickness,
                minInteractiveRatio: minInteractiveRatio,
                maxInteractiveRatio: maxInteractiveRatio,
                paneRects: &paneRects,
                dividers: &dividers
            )
            collectSplitLayout(
                node: second,
                rect: secondRect,
                path: path + [true],
                dividerThickness: dividerThickness,
                minInteractiveRatio: minInteractiveRatio,
                maxInteractiveRatio: maxInteractiveRatio,
                paneRects: &paneRects,
                dividers: &dividers
            )
        }
    }

    // MARK: - Private Tree Helpers

    private static func clampRatio(_ ratio: Double) -> Double {
        min(maximumSplitRatio, max(minimumSplitRatio, ratio))
    }

    private static func clampedInsertionIndex(_ insertionIndex: Int?, count: Int) -> Int {
        guard let insertionIndex else { return count }
        return min(max(0, insertionIndex), count)
    }

    private static func neighborTabID(
        in remainingTabs: [WorkspaceTabState],
        removedIndex: Int
    ) -> UUID? {
        guard !remainingTabs.isEmpty else { return nil }
        return remainingTabs[min(removedIndex, remainingTabs.count - 1)].id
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
        filePath: String?
    ) -> Bool {
        guard pane.kind == kind else { return false }
        switch kind {
        case .changes, .gitHistory:
            return true
        case .editor:
            if let filePath {
                return pane.filePath == filePath
            }
            return true
        case .terminal, .omp:
            if let filePath {
                return pane.filePath == filePath
            }
            return true
        case .browser:
            return false
        }
    }

    private static func matchesCentralWorkspacePane(
        _ pane: PaneDescriptor,
        kind: PaneKind,
        filePath: String?
    ) -> Bool {
        guard pane.kind == kind else { return false }
        switch kind {
        case .changes, .gitHistory:
            return true
        case .editor, .terminal, .omp:
            guard let filePath else { return false }
            return pane.filePath == filePath
        case .browser:
            return false
        }
    }
}
