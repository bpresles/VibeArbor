import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Recursive multi-tab and split-pane workspace container implementing `paradev-panes` semantics.
public struct SplitPaneTreeView<PaneContent: View>: View {
    @Binding private var layout: WorkspaceLayoutState
    @Binding private var focusedPaneID: UUID?
    private let onCreatePane: (PaneKind) -> PaneDescriptor
    @ViewBuilder private let paneContent: (PaneDescriptor, Bool) -> PaneContent

    public init(
        layout: Binding<WorkspaceLayoutState>,
        focusedPaneID: Binding<UUID?>,
        onCreatePane: @escaping (PaneKind) -> PaneDescriptor,
        @ViewBuilder paneContent: @escaping (PaneDescriptor, Bool) -> PaneContent
    ) {
        self._layout = layout
        self._focusedPaneID = focusedPaneID
        self.onCreatePane = onCreatePane
        self.paneContent = paneContent
    }

    public var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if !(layout.sidebar.open && layout.sidebar.fullScreen) {
                    mainArea
                        .frame(
                            width: layout.sidebar.open
                                ? max(280, geometry.size.width * 0.62)
                                : geometry.size.width
                        )
                        .frame(maxHeight: .infinity)
                }

                if layout.sidebar.open {
                    if !layout.sidebar.fullScreen {
                        Divider()
                    }
                    sidebarArea
                        .frame(
                            width: layout.sidebar.fullScreen
                                ? geometry.size.width
                                : max(260, geometry.size.width * 0.38)
                        )
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .background(Color(.systemBackground))
        .onAppear {
            ensureValidFocus()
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

    private var mainArea: some View {
        VStack(spacing: 0) {
            mainTabBar
            Divider()

            if let tab = activeMainTab {
                SplitNodeView(
                    tab: tab,
                    node: tab.layout,
                    path: [],
                    focusedPaneID: $focusedPaneID,
                    allWorkspacePanes: SplitPaneTreeEngine.allPanes(in: layout),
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

    private var mainTabBar: some View {
        HStack(spacing: 8) {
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
                        ForEach(PaneKind.allCases, id: \.self) { kind in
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
                    .help("New Main Tab")
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button {
                    splitCurrentMainPane(.right)
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                }
                .disabled(mainTargetPaneID == nil)
                .help("Split Right")

                Button {
                    splitCurrentMainPane(.down)
                } label: {
                    Image(systemName: "rectangle.split.1x2")
                }
                .disabled(mainTargetPaneID == nil)
                .help("Split Down")

                Button {
                    layout = SplitPaneTreeEngine.equalize(in: layout, tabID: activeMainTab?.id)
                } label: {
                    Image(systemName: "equal.square")
                }
                .disabled(activeMainTab == nil)
                .help("Equalize Splits")

                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 2)

                Button {
                    layout = SplitPaneTreeEngine.setSidebar(in: layout, open: !layout.sidebar.open)
                } label: {
                    Image(systemName: layout.sidebar.open ? "sidebar.right" : "sidebar.trailing")
                        .foregroundStyle(layout.sidebar.open ? Color.accentColor : Color.primary)
                }
                .help("Toggle Sidebar")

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
                .help("Toggle Fullscreen Sidebar")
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
                SplitNodeView(
                    tab: tab,
                    node: tab.layout,
                    path: [],
                    focusedPaneID: $focusedPaneID,
                    allWorkspacePanes: SplitPaneTreeEngine.allPanes(in: layout),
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
                        ForEach(PaneKind.allCases, id: \.self) { kind in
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
                .help(layout.sidebar.fullScreen ? "Exit Fullscreen Sidebar" : "Fullscreen Sidebar")

                Button {
                    layout = SplitPaneTreeEngine.setSidebar(in: layout, open: false, fullScreen: false)
                } label: {
                    Image(systemName: "xmark")
                }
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
        VStack(spacing: 12) {
            Image(systemName: inSidebar ? "sidebar.right" : "rectangle.split.2x1")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(inSidebar ? "Sidebar is empty" : "No open panes")
                .font(.headline)
                .foregroundStyle(.secondary)
            Menu("Open Pane") {
                ForEach(PaneKind.allCases, id: \.self) { kind in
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
                pageSlug: descriptor.pageSlug
            )
            layout = result.state
            focusedPaneID = result.paneID
        } else {
            let result = SplitPaneTreeEngine.newTab(in: layout, pane: descriptor, inSidebar: false)
            layout = result.state
            focusedPaneID = descriptor.id
        }
    }

    private func splitCurrentMainPane(_ direction: SplitInsertionDirection) {
        guard let targetID = mainTargetPaneID else { return }
        let targetKind = SplitPaneTreeEngine.findPane(in: layout, paneID: targetID)?.kind ?? .terminal
        let newPane = onCreatePane(targetKind)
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

// MARK: - Recursive SplitNode Renderer

private struct SplitNodeView<PaneContent: View>: View {
    let tab: WorkspaceTabState
    let node: SplitNode
    let path: [Bool]
    @Binding var focusedPaneID: UUID?
    let allWorkspacePanes: [PaneDescriptor]
    let onFocusPane: (UUID) -> Void
    let onResizeSplit: ([Bool], Double) -> Void
    let onSplitPane: (UUID, SplitInsertionDirection, PaneKind) -> Void
    let onSwapPanes: (UUID, UUID) -> Void
    let onClosePane: (UUID) -> Void
    @ViewBuilder let paneContent: (PaneDescriptor, Bool) -> PaneContent

    @State private var dragStartRatio: Double?

    private static var dividerThickness: CGFloat { 8 }
    private static var minInteractiveRatio: Double { 0.1 }
    private static var maxInteractiveRatio: Double { 0.9 }

    var body: some View {
        switch node {
        case let .pane(paneID):
            paneCard(for: paneID)

        case let .split(direction, ratio, first, second):
            GeometryReader { geometry in
                let clampedRatio = min(Self.maxInteractiveRatio, max(Self.minInteractiveRatio, ratio))
                switch direction {
                case .row:
                    let availableWidth = max(40, geometry.size.width - Self.dividerThickness)
                    let firstWidth = availableWidth * clampedRatio
                    let secondWidth = availableWidth * (1.0 - clampedRatio)

                    HStack(spacing: 0) {
                        SplitNodeView(
                            tab: tab,
                            node: first,
                            path: path + [false],
                            focusedPaneID: $focusedPaneID,
                            allWorkspacePanes: allWorkspacePanes,
                            onFocusPane: onFocusPane,
                            onResizeSplit: onResizeSplit,
                            onSplitPane: onSplitPane,
                            onSwapPanes: onSwapPanes,
                            onClosePane: onClosePane,
                            paneContent: paneContent
                        )
                        .frame(width: firstWidth, height: geometry.size.height)

                        splitDivider(
                            direction: .row,
                            totalExtent: availableWidth,
                            currentRatio: clampedRatio
                        )

                        SplitNodeView(
                            tab: tab,
                            node: second,
                            path: path + [true],
                            focusedPaneID: $focusedPaneID,
                            allWorkspacePanes: allWorkspacePanes,
                            onFocusPane: onFocusPane,
                            onResizeSplit: onResizeSplit,
                            onSplitPane: onSplitPane,
                            onSwapPanes: onSwapPanes,
                            onClosePane: onClosePane,
                            paneContent: paneContent
                        )
                        .frame(width: secondWidth, height: geometry.size.height)
                    }

                case .column:
                    let availableHeight = max(40, geometry.size.height - Self.dividerThickness)
                    let firstHeight = availableHeight * clampedRatio
                    let secondHeight = availableHeight * (1.0 - clampedRatio)

                    VStack(spacing: 0) {
                        SplitNodeView(
                            tab: tab,
                            node: first,
                            path: path + [false],
                            focusedPaneID: $focusedPaneID,
                            allWorkspacePanes: allWorkspacePanes,
                            onFocusPane: onFocusPane,
                            onResizeSplit: onResizeSplit,
                            onSplitPane: onSplitPane,
                            onSwapPanes: onSwapPanes,
                            onClosePane: onClosePane,
                            paneContent: paneContent
                        )
                        .frame(width: geometry.size.width, height: firstHeight)

                        splitDivider(
                            direction: .column,
                            totalExtent: availableHeight,
                            currentRatio: clampedRatio
                        )

                        SplitNodeView(
                            tab: tab,
                            node: second,
                            path: path + [true],
                            focusedPaneID: $focusedPaneID,
                            allWorkspacePanes: allWorkspacePanes,
                            onFocusPane: onFocusPane,
                            onResizeSplit: onResizeSplit,
                            onSplitPane: onSplitPane,
                            onSwapPanes: onSwapPanes,
                            onClosePane: onClosePane,
                            paneContent: paneContent
                        )
                        .frame(width: geometry.size.width, height: secondHeight)
                    }
                }
            }
        }
    }

    private func splitDivider(
        direction: SplitDirection,
        totalExtent: CGFloat,
        currentRatio: Double
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
            if direction == .row {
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
        .frame(
            width: direction == .row ? Self.dividerThickness : nil,
            height: direction == .column ? Self.dividerThickness : nil
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let baseRatio = dragStartRatio ?? currentRatio
                    if dragStartRatio == nil {
                        dragStartRatio = currentRatio
                    }
                    let delta = direction == .row ? value.translation.width : value.translation.height
                    let deltaRatio = Double(delta) / Double(max(1, totalExtent))
                    let updated = min(
                        Self.maxInteractiveRatio,
                        max(Self.minInteractiveRatio, baseRatio + deltaRatio)
                    )
                    onResizeSplit(path, updated)
                }
                .onEnded { _ in
                    dragStartRatio = nil
                }
        )
    }

    private func paneCard(for paneID: UUID) -> some View {
        let descriptor = tab.panes.first(where: { $0.id == paneID })
            ?? PaneDescriptor(id: paneID, kind: .terminal, title: "Pane")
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
                    ForEach(PaneKind.allCases, id: \.self) { kind in
                        Button(kind.displayName) {
                            onSplitPane(descriptor.id, .right, kind)
                        }
                    }
                }
                Menu("Split Down") {
                    ForEach(PaneKind.allCases, id: \.self) { kind in
                        Button(kind.displayName) {
                            onSplitPane(descriptor.id, .down, kind)
                        }
                    }
                }
                let swapTargets = allWorkspacePanes.filter { $0.id != descriptor.id }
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
            }
            .buttonStyle(.plain)

            Button {
                onClosePane(descriptor.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help("Close Pane")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isFocused ? Color.accentColor.opacity(0.08) : Color(.secondarySystemBackground))
    }
}

private extension PaneKind {
    var displayName: String {
        switch self {
        case .terminal: "Terminal"
        case .chatACP: "Agent Chat"
        case .editor: "Code Editor"
        case .changes: "Changes"
        case .browser: "Browser"
        case .pages: "Pages"
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .chatACP: "bubble.left.and.bubble.right"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .changes: "arrow.triangle.branch"
        case .browser: "globe"
        case .pages: "doc.richtext"
        }
    }
}
