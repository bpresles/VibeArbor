import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import VibeArborContracts
import VibeArborCore

/// Recursive multi-tab and split-pane workspace container implementing `paradev-panes` semantics.
public struct SplitPaneTreeView<PaneContent: View>: View {
    private static var quickOpenSidebarKinds: [PaneKind] {
        [.gitHistory, .changes, .browser]
    }

    @Binding private var layout: WorkspaceLayoutState
    @Binding private var focusedPaneID: UUID?
    private let mainAllowedPaneKinds: [PaneKind]
    private let sidebarAllowedPaneKinds: [PaneKind]
    private let isLeftSidebarOpen: Bool
    private let onToggleLeftSidebar: (() -> Void)?
    private let onToggleMaximizeMainView: (() -> Void)?
    private let packageScripts: [PackageScriptItem]
    private let hasPackageManifest: Bool
    private let installCommandLabel: String
    private let isRunScriptDisabled: Bool
    private let onRunBunInstall: (() -> Void)?
    private let onRunPackageScript: ((PackageScriptItem) -> Void)?
    private let isOmpStatsActive: Bool
    private let onOpenOmpStats: (() -> Void)?
    private let changesDiffSummary: GitDiffSummary
    private let onQuickOpenSidebarPane: ((PaneKind) -> Void)?
    private let onSidebarWidthFractionChanged: ((Double) -> Void)?
    private let onCreatePane: (PaneKind) -> PaneDescriptor
    @ViewBuilder private let paneContent: (PaneDescriptor, Bool) -> PaneContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeTabDrag: ActiveTabDragState?
    @State private var hoveredTabDropTarget: TabChipDropTarget?
    @State private var isMainScrollDropTargeted: Bool = false
    @State private var isMainTrailingDropTargeted: Bool = false
    @State private var isSidebarScrollDropTargeted: Bool = false
    @State private var isSidebarTrailingDropTargeted: Bool = false
    @State private var isRightSidebarButtonDropTargeted: Bool = false
    @State private var isMainEmptyDropTargeted: Bool = false
    @State private var isSidebarEmptyDropTargeted: Bool = false

    public init(
        layout: Binding<WorkspaceLayoutState>,
        focusedPaneID: Binding<UUID?>,
        mainAllowedPaneKinds: [PaneKind] = SplitPaneTreeEngine.mainAreaPaneKinds,
        sidebarAllowedPaneKinds: [PaneKind] = SplitPaneTreeEngine.rightSidebarPaneKinds,
        isLeftSidebarOpen: Bool = true,
        onToggleLeftSidebar: (() -> Void)? = nil,
        onToggleMaximizeMainView: (() -> Void)? = nil,
        packageScripts: [PackageScriptItem] = [],
        hasPackageManifest: Bool = false,
        installCommandLabel: String = "bun install",
        isRunScriptDisabled: Bool = false,
        onRunBunInstall: (() -> Void)? = nil,
        onRunPackageScript: ((PackageScriptItem) -> Void)? = nil,
        isOmpStatsActive: Bool = false,
        onOpenOmpStats: (() -> Void)? = nil,
        changesDiffSummary: GitDiffSummary = .zero,
        onQuickOpenSidebarPane: ((PaneKind) -> Void)? = nil,
        onSidebarWidthFractionChanged: ((Double) -> Void)? = nil,
        onCreatePane: @escaping (PaneKind) -> PaneDescriptor,
        @ViewBuilder paneContent: @escaping (PaneDescriptor, Bool) -> PaneContent
    ) {
        self._layout = layout
        self._focusedPaneID = focusedPaneID
        self.mainAllowedPaneKinds = mainAllowedPaneKinds
        self.sidebarAllowedPaneKinds = sidebarAllowedPaneKinds
        self.isLeftSidebarOpen = isLeftSidebarOpen
        self.onToggleLeftSidebar = onToggleLeftSidebar
        self.onToggleMaximizeMainView = onToggleMaximizeMainView
        self.packageScripts = packageScripts
        self.hasPackageManifest = hasPackageManifest
        self.installCommandLabel = installCommandLabel
        self.isRunScriptDisabled = isRunScriptDisabled
        self.onRunBunInstall = onRunBunInstall
        self.onRunPackageScript = onRunPackageScript
        self.isOmpStatsActive = isOmpStatsActive
        self.onOpenOmpStats = onOpenOmpStats
        self.changesDiffSummary = changesDiffSummary
        self.onQuickOpenSidebarPane = onQuickOpenSidebarPane
        self.onSidebarWidthFractionChanged = onSidebarWidthFractionChanged
        self.onCreatePane = onCreatePane
        self.paneContent = paneContent
    }

    private static var sidebarResizeDividerThickness: CGFloat { 10 }

    private var tabMotionAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    private var isAnyTabDropTargeted: Bool {
        hoveredTabDropTarget != nil
            || isMainScrollDropTargeted
            || isMainTrailingDropTargeted
            || isSidebarScrollDropTargeted
            || isSidebarTrailingDropTargeted
            || isRightSidebarButtonDropTargeted
            || isMainEmptyDropTargeted
            || isSidebarEmptyDropTargeted
    }

    private var draggedTabSlotWidth: CGFloat {
        min(max(64, activeTabDrag?.width ?? 88), 180)
    }

    private func isDraggingLastTab(in zone: WorkspaceTabZone) -> Bool {
        let zoneTabs = zone == .main ? layout.tabs : layout.sidebar.tabs
        guard let activeTabDrag,
              activeTabDrag.sourceZone == zone,
              let sourceIndex = zoneTabs.firstIndex(where: { $0.id == activeTabDrag.tabID })
        else {
            return false
        }
        return sourceIndex == zoneTabs.count - 1
    }

    private func shouldShowTrailingInsertionSlot(in zone: WorkspaceTabZone) -> Bool {
        let isZoneTrailingTargeted = zone == .main
            ? (isMainTrailingDropTargeted || isMainScrollDropTargeted)
            : (isSidebarTrailingDropTargeted || isSidebarScrollDropTargeted)
        guard isZoneTrailingTargeted, hoveredTabDropTarget == nil else {
            return false
        }
        return !isDraggingLastTab(in: zone)
    }

    public var body: some View {
        GeometryReader { geometry in
            let widths = SplitPaneTreeEngine.computeAreaWidths(
                totalWidth: geometry.size.width,
                sidebarOpen: layout.sidebar.open,
                sidebarFullScreen: layout.sidebar.fullScreen,
                sidebarWidthFraction: layout.sidebar.widthFraction,
                dividerThickness: Self.sidebarResizeDividerThickness
            )
            let totalH = max(1, geometry.size.height)
            let sidebarFraction = layout.sidebar.widthFraction ?? SplitPaneTreeEngine.defaultSidebarWidthFraction
            let effectiveMainWidth = widths.showMain
                ? widths.mainWidth
                : max(320, geometry.size.width * (1 - sidebarFraction))
            let effectiveSidebarWidth = widths.showSidebar
                ? widths.sidebarWidth
                : max(320, geometry.size.width * sidebarFraction)

            ZStack(alignment: .topLeading) {
                mainArea(isAreaVisible: widths.showMain)
                    .frame(width: max(1, effectiveMainWidth), height: totalH)
                    .position(x: max(1, effectiveMainWidth) / 2, y: totalH / 2)
                    .opacity(widths.showMain ? 1 : 0)
                    .allowsHitTesting(widths.showMain)
                    .accessibilityHidden(!widths.showMain)
                    .zIndex(widths.showMain ? 1 : 0)

                if widths.showSidebar || !layout.sidebar.tabs.isEmpty {
                    let sidebarLeadingX: CGFloat = if !widths.showSidebar {
                        max(0, geometry.size.width - effectiveSidebarWidth)
                    } else if widths.showMain {
                        widths.mainWidth + Self.sidebarResizeDividerThickness
                    } else {
                        0
                    }
                    let sidebarX = sidebarLeadingX + max(1, effectiveSidebarWidth) / 2
                    sidebarArea(isAreaVisible: widths.showSidebar)
                        .frame(width: max(1, effectiveSidebarWidth), height: totalH)
                        .position(x: sidebarX, y: totalH / 2)
                        .opacity(widths.showSidebar ? 1 : 0)
                        .allowsHitTesting(widths.showSidebar)
                        .accessibilityHidden(!widths.showSidebar)
                        .zIndex(widths.showSidebar ? 2 : 0)
                }

                if widths.showMain && widths.showSidebar {
                    RightSidebarResizeHandle(
                        availableWidth: max(1, geometry.size.width - Self.sidebarResizeDividerThickness),
                        currentSidebarWidth: widths.sidebarWidth,
                        onPreviewFraction: { fraction in
                            layout = SplitPaneTreeEngine.resizeSidebar(in: layout, widthFraction: fraction)
                        },
                        onCommitFraction: { fraction in
                            layout = SplitPaneTreeEngine.resizeSidebar(in: layout, widthFraction: fraction)
                            onSidebarWidthFractionChanged?(fraction)
                        }
                    )
                    .frame(width: Self.sidebarResizeDividerThickness, height: totalH)
                    .position(
                        x: widths.mainWidth + Self.sidebarResizeDividerThickness / 2,
                        y: totalH / 2
                    )
                    .zIndex(3)
                }
            }
        }
        .background(Color(.systemBackground), ignoresSafeAreaEdges: .bottom)
        .onAppear {
            ensureValidFocus()
        }
        .onChange(of: layout.sidebar.open) { _, isOpen in
            if isOpen {
                isRightSidebarButtonDropTargeted = false
            } else {
                shiftFocusToMainIfNeeded()
            }
        }
        .onChange(of: layout.sidebar.fullScreen) { _, isFullScreen in
            if isFullScreen {
                shiftFocusToSidebarIfNeeded()
            }
        }
        .onChange(of: layout.workspaceID) { _, _ in
            resetTabDropStates()
        }
    }

    // MARK: - Main Workspace Area

    private var activeMainTab: WorkspaceTabState? {
        if let activeID = layout.activeTabID,
           let matched = layout.tabs.first(where: { $0.id == activeID })
        {
            return matched
        }
        return layout.tabs.first
    }

    private var mainTargetPaneID: UUID? {
        guard let tab = activeMainTab else { return nil }
        if let focusedPaneID, tab.panes.contains(where: { $0.id == focusedPaneID }) {
            return focusedPaneID
        }
        return tab.panes.first?.id
    }

    private func mainArea(isAreaVisible: Bool) -> some View {
        let resolvedActiveID = activeMainTab?.id
        return VStack(spacing: 0) {
            mainToolbar
            Divider()
            mainTabsStrip
            Divider()

            if !layout.tabs.isEmpty {
                ZStack {
                    ForEach(layout.tabs) { tab in
                        let isActiveTab = isAreaVisible && (tab.id == resolvedActiveID)
                        SplitTabCanvasView(
                            tab: tab,
                            isTabActive: isActiveTab,
                            focusedPaneID: $focusedPaneID,
                            allowedPaneKinds: mainAllowedPaneKinds,
                            sameZonePanes: layout.tabs.flatMap(\.panes),
                            onFocusPane: { paneID in
                                focusPane(paneID)
                            },
                            onResizeSplit: { path, ratio in
                                layout = SplitPaneTreeEngine.resizeSplitAtPath(
                                    in: layout,
                                    tabID: tab.id,
                                    path: path,
                                    ratio: ratio
                                )
                            },
                            onSplitPane: { paneID, direction, kind in
                                let newPane = onCreatePane(kind)
                                layout = SplitPaneTreeEngine.split(
                                    in: layout,
                                    paneID: paneID,
                                    direction: direction,
                                    newPane: newPane
                                )
                                focusedPaneID = newPane.id
                            },
                            onSwapPanes: { paneA, paneB in
                                layout = SplitPaneTreeEngine.swap(in: layout, paneA: paneA, paneB: paneB)
                            },
                            onClosePane: { paneID in
                                closePane(paneID)
                            },
                            paneContent: paneContent
                        )
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActiveTab ? 1 : 0)
                        .allowsHitTesting(isActiveTab)
                        .accessibilityHidden(!isActiveTab)
                        .zIndex(isActiveTab ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyWorkspacePlaceholder(inSidebar: false)
            }
        }
        .clipped()
    }

    private var mainToolbar: some View {
        let hasMultipleMainPanes = (activeMainTab?.panes.count ?? 0) > 1
        let quickOpenKinds = Self.quickOpenSidebarKinds.filter { sidebarAllowedPaneKinds.contains($0) }
        let canRunBunInstall = onRunBunInstall != nil && (hasPackageManifest || !packageScripts.isEmpty)
        let hasPlayMenuActions = canRunBunInstall || !packageScripts.isEmpty
        let isPlayDisabled = isRunScriptDisabled || !hasPlayMenuActions

        return ViewThatFits(in: .horizontal) {
            expandedMainToolbar(
                hasMultipleMainPanes: hasMultipleMainPanes,
                quickOpenKinds: quickOpenKinds,
                canRunBunInstall: canRunBunInstall,
                isPlayDisabled: isPlayDisabled
            )

            compactMainToolbar(
                hasMultipleMainPanes: hasMultipleMainPanes,
                quickOpenKinds: quickOpenKinds,
                canRunBunInstall: canRunBunInstall,
                isPlayDisabled: isPlayDisabled
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), ignoresSafeAreaEdges: [])
    }

    private func expandedMainToolbar(
        hasMultipleMainPanes: Bool,
        quickOpenKinds: [PaneKind],
        canRunBunInstall: Bool,
        isPlayDisabled: Bool
    ) -> some View {
        HStack(spacing: 6) {
            // Left-aligned pane layout controls
            HStack(spacing: 6) {
                if !isLeftSidebarOpen, let onToggleLeftSidebar {
                    PaneIconButton(
                        systemImage: "sidebar.left",
                        accessibilityLabel: "Show Projects Sidebar",
                        accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.showLeftSidebarButton,
                        help: "Show Projects Sidebar (⌃⌘S)",
                        action: onToggleLeftSidebar
                    )
                }

                Menu {
                    ForEach(mainAllowedPaneKinds, id: \.self) { kind in
                        Button {
                            splitCurrentMainPane(.right, kind: kind)
                        } label: {
                            Label(kind.displayName, systemImage: kind.symbolName)
                        }
                    }
                } label: {
                    PaneIconMenuLabel(
                        systemImage: "rectangle.split.2x1",
                        isDisabled: mainTargetPaneID == nil
                    )
                }
                .menuIndicator(.hidden)
                .disabled(mainTargetPaneID == nil)
                .accessibilityLabel("Split Right")
                .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.splitRightMenu)
                .help("Split Right…")

                Menu {
                    ForEach(mainAllowedPaneKinds, id: \.self) { kind in
                        Button {
                            splitCurrentMainPane(.down, kind: kind)
                        } label: {
                            Label(kind.displayName, systemImage: kind.symbolName)
                        }
                    }
                } label: {
                    PaneIconMenuLabel(
                        systemImage: "rectangle.split.1x2",
                        isDisabled: mainTargetPaneID == nil
                    )
                }
                .menuIndicator(.hidden)
                .disabled(mainTargetPaneID == nil)
                .accessibilityLabel("Split Down")
                .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.splitDownMenu)
                .help("Split Down…")

                if hasMultipleMainPanes {
                    PaneIconButton(
                        systemImage: "equal.square",
                        isDisabled: activeMainTab == nil,
                        accessibilityLabel: "Equalize Splits",
                        help: "Equalize Splits"
                    ) {
                        layout = SplitPaneTreeEngine.equalize(in: layout, tabID: activeMainTab?.id)
                    }
                }

                PaneIconButton(
                    systemImage: "arrow.right",
                    isDisabled: activeMainTab == nil,
                    accessibilityLabel: "Move Tab to Sidebar",
                    accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.moveMainTabToSidebar,
                    help: "Move Tab to Right Sidebar"
                ) {
                    moveActiveMainTabToSidebar()
                }

                let maximizeLabel = isMainViewMaximized
                    ? "Restore Workspace Sidebars"
                    : "Maximize Central View"
                PaneIconButton(
                    systemImage: isMainViewMaximized
                        ? "arrow.up.right.and.arrow.down.left"
                        : "arrow.down.left.and.arrow.up.right",
                    variant: isMainViewMaximized ? .active : .standard,
                    accessibilityLabel: maximizeLabel,
                    accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.maximizeButton,
                    help: maximizeLabel
                ) {
                    toggleMaximizeMainView()
                }
            }

            Spacer(minLength: 8)

            // Right-aligned quick-open, script runner, and sidebar toggle controls
            HStack(spacing: 6) {
                let gitQuickOpenKinds = quickOpenKinds.filter { $0 == .gitHistory || $0 == .changes }
                let otherQuickOpenKinds = quickOpenKinds.filter { $0 != .gitHistory && $0 != .changes }

                ForEach(gitQuickOpenKinds, id: \.self) { kind in
                    quickOpenButton(for: kind)
                }

                if !gitQuickOpenKinds.isEmpty {
                    Divider()
                        .frame(height: 18)
                        .padding(.horizontal, 2)
                }

                if otherQuickOpenKinds.contains(.browser) {
                    PaneIconButton(
                        systemImage: "chart.bar.fill",
                        variant: isOmpStatsActive ? .active : .standard,
                        isDisabled: onOpenOmpStats == nil,
                        accessibilityLabel: "OMP Stats",
                        accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.openOmpStats,
                        help: "Open Oh My Pi Stats Dashboard"
                    ) {
                        onOpenOmpStats?()
                    }
                }

                ForEach(otherQuickOpenKinds, id: \.self) { kind in
                    quickOpenButton(for: kind)
                }

                if onRunPackageScript != nil || onRunBunInstall != nil {
                    Menu {
                        playScriptsMenuItems(canRunBunInstall: canRunBunInstall)
                    } label: {
                        PaneIconMenuLabel(
                            systemImage: "play.fill",
                            variant: .standard,
                            isDisabled: isPlayDisabled
                        )
                    }
                    .menuIndicator(.hidden)
                    .disabled(isPlayDisabled)
                    .accessibilityLabel("Run package.json Script")
                    .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.playMenu)
                    .help(playButtonHelp)
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                rightSidebarToggleButton
            }
        }
    }

    private func compactMainToolbar(
        hasMultipleMainPanes: Bool,
        quickOpenKinds: [PaneKind],
        canRunBunInstall: Bool,
        isPlayDisabled: Bool
    ) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                if !isLeftSidebarOpen, let onToggleLeftSidebar {
                    PaneIconButton(
                        systemImage: "sidebar.left",
                        accessibilityLabel: "Show Projects Sidebar",
                        accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.showLeftSidebarButton,
                        help: "Show Projects Sidebar (⌃⌘S)",
                        action: onToggleLeftSidebar
                    )
                }

                Menu {
                    Menu {
                        ForEach(mainAllowedPaneKinds, id: \.self) { kind in
                            Button {
                                splitCurrentMainPane(.right, kind: kind)
                            } label: {
                                Label(kind.displayName, systemImage: kind.symbolName)
                            }
                        }
                    } label: {
                        Label("Split Right", systemImage: "rectangle.split.2x1")
                    }
                    .disabled(mainTargetPaneID == nil)

                    Menu {
                        ForEach(mainAllowedPaneKinds, id: \.self) { kind in
                            Button {
                                splitCurrentMainPane(.down, kind: kind)
                            } label: {
                                Label(kind.displayName, systemImage: kind.symbolName)
                            }
                        }
                    } label: {
                        Label("Split Down", systemImage: "rectangle.split.1x2")
                    }
                    .disabled(mainTargetPaneID == nil)

                    if hasMultipleMainPanes {
                        Button {
                            layout = SplitPaneTreeEngine.equalize(in: layout, tabID: activeMainTab?.id)
                        } label: {
                            Label("Equalize Splits", systemImage: "equal.square")
                        }
                        .disabled(activeMainTab == nil)
                    }

                    Button {
                        moveActiveMainTabToSidebar()
                    } label: {
                        Label("Move Tab to Sidebar", systemImage: "arrow.right")
                    }
                    .disabled(activeMainTab == nil)
                    .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.moveMainTabToSidebar)

                    Button {
                        toggleMaximizeMainView()
                    } label: {
                        Label(
                            isMainViewMaximized ? "Restore Workspace Sidebars" : "Maximize Central View",
                            systemImage: isMainViewMaximized
                                ? "arrow.up.right.and.arrow.down.left"
                                : "arrow.down.left.and.arrow.up.right"
                        )
                    }

                    if !quickOpenKinds.isEmpty {
                        let gitQuickOpenKinds = quickOpenKinds.filter { $0 == .gitHistory || $0 == .changes }
                        let otherQuickOpenKinds = quickOpenKinds.filter { $0 != .gitHistory && $0 != .changes }

                        if !gitQuickOpenKinds.isEmpty {
                            Divider()
                            ForEach(gitQuickOpenKinds, id: \.self) { kind in
                                compactQuickOpenMenuItem(for: kind)
                            }
                        }

                        if !otherQuickOpenKinds.isEmpty {
                            Divider()
                            if otherQuickOpenKinds.contains(.browser) {
                                Button {
                                    onOpenOmpStats?()
                                } label: {
                                    Label("OMP Stats", systemImage: "chart.bar.fill")
                                }
                                .disabled(onOpenOmpStats == nil)
                            }
                            ForEach(otherQuickOpenKinds, id: \.self) { kind in
                                compactQuickOpenMenuItem(for: kind)
                            }
                        }
                    }

                    if onRunPackageScript != nil || onRunBunInstall != nil {
                        Menu {
                            playScriptsMenuItems(canRunBunInstall: canRunBunInstall)
                        } label: {
                            Label("Run Script", systemImage: "play.fill")
                        }
                        .disabled(isPlayDisabled)
                    }
                } label: {
                    PaneIconMenuLabel(systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .accessibilityLabel("Workspace Actions")
                .help("Workspace Actions")
            }

            Spacer(minLength: 8)

            rightSidebarToggleButton
        }
    }

    private var rightSidebarToggleButton: some View {
        PaneIconButton(
            systemImage: layout.sidebar.open ? "sidebar.right" : "sidebar.trailing",
            variant: (layout.sidebar.open || isRightSidebarButtonDropTargeted) ? .active : .standard,
            accessibilityLabel: "Toggle Right Sidebar",
            help: "Toggle Right Sidebar"
        ) {
            let nextOpen = !layout.sidebar.open
            layout = SplitPaneTreeEngine.setSidebar(in: layout, open: nextOpen)
            if !nextOpen {
                shiftFocusToMainIfNeeded()
            }
        }
        .scaleEffect(isRightSidebarButtonDropTargeted ? 1.08 : 1.0)
        .animation(tabMotionAnimation, value: isRightSidebarButtonDropTargeted)
        .modifier(
            RightSidebarToggleDropModifier(
                isEnabled: !layout.sidebar.open,
                isTargeted: $isRightSidebarButtonDropTargeted,
                onDropItem: { item in
                    isRightSidebarButtonDropTargeted = false
                    return handleTabDrop(
                        payload: item.payload,
                        targetZone: .sidebar,
                        insertionGap: layout.sidebar.tabs.count
                    )
                }
            )
        )
    }

    @ViewBuilder
    private func quickOpenButton(for kind: PaneKind) -> some View {
        let isActive = isSidebarKindActive(kind)
        let quickOpenID = quickOpenAccessibilityIdentifier(for: kind)
        if kind == .changes {
            PaneIconDiffCounterButton(
                systemImage: kind.symbolName,
                additions: changesDiffSummary.additions,
                deletions: changesDiffSummary.deletions,
                variant: isActive ? .active : .standard,
                accessibilityLabel: kind.displayName,
                accessibilityIdentifier: quickOpenID,
                help: "Open \(kind.displayName)"
            ) {
                quickOpenSidebarPane(kind)
            }
        } else {
            PaneIconButton(
                systemImage: kind.symbolName,
                variant: isActive ? .active : .standard,
                accessibilityLabel: kind.displayName,
                accessibilityIdentifier: quickOpenID,
                help: "Open \(kind.displayName)"
            ) {
                quickOpenSidebarPane(kind)
            }
        }
    }

    @ViewBuilder
    private func compactQuickOpenMenuItem(for kind: PaneKind) -> some View {
        let labelTitle: String = if kind == .changes,
                                  changesDiffSummary.additions > 0 || changesDiffSummary.deletions > 0
        {
            "\(kind.displayName) (+\(changesDiffSummary.additions) −\(changesDiffSummary.deletions))"
        } else {
            kind.displayName
        }
        if let quickOpenID = quickOpenAccessibilityIdentifier(for: kind) {
            Button {
                quickOpenSidebarPane(kind)
            } label: {
                Label(labelTitle, systemImage: kind.symbolName)
            }
            .accessibilityIdentifier(quickOpenID)
        } else {
            Button {
                quickOpenSidebarPane(kind)
            } label: {
                Label(labelTitle, systemImage: kind.symbolName)
            }
        }
    }

    private func quickOpenAccessibilityIdentifier(for kind: PaneKind) -> String? {
        switch kind {
        case .gitHistory: VibeArborAccessibilityID.SplitPane.quickOpenGitHistory
        case .changes: VibeArborAccessibilityID.SplitPane.quickOpenChanges
        case .browser: VibeArborAccessibilityID.SplitPane.quickOpenBrowser
        default: nil
        }
    }

    private var mainTabsStrip: some View {
        let mainSourceTabIndex: Int? = if let activeTabDrag, activeTabDrag.sourceZone == .main {
            layout.tabs.firstIndex(where: { $0.id == activeTabDrag.tabID })
        } else {
            nil
        }
        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(layout.tabs.enumerated()), id: \.element.id) { index, tab in
                        let isSelected = tab.id == activeMainTab?.id
                        DraggableWorkspaceTabChip(
                            workspaceID: layout.workspaceID,
                            tab: tab,
                            tabIndex: index,
                            zone: .main,
                            isSelected: isSelected,
                            defaultSymbolName: "square.split.2x1",
                            horizontalPadding: 10,
                            verticalPadding: 6,
                            font: .caption.weight(isSelected ? .semibold : .regular),
                            activeTabDrag: activeTabDrag,
                            isAnyDropTargeted: isAnyTabDropTargeted,
                            insertionSlotWidth: draggedTabSlotWidth,
                            sourceTabIndex: mainSourceTabIndex,
                            hoveredTarget: $hoveredTabDropTarget,
                            onDragStarted: { dragState in
                                activeTabDrag = dragState
                            },
                            onSelect: {
                                selectMainTab(tab)
                            },
                            onPerformDrop: { payload, targetZone, insertionGap in
                                handleTabDrop(
                                    payload: payload,
                                    targetZone: targetZone,
                                    insertionGap: insertionGap
                                )
                            }
                        )
                        .transition(
                            .asymmetric(
                                insertion: .scale(scale: 0.88).combined(with: .opacity),
                                removal: .scale(scale: 0.88).combined(with: .opacity)
                            )
                        )
                    }

                    if shouldShowTrailingInsertionSlot(in: .main) {
                        TabInsertionSlotPlaceholder(width: draggedTabSlotWidth, height: 28)
                            .transition(.scale(scale: 0.82).combined(with: .opacity))
                    }

                    Menu {
                        ForEach(mainAllowedPaneKinds, id: \.self) { kind in
                            Button {
                                addNewTab(kind: kind, inSidebar: false)
                            } label: {
                                Label(kind.displayName, systemImage: kind.symbolName)
                            }
                        }
                    } label: {
                        PaneIconMenuLabel(systemImage: "plus")
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("New Main Tab")
                    .help("New Main Tab")
                }
                .animation(tabMotionAnimation, value: hoveredTabDropTarget)
                .animation(tabMotionAnimation, value: shouldShowTrailingInsertionSlot(in: .main))
                .animation(tabMotionAnimation, value: layout.tabs.map(\.id))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dropDestination(for: WorkspaceTabTransferItem.self) { items, _ in
                guard let item = items.first else { return false }
                return handleTabDrop(
                    payload: item.payload,
                    targetZone: .main,
                    insertionGap: layout.tabs.count
                )
            } isTargeted: { targeted in
                isMainScrollDropTargeted = targeted
            }

            tabStripTrailingDropZone(
                zone: .main,
                accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.mainTabStripDropZone,
                isTargeted: $isMainTrailingDropTargeted
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(.secondarySystemBackground).opacity(0.75))
    }

    @ViewBuilder
    private func playScriptsMenuItems(canRunBunInstall: Bool) -> some View {
        if canRunBunInstall, let onRunBunInstall {
            Button {
                onRunBunInstall()
            } label: {
                Text("Install Dependencies")
                Text(installCommandLabel)
            }
            if !packageScripts.isEmpty {
                Divider()
            }
        }
        if let onRunPackageScript {
            ForEach(packageScripts) { script in
                Button {
                    onRunPackageScript(script)
                } label: {
                    Text(script.name)
                    Text(script.command)
                }
            }
        }
    }

    private var playButtonHelp: String {
        if isRunScriptDisabled {
            return "Run Scripts (Pro Required)"
        }
        if !hasPackageManifest && packageScripts.isEmpty {
            return "No package.json found"
        }
        return "Run package.json Script…"
    }

    // MARK: - Right Sidebar Area

    private var activeSidebarTab: WorkspaceTabState? {
        if let activeID = layout.sidebar.activeTabID,
           let matched = layout.sidebar.tabs.first(where: { $0.id == activeID })
        {
            return matched
        }
        return layout.sidebar.tabs.first
    }

    private func sidebarArea(isAreaVisible: Bool) -> some View {
        let resolvedActiveSidebarID = activeSidebarTab?.id
        return VStack(spacing: 0) {
            if isAreaVisible {
                sidebarToolbar
                Divider()
                sidebarTabsStrip
                Divider()
            }

            if !layout.sidebar.tabs.isEmpty {
                ZStack {
                    ForEach(layout.sidebar.tabs) { tab in
                        let isActiveTab = isAreaVisible && (tab.id == resolvedActiveSidebarID)
                        SplitTabCanvasView(
                            tab: tab,
                            isTabActive: isActiveTab,
                            focusedPaneID: $focusedPaneID,
                            allowedPaneKinds: sidebarAllowedPaneKinds,
                            sameZonePanes: layout.sidebar.tabs.flatMap(\.panes),
                            onFocusPane: { paneID in
                                focusPane(paneID)
                            },
                            onResizeSplit: { path, ratio in
                                layout = SplitPaneTreeEngine.resizeSplitAtPath(
                                    in: layout,
                                    tabID: tab.id,
                                    path: path,
                                    ratio: ratio
                                )
                            },
                            onSplitPane: { paneID, direction, kind in
                                let newPane = onCreatePane(kind)
                                layout = SplitPaneTreeEngine.split(
                                    in: layout,
                                    paneID: paneID,
                                    direction: direction,
                                    newPane: newPane
                                )
                                focusedPaneID = newPane.id
                            },
                            onSwapPanes: { paneA, paneB in
                                layout = SplitPaneTreeEngine.swap(in: layout, paneA: paneA, paneB: paneB)
                            },
                            onClosePane: { paneID in
                                closePane(paneID)
                            },
                            paneContent: paneContent
                        )
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActiveTab ? 1 : 0)
                        .allowsHitTesting(isActiveTab)
                        .accessibilityHidden(!isActiveTab)
                        .zIndex(isActiveTab ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyWorkspacePlaceholder(inSidebar: true)
            }
        }
        .background(Color(.systemBackground), ignoresSafeAreaEdges: .bottom)
        .clipped()
    }

    private var sidebarToolbar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                PaneIconButton(
                    systemImage: "arrow.left",
                    isDisabled: activeSidebarTab == nil,
                    accessibilityLabel: "Move Tab to Center",
                    accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.moveSidebarTabToCenter,
                    help: "Move Tab to Central Workspace"
                ) {
                    moveActiveSidebarTabToCenter()
                }

                PaneIconButton(
                    systemImage: layout.sidebar.fullScreen
                        ? "arrow.up.right.and.arrow.down.left"
                        : "arrow.down.left.and.arrow.up.right",
                    variant: layout.sidebar.fullScreen ? .active : .standard,
                    accessibilityLabel: layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar",
                    help: layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar"
                ) {
                    toggleFullscreenSidebar()
                }
            }

            Spacer(minLength: 8)

            PaneIconButton(
                systemImage: "xmark",
                accessibilityLabel: "Hide Sidebar",
                accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.closeRightSidebar,
                help: "Hide Sidebar"
            ) {
                layout = SplitPaneTreeEngine.setSidebar(in: layout, open: false, fullScreen: false)
                shiftFocusToMainIfNeeded()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), ignoresSafeAreaEdges: [])
    }

    private var sidebarTabsStrip: some View {
        let sidebarSourceTabIndex: Int? = if let activeTabDrag, activeTabDrag.sourceZone == .sidebar {
            layout.sidebar.tabs.firstIndex(where: { $0.id == activeTabDrag.tabID })
        } else {
            nil
        }
        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(layout.sidebar.tabs.enumerated()), id: \.element.id) { index, tab in
                        let isSelected = tab.id == activeSidebarTab?.id
                        DraggableWorkspaceTabChip(
                            workspaceID: layout.workspaceID,
                            tab: tab,
                            tabIndex: index,
                            zone: .sidebar,
                            isSelected: isSelected,
                            defaultSymbolName: "sidebar.right",
                            horizontalPadding: 10,
                            verticalPadding: 6,
                            font: .caption.weight(isSelected ? .semibold : .regular),
                            activeTabDrag: activeTabDrag,
                            isAnyDropTargeted: isAnyTabDropTargeted,
                            insertionSlotWidth: draggedTabSlotWidth,
                            sourceTabIndex: sidebarSourceTabIndex,
                            hoveredTarget: $hoveredTabDropTarget,
                            onDragStarted: { dragState in
                                activeTabDrag = dragState
                            },
                            onSelect: {
                                selectSidebarTab(tab)
                            },
                            onPerformDrop: { payload, targetZone, insertionGap in
                                handleTabDrop(
                                    payload: payload,
                                    targetZone: targetZone,
                                    insertionGap: insertionGap
                                )
                            }
                        )
                        .transition(
                            .asymmetric(
                                insertion: .scale(scale: 0.88).combined(with: .opacity),
                                removal: .scale(scale: 0.88).combined(with: .opacity)
                            )
                        )
                    }

                    if shouldShowTrailingInsertionSlot(in: .sidebar) {
                        TabInsertionSlotPlaceholder(width: draggedTabSlotWidth, height: 28)
                            .transition(.scale(scale: 0.82).combined(with: .opacity))
                    }

                    Menu {
                        ForEach(sidebarAllowedPaneKinds, id: \.self) { kind in
                            Button {
                                addNewTab(kind: kind, inSidebar: true)
                            } label: {
                                Label(kind.displayName, systemImage: kind.symbolName)
                            }
                        }
                    } label: {
                        PaneIconMenuLabel(systemImage: "plus")
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("New Sidebar Pane")
                    .help("New Sidebar Pane")
                }
                .animation(tabMotionAnimation, value: hoveredTabDropTarget)
                .animation(tabMotionAnimation, value: shouldShowTrailingInsertionSlot(in: .sidebar))
                .animation(tabMotionAnimation, value: layout.sidebar.tabs.map(\.id))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dropDestination(for: WorkspaceTabTransferItem.self) { items, _ in
                guard let item = items.first else { return false }
                return handleTabDrop(
                    payload: item.payload,
                    targetZone: .sidebar,
                    insertionGap: layout.sidebar.tabs.count
                )
            } isTargeted: { targeted in
                isSidebarScrollDropTargeted = targeted
            }

            tabStripTrailingDropZone(
                zone: .sidebar,
                accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.sidebarTabStripDropZone,
                isTargeted: $isSidebarTrailingDropTargeted
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(.secondarySystemBackground).opacity(0.75))
    }

    private func tabStripTrailingDropZone(
        zone: WorkspaceTabZone,
        accessibilityIdentifier: String,
        isTargeted: Binding<Bool>
    ) -> some View {
        let insertionCount = zone == .main ? layout.tabs.count : layout.sidebar.tabs.count
        let suppressNoOp = isDraggingLastTab(in: zone)
        let isScrollFallbackTargeted = !suppressNoOp
            && (zone == .main ? isMainScrollDropTargeted : isSidebarScrollDropTargeted)
            && hoveredTabDropTarget == nil
        let isDirectlyTargeted = !suppressNoOp && isTargeted.wrappedValue
        let isEffectivelyTargeted = isDirectlyTargeted || isScrollFallbackTargeted

        return ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(
                    isDirectlyTargeted
                        ? Color.accentColor.opacity(0.14)
                        : (isScrollFallbackTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(
                            isDirectlyTargeted
                                ? Color.accentColor.opacity(0.45)
                                : (isScrollFallbackTargeted ? Color.accentColor.opacity(0.28) : Color.clear),
                            lineWidth: 1
                        )
                )
                .scaleEffect(isEffectivelyTargeted ? 1.0 : 0.92)

            if isEffectivelyTargeted {
                Capsule()
                    .fill(Color.accentColor.opacity(isDirectlyTargeted ? 1.0 : 0.65))
                    .frame(width: 2.5)
                    .padding(.vertical, 4)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .frame(width: zone == .main ? 44 : 36, height: 28)
        .contentShape(Rectangle())
        .animation(tabMotionAnimation, value: isEffectivelyTargeted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(zone == .main ? "Main Tab Drop Zone" : "Sidebar Tab Drop Zone")
        .accessibilityIdentifier(accessibilityIdentifier)
        .dropDestination(for: WorkspaceTabTransferItem.self) { items, _ in
            guard let item = items.first else { return false }
            return handleTabDrop(
                payload: item.payload,
                targetZone: zone,
                insertionGap: insertionCount
            )
        } isTargeted: { targeted in
            isTargeted.wrappedValue = targeted
        }
    }

    private func emptyWorkspacePlaceholder(inSidebar: Bool) -> some View {
        let allowedKinds = inSidebar ? sidebarAllowedPaneKinds : mainAllowedPaneKinds
        let isTargeted = inSidebar ? isSidebarEmptyDropTargeted : isMainEmptyDropTargeted
        let targetZone: WorkspaceTabZone = inSidebar ? .sidebar : .main
        let insertionCount = inSidebar ? layout.sidebar.tabs.count : layout.tabs.count
        return EmptyPaneLauncherView(
            allowedKinds: allowedKinds,
            isSidebar: inSidebar,
            isDropTargeted: isTargeted
        ) { kind in
            addNewTab(kind: kind, inSidebar: inSidebar)
        }
        .contentShape(Rectangle())
        .dropDestination(for: WorkspaceTabTransferItem.self) { items, _ in
            guard let item = items.first else { return false }
            return handleTabDrop(
                payload: item.payload,
                targetZone: targetZone,
                insertionGap: insertionCount
            )
        } isTargeted: { targeted in
            if inSidebar {
                isSidebarEmptyDropTargeted = targeted
            } else {
                isMainEmptyDropTargeted = targeted
            }
        }
    }

    // MARK: - Actions

    private func isSidebarKindActive(_ kind: PaneKind) -> Bool {
        let activeInOpenSidebar = layout.sidebar.open
            && activeSidebarTab?.panes.contains(where: { $0.kind == kind }) == true
        let isMainAreaVisible = !layout.sidebar.open || !layout.sidebar.fullScreen
        let activeInMainWorkspace = isMainAreaVisible
            && activeMainTab?.panes.contains(where: { $0.kind == kind }) == true
        return activeInOpenSidebar || activeInMainWorkspace
    }

    private func quickOpenSidebarPane(_ kind: PaneKind) {
        if let onQuickOpenSidebarPane {
            onQuickOpenSidebarPane(kind)
            return
        }
        addNewTab(kind: kind, inSidebar: true)
    }

    private func selectMainTab(_ tab: WorkspaceTabState) {
        activeTabDrag = nil
        layout = WorkspaceLayoutState(
            workspaceID: layout.workspaceID,
            activeTabID: tab.id,
            tabs: layout.tabs,
            sidebar: layout.sidebar
        )
        if let firstPane = tab.panes.first {
            focusedPaneID = firstPane.id
        }
    }

    private func selectSidebarTab(_ tab: WorkspaceTabState) {
        activeTabDrag = nil
        layout = WorkspaceLayoutState(
            workspaceID: layout.workspaceID,
            activeTabID: layout.activeTabID,
            tabs: layout.tabs,
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: layout.sidebar.fullScreen,
                activeTabID: tab.id,
                tabs: layout.sidebar.tabs,
                widthFraction: layout.sidebar.widthFraction
            )
        )
        if let firstPane = tab.panes.first {
            focusedPaneID = firstPane.id
        }
    }

    private func moveActiveSidebarTabToCenter() {
        guard let tab = activeSidebarTab else { return }
        layout = SplitPaneTreeEngine.moveTabToMain(in: layout, tabID: tab.id)
        preserveFocus(inside: tab)
    }

    private func moveActiveMainTabToSidebar() {
        guard let tab = activeMainTab else { return }
        layout = SplitPaneTreeEngine.moveTabToSidebar(in: layout, tabID: tab.id)
        preserveFocus(inside: tab)
    }

    private func preserveFocus(inside tab: WorkspaceTabState) {
        if let focusedPaneID, tab.panes.contains(where: { $0.id == focusedPaneID }) {
            return
        }
        focusedPaneID = tab.panes.first?.id
    }

    private func resetTabDropStates() {
        hoveredTabDropTarget = nil
        activeTabDrag = nil
        isMainScrollDropTargeted = false
        isMainTrailingDropTargeted = false
        isSidebarScrollDropTargeted = false
        isSidebarTrailingDropTargeted = false
        isRightSidebarButtonDropTargeted = false
        isMainEmptyDropTargeted = false
        isSidebarEmptyDropTargeted = false
    }

    @discardableResult
    private func handleTabDrop(
        payload: WorkspaceTabDragPayload,
        targetZone: WorkspaceTabZone,
        insertionGap: Int
    ) -> Bool {
        resetTabDropStates()
        guard payload.workspaceID == layout.workspaceID else { return false }

        switch (payload.sourceZone, targetZone) {
        case (.main, .main):
            guard let sourceIndex = layout.tabs.firstIndex(where: { $0.id == payload.tabID }) else {
                return false
            }
            let targetIndex = sourceIndex < insertionGap ? insertionGap - 1 : insertionGap
            guard targetIndex != sourceIndex else { return true }
            layout = SplitPaneTreeEngine.reorderTab(
                in: layout,
                tabID: payload.tabID,
                toIndex: targetIndex,
                inSidebar: false
            )
            return true

        case (.sidebar, .sidebar):
            guard let sourceIndex = layout.sidebar.tabs.firstIndex(where: { $0.id == payload.tabID }) else {
                return false
            }
            let targetIndex = sourceIndex < insertionGap ? insertionGap - 1 : insertionGap
            guard targetIndex != sourceIndex else { return true }
            layout = SplitPaneTreeEngine.reorderTab(
                in: layout,
                tabID: payload.tabID,
                toIndex: targetIndex,
                inSidebar: true
            )
            return true

        case (.sidebar, .main):
            guard let movedTab = layout.sidebar.tabs.first(where: { $0.id == payload.tabID }) else {
                return false
            }
            layout = SplitPaneTreeEngine.moveTabToMain(
                in: layout,
                tabID: payload.tabID,
                at: insertionGap
            )
            preserveFocus(inside: movedTab)
            return true

        case (.main, .sidebar):
            guard let movedTab = layout.tabs.first(where: { $0.id == payload.tabID }) else {
                return false
            }
            layout = SplitPaneTreeEngine.moveTabToSidebar(
                in: layout,
                tabID: payload.tabID,
                at: insertionGap
            )
            preserveFocus(inside: movedTab)
            return true
        }
    }

    private func addNewTab(kind: PaneKind, inSidebar: Bool) {
        let descriptor = onCreatePane(kind)
        if inSidebar {
            let result = SplitPaneTreeEngine.openSidebarPane(
                in: layout,
                kind: descriptor.kind,
                title: descriptor.title,
                filePath: descriptor.filePath,
                urlString: descriptor.urlString,
                allowLAN: descriptor.allowLAN
            )
            layout = result.state
            focusedPaneID = result.paneID
        } else {
            let result = SplitPaneTreeEngine.newTab(in: layout, pane: descriptor, inSidebar: false)
            layout = result.state
            focusedPaneID = descriptor.id
        }
    }

    private func splitCurrentMainPane(_ direction: SplitInsertionDirection, kind: PaneKind) {
        guard let targetID = mainTargetPaneID else { return }
        let resolvedKind = mainAllowedPaneKinds.contains(kind) ? kind : (mainAllowedPaneKinds.first ?? .terminal)
        let newPane = onCreatePane(resolvedKind)
        layout = SplitPaneTreeEngine.split(
            in: layout,
            paneID: targetID,
            direction: direction,
            newPane: newPane
        )
        focusedPaneID = newPane.id
    }

    private func focusPane(_ paneID: UUID) {
        focusedPaneID = paneID
        layout = SplitPaneTreeEngine.focus(in: layout, paneID: paneID)
    }

    private func closePane(_ paneID: UUID) {
        layout = SplitPaneTreeEngine.close(in: layout, paneID: paneID)
        ensureValidFocus()
    }

    private func ensureValidFocus() {
        if let focusedPaneID, SplitPaneTreeEngine.findPane(in: layout, paneID: focusedPaneID) != nil {
            if !layout.sidebar.open {
                shiftFocusToMainIfNeeded()
            }
            return
        }
        focusedPaneID = activeMainTab?.panes.first?.id ?? activeSidebarTab?.panes.first?.id
    }

    private var isMainViewMaximized: Bool {
        !isLeftSidebarOpen && !layout.sidebar.open
    }

    private func toggleMaximizeMainView() {
        if let onToggleMaximizeMainView {
            onToggleMaximizeMainView()
            return
        }
        if isMainViewMaximized {
            layout = SplitPaneTreeEngine.setSidebar(in: layout, open: true, fullScreen: false)
            if !isLeftSidebarOpen {
                onToggleLeftSidebar?()
            }
        } else {
            if layout.sidebar.open || layout.sidebar.fullScreen {
                layout = SplitPaneTreeEngine.setSidebar(in: layout, open: false, fullScreen: false)
                shiftFocusToMainIfNeeded()
            }
            if isLeftSidebarOpen {
                onToggleLeftSidebar?()
            }
        }
    }

    private func toggleFullscreenSidebar() {
        let nextFullScreen = !layout.sidebar.fullScreen
        layout = SplitPaneTreeEngine.setSidebar(
            in: layout,
            open: true,
            fullScreen: nextFullScreen
        )
        if nextFullScreen {
            shiftFocusToSidebarIfNeeded()
        }
    }

    private func shiftFocusToMainIfNeeded() {
        guard let focusedPaneID,
              layout.sidebar.tabs.contains(where: { $0.panes.contains(where: { $0.id == focusedPaneID }) })
        else {
            return
        }
        self.focusedPaneID = activeMainTab?.panes.first?.id
    }

    private func shiftFocusToSidebarIfNeeded() {
        guard let targetSidebarPaneID = activeSidebarTab?.panes.first?.id else {
            return
        }
        if let focusedPaneID,
           layout.sidebar.tabs.contains(where: { $0.panes.contains(where: { $0.id == focusedPaneID }) })
        {
            return
        }
        self.focusedPaneID = targetSidebarPaneID
    }
}

// MARK: - Flat Split-Pane Canvas Renderer

/// Renders all panes in a tab inside a flat `ZStack` keyed by `PaneDescriptor.id` so splitting
/// or closing a sibling pane preserves existing pane view identities (e.g., running terminals / TUIs).
private struct SplitTabCanvasView<PaneContent: View>: View {
    let tab: WorkspaceTabState
    let isTabActive: Bool
    @Binding var focusedPaneID: UUID?
    let allowedPaneKinds: [PaneKind]
    let sameZonePanes: [PaneDescriptor]
    let onFocusPane: (UUID) -> Void
    let onResizeSplit: ([Bool], Double) -> Void
    let onSplitPane: (UUID, SplitInsertionDirection, PaneKind) -> Void
    let onSwapPanes: (UUID, UUID) -> Void
    let onClosePane: (UUID) -> Void
    @ViewBuilder let paneContent: (PaneDescriptor, Bool) -> PaneContent

    private static var dividerThickness: CGFloat { 8 }
    private static var minInteractiveRatio: Double { 0.1 }
    private static var maxInteractiveRatio: Double { 0.9 }

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let computed = SplitPaneTreeEngine.computeSplitLayout(
                node: tab.layout,
                rect: bounds,
                dividerThickness: Self.dividerThickness,
                minInteractiveRatio: Self.minInteractiveRatio,
                maxInteractiveRatio: Self.maxInteractiveRatio
            )

            ZStack(alignment: .topLeading) {
                ForEach(tab.panes) { descriptor in
                    if let rect = computed.paneRects[descriptor.id] {
                        paneCard(for: descriptor)
                            .frame(width: max(1, rect.width), height: max(1, rect.height))
                            .position(x: rect.midX, y: rect.midY)
                    }
                }

                ForEach(computed.dividers) { divider in
                    SplitDividerView(
                        divider: divider,
                        minInteractiveRatio: Self.minInteractiveRatio,
                        maxInteractiveRatio: Self.maxInteractiveRatio,
                        onResizeSplit: onResizeSplit
                    )
                    .frame(width: max(1, divider.rect.width), height: max(1, divider.rect.height))
                    .position(x: divider.rect.midX, y: divider.rect.midY)
                }
            }
        }
    }

    private func paneCard(for descriptor: PaneDescriptor) -> some View {
        let isFocused = isTabActive && (focusedPaneID == descriptor.id)

        return VStack(spacing: 0) {
            paneHeader(for: descriptor, isFocused: isFocused)
            Divider()
            paneContent(descriptor, isFocused)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isFocused ? Color.accentColor : Color(.separator),
                    lineWidth: isFocused ? 2 : 1
                )
        )
        .contentShape(Rectangle())
        .simultaneousGesture(
            TapGesture().onEnded {
                onFocusPane(descriptor.id)
            }
        )
    }

    private func paneHeader(for descriptor: PaneDescriptor, isFocused: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: descriptor.kind.symbolName)
                .font(.caption)
                .foregroundStyle(isFocused ? Color.accentColor : Color.secondary)

            Text(descriptor.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            Spacer(minLength: 4)

            Menu {
                Menu("Split Right") {
                    ForEach(allowedPaneKinds, id: \.self) { kind in
                        Button(kind.displayName) {
                            onSplitPane(descriptor.id, .right, kind)
                        }
                    }
                }
                Menu("Split Down") {
                    ForEach(allowedPaneKinds, id: \.self) { kind in
                        Button(kind.displayName) {
                            onSplitPane(descriptor.id, .down, kind)
                        }
                    }
                }
                let swapTargets = sameZonePanes.filter { $0.id != descriptor.id }
                if !swapTargets.isEmpty {
                    Menu("Swap With") {
                        ForEach(swapTargets) { target in
                            Button("\(target.title) (\(target.kind.displayName))") {
                                onSwapPanes(descriptor.id, target.id)
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Pane Actions")
            .help("Pane Actions")

            Button {
                onClosePane(descriptor.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Pane")
            .help("Close Pane")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .background(isFocused ? Color.accentColor.opacity(0.08) : Color(.secondarySystemBackground))
    }
}

private struct RightSidebarResizeHandle: View {
    let availableWidth: CGFloat
    let currentSidebarWidth: CGFloat
    let onPreviewFraction: (Double) -> Void
    let onCommitFraction: (Double) -> Void

    @State private var dragStartFraction: Double?
    @GestureState private var isDragging: Bool = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
            Rectangle()
                .fill(Color(.separator))
                .frame(width: 1)
            Capsule()
                .fill(isDragging ? Color.accentColor : Color.secondary.opacity(0.45))
                .frame(width: 4, height: 32)
        }
        .frame(width: 10)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        #if os(iOS)
        .hoverEffect(.automatic)
        #endif
        .accessibilityLabel("Resize Right Sidebar")
        .help("Drag to resize right sidebar; double-tap to reset")
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    if dragStartFraction == nil {
                        dragStartFraction = Double(currentSidebarWidth) / Double(max(1, availableWidth))
                    }
                    let baseFraction = dragStartFraction ?? SplitPaneTreeEngine.defaultSidebarWidthFraction
                    let delta = -Double(value.translation.width) / Double(max(1, availableWidth))
                    let updated = clampedFraction(baseFraction + delta)
                    onPreviewFraction(updated)
                }
                .onEnded { value in
                    let baseFraction = dragStartFraction
                        ?? (Double(currentSidebarWidth) / Double(max(1, availableWidth)))
                    let delta = -Double(value.translation.width) / Double(max(1, availableWidth))
                    let finalFraction = clampedFraction(baseFraction + delta)
                    dragStartFraction = nil
                    onCommitFraction(finalFraction)
                }
        )
        .onTapGesture(count: 2) {
            dragStartFraction = nil
            onCommitFraction(SplitPaneTreeEngine.defaultSidebarWidthFraction)
        }
    }

    private func clampedFraction(_ raw: Double) -> Double {
        guard raw.isFinite else {
            return SplitPaneTreeEngine.defaultSidebarWidthFraction
        }
        return min(
            SplitPaneTreeEngine.maximumSidebarWidthFraction,
            max(SplitPaneTreeEngine.minimumSidebarWidthFraction, raw)
        )
    }
}

private struct SplitDividerView: View {
    let divider: SplitDividerSpec
    let minInteractiveRatio: Double
    let maxInteractiveRatio: Double
    let onResizeSplit: ([Bool], Double) -> Void

    @State private var dragStartRatio: Double?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
            if divider.direction == .row {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: 1)
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 4, height: 28)
            } else {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 1)
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 28, height: 4)
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let baseRatio = dragStartRatio ?? divider.ratio
                    if dragStartRatio == nil {
                        dragStartRatio = divider.ratio
                    }
                    let delta = divider.direction == .row ? value.translation.width : value.translation.height
                    let deltaRatio = Double(delta) / Double(max(1, divider.totalExtent))
                    let updated = min(
                        maxInteractiveRatio,
                        max(minInteractiveRatio, baseRatio + deltaRatio)
                    )
                    onResizeSplit(divider.path, updated)
                }
                .onEnded { _ in
                    dragStartRatio = nil
                }
        )
    }
}

private struct ActiveTabDragState: Equatable {
    let tabID: UUID
    let sourceZone: WorkspaceTabZone
    let width: CGFloat
}

private enum TabDropEdge: Equatable {
    case leading
    case trailing
}

private struct TabChipDropTarget: Equatable {
    let zone: WorkspaceTabZone
    let tabID: UUID
    let edge: TabDropEdge
}

private struct TabInsertionSlotPlaceholder: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color.accentColor.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        Color.accentColor.opacity(0.65),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                    )
            )
            .frame(width: width, height: height)
    }
}

private struct DraggableWorkspaceTabChip: View {
    let workspaceID: UUID
    let tab: WorkspaceTabState
    let tabIndex: Int
    let zone: WorkspaceTabZone
    let isSelected: Bool
    let defaultSymbolName: String
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let font: Font
    let activeTabDrag: ActiveTabDragState?
    let isAnyDropTargeted: Bool
    let insertionSlotWidth: CGFloat
    let sourceTabIndex: Int?
    @Binding var hoveredTarget: TabChipDropTarget?
    let onDragStarted: (ActiveTabDragState) -> Void
    let onSelect: () -> Void
    let onPerformDrop: @MainActor @Sendable (WorkspaceTabDragPayload, WorkspaceTabZone, Int) -> Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chipSize: CGSize = .zero

    private var tabMotionAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    private var isBeingDragged: Bool {
        activeTabDrag?.tabID == tab.id && isAnyDropTargeted
    }

    private var activeEdge: TabDropEdge? {
        guard let hoveredTarget,
              hoveredTarget.zone == zone,
              hoveredTarget.tabID == tab.id
        else {
            return nil
        }
        return hoveredTarget.edge
    }

    private var effectiveActiveEdge: TabDropEdge? {
        guard let activeEdge else { return nil }
        if let activeTabDrag, activeTabDrag.sourceZone == zone {
            if tab.id == activeTabDrag.tabID {
                return nil
            }
            if activeEdge == .leading, sourceTabIndex == tabIndex - 1 {
                return nil
            }
            if activeEdge == .trailing, sourceTabIndex == tabIndex + 1 {
                return nil
            }
        }
        return activeEdge
    }

    private var insertionSlotTotalWidth: CGFloat {
        insertionSlotWidth + 6
    }

    var body: some View {
        HStack(spacing: 0) {
            if effectiveActiveEdge == .leading {
                insertionSlotPlaceholder
            }

            Button(action: onSelect) {
                tabChipLabel
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, verticalPadding)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(.tertiarySystemBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .opacity(isBeingDragged ? 0.35 : 1.0)
            .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.tabButton(title: tab.title))
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                chipSize = newSize
            }
            .onDrag {
                let width = chipSize.width > 0 ? chipSize.width : 88
                onDragStarted(
                    ActiveTabDragState(
                        tabID: tab.id,
                        sourceZone: zone,
                        width: width
                    )
                )
                let item = WorkspaceTabTransferItem(
                    payload: WorkspaceTabDragPayload(
                        workspaceID: workspaceID,
                        tabID: tab.id,
                        sourceZone: zone
                    )
                )
                let provider = NSItemProvider()
                provider.register(item)
                return provider
            } preview: {
                dragPreviewView
            }

            if effectiveActiveEdge == .trailing {
                insertionSlotPlaceholder
            }
        }
        .contentShape(Rectangle())
        .animation(tabMotionAnimation, value: effectiveActiveEdge)
        .animation(tabMotionAnimation, value: isBeingDragged)
        .onDrop(
            of: [.vibearborWorkspaceTab],
            delegate: WorkspaceTabChipDropDelegate(
                zone: zone,
                tabIndex: tabIndex,
                tabID: tab.id,
                chipWidth: chipSize.width,
                insertionSlotTotalWidth: insertionSlotTotalWidth,
                isLeadingSlotExpanded: effectiveActiveEdge == .leading,
                hoveredTarget: $hoveredTarget,
                onPerformDrop: onPerformDrop
            )
        )
        .onDisappear {
            if hoveredTarget?.zone == zone && hoveredTarget?.tabID == tab.id {
                hoveredTarget = nil
            }
        }
    }

    private var tabChipLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: tab.panes.first?.kind.symbolName ?? defaultSymbolName)
                .font(.caption)
            Text(tab.title)
                .font(font)
                .lineLimit(1)
        }
    }

    private var dragPreviewView: some View {
        tabChipLabel
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.accentColor.opacity(0.6), lineWidth: 1)
            )
    }

    private var insertionSlotPlaceholder: some View {
        TabInsertionSlotPlaceholder(
            width: insertionSlotWidth,
            height: chipSize.height > 0 ? chipSize.height : 28
        )
        .padding(.horizontal, 3)
        .transition(.scale(scale: 0.82).combined(with: .opacity))
    }
}

private struct RightSidebarToggleDropModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var isTargeted: Bool
    let onDropItem: (WorkspaceTabTransferItem) -> Bool

    func body(content: Content) -> some View {
        content.dropDestination(for: WorkspaceTabTransferItem.self) { items, _ in
            guard isEnabled, let item = items.first else { return false }
            return onDropItem(item)
        } isTargeted: { targeted in
            isTargeted = isEnabled ? targeted : false
        }
    }
}

private struct WorkspaceTabChipDropDelegate: DropDelegate {
    let zone: WorkspaceTabZone
    let tabIndex: Int
    let tabID: UUID
    let chipWidth: CGFloat
    let insertionSlotTotalWidth: CGFloat
    let isLeadingSlotExpanded: Bool
    @Binding var hoveredTarget: TabChipDropTarget?
    let onPerformDrop: @MainActor @Sendable (WorkspaceTabDragPayload, WorkspaceTabZone, Int) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.vibearborWorkspaceTab])
    }

    func dropEntered(info: DropInfo) {
        updateTarget(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateTarget(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if hoveredTarget?.zone == zone && hoveredTarget?.tabID == tabID {
            hoveredTarget = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let edge = resolvedEdge(for: info)
        if hoveredTarget?.zone == zone && hoveredTarget?.tabID == tabID {
            hoveredTarget = nil
        }
        guard let provider = info.itemProviders(for: [.vibearborWorkspaceTab]).first else {
            return false
        }
        let insertionGap = edge == .leading ? tabIndex : (tabIndex + 1)
        let targetZone = zone
        let handler = onPerformDrop
        _ = provider.loadTransferable(type: WorkspaceTabTransferItem.self) { result in
            guard case let .success(item) = result else { return }
            Task { @MainActor in
                _ = handler(item.payload, targetZone, insertionGap)
            }
        }
        return true
    }

    private func resolvedEdge(for info: DropInfo) -> TabDropEdge {
        guard chipWidth > 0 else { return .trailing }
        let leadingOffset: CGFloat = isLeadingSlotExpanded ? insertionSlotTotalWidth : 0
        return info.location.x < (leadingOffset + chipWidth * 0.5) ? .leading : .trailing
    }

    private func updateTarget(for info: DropInfo) {
        let next = TabChipDropTarget(zone: zone, tabID: tabID, edge: resolvedEdge(for: info))
        if hoveredTarget != next {
            hoveredTarget = next
        }
    }
}
