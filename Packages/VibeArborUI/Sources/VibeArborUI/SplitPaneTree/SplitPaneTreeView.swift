import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Recursive multi-tab and split-pane workspace container implementing `paradev-panes` semantics.
public struct SplitPaneTreeView<PaneContent: View>: View {
    private static var quickOpenSidebarKinds: [PaneKind] {
        [.editor, .changes, .browser, .pages]
    }

    @Binding private var layout: WorkspaceLayoutState
    @Binding private var focusedPaneID: UUID?
    private let mainAllowedPaneKinds: [PaneKind]
    private let sidebarAllowedPaneKinds: [PaneKind]
    private let onQuickOpenSidebarPane: ((PaneKind) -> Void)?
    private let onCreatePane: (PaneKind) -> PaneDescriptor
    @ViewBuilder private let paneContent: (PaneDescriptor, Bool) -> PaneContent

    public init(
        layout: Binding<WorkspaceLayoutState>,
        focusedPaneID: Binding<UUID?>,
        mainAllowedPaneKinds: [PaneKind] = SplitPaneTreeEngine.mainAreaPaneKinds,
        sidebarAllowedPaneKinds: [PaneKind] = SplitPaneTreeEngine.rightSidebarPaneKinds,
        onQuickOpenSidebarPane: ((PaneKind) -> Void)? = nil,
        onCreatePane: @escaping (PaneKind) -> PaneDescriptor,
        @ViewBuilder paneContent: @escaping (PaneDescriptor, Bool) -> PaneContent
    ) {
        self._layout = layout
        self._focusedPaneID = focusedPaneID
        self.mainAllowedPaneKinds = mainAllowedPaneKinds
        self.sidebarAllowedPaneKinds = sidebarAllowedPaneKinds
        self.onQuickOpenSidebarPane = onQuickOpenSidebarPane
        self.onCreatePane = onCreatePane
        self.paneContent = paneContent
    }

    public var body: some View {
        GeometryReader { geometry in
            let widths = computeAreaWidths(totalWidth: geometry.size.width)
            HStack(spacing: 0) {
                if widths.showMain {
                    mainArea(availableWidth: widths.mainWidth)
                        .frame(width: widths.mainWidth)
                        .frame(maxHeight: .infinity)
                }

                if widths.showSidebar {
                    if widths.showMain {
                        Divider()
                    }
                    sidebarArea
                        .frame(width: widths.sidebarWidth)
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .background(Color(.systemBackground))
        .onAppear {
            ensureValidFocus()
        }
    }

    private struct SplitAreaWidths {
        let showMain: Bool
        let mainWidth: CGFloat
        let showSidebar: Bool
        let sidebarWidth: CGFloat
    }

    private func computeAreaWidths(totalWidth: CGFloat) -> SplitAreaWidths {
        let width = max(0, totalWidth)
        guard layout.sidebar.open else {
            return SplitAreaWidths(showMain: true, mainWidth: width, showSidebar: false, sidebarWidth: 0)
        }
        if layout.sidebar.fullScreen || width < 360 {
            return SplitAreaWidths(showMain: false, mainWidth: 0, showSidebar: true, sidebarWidth: width)
        }
        let available = max(0, width - 1)
        let mainWidth = width >= 541
            ? floor(max(280, available * 0.62))
            : max(120, floor(available * 0.52))
        let sidebarWidth = max(0, available - mainWidth)
        return SplitAreaWidths(showMain: true, mainWidth: mainWidth, showSidebar: true, sidebarWidth: sidebarWidth)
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

    private func mainArea(availableWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            mainTabBar(availableWidth: availableWidth)
            Divider()

            if let tab = activeMainTab {
                SplitTabCanvasView(
                    tab: tab,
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
            } else {
                emptyWorkspacePlaceholder(inSidebar: false)
            }
        }
    }

    private func mainTabBar(availableWidth: CGFloat) -> some View {
        let isCompactToolbar = availableWidth < 520
        let hasMultipleMainPanes = (activeMainTab?.panes.count ?? 0) > 1
        let quickOpenKinds = Self.quickOpenSidebarKinds.filter { sidebarAllowedPaneKinds.contains($0) }

        return HStack(spacing: 8) {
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
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .padding(7)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(Color(.tertiarySystemBackground))
                            )
                    }
                    .accessibilityLabel("New Main Tab")
                    .help("New Main Tab")
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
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

                        if !quickOpenKinds.isEmpty {
                            Divider()
                            ForEach(quickOpenKinds, id: \.self) { kind in
                                Button {
                                    quickOpenSidebarPane(kind)
                                } label: {
                                    Label(kind.displayName, systemImage: kind.symbolName)
                                }
                            }
                        }

                        Divider()

                        Button {
                            layout = SplitPaneTreeEngine.setSidebar(
                                in: layout,
                                open: true,
                                fullScreen: !layout.sidebar.fullScreen
                            )
                        } label: {
                            Label(
                                layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar",
                                systemImage: layout.sidebar.fullScreen
                                    ? "arrow.down.right.and.arrow.up.left"
                                    : "arrow.up.left.and.arrow.down.right"
                            )
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Workspace Actions")
                    .help("Workspace Actions")

                    Button {
                        layout = SplitPaneTreeEngine.setSidebar(in: layout, open: !layout.sidebar.open)
                    } label: {
                        Image(systemName: layout.sidebar.open ? "sidebar.right" : "sidebar.trailing")
                            .foregroundStyle(layout.sidebar.open ? Color.accentColor : Color.primary)
                    }
                    .accessibilityLabel("Toggle Right Sidebar")
                    .help("Toggle Right Sidebar")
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
                        Image(systemName: "rectangle.split.2x1")
                    }
                    .menuIndicator(.hidden)
                    .disabled(mainTargetPaneID == nil)
                    .accessibilityLabel("Split Right")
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
                        Image(systemName: "rectangle.split.1x2")
                    }
                    .menuIndicator(.hidden)
                    .disabled(mainTargetPaneID == nil)
                    .accessibilityLabel("Split Down")
                    .help("Split Down…")

                    if hasMultipleMainPanes {
                        Button {
                            layout = SplitPaneTreeEngine.equalize(in: layout, tabID: activeMainTab?.id)
                        } label: {
                            Image(systemName: "equal.square")
                        }
                        .disabled(activeMainTab == nil)
                        .accessibilityLabel("Equalize Splits")
                        .help("Equalize Splits")
                    }

                    if !quickOpenKinds.isEmpty {
                        Divider()
                            .frame(height: 16)
                            .padding(.horizontal, 2)

                        ForEach(quickOpenKinds, id: \.self) { kind in
                            let isActive = isSidebarKindActive(kind)
                            Button {
                                quickOpenSidebarPane(kind)
                            } label: {
                                Image(systemName: kind.symbolName)
                                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                            }
                            .tint(isActive ? Color.accentColor : nil)
                            .accessibilityLabel(kind.displayName)
                            .help("Open \(kind.displayName)")
                        }
                    }

                    Divider()
                        .frame(height: 16)
                        .padding(.horizontal, 2)

                    Button {
                        layout = SplitPaneTreeEngine.setSidebar(in: layout, open: !layout.sidebar.open)
                    } label: {
                        Image(systemName: layout.sidebar.open ? "sidebar.right" : "sidebar.trailing")
                            .foregroundStyle(layout.sidebar.open ? Color.accentColor : Color.primary)
                    }
                    .accessibilityLabel("Toggle Right Sidebar")
                    .help("Toggle Right Sidebar")

                    Button {
                        layout = SplitPaneTreeEngine.setSidebar(
                            in: layout,
                            open: true,
                            fullScreen: !layout.sidebar.fullScreen
                        )
                    } label: {
                        Image(
                            systemName: layout.sidebar.fullScreen
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right"
                        )
                    }
                    .accessibilityLabel("Toggle Fullscreen Sidebar")
                    .help("Toggle Fullscreen Sidebar")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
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

    private var sidebarArea: some View {
        VStack(spacing: 0) {
            sidebarTabBar
            Divider()

            if let tab = activeSidebarTab {
                SplitTabCanvasView(
                    tab: tab,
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
                                    tabs: layout.sidebar.tabs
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
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .padding(6)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(Color(.tertiarySystemBackground))
                            )
                    }
                    .accessibilityLabel("New Sidebar Pane")
                    .help("New Sidebar Pane")
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button {
                    layout = SplitPaneTreeEngine.setSidebar(
                        in: layout,
                        open: true,
                        fullScreen: !layout.sidebar.fullScreen
                    )
                } label: {
                    Image(
                        systemName: layout.sidebar.fullScreen
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right"
                    )
                }
                .accessibilityLabel(layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar")
                .help(layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar")

                Button {
                    layout = SplitPaneTreeEngine.setSidebar(in: layout, open: false, fullScreen: false)
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("Hide Sidebar")
                .help("Hide Sidebar")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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
                pageSlug: descriptor.pageSlug,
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
            return
        }
        focusedPaneID = activeMainTab?.panes.first?.id ?? activeSidebarTab?.panes.first?.id
    }
}

// MARK: - Flat Split-Pane Canvas Renderer

/// Renders all panes in a tab inside a flat `ZStack` keyed by `PaneDescriptor.id` so splitting
/// or closing a sibling pane preserves existing pane view identities (e.g., running terminals / TUIs).
private struct SplitTabCanvasView<PaneContent: View>: View {
    let tab: WorkspaceTabState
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
        let isFocused = (focusedPaneID == descriptor.id)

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
        case .chatACP: "Oh My Pi"
        case .editor: "Code Editor"
        case .changes: "Changes"
        case .browser: "Browser"
        case .pages: "Pages"
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .chatACP: "sparkles"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .changes: "arrow.triangle.branch"
        case .browser: "globe"
        case .pages: "doc.richtext"
        }
    }
}
