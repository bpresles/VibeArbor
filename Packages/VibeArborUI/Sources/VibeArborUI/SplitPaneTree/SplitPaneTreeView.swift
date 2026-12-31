import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Recursive multi-tab and split-pane workspace container implementing `paradev-panes` semantics.
public struct SplitPaneTreeView<PaneContent: View>: View {
    private static var quickOpenSidebarKinds: [PaneKind] {
        [.editor, .changes, .browser]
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
    private let onQuickOpenSidebarPane: ((PaneKind) -> Void)?
    private let onSidebarWidthFractionChanged: ((Double) -> Void)?
    private let onCreatePane: (PaneKind) -> PaneDescriptor
    @ViewBuilder private let paneContent: (PaneDescriptor, Bool) -> PaneContent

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
        self.onQuickOpenSidebarPane = onQuickOpenSidebarPane
        self.onSidebarWidthFractionChanged = onSidebarWidthFractionChanged
        self.onCreatePane = onCreatePane
        self.paneContent = paneContent
    }

    private static var sidebarResizeDividerThickness: CGFloat { 10 }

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
                mainArea(availableWidth: effectiveMainWidth, isAreaVisible: widths.showMain)
                    .frame(width: max(1, effectiveMainWidth), height: totalH)
                    .position(x: max(1, effectiveMainWidth) / 2, y: totalH / 2)
                    .opacity(widths.showMain ? 1 : 0)
                    .allowsHitTesting(widths.showMain)
                    .accessibilityHidden(!widths.showMain)
                    .zIndex(widths.showMain ? 1 : 0)

                if widths.showSidebar || !layout.sidebar.tabs.isEmpty {
                    let sidebarX = (widths.showMain && widths.showSidebar
                        ? widths.mainWidth + Self.sidebarResizeDividerThickness
                        : 0) + max(1, effectiveSidebarWidth) / 2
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
        .background(Color(.systemBackground))
        .onAppear {
            ensureValidFocus()
        }
        .onChange(of: layout.sidebar.open) { _, isOpen in
            if !isOpen {
                shiftFocusToMainIfNeeded()
            }
        }
        .onChange(of: layout.sidebar.fullScreen) { _, isFullScreen in
            if isFullScreen {
                shiftFocusToSidebarIfNeeded()
            }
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

    private func mainArea(availableWidth: CGFloat, isAreaVisible: Bool) -> some View {
        let resolvedActiveID = activeMainTab?.id
        return VStack(spacing: 0) {
            mainToolbar(availableWidth: availableWidth)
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
    }

    private func mainToolbar(availableWidth: CGFloat) -> some View {
        let isCompactToolbar = availableWidth < 360
        let hasMultipleMainPanes = (activeMainTab?.panes.count ?? 0) > 1
        let quickOpenKinds = Self.quickOpenSidebarKinds.filter { sidebarAllowedPaneKinds.contains($0) }
        let canRunBunInstall = onRunBunInstall != nil && (hasPackageManifest || !packageScripts.isEmpty)
        let hasPlayMenuActions = canRunBunInstall || !packageScripts.isEmpty
        let isPlayDisabled = isRunScriptDisabled || !hasPlayMenuActions || mainTargetPaneID == nil

        return HStack(spacing: 6) {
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

                if isCompactToolbar {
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
                            toggleMaximizeMainView()
                        } label: {
                            Label(
                                isMainViewMaximized ? "Restore Workspace Sidebars" : "Maximize Central View",
                                systemImage: isMainViewMaximized
                                    ? "arrow.down.right.and.arrow.up.left"
                                    : "arrow.up.left.and.arrow.down.right"
                            )
                        }

                        if !quickOpenKinds.isEmpty {
                            Divider()
                            ForEach(quickOpenKinds, id: \.self) { kind in
                                if kind == .browser {
                                    Button {
                                        onOpenOmpStats?()
                                    } label: {
                                        Label("OMP Stats", systemImage: "chart.bar.fill")
                                    }
                                    .disabled(onOpenOmpStats == nil)
                                }
                                Button {
                                    quickOpenSidebarPane(kind)
                                } label: {
                                    Label(kind.displayName, systemImage: kind.symbolName)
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
                } else {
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

                    let maximizeLabel = isMainViewMaximized
                        ? "Restore Workspace Sidebars"
                        : "Maximize Central View"
                    PaneIconButton(
                        systemImage: isMainViewMaximized
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        variant: isMainViewMaximized ? .active : .standard,
                        accessibilityLabel: maximizeLabel,
                        accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.maximizeButton,
                        help: maximizeLabel
                    ) {
                        toggleMaximizeMainView()
                    }
                }
            }

            Spacer(minLength: 8)

            // Right-aligned quick-open, script runner, and sidebar toggle controls
            HStack(spacing: 6) {
                if !isCompactToolbar {
                    if !quickOpenKinds.isEmpty {
                        ForEach(quickOpenKinds, id: \.self) { kind in
                            if kind == .browser {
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
                            let isActive = isSidebarKindActive(kind)
                            let quickOpenID: String? = switch kind {
                            case .editor: VibeArborAccessibilityID.SplitPane.quickOpenEditor
                            case .changes: VibeArborAccessibilityID.SplitPane.quickOpenChanges
                            case .browser: VibeArborAccessibilityID.SplitPane.quickOpenBrowser
                            default: nil
                            }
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
                }

                PaneIconButton(
                    systemImage: layout.sidebar.open ? "sidebar.right" : "sidebar.trailing",
                    variant: layout.sidebar.open ? .active : .standard,
                    accessibilityLabel: "Toggle Right Sidebar",
                    help: "Toggle Right Sidebar"
                ) {
                    let nextOpen = !layout.sidebar.open
                    layout = SplitPaneTreeEngine.setSidebar(in: layout, open: nextOpen)
                    if !nextOpen {
                        shiftFocusToMainIfNeeded()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private var mainTabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(layout.tabs) { tab in
                    let isSelected = tab.id == activeMainTab?.id
                    Button {
                        selectMainTab(tab)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.panes.first?.kind.symbolName ?? "square.split.2x1")
                                .font(.caption)
                            Text(tab.title)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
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
                    .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.tabButton(title: tab.title))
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        if mainTargetPaneID == nil {
            return "Open a main pane to run scripts"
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
            sidebarTabBar
            Divider()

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
        .background(Color(.systemBackground))
    }

    private var sidebarTabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(layout.sidebar.tabs) { tab in
                        let isSelected = tab.id == activeSidebarTab?.id
                        Button {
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
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.panes.first?.kind.symbolName ?? "sidebar.right")
                                    .font(.caption2)
                                Text(tab.title)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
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
                        .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.tabButton(title: tab.title))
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
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                PaneIconButton(
                    systemImage: layout.sidebar.fullScreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right",
                    variant: layout.sidebar.fullScreen ? .active : .standard,
                    accessibilityLabel: layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar",
                    help: layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar"
                ) {
                    toggleFullscreenSidebar()
                }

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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func emptyWorkspacePlaceholder(inSidebar: Bool) -> some View {
        let allowedKinds = inSidebar ? sidebarAllowedPaneKinds : mainAllowedPaneKinds
        return VStack(spacing: 12) {
            Image(systemName: inSidebar ? "sidebar.right" : "rectangle.split.2x1")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(inSidebar ? "Sidebar is empty" : "No open panes")
                .font(.headline)
                .foregroundStyle(.secondary)
            Menu("Open Pane") {
                ForEach(allowedKinds, id: \.self) { kind in
                    Button {
                        addNewTab(kind: kind, inSidebar: inSidebar)
                    } label: {
                        Label(kind.displayName, systemImage: kind.symbolName)
                    }
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func isSidebarKindActive(_ kind: PaneKind) -> Bool {
        guard layout.sidebar.open else { return false }
        return activeSidebarTab?.panes.contains(where: { $0.kind == kind }) == true
    }

    private func quickOpenSidebarPane(_ kind: PaneKind) {
        if let onQuickOpenSidebarPane {
            onQuickOpenSidebarPane(kind)
            return
        }
        addNewTab(kind: kind, inSidebar: true)
    }

    private func selectMainTab(_ tab: WorkspaceTabState) {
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

private extension PaneKind {
    var displayName: String {
        switch self {
        case .terminal: "Terminal"
        case .omp: "Oh My Pi"
        case .editor: "Code Editor"
        case .changes: "Changes"
        case .browser: "Browser"
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .omp: "sparkles"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .changes: "arrow.triangle.branch"
        case .browser: "globe"
        }
    }
}
