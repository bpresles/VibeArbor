import Foundation
import SwiftUI
import VibeArborContracts

/// Target metadata for confirming and executing a per-file discard action.
public struct ChangesDiscardTarget: Identifiable, Hashable, Sendable {
    public let path: String
    public let oldPath: String?
    public let isUntracked: Bool
    public let isNewlyAdded: Bool

    public var id: String { path }

    public init(
        path: String,
        oldPath: String? = nil,
        isUntracked: Bool,
        isNewlyAdded: Bool
    ) {
        self.path = path
        self.oldPath = oldPath
        self.isUntracked = isUntracked
        self.isNewlyAdded = isNewlyAdded
    }
}

/// Snapshot of a `ChangesPaneView`'s git status, diffs, filter/collapse state, commit message, and PR banner.
public struct ChangesPaneSavedState: Sendable {
    public var workspacePath: String
    public var status: GitRepoStatus?
    public var diffs: [GitDiffEntry]
    public var selectedFilePath: String?
    public var collapsedFilePaths: Set<String>
    public var commitMessage: String
    public var createdPullRequest: ForgePullRequest?

    public init(
        workspacePath: String,
        status: GitRepoStatus?,
        diffs: [GitDiffEntry],
        selectedFilePath: String?,
        collapsedFilePaths: Set<String>,
        commitMessage: String,
        createdPullRequest: ForgePullRequest?
    ) {
        self.workspacePath = workspacePath
        self.status = status
        self.diffs = diffs
        self.selectedFilePath = selectedFilePath
        self.collapsedFilePaths = collapsedFilePaths
        self.commitMessage = commitMessage
        self.createdPullRequest = createdPullRequest
    }
}

/// Retains `ChangesPaneView` state per pane across workspace switches.
@MainActor
public final class ChangesPaneStateStore {
    private var states: [UUID: ChangesPaneSavedState] = [:]
    private var activeRegisteredIDs: Set<UUID> = []
    private var prunedIDs: Set<UUID> = []

    public init() {}

    public func state(for paneID: UUID) -> ChangesPaneSavedState? {
        states[paneID]
    }

    public func register(_ paneID: UUID) {
        prunedIDs.remove(paneID)
        activeRegisteredIDs.insert(paneID)
    }

    public func save(_ state: ChangesPaneSavedState, for paneID: UUID) {
        prunedIDs.remove(paneID)
        states[paneID] = state
    }

    public func saveIfNotPruned(_ state: ChangesPaneSavedState, for paneID: UUID) {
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

/// Working-tree Git status, colored unified diff viewer, staging/commit/push actions,
/// and Pull/Merge Request creation sheet (strictly excluding graphical inter-worktree merge UI).
public struct ChangesPaneView: View {
    private struct PersistedUIStateKey: Equatable {
        let selectedFilePath: String?
        let collapsedFilePaths: Set<String>
        let commitMessage: String
        let createdPullRequest: ForgePullRequest?
    }

    private let paneID: UUID?
    private let stateStore: ChangesPaneStateStore?
    private let isReadOnly: Bool
    private let isFocused: Bool
    private let defaultBaseBranch: String
    private let workspacePath: String
    private let refreshTrigger: Int
    private let onRefresh: @Sendable () async -> (GitRepoStatus?, [GitDiffEntry], String?)
    private let onStageAll: @Sendable () async -> String?
    private let onCommit: @Sendable (_ message: String) async -> String?
    private let onPush: @Sendable () async -> String?
    private let onCreatePR: @Sendable (_ title: String, _ body: String, _ baseBranch: String) async -> Result<ForgePullRequest, Error>
    private let onDiscardFile: (@Sendable (_ path: String, _ oldPath: String?) async -> String?)?

    @State private var status: GitRepoStatus?
    @State private var diffs: [GitDiffEntry] = []
    @State private var selectedFilePath: String?
    @State private var collapsedFilePaths: Set<String> = []
    @State private var commitMessage: String = ""

    @State private var isBusy: Bool = false
    @State private var refreshGeneration: UInt64 = 0
    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var createdPullRequest: ForgePullRequest?
    @State private var pendingDiscardTarget: ChangesDiscardTarget?

    @State private var showCreatePRSheet: Bool = false
    @State private var prTitle: String = ""
    @State private var prBody: String = ""
    @State private var prBaseBranch: String = ""
    @State private var isCreatingPR: Bool = false
    @State private var prSheetError: String?
    @FocusState private var isCommitFieldFocused: Bool

    public init(
        paneID: UUID? = nil,
        stateStore: ChangesPaneStateStore? = nil,
        isReadOnly: Bool = false,
        isFocused: Bool = true,
        defaultBaseBranch: String = "main",
        workspacePath: String = "",
        refreshTrigger: Int = 0,
        onRefresh: @escaping @Sendable () async -> (GitRepoStatus?, [GitDiffEntry], String?),
        onStageAll: @escaping @Sendable () async -> String?,
        onCommit: @escaping @Sendable (_ message: String) async -> String?,
        onPush: @escaping @Sendable () async -> String?,
        onCreatePR: @escaping @Sendable (_ title: String, _ body: String, _ baseBranch: String) async -> Result<ForgePullRequest, Error>,
        onDiscardFile: (@Sendable (_ path: String, _ oldPath: String?) async -> String?)? = nil
    ) {
        self.paneID = paneID
        self.stateStore = stateStore
        self.isReadOnly = isReadOnly
        self.isFocused = isFocused
        self.defaultBaseBranch = defaultBaseBranch
        self.workspacePath = workspacePath
        self.refreshTrigger = refreshTrigger
        self.onRefresh = onRefresh
        self.onStageAll = onStageAll
        self.onCommit = onCommit
        self.onPush = onPush
        self.onCreatePR = onCreatePR
        self.onDiscardFile = onDiscardFile
        self._prBaseBranch = State(initialValue: defaultBaseBranch)

        if let paneID,
           let saved = stateStore?.state(for: paneID),
           saved.workspacePath == workspacePath
        {
            self._status = State(initialValue: saved.status)
            self._diffs = State(initialValue: saved.diffs)
            self._selectedFilePath = State(initialValue: saved.selectedFilePath)
            self._collapsedFilePaths = State(initialValue: saved.collapsedFilePaths)
            self._commitMessage = State(initialValue: saved.commitMessage)
            self._createdPullRequest = State(initialValue: saved.createdPullRequest)
        }
    }

    private var persistedUIStateKey: PersistedUIStateKey {
        PersistedUIStateKey(
            selectedFilePath: selectedFilePath,
            collapsedFilePaths: collapsedFilePaths,
            commitMessage: commitMessage,
            createdPullRequest: createdPullRequest
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            Divider()

            if isReadOnly {
                readOnlyNoticeBanner
                Divider()
            }

            if let errorBanner {
                let isNoRepoSelection = errorBanner.hasPrefix("No repository or worktree selected")
                bannerView(
                    text: errorBanner,
                    tint: isNoRepoSelection ? .blue : .red,
                    icon: isNoRepoSelection ? "info.circle.fill" : "exclamationmark.triangle.fill"
                ) {
                    self.errorBanner = nil
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(VibeArborAccessibilityID.Changes.errorBanner)
                Divider()
            } else if let statusBanner {
                bannerView(text: statusBanner, tint: .green, icon: "checkmark.circle.fill") {
                    self.statusBanner = nil
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(VibeArborAccessibilityID.Changes.statusBanner)
                Divider()
            }

            if let createdPullRequest {
                createdPRBanner(createdPullRequest)
                Divider()
            }

            GeometryReader { geometry in
                if geometry.size.width >= 620 {
                    HStack(spacing: 0) {
                        fileListPane
                            .frame(width: min(280, max(210, geometry.size.width * 0.3)))
                        Divider()
                        VStack(spacing: 0) {
                            wideDiffHeaderBar
                            Divider()
                            diffDetailPane
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        compactFilePicker
                        Divider()
                        diffDetailPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            Divider()
            commitAndGitActionBar
        }
        .background(Color(.systemBackground))
        .onAppear {
            if let paneID {
                stateStore?.register(paneID)
            }
        }
        .task {
            await performRefresh()
        }
        .onChange(of: isFocused) { _, newValue in
            if !newValue {
                isCommitFieldFocused = false
            } else if !isBusy {
                Task { await performRefresh() }
            }
        }
        .onChange(of: workspacePath) { oldPath, newPath in
            guard oldPath != newPath else { return }
            selectedFilePath = nil
            collapsedFilePaths.removeAll()
            persistState()
            Task { await performRefresh() }
        }
        .onChange(of: refreshTrigger) { _, _ in
            Task { await performRefresh() }
        }
        .onChange(of: persistedUIStateKey) { _, _ in
            persistState()
        }
        .onDisappear {
            persistStateIfNotPruned()
        }
        .sheet(isPresented: $showCreatePRSheet) {
            createPRSheet
        }
        .alert(
            "Discard Changes?",
            isPresented: Binding(
                get: { pendingDiscardTarget != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingDiscardTarget = nil
                    }
                }
            ),
            presenting: pendingDiscardTarget
        ) { target in
            Button("Discard", role: .destructive) {
                pendingDiscardTarget = nil
                Task { await performDiscardFile(target) }
            }
            Button("Cancel", role: .cancel) {
                pendingDiscardTarget = nil
            }
        } message: { target in
            Text(discardConfirmationMessage(for: target))
        }
    }

    // MARK: - Header Toolbar

    private var headerToolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(.secondary)

            if let status {
                Text(status.isDetached ? "HEAD detached" : status.branch)
                    .font(.subheadline.weight(.semibold).monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let oid = status.headOID, !oid.isEmpty {
                    Text(String(oid.prefix(7)))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            } else {
                Text("Changes")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }

            let changeCount = status?.changes.count ?? diffs.count
            Text("\(changeCount) changed")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color(.tertiarySystemBackground))
                )
                .foregroundStyle(.secondary)
                .fixedSize()

            Spacer(minLength: 4)

            PaneIconButton(
                systemImage: "arrow.clockwise",
                isBusy: isBusy,
                isDisabled: isBusy,
                accessibilityLabel: "Refresh Changes",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.refreshButton,
                help: "Refresh Changes"
            ) {
                Task { await performRefresh() }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private var readOnlyNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            Text("Read & Export Only — Git status and unified diffs remain viewable; stage, discard, commit, push, and PR creation are disabled.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.1))
    }

    // MARK: - File List & Picker

    private var allFilePaths: [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for change in status?.changes ?? [] where seen.insert(change.path).inserted {
            paths.append(change.path)
        }
        for diff in diffs where seen.insert(diff.path).inserted {
            paths.append(diff.path)
        }
        return paths
    }

    private var filteredDiffs: [GitDiffEntry] {
        guard let selectedFilePath else { return diffs }
        return diffs.filter { $0.path == selectedFilePath }
    }

    private var visibleDiffPaths: [String] {
        filteredDiffs.map(\.path)
    }

    private var hasAnyCollapsedVisibleDiff: Bool {
        filteredDiffs.contains { collapsedFilePaths.contains($0.path) }
    }

    private var allVisibleDiffsCollapsed: Bool {
        !filteredDiffs.isEmpty && filteredDiffs.allSatisfy { collapsedFilePaths.contains($0.path) }
    }

    private var diffFoldButtons: some View {
        HStack(spacing: 6) {
            PaneIconButton(
                systemImage: "rectangle.expand.vertical",
                isDisabled: filteredDiffs.isEmpty || !hasAnyCollapsedVisibleDiff,
                accessibilityLabel: "Expand All Files",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.expandAllButton,
                help: "Expand All"
            ) {
                collapsedFilePaths.subtract(visibleDiffPaths)
            }

            PaneIconButton(
                systemImage: "rectangle.compress.vertical",
                isDisabled: filteredDiffs.isEmpty || allVisibleDiffsCollapsed,
                accessibilityLabel: "Collapse All Files",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.collapseAllButton,
                help: "Collapse All"
            ) {
                collapsedFilePaths.formUnion(visibleDiffPaths)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Changes.expandCollapseAllButton)
    }

    private var wideDiffHeaderBar: some View {
        HStack(spacing: 8) {
            Text(selectedFilePath ?? "Diffs (\(filteredDiffs.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer()
            diffFoldButtons
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .frame(minHeight: 32)
        .background(Color(.secondarySystemBackground))
    }

    private var fileListPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Changed Files")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if selectedFilePath != nil {
                    Button("Show All") {
                        selectedFilePath = nil
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            Divider()

            if allFilePaths.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Working tree clean")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Button {
                        selectedFilePath = nil
                    } label: {
                        HStack {
                            Label("All Changed Files", systemImage: "doc.on.doc")
                                .font(.caption.weight(selectedFilePath == nil ? .semibold : .regular))
                            Spacer()
                            Text("\(diffs.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(selectedFilePath == nil ? Color.accentColor.opacity(0.12) : Color.clear)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Changes.allFilesButton)

                    ForEach(allFilePaths, id: \.self) { path in
                        let change = status?.changes.first(where: { $0.path == path })
                        let diff = diffs.first(where: { $0.path == path })
                        Button {
                            selectedFilePath = path
                        } label: {
                            HStack(spacing: 6) {
                                if let change {
                                    statusBadge(for: change)
                                }
                                Text(path)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer()
                                if let diff {
                                    HStack(spacing: 4) {
                                        Text("+\(diff.additions)")
                                            .foregroundStyle(.green)
                                        Text("-\(diff.deletions)")
                                            .foregroundStyle(.red)
                                    }
                                    .font(.caption2.monospacedDigit())
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Changes.fileRow(path: path))
                        .listRowBackground(selectedFilePath == path ? Color.accentColor.opacity(0.12) : Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if canDiscardFiles {
                                Button(role: .destructive) {
                                    pendingDiscardTarget = makeDiscardTarget(for: path, diff: diff)
                                } label: {
                                    Label("Discard", systemImage: "arrow.uturn.backward")
                                }
                            }
                        }
                        .contextMenu {
                            if canDiscardFiles {
                                Button(role: .destructive) {
                                    pendingDiscardTarget = makeDiscardTarget(for: path, diff: diff)
                                } label: {
                                    Label("Discard Changes", systemImage: "arrow.uturn.backward")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .background(Color(.systemBackground))
    }

    private var compactFilePicker: some View {
        HStack(spacing: 6) {
            Text("Filter:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()

            Menu {
                Button {
                    selectedFilePath = nil
                } label: {
                    if selectedFilePath == nil {
                        Label("All Files (\(diffs.count))", systemImage: "checkmark")
                    } else {
                        Text("All Files (\(diffs.count))")
                    }
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Changes.allFilesButton)

                ForEach(allFilePaths, id: \.self) { path in
                    Button {
                        selectedFilePath = path
                    } label: {
                        if selectedFilePath == path {
                            Label(path, systemImage: "checkmark")
                        } else {
                            Text(path)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(selectedFilePath ?? "All Files (\(diffs.count))")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(Color.accentColor)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .layoutPriority(1)
            .accessibilityIdentifier(VibeArborAccessibilityID.Changes.fileFilterMenu)

            Spacer(minLength: 4)
            diffFoldButtons
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(.secondarySystemBackground))
    }

    private func statusBadge(for change: GitFileChange) -> some View {
        let (code, color): (String, Color) = switch change.status {
        case .added: ("A", .green)
        case .modified: ("M", .orange)
        case .deleted: ("D", .red)
        case .renamed: ("R", .blue)
        case .untracked: ("?", .teal)
        case .conflicted: ("!", .purple)
        }
        return HStack(spacing: 2) {
            Text(code)
                .font(.caption2.weight(.bold).monospaced())
                .foregroundStyle(color)
            if change.staged {
                Circle()
                    .fill(Color.green)
                    .frame(width: 5, height: 5)
            }
        }
    }

    // MARK: - Unified Diff Viewer

    private var diffDetailPane: some View {
        ScrollView {
            if filteredDiffs.isEmpty {
                VStack(spacing: 10) {
                    let isNoRepoSelection =
                        status == nil && (errorBanner?.hasPrefix("No repository or worktree selected") == true)
                    Image(systemName: isNoRepoSelection ? "folder.badge.questionmark" : "text.alignleft")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(
                        isNoRepoSelection
                            ? "Select a repository or worktree from \"Repositories & Worktrees\" in the side panel"
                            : (allFilePaths.isEmpty ? "No uncommitted changes" : "No unified diff patch for selection")
                    )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 220)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(VibeArborAccessibilityID.Changes.emptyState)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(filteredDiffs) { entry in
                        DiffFileCard(
                            entry: entry,
                            isCollapsed: collapsedFilePaths.contains(entry.path),
                            onToggleCollapse: {
                                if collapsedFilePaths.contains(entry.path) {
                                    collapsedFilePaths.remove(entry.path)
                                } else {
                                    collapsedFilePaths.insert(entry.path)
                                }
                            },
                            onRequestDiscard: (onDiscardFile != nil && !isReadOnly) ? {
                                pendingDiscardTarget = makeDiscardTarget(for: entry.path, diff: entry)
                            } : nil,
                            isDiscardDisabled: !canDiscardFiles
                        )
                    }
                }
                .padding(10)
            }
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Commit & Git Actions

    private var commitAndGitActionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                commitMessageField
                    .frame(minWidth: 220, maxWidth: .infinity)
                gitActionButtonsRow
            }

            VStack(spacing: 8) {
                commitMessageField
                    .frame(maxWidth: .infinity)
                HStack {
                    Spacer(minLength: 0)
                    gitActionButtonsRow
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private var commitMessageField: some View {
        TextField("Commit message...", text: $commitMessage)
            .textFieldStyle(.roundedBorder)
            .focused($isCommitFieldFocused)
            .disabled(isReadOnly || isBusy)
            .accessibilityIdentifier(VibeArborAccessibilityID.Changes.commitMessageField)
    }

    private var gitActionButtonsRow: some View {
        let canCommit = !isReadOnly && !isBusy && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 6) {
            PaneIconButton(
                systemImage: "plus.circle",
                isDisabled: isReadOnly || isBusy,
                accessibilityLabel: "Stage All",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.stageAllButton,
                help: "Stage All Changes"
            ) {
                Task { await performStageAll() }
            }

            PaneIconButton(
                systemImage: "checkmark",
                variant: canCommit ? .prominent : .standard,
                isDisabled: !canCommit,
                accessibilityLabel: "Commit",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.commitButton,
                help: "Commit Staged Changes"
            ) {
                Task { await performCommit() }
            }

            PaneIconButton(
                systemImage: "arrow.up.circle",
                isDisabled: isReadOnly || isBusy,
                accessibilityLabel: "Push",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.pushButton,
                help: "Push to Remote"
            ) {
                Task { await performPush() }
            }

            PaneIconButton(
                systemImage: "arrow.triangle.pull",
                isDisabled: isReadOnly || isBusy,
                accessibilityLabel: "Create Pull Request",
                accessibilityIdentifier: VibeArborAccessibilityID.Changes.createPRButton,
                help: "Create Pull Request"
            ) {
                if prTitle.isEmpty {
                    let firstLine = commitMessage
                        .split(separator: "\n", maxSplits: 1)
                        .first
                        .map(String.init) ?? ""
                    prTitle = firstLine
                }
                if prBaseBranch.isEmpty {
                    prBaseBranch = defaultBaseBranch
                }
                prSheetError = nil
                showCreatePRSheet = true
            }
        }
        .fixedSize()
    }

    // MARK: - Create PR Sheet

    private var createPRSheet: some View {
        NavigationStack {
            Form {
                Section("Pull Request Details") {
                    TextField("Title", text: $prTitle)
                    TextField("Base branch (e.g. main)", text: $prBaseBranch)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("Description") {
                    TextEditor(text: $prBody)
                        .frame(minHeight: 110)
                }

                if let prSheetError {
                    Section {
                        Label(prSheetError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Create Pull Request")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showCreatePRSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submitCreatePR() }
                    } label: {
                        if isCreatingPR {
                            ProgressView()
                        } else {
                            Text("Create PR")
                        }
                    }
                    .disabled(
                        isReadOnly
                            || isCreatingPR
                            || prTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || prBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
    }

    private func createdPRBanner(_ pr: ForgePullRequest) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Text("PR #\(pr.number): \(pr.title) (\(pr.sourceBranch) -> \(pr.targetBranch))")
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer()
            if let url = URL(string: pr.webURL) {
                Link("Open", destination: url)
                    .font(.caption.weight(.semibold))
            }
            Button {
                createdPullRequest = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.green.opacity(0.1))
    }

    private func bannerView(
        text: String,
        tint: Color,
        icon: String,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                onDismiss()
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
    }

    // MARK: - Async Action Drivers

    private func performRefresh() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isBusy = true
        let (newStatus, newDiffs, error) = await onRefresh()
        guard refreshGeneration == generation else { return }
        status = newStatus
        diffs = newDiffs
        collapsedFilePaths.formIntersection(Set(newDiffs.map(\.path)))
        if let selectedFilePath, !allFilePaths.contains(selectedFilePath) {
            self.selectedFilePath = nil
        }
        if let error, !error.isEmpty {
            errorBanner = error
        } else {
            errorBanner = nil
        }
        isBusy = false
        persistStateIfNotPruned()
    }

    private func currentSavedState() -> ChangesPaneSavedState {
        ChangesPaneSavedState(
            workspacePath: workspacePath,
            status: status,
            diffs: diffs,
            selectedFilePath: selectedFilePath,
            collapsedFilePaths: collapsedFilePaths,
            commitMessage: commitMessage,
            createdPullRequest: createdPullRequest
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

    private func performStageAll() async {
        guard !isReadOnly else { return }
        isBusy = true
        if let error = await onStageAll() {
            errorBanner = error
            isBusy = false
            return
        }
        statusBanner = "Staged all changes"
        isBusy = false
        await performRefresh()
    }

    private func performCommit() async {
        guard !isReadOnly else { return }
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isBusy = true
        if let error = await onCommit(trimmed) {
            errorBanner = error
            isBusy = false
            return
        }
        commitMessage = ""
        statusBanner = "Committed changes"
        isBusy = false
        await performRefresh()
    }

    private var canDiscardFiles: Bool {
        onDiscardFile != nil && !isReadOnly && !isBusy
    }

    private func makeDiscardTarget(for path: String, diff: GitDiffEntry? = nil) -> ChangesDiscardTarget {
        let matchingChanges = (status?.changes ?? []).filter { $0.path == path }
        let resolvedDiff = diff ?? diffs.first(where: { $0.path == path })
        let isUntracked = !matchingChanges.isEmpty && matchingChanges.allSatisfy {
            $0.status == .untracked && !$0.staged
        }
        let isNewlyAdded = (status?.headOID == nil && !matchingChanges.isEmpty)
            || matchingChanges.contains { $0.staged && $0.status == .added }
        return ChangesDiscardTarget(
            path: path,
            oldPath: resolvedDiff?.oldPath,
            isUntracked: isUntracked,
            isNewlyAdded: isNewlyAdded
        )
    }

    private func discardConfirmationMessage(for target: ChangesDiscardTarget) -> String {
        if target.isUntracked || target.isNewlyAdded {
            return "Permanently delete \"\(target.path)\"? This file is not tracked in HEAD and cannot be recovered."
        }
        if let oldPath = target.oldPath, oldPath != target.path {
            return "Revert \"\(oldPath) -> \(target.path)\" to HEAD? All uncommitted changes to this file will be lost."
        }
        return "Revert \"\(target.path)\" to HEAD? All uncommitted changes to this file will be lost."
    }

    private func performDiscardFile(_ target: ChangesDiscardTarget) async {
        guard !isReadOnly, let onDiscardFile, !isBusy else { return }
        isBusy = true
        if let error = await onDiscardFile(target.path, target.oldPath) {
            errorBanner = error
            isBusy = false
            return
        }
        errorBanner = nil
        statusBanner = "Discarded changes in \(target.path)"
        isBusy = false
        await performRefresh()
    }

    private func performPush() async {
        guard !isReadOnly else { return }
        isBusy = true
        defer { isBusy = false }
        if let error = await onPush() {
            errorBanner = error
            return
        }
        errorBanner = nil
        statusBanner = "Pushed to remote"
    }

    private func submitCreatePR() async {
        guard !isReadOnly else { return }
        let title = prTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = prBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !base.isEmpty else { return }

        isCreatingPR = true
        defer { isCreatingPR = false }

        let result = await onCreatePR(title, prBody, base)
        switch result {
        case let .success(pr):
            createdPullRequest = pr
            prSheetError = nil
            showCreatePRSheet = false
            statusBanner = "Created PR #\(pr.number)"
        case let .failure(error):
            prSheetError = error.localizedDescription
        }
    }
}

// MARK: - Unified Diff File Card

private struct DiffFileCard: View {
    let entry: GitDiffEntry
    let isCollapsed: Bool
    let onToggleCollapse: () -> Void
    let onRequestDiscard: (() -> Void)?
    let isDiscardDisabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onToggleCollapse) {
                    HStack(spacing: 8) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Image(systemName: "doc.plaintext")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let oldPath = entry.oldPath, oldPath != entry.path {
                            Text("\(oldPath) -> \(entry.path)")
                                .font(.caption.weight(.semibold).monospaced())
                                .lineLimit(1)
                        } else {
                            Text(entry.path)
                                .font(.caption.weight(.semibold).monospaced())
                                .lineLimit(1)
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            Text("+\(entry.additions)")
                                .foregroundStyle(.green)
                            Text("-\(entry.deletions)")
                                .foregroundStyle(.red)
                        }
                        .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed ? "Expand \(entry.path)" : "Collapse \(entry.path)")
                .accessibilityHint("Toggles unified diff visibility")

                if let onRequestDiscard {
                    Button(action: onRequestDiscard) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDiscardDisabled)
                    .help("Discard Changes")
                    .accessibilityLabel("Discard changes in \(entry.path)")
                    .accessibilityIdentifier(VibeArborAccessibilityID.Changes.discardButton(path: entry.path))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            if !isCollapsed {
                Divider()

                ScrollView(.horizontal, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let lines = entry.patch.split(separator: "\n", omittingEmptySubsequences: false)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                            let line = String(rawLine)
                            let style = DiffLineStyle.classify(line)
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 12, weight: style.isBold ? .semibold : .regular, design: .monospaced))
                                .foregroundStyle(style.foregroundColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(style.backgroundColor)
                        }
                    }
                    .frame(minWidth: 420, alignment: .leading)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(.separator), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Changes.diffCard(path: entry.path))
    }
}

private struct DiffLineStyle {
    let foregroundColor: Color
    let backgroundColor: Color
    let isBold: Bool

    static func classify(_ line: String) -> DiffLineStyle {
        if line.hasPrefix("@@") {
            return DiffLineStyle(
                foregroundColor: .cyan,
                backgroundColor: Color.blue.opacity(0.11),
                isBold: true
            )
        }
        if line.hasPrefix("+++")
            || line.hasPrefix("---")
            || line.hasPrefix("diff ")
            || line.hasPrefix("index ")
            || line.hasPrefix("new file mode ")
            || line.hasPrefix("deleted file mode ")
        {
            return DiffLineStyle(
                foregroundColor: .secondary,
                backgroundColor: Color(.tertiarySystemBackground).opacity(0.5),
                isBold: true
            )
        }
        if line.hasPrefix("+") {
            return DiffLineStyle(
                foregroundColor: .green,
                backgroundColor: Color.green.opacity(0.13),
                isBold: false
            )
        }
        if line.hasPrefix("-") {
            return DiffLineStyle(
                foregroundColor: .red,
                backgroundColor: Color.red.opacity(0.13),
                isBold: false
            )
        }
        return DiffLineStyle(
            foregroundColor: .primary,
            backgroundColor: .clear,
            isBold: false
        )
    }
}
