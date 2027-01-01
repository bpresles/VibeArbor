import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import VibeArborContracts
import VibeArborCore

/// Commit graph branch filter scope.
public enum GitHistoryScope: Equatable, Hashable, Sendable {
    case allBranches
    case currentBranch
    case ref(fullName: String, displayName: String)

    public var label: String {
        switch self {
        case .allBranches:
            return "All Branches"
        case .currentBranch:
            return "Current Branch"
        case let .ref(_, displayName):
            return displayName
        }
    }

    var refFilter: String? {
        switch self {
        case .allBranches, .currentBranch:
            return nil
        case let .ref(fullName, _):
            return fullName
        }
    }

    var allRefs: Bool {
        if case .allBranches = self {
            return true
        }
        return false
    }
}

/// Snapshot of a `GitHistoryPaneView`'s loaded refs, commits, filters, and selection state.
public struct GitHistoryPaneSavedState: Sendable {
    public var workspacePath: String
    public var refsSnapshot: GitRefsSnapshot?
    public var commits: [GitCommitNode]
    public var hasMore: Bool
    public var nextSkip: Int
    public var headOID: String?
    public var scope: GitHistoryScope
    public var sortMode: GitCommitSortMode
    public var showBranchSidebar: Bool
    public var showRefBadges: Bool
    public var showTags: Bool
    public var expandedBranchGroupIDs: Set<String>
    public var searchQuery: String
    public var selectedCommitOID: String?
    public var selectedParentIndex: Int
    public var selectedCommitDetail: GitCommitDetail?

    public init(
        workspacePath: String,
        refsSnapshot: GitRefsSnapshot? = nil,
        commits: [GitCommitNode] = [],
        hasMore: Bool = false,
        nextSkip: Int = 0,
        headOID: String? = nil,
        scope: GitHistoryScope = .allBranches,
        sortMode: GitCommitSortMode = .topological,
        showBranchSidebar: Bool = false,
        showRefBadges: Bool = true,
        showTags: Bool = true,
        expandedBranchGroupIDs: Set<String> = [],
        searchQuery: String = "",
        selectedCommitOID: String? = nil,
        selectedParentIndex: Int = 0,
        selectedCommitDetail: GitCommitDetail? = nil
    ) {
        self.workspacePath = workspacePath
        self.refsSnapshot = refsSnapshot
        self.commits = commits
        self.hasMore = hasMore
        self.nextSkip = nextSkip
        self.headOID = headOID
        self.scope = scope
        self.sortMode = sortMode
        self.showBranchSidebar = showBranchSidebar
        self.showRefBadges = showRefBadges
        self.showTags = showTags
        self.expandedBranchGroupIDs = expandedBranchGroupIDs
        self.searchQuery = searchQuery
        self.selectedCommitOID = selectedCommitOID
        self.selectedParentIndex = selectedParentIndex
        self.selectedCommitDetail = selectedCommitDetail
    }
}

/// Retains `GitHistoryPaneView` state per pane across workspace switches.
@MainActor
public final class GitHistoryPaneStateStore {
    private var states: [UUID: GitHistoryPaneSavedState] = [:]
    private var activeRegisteredIDs: Set<UUID> = []
    private var prunedIDs: Set<UUID> = []

    public init() {}

    public func state(for paneID: UUID) -> GitHistoryPaneSavedState? {
        states[paneID]
    }

    public func register(_ paneID: UUID) {
        prunedIDs.remove(paneID)
        activeRegisteredIDs.insert(paneID)
    }

    public func save(_ state: GitHistoryPaneSavedState, for paneID: UUID) {
        prunedIDs.remove(paneID)
        states[paneID] = state
    }

    public func saveIfNotPruned(_ state: GitHistoryPaneSavedState, for paneID: UUID) {
        guard !prunedIDs.contains(paneID) else { return }
        states[paneID] = state
    }

    public func prune(keeping activeIDs: Set<UUID>) {
        let removed = Set(states.keys).union(activeRegisteredIDs).subtracting(activeIDs)
        prunedIDs.formUnion(removed)
        activeRegisteredIDs.formIntersection(activeIDs)
        states = states.filter { activeIDs.contains($0.key) }
    }

    public func removeAll() {
        prunedIDs.formUnion(states.keys)
        prunedIDs.formUnion(activeRegisteredIDs)
        activeRegisteredIDs.removeAll()
        states.removeAll()
    }
}

/// Interactive Git commit graph, hierarchical branch/tag browser, search/scope controls,
/// and read-only commit detail diff inspector.
public struct GitHistoryPaneView: View {
    private static let pageSize = 100

    private struct PersistedUIStateKey: Equatable {
        let scope: GitHistoryScope
        let sortMode: GitCommitSortMode
        let showBranchSidebar: Bool
        let showRefBadges: Bool
        let showTags: Bool
        let expandedBranchGroupIDs: Set<String>
        let searchQuery: String
        let selectedCommitOID: String?
        let selectedParentIndex: Int
    }

    private struct GraphCacheKey: Equatable {
        let commits: [GitCommitNode]
        let headOID: String?
        let searchQuery: String
        let showTags: Bool
    }

    private struct BranchTreeBuildKey: Equatable {
        let refsSnapshot: GitRefsSnapshot?
        let showTags: Bool
    }

    private struct BranchTreeFlattenKey: Equatable {
        let expandedBranchGroupIDs: Set<String>
        let branchSearchQuery: String
    }

    @MainActor
    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    @MainActor
    private static let absoluteDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private let paneID: UUID?
    private let stateStore: GitHistoryPaneStateStore?
    private let isFocused: Bool
    private let workspacePath: String
    private let refreshTrigger: Int
    private let onFetchRefs: @Sendable (_ repoPath: String) async -> Result<GitRefsSnapshot, Error>
    private let onFetchLogGraph: @Sendable (_ repoPath: String, _ query: GitHistoryQuery) async -> Result<GitCommitPage, Error>
    private let onFetchCommitDetail: @Sendable (_ repoPath: String, _ oid: String, _ parentIndex: Int) async -> Result<GitCommitDetail, Error>

    @State private var refsSnapshot: GitRefsSnapshot?
    @State private var commits: [GitCommitNode] = []
    @State private var hasMore: Bool = false
    @State private var nextSkip: Int = 0
    @State private var headOID: String?

    @State private var scope: GitHistoryScope = .allBranches
    @State private var sortMode: GitCommitSortMode = .topological
    @State private var showBranchSidebar: Bool = false
    @State private var showRefBadges: Bool = true
    @State private var showTags: Bool = true
    @State private var expandedBranchGroupIDs: Set<String> = []
    @State private var branchSearchQuery: String = ""
    @State private var searchQuery: String = ""

    @State private var selectedCommitOID: String?
    @State private var selectedParentIndex: Int = 0
    @State private var selectedCommitDetail: GitCommitDetail?
    @State private var collapsedDetailDiffPaths: Set<String> = []
    @State private var scrollTargetOID: String?

    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var isLoadingDetail: Bool = false
    @State private var loadGeneration: UInt64 = 0
    @State private var loadMoreGeneration: UInt64 = 0
    @State private var detailGeneration: UInt64 = 0
    @State private var jumpSearchTask: Task<Void, Never>?
    @State private var cachedGraphResult: GitGraphLayoutResult = GitGraphLayoutResult(rows: [], maxLanes: 0)
    @State private var cachedBranchTreeNodes: [GitBranchTreeNode] = []
    @State private var cachedFlattenedBranchRows: [FlattenedBranchTreeRow] = []
    @State private var errorBanner: String?
    @State private var copiedSHAToken: UInt64 = 0
    @State private var isSHACopied: Bool = false

    public init(
        paneID: UUID? = nil,
        stateStore: GitHistoryPaneStateStore? = nil,
        isFocused: Bool = true,
        workspacePath: String = "",
        refreshTrigger: Int = 0,
        onFetchRefs: @escaping @Sendable (_ repoPath: String) async -> Result<GitRefsSnapshot, Error>,
        onFetchLogGraph: @escaping @Sendable (_ repoPath: String, _ query: GitHistoryQuery) async -> Result<GitCommitPage, Error>,
        onFetchCommitDetail: @escaping @Sendable (_ repoPath: String, _ oid: String, _ parentIndex: Int) async -> Result<GitCommitDetail, Error>
    ) {
        self.paneID = paneID
        self.stateStore = stateStore
        self.isFocused = isFocused
        self.workspacePath = workspacePath
        self.refreshTrigger = refreshTrigger
        self.onFetchRefs = onFetchRefs
        self.onFetchLogGraph = onFetchLogGraph
        self.onFetchCommitDetail = onFetchCommitDetail

        if let paneID,
           let saved = stateStore?.state(for: paneID),
           saved.workspacePath == workspacePath
        {
            self._refsSnapshot = State(initialValue: saved.refsSnapshot)
            self._commits = State(initialValue: saved.commits)
            self._hasMore = State(initialValue: saved.hasMore)
            self._nextSkip = State(initialValue: saved.nextSkip)
            self._headOID = State(initialValue: saved.headOID)
            self._scope = State(initialValue: saved.scope)
            self._sortMode = State(initialValue: saved.sortMode)
            self._showBranchSidebar = State(initialValue: saved.showBranchSidebar)
            self._showRefBadges = State(initialValue: saved.showRefBadges)
            self._showTags = State(initialValue: saved.showTags)
            self._expandedBranchGroupIDs = State(initialValue: saved.expandedBranchGroupIDs)
            self._searchQuery = State(initialValue: saved.searchQuery)
            self._selectedCommitOID = State(initialValue: saved.selectedCommitOID)
            self._selectedParentIndex = State(initialValue: saved.selectedParentIndex)
            self._selectedCommitDetail = State(initialValue: saved.selectedCommitDetail)

            let baseGraph = GitGraphLayoutEngine.layout(commits: saved.commits, headOID: saved.headOID)
            let filteredGraph = GitGraphLayoutEngine.filterRows(
                baseGraph,
                searchQuery: saved.searchQuery,
                showTags: saved.showTags
            )
            let treeNodes = GitBranchTreeBuilder.buildTree(
                from: saved.refsSnapshot?.refs ?? [],
                showTags: saved.showTags
            )
            let flattenedRows = GitBranchTreeBuilder.flatten(
                nodes: treeNodes,
                expandedIDs: saved.expandedBranchGroupIDs,
                searchQuery: ""
            )
            self._cachedGraphResult = State(initialValue: filteredGraph)
            self._cachedBranchTreeNodes = State(initialValue: treeNodes)
            self._cachedFlattenedBranchRows = State(initialValue: flattenedRows)
        }
    }

    private var persistedUIStateKey: PersistedUIStateKey {
        PersistedUIStateKey(
            scope: scope,
            sortMode: sortMode,
            showBranchSidebar: showBranchSidebar,
            showRefBadges: showRefBadges,
            showTags: showTags,
            expandedBranchGroupIDs: expandedBranchGroupIDs,
            searchQuery: searchQuery,
            selectedCommitOID: selectedCommitOID,
            selectedParentIndex: selectedParentIndex
        )
    }

    private var graphCacheKey: GraphCacheKey {
        GraphCacheKey(
            commits: commits,
            headOID: headOID,
            searchQuery: searchQuery,
            showTags: showTags
        )
    }

    private var branchTreeBuildKey: BranchTreeBuildKey {
        BranchTreeBuildKey(
            refsSnapshot: refsSnapshot,
            showTags: showTags
        )
    }

    private var branchTreeFlattenKey: BranchTreeFlattenKey {
        BranchTreeFlattenKey(
            expandedBranchGroupIDs: expandedBranchGroupIDs,
            branchSearchQuery: branchSearchQuery
        )
    }

    private var selectedCommitNode: GitCommitNode? {
        guard let selectedCommitOID else { return nil }
        if let detailCommit = selectedCommitDetail?.commit, detailCommit.oid == selectedCommitOID {
            return detailCommit
        }
        return commits.first(where: { $0.oid == selectedCommitOID })
    }

    public var body: some View {
        VStack(spacing: 0) {
            topControlsBar
            Divider()
            if let errorBanner {
                errorBannerView(errorBanner)
                Divider()
            }

            GeometryReader { geometry in
                let isWideSidebar = geometry.size.width >= 620
                let sidebarWidth: CGFloat = (showBranchSidebar && isWideSidebar)
                    ? min(250, max(210, geometry.size.width * 0.28))
                    : 0
                let contentWidth = max(0, geometry.size.width - (sidebarWidth > 0 ? sidebarWidth + 1 : 0))
                let isWideDetail = contentWidth >= 720
                let layoutResult = cachedGraphResult

                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        if showBranchSidebar && isWideSidebar {
                            branchSidebarPanel
                                .frame(width: sidebarWidth)
                            Divider()
                        }

                        mainContentArea(
                            layoutResult: layoutResult,
                            totalWidth: contentWidth,
                            totalHeight: geometry.size.height,
                            isWideDetail: isWideDetail
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    if showBranchSidebar && !isWideSidebar {
                        Color.black.opacity(0.28)
                            .onTapGesture {
                                showBranchSidebar = false
                            }
                            .zIndex(1)

                        branchSidebarPanel
                            .frame(width: min(250, max(210, geometry.size.width * 0.74)))
                            .frame(maxHeight: .infinity)
                            .background(Color(.systemBackground))
                            .shadow(color: .black.opacity(0.22), radius: 10, x: 3, y: 0)
                            .zIndex(2)
                    }
                }
            }
        }
        .background(Color(.systemBackground))
        .onAppear {
            if let paneID {
                stateStore?.register(paneID)
            }
        }
        .task {
            await performReload(resetPagination: true)
        }
        .onChange(of: workspacePath) { oldPath, newPath in
            guard oldPath != newPath else { return }
            jumpSearchTask?.cancel()
            jumpSearchTask = nil
            scrollTargetOID = nil
            refsSnapshot = nil
            commits = []
            hasMore = false
            nextSkip = 0
            headOID = nil
            scope = .allBranches
            selectedCommitOID = nil
            selectedParentIndex = 0
            selectedCommitDetail = nil
            collapsedDetailDiffPaths.removeAll()
            expandedBranchGroupIDs.removeAll()
            recomputeGraphCache()
            recomputeBranchTreeCache()
            Task { await performReload(resetPagination: true) }
        }
        .onChange(of: graphCacheKey) { _, _ in
            recomputeGraphCache()
        }
        .onChange(of: branchTreeBuildKey) { _, _ in
            recomputeBranchTreeCache()
        }
        .onChange(of: branchTreeFlattenKey) { _, _ in
            recomputeFlattenedBranchRowsCache()
        }
        .onChange(of: refreshTrigger) { _, _ in
            Task { await performReload(resetPagination: true) }
        }
        .onChange(of: isFocused) { _, newValue in
            if newValue && commits.isEmpty && !isLoading {
                Task { await performReload(resetPagination: true) }
            }
        }
        .onChange(of: scope) { _, _ in
            Task { await performReload(resetPagination: true) }
        }
        .onChange(of: sortMode) { _, _ in
            Task { await performReload(resetPagination: true) }
        }
        .onChange(of: persistedUIStateKey) { _, _ in
            persistState()
        }
        .onDisappear {
            jumpSearchTask?.cancel()
            jumpSearchTask = nil
            persistStateIfNotPruned()
        }
    }

    // MARK: - Top Toolbar & Search

    private var topControlsBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                branchSidebarToggleButton
                scopeMenuControl
                sortAndDisplayMenuControl
                jumpToRefMenuControl
                searchTextField
                    .frame(minWidth: 150, maxWidth: 240)
                Spacer(minLength: 4)
                refreshToolbarButton
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    branchSidebarToggleButton
                    scopeMenuControl
                    sortAndDisplayMenuControl
                    jumpToRefMenuControl
                    Spacer(minLength: 4)
                    refreshToolbarButton
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider()

                searchTextField
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .background(Color(.secondarySystemBackground))
        }
    }

    private var branchSidebarToggleButton: some View {
        PaneIconButton(
            systemImage: "sidebar.left",
            variant: showBranchSidebar ? .active : .standard,
            accessibilityLabel: showBranchSidebar ? "Hide Branch Tree" : "Show Branch Tree",
            accessibilityIdentifier: VibeArborAccessibilityID.GitHistory.branchSidebarToggle,
            help: "Toggle Branch & Tag Tree"
        ) {
            showBranchSidebar.toggle()
        }
    }

    private var scopeMenuControl: some View {
        Menu {
            Button {
                scope = .allBranches
            } label: {
                if scope == .allBranches {
                    Label("All Branches", systemImage: "checkmark")
                } else {
                    Text("All Branches")
                }
            }

            Button {
                scope = .currentBranch
            } label: {
                if scope == .currentBranch {
                    Label("Current Branch", systemImage: "checkmark")
                } else {
                    Text("Current Branch")
                }
            }

            let localRefs = (refsSnapshot?.refs ?? []).filter { $0.kind == .localBranch }
            let remoteRefs = (refsSnapshot?.refs ?? []).filter { $0.kind == .remoteBranch }
            let tagRefs = showTags ? (refsSnapshot?.refs ?? []).filter { $0.kind == .tag } : []

            if !localRefs.isEmpty {
                Divider()
                Section("Local Branches") {
                    ForEach(localRefs) { ref in
                        scopeMenuItem(for: ref)
                    }
                }
            }

            if !remoteRefs.isEmpty {
                Section("Remote Branches") {
                    ForEach(remoteRefs) { ref in
                        scopeMenuItem(for: ref)
                    }
                }
            }

            if !tagRefs.isEmpty {
                Section("Tags") {
                    ForEach(tagRefs) { ref in
                        scopeMenuItem(for: ref)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption.weight(.semibold))
                Text(scope.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
            )
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Commit Scope: \(scope.label)")
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.scopeMenu)
        .help("Filter Commit Scope")
    }

    private func scopeMenuItem(for ref: GitRefItem) -> some View {
        let targetScope = GitHistoryScope.ref(fullName: ref.fullName, displayName: ref.name)
        return Button {
            scope = targetScope
        } label: {
            if scope == targetScope {
                Label(ref.name, systemImage: "checkmark")
            } else {
                Text(ref.name)
            }
        }
    }

    private var sortAndDisplayMenuControl: some View {
        Menu {
            Section("Commit Order") {
                sortOrderButton(.topological, title: "Topological")
                sortOrderButton(.date, title: "By Date")
                sortOrderButton(.firstParent, title: "First Parent")
            }

            Divider()

            Section("Display") {
                Button {
                    showRefBadges.toggle()
                } label: {
                    if showRefBadges {
                        Label("Show Branch Labels", systemImage: "checkmark")
                    } else {
                        Text("Show Branch Labels")
                    }
                }

                Button {
                    showTags.toggle()
                } label: {
                    if showTags {
                        Label("Show Tags", systemImage: "checkmark")
                    } else {
                        Text("Show Tags")
                    }
                }
            }
        } label: {
            PaneIconMenuLabel(systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Sort and Display Options")
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.sortMenu)
        .help("Sort Order & Display Options")
    }

    private func sortOrderButton(_ mode: GitCommitSortMode, title: String) -> some View {
        Button {
            sortMode = mode
        } label: {
            if sortMode == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var jumpToRefMenuControl: some View {
        let jumpableRefs = (refsSnapshot?.refs ?? []).filter {
            $0.kind != .head && ($0.kind != .tag || showTags)
        }
        let hasHead = (refsSnapshot?.headOID ?? headOID) != nil

        return Menu {
            if let headTarget = refsSnapshot?.headOID ?? headOID {
                Button {
                    jumpToCommit(oid: headTarget, refForScopeIfMissing: nil)
                } label: {
                    Label("HEAD (\(String(headTarget.prefix(7))))", systemImage: "scope")
                }
            }

            if !jumpableRefs.isEmpty {
                Divider()
                ForEach(jumpableRefs) { ref in
                    Button {
                        jumpToCommit(oid: ref.targetOID, refForScopeIfMissing: ref)
                    } label: {
                        Label(
                            "\(ref.name) (\(ref.shortOID))",
                            systemImage: ref.kind == .tag ? "tag" : "arrow.triangle.branch"
                        )
                    }
                }
            }
        } label: {
            PaneIconMenuLabel(
                systemImage: "scope",
                isDisabled: !hasHead && jumpableRefs.isEmpty
            )
        }
        .menuIndicator(.hidden)
        .disabled(!hasHead && jumpableRefs.isEmpty)
        .accessibilityLabel("Jump to Reference")
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.jumpToRefButton)
        .help("Jump to Branch, Tag, or HEAD")
    }

    private var searchTextField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Search commits, author, SHA…", text: $searchQuery)
                .font(.caption)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.searchField)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Commit Search")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(.tertiarySystemFill))
        )
    }

    private var refreshToolbarButton: some View {
        PaneIconButton(
            systemImage: "arrow.clockwise",
            isBusy: isLoading,
            isDisabled: isLoading,
            accessibilityLabel: "Refresh Git History",
            accessibilityIdentifier: VibeArborAccessibilityID.GitHistory.refreshButton,
            help: "Refresh Git History"
        ) {
            Task { await performReload(resetPagination: true) }
        }
    }

    // MARK: - Branch Tree Sidebar

    private var branchSidebarPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Branches & Tags")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showBranchSidebar = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Branch Tree")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Filter refs…", text: $branchSearchQuery)
                    .font(.caption)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if !branchSearchQuery.isEmpty {
                    Button {
                        branchSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill).opacity(0.6))

            Divider()

            if cachedFlattenedBranchRows.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("No matching references")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(cachedFlattenedBranchRows) { row in
                            branchTreeRowView(row)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.branchSidebar)
    }

    private func branchTreeRowView(_ row: FlattenedBranchTreeRow) -> some View {
        let isCurrent = row.node.refItem?.isCurrent == true
        let isScoped = row.node.refItem.map {
            scope == .ref(fullName: $0.fullName, displayName: $0.name)
        } ?? false

        return Button {
            handleBranchTreeRowTap(row)
        } label: {
            HStack(spacing: 5) {
                if row.depth > 0 {
                    Color.clear
                        .frame(width: CGFloat(row.depth) * 12, height: 1)
                }

                if row.node.isGroup {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: groupIconName(for: row.node.id))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Color.clear.frame(width: 12)
                    Image(systemName: row.node.kind == .tag ? "tag" : "arrow.triangle.branch")
                        .font(.caption2)
                        .foregroundStyle(isCurrent ? Color.green : Color.secondary)
                }

                Text(row.node.displayName)
                    .font(.caption.weight((isCurrent || isScoped) ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.green : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if isCurrent {
                    Text("HEAD")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.green.opacity(0.18)))
                        .foregroundStyle(.green)
                } else if let shortOID = row.node.refItem?.shortOID {
                    Text(shortOID)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 32, alignment: .leading)
            .background(isScoped ? Color.accentColor.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.branchTreeRow(id: row.node.id))
        .contextMenu {
            if let ref = row.node.refItem {
                Button {
                    scope = .ref(fullName: ref.fullName, displayName: ref.name)
                } label: {
                    Label("Filter History to \(ref.name)", systemImage: "line.3.horizontal.decrease.circle")
                }

                Button {
                    jumpToCommit(oid: ref.targetOID, refForScopeIfMissing: ref)
                } label: {
                    Label("Jump to Commit \(ref.shortOID)", systemImage: "scope")
                }
            }
        }
    }

    private func groupIconName(for id: String) -> String {
        if id == GitBranchTreeBuilder.localGroupID {
            return "laptopcomputer"
        }
        if id.hasPrefix(GitBranchTreeBuilder.remotesGroupID) {
            return "network"
        }
        if id.hasPrefix(GitBranchTreeBuilder.tagsGroupID) {
            return "tag"
        }
        return "folder"
    }

    private func handleBranchTreeRowTap(_ row: FlattenedBranchTreeRow) {
        if row.node.isGroup {
            if expandedBranchGroupIDs.contains(row.node.id) {
                expandedBranchGroupIDs.remove(row.node.id)
            } else {
                expandedBranchGroupIDs.insert(row.node.id)
            }
            return
        }

        guard let ref = row.node.refItem else { return }
        if scope == .allBranches && commits.contains(where: { $0.oid == ref.targetOID }) {
            jumpToCommit(oid: ref.targetOID, refForScopeIfMissing: ref)
        } else {
            scope = .ref(fullName: ref.fullName, displayName: ref.name)
            selectCommit(oid: ref.targetOID)
        }
    }

    // MARK: - Main Content (Graph + Detail)

    @ViewBuilder
    private func mainContentArea(
        layoutResult: GitGraphLayoutResult,
        totalWidth: CGFloat,
        totalHeight: CGFloat,
        isWideDetail: Bool
    ) -> some View {
        let detailWidth: CGFloat = (isWideDetail && selectedCommitNode != nil)
            ? min(460, max(300, totalWidth * 0.44))
            : 0
        let effectiveListWidth = (isWideDetail && selectedCommitNode != nil)
            ? max(0, totalWidth - detailWidth - 1)
            : totalWidth

        if let selectedCommit = selectedCommitNode {
            if isWideDetail {
                HStack(spacing: 0) {
                    commitListSection(layoutResult: layoutResult, availableWidth: effectiveListWidth)
                        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    commitDetailInspector(for: selectedCommit)
                        .frame(width: detailWidth)
                        .frame(maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    commitListSection(layoutResult: layoutResult, availableWidth: totalWidth)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    commitDetailInspector(for: selectedCommit)
                        .frame(height: max(220, min(380, totalHeight * 0.48)))
                        .frame(maxWidth: .infinity)
                }
            }
        } else {
            commitListSection(layoutResult: layoutResult, availableWidth: totalWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func commitListSection(
        layoutResult: GitGraphLayoutResult,
        availableWidth: CGFloat
    ) -> some View {
        let metrics = graphMetrics(maxLanes: layoutResult.maxLanes)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !layoutResult.isFlatListMode {
                    Text("Graph")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: metrics.width, alignment: .leading)
                }
                Text(layoutResult.isFlatListMode ? "Matching Commits (\(layoutResult.rows.count))" : "Description")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if availableWidth >= 680 {
                    Text("Author · Date · SHA")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(.secondarySystemBackground).opacity(0.65))

            Divider()

            if layoutResult.rows.isEmpty && !isLoading {
                emptyStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(layoutResult.rows.enumerated()), id: \.element.id) { index, row in
                                commitRowView(
                                    row: row,
                                    graphWidth: metrics.width,
                                    laneSpacing: metrics.laneSpacing,
                                    isFlatListMode: layoutResult.isFlatListMode,
                                    isCompactRow: availableWidth < 680
                                )
                                .id(row.commit.oid)
                                .onAppear {
                                    if hasMore,
                                       !isLoadingMore,
                                       searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                       index >= max(0, layoutResult.rows.count - 5)
                                    {
                                        Task { await loadMoreCommits() }
                                    }
                                }

                                Divider()
                            }

                            if hasMore && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                HStack {
                                    Spacer()
                                    Button {
                                        Task { await loadMoreCommits() }
                                    } label: {
                                        if isLoadingMore {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Text("Load more commits")
                                                .font(.caption.weight(.semibold))
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(isLoadingMore)
                                    .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.loadMoreButton)
                                    Spacer()
                                }
                                .padding(.vertical, 10)
                            }
                        }
                    }
                    .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.commitList)
                    .onAppear {
                        tryScrollIfPresent(proxy: proxy)
                    }
                    .onChange(of: scrollTargetOID) { _, _ in
                        tryScrollIfPresent(proxy: proxy)
                    }
                    .onChange(of: cachedGraphResult) { _, _ in
                        tryScrollIfPresent(proxy: proxy)
                    }
                }
            }
        }
    }

    private func tryScrollIfPresent(proxy: ScrollViewProxy) {
        guard let target = scrollTargetOID,
              cachedGraphResult.rows.contains(where: { $0.commit.oid == target })
        else {
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            proxy.scrollTo(target, anchor: .center)
        }
        scrollTargetOID = nil
    }

    private func graphMetrics(maxLanes: Int) -> (width: CGFloat, laneSpacing: CGFloat) {
        let lanes = max(1, maxLanes)
        let maxGraphWidth: CGFloat = 140
        let horizontalPadding: CGFloat = 20
        let defaultSpacing: CGFloat = 14
        let neededWidth = CGFloat(lanes - 1) * defaultSpacing + horizontalPadding
        if neededWidth <= maxGraphWidth {
            return (neededWidth, defaultSpacing)
        }
        let clampedSpacing = max(6, (maxGraphWidth - horizontalPadding) / CGFloat(max(1, lanes - 1)))
        let totalWidth = CGFloat(lanes - 1) * clampedSpacing + horizontalPadding
        return (totalWidth, clampedSpacing)
    }

    private func commitRowView(
        row: GitGraphRow,
        graphWidth: CGFloat,
        laneSpacing: CGFloat,
        isFlatListMode: Bool,
        isCompactRow: Bool
    ) -> some View {
        let isSelected = selectedCommitOID == row.commit.oid
        let rowHeight: CGFloat = isCompactRow ? 54 : 38

        return Button {
            selectCommit(oid: row.commit.oid)
        } label: {
            HStack(spacing: 8) {
                if !isFlatListMode {
                    CommitGraphRowCanvas(row: row, laneSpacing: laneSpacing)
                        .frame(width: graphWidth, height: rowHeight)
                } else {
                    Circle()
                        .fill(CommitGraphPalette.color(at: row.colorIndex))
                        .frame(width: 8, height: 8)
                        .padding(.leading, 4)
                }

                if isCompactRow {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if showRefBadges && !row.commit.refs.isEmpty {
                                refBadgesRow(for: row.commit.refs)
                            }
                            Text(row.commit.subject)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        HStack(spacing: 6) {
                            Text(row.commit.authorName)
                                .lineLimit(1)
                            Text("·")
                            Text(Self.relativeDateString(from: row.commit.authorTimestamp))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(row.commit.shortOID)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    HStack(spacing: 8) {
                        if showRefBadges && !row.commit.refs.isEmpty {
                            refBadgesRow(for: row.commit.refs)
                        }
                        Text(row.commit.subject)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 8)

                        HStack(spacing: 6) {
                            Text(row.commit.authorName)
                                .lineLimit(1)
                            Text("·")
                            Text(Self.relativeDateString(from: row.commit.authorTimestamp))
                                .lineLimit(1)
                            Text(row.commit.shortOID)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color(.tertiarySystemFill))
                                )
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.vertical, 6)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: rowHeight, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.commitRow(shortOID: row.commit.shortOID))
    }

    @ViewBuilder
    private func refBadgesRow(for refs: [GitRefBadge]) -> some View {
        let visibleRefs = showTags ? refs : refs.filter { $0.kind != .tag }
        if !visibleRefs.isEmpty {
            HStack(spacing: 4) {
                ForEach(visibleRefs.prefix(3)) { badge in
                    refBadgePill(badge)
                }
                if visibleRefs.count > 3 {
                    Text("+\(visibleRefs.count - 3)")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color(.tertiarySystemFill)))
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
    }

    private func refBadgePill(_ badge: GitRefBadge) -> some View {
        let tint = Self.badgeTint(for: badge)
        let isTag = badge.kind == .tag
        return HStack(spacing: 3) {
            if isTag {
                Image(systemName: "tag")
                    .font(.system(size: 8, weight: .semibold))
            } else if badge.kind == .head {
                Image(systemName: "scope")
                    .font(.system(size: 8, weight: .semibold))
            }
            Text(badge.name)
                .font(.system(size: 10, weight: (badge.isCurrent || badge.kind == .head) ? .bold : .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(tint.opacity(isTag ? 0.10 : (badge.isCurrent ? 0.22 : 0.14)))
        )
        .overlay(
            Capsule()
                .stroke(tint.opacity(isTag ? 0.65 : 0.35), lineWidth: isTag ? 1 : 0.5)
        )
        .foregroundStyle(tint)
    }

    // MARK: - Commit Detail Inspector

    private func commitDetailInspector(for commit: GitCommitNode) -> some View {
        let detail = (selectedCommitDetail?.commit.oid == commit.oid) ? selectedCommitDetail : nil
        let files = detail?.files ?? []

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Commit \(commit.shortOID)")
                    .font(.caption.weight(.semibold).monospaced())
                    .lineLimit(1)

                Spacer()

                Button {
                    copySHA(commit.oid)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSHACopied ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                        Text(isSHACopied ? "Copied" : "Copy SHA")
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(.tertiarySystemFill))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.copySHAButton)

                Button {
                    detailGeneration &+= 1
                    isLoadingDetail = false
                    selectedCommitOID = nil
                    selectedCommitDetail = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Commit Detail")
                .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.detailCloseButton)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(commit.subject)
                            .font(.subheadline.weight(.semibold))
                            .textSelection(.enabled)

                        if !commit.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(commit.body)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }

                        if showRefBadges && !commit.refs.isEmpty {
                            refBadgesRow(for: commit.refs)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        detailMetadataRow(label: "SHA", value: commit.oid, monospaced: true)
                        detailMetadataRow(
                            label: "Author",
                            value: commit.authorEmail.isEmpty
                                ? commit.authorName
                                : "\(commit.authorName) <\(commit.authorEmail)>"
                        )
                        detailMetadataRow(
                            label: "Date",
                            value: "\(Self.formattedDateString(from: commit.authorTimestamp)) (\(Self.relativeDateString(from: commit.authorTimestamp)))"
                        )

                        if !commit.parentOIDs.isEmpty {
                            HStack(alignment: .center, spacing: 6) {
                                Text(commit.parentOIDs.count > 1 ? "Parents:" : "Parent:")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)

                                ForEach(Array(commit.parentOIDs.enumerated()), id: \.offset) { _, parentOID in
                                    let shortParent = String(parentOID.prefix(7))
                                    Button {
                                        jumpToCommit(oid: parentOID, refForScopeIfMissing: nil)
                                    } label: {
                                        Text(shortParent)
                                            .font(.caption2.monospaced())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .fill(Color.accentColor.opacity(0.14))
                                            )
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.parentButton(shortOID: shortParent))
                                }
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(.secondarySystemBackground))
                    )

                    if commit.parentOIDs.count > 1 {
                        HStack(spacing: 8) {
                            Text("Diff vs:")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            Picker("Parent", selection: $selectedParentIndex) {
                                ForEach(Array(commit.parentOIDs.enumerated()), id: \.offset) { idx, parentOID in
                                    Text("Parent \(idx + 1) (\(String(parentOID.prefix(7))))")
                                        .tag(idx)
                                }
                            }
                            .pickerStyle(.menu)
                            .onChange(of: selectedParentIndex) { _, newIndex in
                                Task { await loadCommitDetail(oid: commit.oid, parentIndex: newIndex) }
                            }
                        }
                    }

                    if detail?.truncated == true {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                            Text("Diff output truncated for a large commit.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.orange.opacity(0.12))
                        )
                    }

                    if isLoadingDetail && detail == nil {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading changed files…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else if let detail {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Changed Files (\(files.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            if files.isEmpty {
                                Text("No file diff entries in this commit.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(files) { entry in
                                    DiffFileCard(
                                        entry: entry,
                                        isCollapsed: collapsedDetailDiffPaths.contains(entry.path),
                                        onToggleCollapse: {
                                            if collapsedDetailDiffPaths.contains(entry.path) {
                                                collapsedDetailDiffPaths.remove(entry.path)
                                            } else {
                                                collapsedDetailDiffPaths.insert(entry.path)
                                            }
                                        },
                                        onRequestDiscard: nil,
                                        isDiscardDisabled: true,
                                        showDiscardButton: false
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.detailPanel)
    }

    private func detailMetadataRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("\(label):")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .caption2.monospaced() : .caption2)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    private var emptyStateView: some View {
        let isNoRepoSelection = errorBanner?.hasPrefix("No repository or worktree selected") == true
        let hasSearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 10) {
            Image(systemName: isNoRepoSelection ? "folder.badge.questionmark" : "clock.arrow.circlepath")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(
                isNoRepoSelection
                    ? "Select a repository or worktree from \"Repositories & Worktrees\" in the side panel"
                    : (hasSearch ? "No commits match \"\(searchQuery)\"" : "No commits found")
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.emptyState)
    }

    private func errorBannerView(_ text: String) -> some View {
        let isNoRepoSelection = text.hasPrefix("No repository or worktree selected")
        let tint: Color = isNoRepoSelection ? .blue : .red
        let icon = isNoRepoSelection ? "info.circle.fill" : "exclamationmark.triangle.fill"

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                errorBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.GitHistory.errorBanner)
    }

    // MARK: - Async Data Loading & Navigation

    private func performReload(resetPagination: Bool) async {
        loadGeneration &+= 1
        loadMoreGeneration &+= 1
        let generation = loadGeneration
        let detailGenBeforeReload = detailGeneration
        let targetPath = workspacePath
        let activeScope = scope
        let activeSort = sortMode
        isLoadingMore = false
        isLoading = true

        async let refsTask = onFetchRefs(targetPath)
        let query = GitHistoryQuery(
            refFilter: activeScope.refFilter,
            allRefs: activeScope.allRefs,
            sortMode: activeSort,
            skip: resetPagination ? 0 : nextSkip,
            limit: Self.pageSize
        )
        async let pageTask = onFetchLogGraph(targetPath, query)

        let (refsResult, pageResult) = await (refsTask, pageTask)
        guard loadGeneration == generation, workspacePath == targetPath else { return }

        switch refsResult {
        case let .success(snapshot):
            refsSnapshot = snapshot
            if expandedBranchGroupIDs.isEmpty {
                let tree = GitBranchTreeBuilder.buildTree(from: snapshot.refs, showTags: showTags)
                expandedBranchGroupIDs = GitBranchTreeBuilder.defaultExpandedGroupIDs(from: tree)
            }
        case .failure:
            break
        }

        switch pageResult {
        case let .success(page):
            let headChanged = (headOID != nil && page.headOID != headOID)
            if resetPagination || headChanged {
                commits = []
            }
            _ = appendUniqueCommits(page.commits)
            hasMore = page.hasMore
            nextSkip = page.nextSkip
            headOID = page.headOID ?? refsSnapshot?.headOID
            errorBanner = nil
        case let .failure(error):
            if resetPagination {
                commits = []
                hasMore = false
                nextSkip = 0
            }
            errorBanner = error.localizedDescription
        }

        recomputeBranchTreeCache()
        recomputeGraphCache()
        isLoading = false
        persistStateIfNotPruned()

        if let target = scrollTargetOID, !commits.contains(where: { $0.oid == target }) {
            if hasMore && activeScope == .allBranches {
                startJumpSearchLoop(for: target)
            } else if !hasMore {
                scrollTargetOID = nil
            }
        }

        if let selectedCommitOID, detailGeneration == detailGenBeforeReload {
            await loadCommitDetail(oid: selectedCommitOID, parentIndex: selectedParentIndex)
        }
    }

    private func loadMoreCommits() async {
        guard hasMore, !isLoading, !isLoadingMore else { return }
        loadMoreGeneration &+= 1
        let generation = loadGeneration
        let moreGen = loadMoreGeneration
        let targetPath = workspacePath
        let previousSkip = nextSkip
        isLoadingMore = true

        let query = GitHistoryQuery(
            refFilter: scope.refFilter,
            allRefs: scope.allRefs,
            sortMode: sortMode,
            skip: previousSkip,
            limit: Self.pageSize
        )
        let result = await onFetchLogGraph(targetPath, query)
        guard loadGeneration == generation,
              loadMoreGeneration == moreGen,
              workspacePath == targetPath
        else {
            return
        }

        switch result {
        case let .success(page):
            if let pageHead = page.headOID, let currentHead = headOID, pageHead != currentHead {
                isLoadingMore = false
                await performReload(resetPagination: true)
                return
            }
            let insertedCount = appendUniqueCommits(page.commits)
            if page.commits.isEmpty || insertedCount == 0 || page.nextSkip <= previousSkip {
                hasMore = false
            } else {
                hasMore = page.hasMore
            }
            nextSkip = page.nextSkip
            if let pageHead = page.headOID {
                headOID = pageHead
            }
            recomputeGraphCache()
        case let .failure(error):
            errorBanner = error.localizedDescription
        }

        isLoadingMore = false
        persistStateIfNotPruned()
    }

    @discardableResult
    private func appendUniqueCommits(_ incoming: [GitCommitNode]) -> Int {
        var existingOIDs = Set(commits.map(\.oid))
        var inserted = 0
        for commit in incoming where existingOIDs.insert(commit.oid).inserted {
            commits.append(commit)
            inserted += 1
        }
        return inserted
    }

    private func selectCommit(oid: String) {
        selectedCommitOID = oid
        selectedParentIndex = 0
        collapsedDetailDiffPaths.removeAll()
        if selectedCommitDetail?.commit.oid != oid {
            selectedCommitDetail = nil
        }
        Task { await loadCommitDetail(oid: oid, parentIndex: 0) }
    }

    private func loadCommitDetail(oid: String, parentIndex: Int) async {
        detailGeneration &+= 1
        let generation = detailGeneration
        let targetPath = workspacePath
        isLoadingDetail = true

        let result = await onFetchCommitDetail(targetPath, oid, parentIndex)
        guard detailGeneration == generation,
              workspacePath == targetPath,
              selectedCommitOID == oid
        else {
            return
        }

        switch result {
        case let .success(detail):
            selectedCommitDetail = detail
            collapsedDetailDiffPaths.formIntersection(Set(detail.files.map(\.path)))
        case let .failure(error):
            errorBanner = error.localizedDescription
        }
        isLoadingDetail = false
        persistStateIfNotPruned()
    }

    private func jumpToCommit(oid: String, refForScopeIfMissing: GitRefItem?) {
        jumpSearchTask?.cancel()
        jumpSearchTask = nil

        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        selectCommit(oid: oid)
        scrollTargetOID = oid

        if commits.contains(where: { $0.oid == oid }) {
            return
        }

        if let refForScopeIfMissing {
            let targetScope = GitHistoryScope.ref(
                fullName: refForScopeIfMissing.fullName,
                displayName: refForScopeIfMissing.name
            )
            if scope != targetScope {
                scope = targetScope
                return
            }
        } else if scope != .allBranches {
            scope = .allBranches
            return
        }

        if hasMore {
            startJumpSearchLoop(for: oid)
        } else {
            scrollTargetOID = nil
        }
    }

    private func startJumpSearchLoop(for oid: String) {
        jumpSearchTask?.cancel()
        jumpSearchTask = Task { @MainActor in
            for _ in 0..<5 {
                guard !Task.isCancelled,
                      scrollTargetOID == oid,
                      !commits.contains(where: { $0.oid == oid }),
                      hasMore
                else {
                    break
                }
                while isLoading || isLoadingMore {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                }
                guard !commits.contains(where: { $0.oid == oid }), hasMore else { break }
                await loadMoreCommits()
            }
            if !Task.isCancelled,
               scrollTargetOID == oid,
               !commits.contains(where: { $0.oid == oid })
            {
                scrollTargetOID = nil
            }
        }
    }

    private func recomputeGraphCache() {
        let base = GitGraphLayoutEngine.layout(commits: commits, headOID: headOID)
        cachedGraphResult = GitGraphLayoutEngine.filterRows(
            base,
            searchQuery: searchQuery,
            showTags: showTags
        )
    }

    private func recomputeBranchTreeCache() {
        cachedBranchTreeNodes = GitBranchTreeBuilder.buildTree(
            from: refsSnapshot?.refs ?? [],
            showTags: showTags
        )
        recomputeFlattenedBranchRowsCache()
    }

    private func recomputeFlattenedBranchRowsCache() {
        cachedFlattenedBranchRows = GitBranchTreeBuilder.flatten(
            nodes: cachedBranchTreeNodes,
            expandedIDs: expandedBranchGroupIDs,
            searchQuery: branchSearchQuery
        )
    }

    private func copySHA(_ sha: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = sha
        #endif
        copiedSHAToken &+= 1
        let token = copiedSHAToken
        isSHACopied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedSHAToken == token {
                isSHACopied = false
            }
        }
    }

    private func currentSavedState() -> GitHistoryPaneSavedState {
        GitHistoryPaneSavedState(
            workspacePath: workspacePath,
            refsSnapshot: refsSnapshot,
            commits: commits,
            hasMore: hasMore,
            nextSkip: nextSkip,
            headOID: headOID,
            scope: scope,
            sortMode: sortMode,
            showBranchSidebar: showBranchSidebar,
            showRefBadges: showRefBadges,
            showTags: showTags,
            expandedBranchGroupIDs: expandedBranchGroupIDs,
            searchQuery: searchQuery,
            selectedCommitOID: selectedCommitOID,
            selectedParentIndex: selectedParentIndex,
            selectedCommitDetail: selectedCommitDetail
        )
    }

    private func persistState() {
        guard let paneID, let stateStore else { return }
        stateStore.save(currentSavedState(), for: paneID)
    }

    private func persistStateIfNotPruned() {
        guard let paneID, let stateStore else { return }
        stateStore.saveIfNotPruned(currentSavedState(), for: paneID)
    }

    // MARK: - Formatting & Palette Helpers

    private static func badgeTint(for badge: GitRefBadge) -> Color {
        switch badge.kind {
        case .head:
            return .blue
        case .localBranch:
            return badge.isCurrent ? .green : .teal
        case .remoteBranch:
            let remotePrefix = badge.name.split(separator: "/", maxSplits: 1).first.map(String.init) ?? badge.name
            let hash = remotePrefix.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
            let remoteColors: [Color] = [.purple, .indigo, .cyan, .mint, .pink]
            return remoteColors[abs(hash) % remoteColors.count]
        case .tag:
            return .orange
        }
    }

    @MainActor
    private static func relativeDateString(from timestamp: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        return relativeDateFormatter.localizedString(for: date, relativeTo: Date())
    }

    @MainActor
    private static func formattedDateString(from timestamp: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        return absoluteDateFormatter.string(from: date)
    }
}

// MARK: - Graph Canvas & Palette

private enum CommitGraphPalette {
    private static let colors: [Color] = [
        Color(red: 0.16, green: 0.52, blue: 0.96),
        Color(red: 0.13, green: 0.70, blue: 0.42),
        Color(red: 0.93, green: 0.49, blue: 0.13),
        Color(red: 0.64, green: 0.36, blue: 0.92),
        Color(red: 0.89, green: 0.28, blue: 0.55),
        Color(red: 0.08, green: 0.68, blue: 0.72),
        Color(red: 0.38, green: 0.42, blue: 0.95),
        Color(red: 0.76, green: 0.54, blue: 0.18),
    ]

    static func color(at index: Int) -> Color {
        colors[abs(index) % colors.count]
    }
}

private struct CommitGraphRowCanvas: View {
    let row: GitGraphRow
    let laneSpacing: CGFloat

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            let strokeStyle = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)

            func xForLane(_ lane: Int) -> CGFloat {
                10 + CGFloat(lane) * laneSpacing
            }

            func drawHalfSegment(_ segment: GitGraphSegment, startY: CGFloat, endY: CGFloat) {
                let startX = xForLane(segment.fromLane)
                let endX = xForLane(segment.toLane)
                var path = Path()
                path.move(to: CGPoint(x: startX, y: startY))
                if segment.fromLane == segment.toLane {
                    path.addLine(to: CGPoint(x: endX, y: endY))
                } else {
                    let dy = endY - startY
                    path.addCurve(
                        to: CGPoint(x: endX, y: endY),
                        control1: CGPoint(x: startX, y: startY + dy * 0.55),
                        control2: CGPoint(x: endX, y: endY - dy * 0.55)
                    )
                }
                context.stroke(
                    path,
                    with: .color(CommitGraphPalette.color(at: segment.colorIndex)),
                    style: strokeStyle
                )
            }

            for segment in row.incomingSegments {
                drawHalfSegment(segment, startY: 0, endY: midY)
            }
            for segment in row.outgoingSegments {
                drawHalfSegment(segment, startY: midY, endY: size.height)
            }

            let cx = xForLane(row.lane)
            let nodeColor = CommitGraphPalette.color(at: row.colorIndex)

            if row.isHead {
                let outerRect = CGRect(x: cx - 6, y: midY - 6, width: 12, height: 12)
                context.fill(Path(ellipseIn: outerRect), with: .color(Color(.systemBackground)))
                context.stroke(Path(ellipseIn: outerRect), with: .color(nodeColor), style: StrokeStyle(lineWidth: 2))
                let innerRect = CGRect(x: cx - 3.2, y: midY - 3.2, width: 6.4, height: 6.4)
                context.fill(Path(ellipseIn: innerRect), with: .color(nodeColor))
            } else if row.isMerge {
                let squareRect = CGRect(x: cx - 4.5, y: midY - 4.5, width: 9, height: 9)
                let rounded = Path(roundedRect: squareRect, cornerRadius: 2.2)
                context.fill(rounded, with: .color(nodeColor))
                let innerRect = CGRect(x: cx - 1.8, y: midY - 1.8, width: 3.6, height: 3.6)
                context.fill(Path(ellipseIn: innerRect), with: .color(Color(.systemBackground)))
            } else {
                let haloRect = CGRect(x: cx - 5, y: midY - 5, width: 10, height: 10)
                context.fill(Path(ellipseIn: haloRect), with: .color(Color(.systemBackground)))
                let dotRect = CGRect(x: cx - 4, y: midY - 4, width: 8, height: 8)
                context.fill(Path(ellipseIn: dotRect), with: .color(nodeColor))
            }
        }
    }
}
