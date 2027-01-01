import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Sort order for repositories displayed in `WorkspacesSidebarView`.
public enum WorkspaceSortOrder: String, CaseIterable, Identifiable, Sendable {
    case nameAsc
    case mostWorktrees
    case nameDesc

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nameAsc: "Name (A–Z)"
        case .mostWorktrees: "Most Worktrees"
        case .nameDesc: "Name (Z–A)"
        }
    }
}

/// Visual activity state for a repository or worktree status dot.
public enum WorkspaceIndicatorState: Sendable, Equatable {
    case idle
    case running
    case waitingPermission
}

/// Discovered repository and its associated worktrees displayed in `WorkspacesSidebarView`.
public struct WorkspaceRepositoryItem: Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let worktrees: [GitWorktreeInfo]

    public init(name: String, path: String, worktrees: [GitWorktreeInfo]) {
        self.name = name
        self.path = path
        self.worktrees = worktrees
    }
}

private struct NewWorktreeSheetTarget: Identifiable {
    let id = UUID()
    let initialRepositoryPath: String?
}

private struct CheckoutPRSheetTarget: Identifiable {
    let id = UUID()
    let initialRepositoryPath: String?
}

/// Paradev Desktop-inspired Projects & Worktrees sidebar with touch-friendly `>= 44 pt` targets.
public struct WorkspacesSidebarView: View {
    private let appGroupContainer: AppGroupContainer
    private let forgeAccountStore: ForgeAccountStore
    private let sshKeyManager: SSHKeyManager
    private let githubClient: GitHubForgeClient
    private let gitlabClient: GitLabForgeClient

    @Binding private var selectedWorkspacePath: String
    public let isReadOnly: Bool
    private let cloneRequestTrigger: Int
    private let newWorktreeRequestTrigger: Int
    private let statusProvider: (@MainActor (String) -> WorkspaceIndicatorState)?
    private let onOpenRightSidebarPane: (@MainActor (PaneKind, String) -> Void)?
    private let onExportWorkspace: (@MainActor (String) -> Void)?
    private let onFetchWorktrees: @Sendable (_ repoPath: String) async -> [GitWorktreeInfo]
    private let onFetchBranches: @Sendable (_ repoPath: String) async -> [GitBranchOption]
    private let onCloneRepository: @Sendable (
        _ cloneURL: String,
        _ destinationName: String,
        _ account: ForgeAccount?,
        _ sshKey: SSHKeyMetadata?
    ) async throws -> Void
    private let onCreateWorktree: @Sendable (
        _ repoPath: String,
        _ branch: String,
        _ worktreeName: String,
        _ createBranch: Bool
    ) async throws -> Void
    private let onCheckoutPRAsWorktree: @Sendable (
        _ repoPath: String,
        _ pullRequest: ForgePullRequest,
        _ account: ForgeAccount?
    ) async throws -> Void

    @State private var repositories: [WorkspaceRepositoryItem] = []
    @State private var accounts: [ForgeAccount] = []
    @State private var sshKeys: [SSHKeyMetadata] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    @State private var isSearching = false
    @State private var searchQuery = ""
    @State private var sortOrder: WorkspaceSortOrder = .nameAsc
    @State private var expandedRepoPaths: Set<String> = []
    @State private var knownRepoPaths: Set<String> = []

    @State private var isShowingCloneSheet = false
    @State private var newWorktreeTarget: NewWorktreeSheetTarget?
    @State private var checkoutPRTarget: CheckoutPRSheetTarget?

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        forgeAccountStore: ForgeAccountStore = ForgeAccountStore(),
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        githubClient: GitHubForgeClient = GitHubForgeClient(),
        gitlabClient: GitLabForgeClient = GitLabForgeClient(),
        selectedWorkspacePath: Binding<String>,
        isReadOnly: Bool = false,
        cloneRequestTrigger: Int = 0,
        newWorktreeRequestTrigger: Int = 0,
        statusProvider: (@MainActor (String) -> WorkspaceIndicatorState)? = nil,
        onOpenRightSidebarPane: (@MainActor (PaneKind, String) -> Void)? = nil,
        onExportWorkspace: (@MainActor (String) -> Void)? = nil,
        onFetchWorktrees: @escaping @Sendable (_ repoPath: String) async -> [GitWorktreeInfo] = { _ in [] },
        onFetchBranches: @escaping @Sendable (_ repoPath: String) async -> [GitBranchOption] = { _ in [] },
        onCloneRepository: @escaping @Sendable (
            _ cloneURL: String,
            _ destinationName: String,
            _ account: ForgeAccount?,
            _ sshKey: SSHKeyMetadata?
        ) async throws -> Void = { _, _, _, _ in },
        onCreateWorktree: @escaping @Sendable (
            _ repoPath: String,
            _ branch: String,
            _ worktreeName: String,
            _ createBranch: Bool
        ) async throws -> Void = { _, _, _, _ in },
        onCheckoutPRAsWorktree: @escaping @Sendable (
            _ repoPath: String,
            _ pullRequest: ForgePullRequest,
            _ account: ForgeAccount?
        ) async throws -> Void = { _, _, _ in }
    ) {
        self.appGroupContainer = appGroupContainer
        self.forgeAccountStore = forgeAccountStore
        self.sshKeyManager = sshKeyManager
        self.githubClient = githubClient
        self.gitlabClient = gitlabClient
        self._selectedWorkspacePath = selectedWorkspacePath
        self.isReadOnly = isReadOnly
        self.cloneRequestTrigger = cloneRequestTrigger
        self.newWorktreeRequestTrigger = newWorktreeRequestTrigger
        self.statusProvider = statusProvider
        self.onOpenRightSidebarPane = onOpenRightSidebarPane
        self.onExportWorkspace = onExportWorkspace
        self.onFetchWorktrees = onFetchWorktrees
        self.onFetchBranches = onFetchBranches
        self.onCloneRepository = onCloneRepository
        self.onCreateWorktree = onCreateWorktree
        self.onCheckoutPRAsWorktree = onCheckoutPRAsWorktree
    }

    /// Returns `true` only for user repository directories (excluding empty names, dotfiles, and `.noindex` bundles).
    public nonisolated static func shouldIncludeRepositoryDirectory(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix(".") { return false }
        if trimmed.lowercased().hasSuffix(".noindex") { return false }
        return true
    }

    /// Filters `repositories` by name/branch query and sorts them using `sortOrder`.
    public nonisolated static func filterAndSort(
        _ repositories: [WorkspaceRepositoryItem],
        query: String,
        sortOrder: WorkspaceSortOrder
    ) -> [WorkspaceRepositoryItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [WorkspaceRepositoryItem]
        if trimmed.isEmpty {
            filtered = repositories
        } else {
            filtered = repositories.compactMap { repo in
                if repo.name.localizedCaseInsensitiveContains(trimmed) {
                    return repo
                }
                let matchingWorktrees = repo.worktrees.filter { wt in
                    wt.name.localizedCaseInsensitiveContains(trimmed)
                        || (wt.branch?.localizedCaseInsensitiveContains(trimmed) == true)
                }
                guard !matchingWorktrees.isEmpty else { return nil }
                return WorkspaceRepositoryItem(
                    name: repo.name,
                    path: repo.path,
                    worktrees: matchingWorktrees
                )
            }
        }

        return filtered.sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            switch sortOrder {
            case .nameAsc:
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                return lhs.path < rhs.path
            case .nameDesc:
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedDescending
                }
                return lhs.path > rhs.path
            case .mostWorktrees:
                if lhs.worktrees.count != rhs.worktrees.count {
                    return lhs.worktrees.count > rhs.worktrees.count
                }
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                return lhs.path < rhs.path
            }
        }
    }

    private var displayedRepositories: [WorkspaceRepositoryItem] {
        Self.filterAndSort(repositories, query: searchQuery, sortOrder: sortOrder)
    }

    public var body: some View {
        VStack(spacing: 0) {
            projectsHeaderBar

            if isSearching {
                inlineSearchBar
            }

            Divider()

            projectsListContent
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.container)
        .task {
            await refreshWorkspaces()
            if newWorktreeRequestTrigger > 0, !isReadOnly, !repositories.isEmpty {
                newWorktreeTarget = NewWorktreeSheetTarget(initialRepositoryPath: repositories.first?.path)
            }
        }
        .onChange(of: cloneRequestTrigger) { _, newValue in
            guard newValue > 0, !isReadOnly else { return }
            reloadCredentialsMetadata()
            isShowingCloneSheet = true
        }
        .onChange(of: newWorktreeRequestTrigger) { _, newValue in
            guard newValue > 0, !isReadOnly else { return }
            newWorktreeTarget = NewWorktreeSheetTarget(initialRepositoryPath: repositories.first?.path)
        }
        .sheet(isPresented: $isShowingCloneSheet) {
            CloneRepositorySheet(
                accounts: accounts,
                sshKeys: sshKeys,
                forgeAccountStore: forgeAccountStore,
                sshKeyManager: sshKeyManager,
                githubClient: githubClient,
                gitlabClient: gitlabClient
            ) { url, name, account, sshKey in
                try await onCloneRepository(url, name, account, sshKey)
                await refreshWorkspaces()
            }
        }
        .sheet(item: $newWorktreeTarget) { target in
            NewWorktreeSheet(
                repositories: repositories,
                initialRepositoryPath: target.initialRepositoryPath,
                onFetchBranches: onFetchBranches
            ) { repoPath, branch, wtName, createBranch in
                try await onCreateWorktree(repoPath, branch, wtName, createBranch)
                await refreshWorkspaces()
            }
        }
        .sheet(item: $checkoutPRTarget) { target in
            CheckoutPRWorktreeSheet(
                repositories: repositories,
                initialRepositoryPath: target.initialRepositoryPath,
                accounts: accounts,
                forgeAccountStore: forgeAccountStore,
                githubClient: githubClient,
                gitlabClient: gitlabClient
            ) { repoPath, pr, account in
                try await onCheckoutPRAsWorktree(repoPath, pr, account)
                await refreshWorkspaces()
            }
        }
    }

    // MARK: - Header & Search

    private var projectsHeaderBar: some View {
        HStack(spacing: 2) {
            Text("PROJECTS")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 4)

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isSearching.toggle()
                    if !isSearching {
                        searchQuery = ""
                    }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isSearching ? Color.accentColor : Color.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search Projects")
            .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.searchButton)
            .help("Search Projects & Worktrees")

            Menu {
                ForEach(WorkspaceSortOrder.allCases) { order in
                    Button {
                        sortOrder = order
                    } label: {
                        if sortOrder == order {
                            Label(order.displayName, systemImage: "checkmark")
                        } else {
                            Text(order.displayName)
                        }
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Sort Projects")
            .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.sortMenu)
            .help("Sort Projects")

            Button {
                Task { await refreshWorkspaces() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Refresh Projects")
            .help("Refresh Projects & Worktrees")

            Button {
                reloadCredentialsMetadata()
                isShowingCloneSheet = true
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isReadOnly ? Color.secondary.opacity(0.45) : Color.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly)
            .accessibilityLabel("Clone Repository")
            .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.cloneButton)
            .help("Clone / Add Repository")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }

    private var inlineSearchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Filter projects & branches…", text: $searchQuery)
                .font(.subheadline)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.searchField)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
    }

    // MARK: - List & Rows

    @ViewBuilder
    private var projectsListContent: some View {
        let items = displayedRepositories
        if repositories.isEmpty && !isLoading {
            VStack(spacing: 12) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 12)
                }

                ContentUnavailableView {
                    Label("No Projects", systemImage: "folder.badge.plus")
                } description: {
                    Text("Clone a repository to manage worktrees and work with Oh My Pi.")
                } actions: {
                    Button {
                        reloadCredentialsMetadata()
                        isShowingCloneSheet = true
                    } label: {
                        Label("Clone Repository…", systemImage: "square.and.arrow.down")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isReadOnly)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty && !isLoading {
            ContentUnavailableView.search(text: searchQuery)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    ForEach(items) { repo in
                        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                        let isExpanded = !trimmedQuery.isEmpty
                            || expandedRepoPaths.contains(repo.path)
                        let mainInfo = repo.worktrees.first(where: { $0.isMain || $0.path == repo.path })
                        let linkedWorktrees = repo.worktrees.filter { !$0.isMain && $0.path != repo.path }
                        let shouldShowMainRow = mainInfo != nil
                            || trimmedQuery.isEmpty
                            || repo.name.localizedCaseInsensitiveContains(trimmedQuery)
                            || linkedWorktrees.isEmpty
                        let mainTitle: String = {
                            if let branch = mainInfo?.branch, !branch.isEmpty {
                                return "Main (\(branch))"
                            }
                            return "Main"
                        }()

                        VStack(spacing: 2) {
                            projectHeaderRow(repo: repo, isExpanded: isExpanded)
                            if isExpanded {
                                if shouldShowMainRow {
                                    worktreeRow(
                                        title: mainTitle,
                                        path: mainInfo?.path ?? repo.path,
                                        systemImage: "folder.fill"
                                    )
                                    .padding(.leading, 10)
                                }

                                ForEach(linkedWorktrees) { wt in
                                    let wtSubtitle = (wt.branch != nil && !wt.branch!.isEmpty && wt.branch != wt.name)
                                        ? wt.branch
                                        : nil
                                    worktreeRow(
                                        title: wt.name,
                                        subtitle: wtSubtitle,
                                        path: wt.path,
                                        systemImage: "arrow.triangle.branch"
                                    )
                                    .padding(.leading, 10)
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .background(Color(.systemGroupedBackground))
        }
    }

    private func projectHeaderRow(repo: WorkspaceRepositoryItem, isExpanded: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                toggleExpanded(repo.path)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: "shippingbox.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(repo.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(repo.name), \(isExpanded ? "collapse" : "expand")")
            .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.repoRow(name: repo.name))

            Button {
                newWorktreeTarget = NewWorktreeSheetTarget(initialRepositoryPath: repo.path)
            } label: {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isReadOnly ? Color.secondary.opacity(0.45) : Color.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly)
            .accessibilityLabel("New Worktree in \(repo.name)")
            .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.newWorktreeButton)
            .help("New Worktree in \(repo.name)")
        }
        .contextMenu {
            Button {
                newWorktreeTarget = NewWorktreeSheetTarget(initialRepositoryPath: repo.path)
            } label: {
                Label("New Worktree…", systemImage: "plus.rectangle.on.folder")
            }
            .disabled(isReadOnly)

            Button {
                reloadCredentialsMetadata()
                checkoutPRTarget = CheckoutPRSheetTarget(initialRepositoryPath: repo.path)
            } label: {
                Label("Checkout PR as Worktree…", systemImage: "arrow.triangle.pull")
            }
            .disabled(isReadOnly)

            Divider()

            Button {
                Task { await refreshWorkspaces() }
            } label: {
                Label("Refresh Worktrees", systemImage: "arrow.clockwise")
            }
        }
    }

    private func worktreeRow(
        title: String,
        subtitle: String? = nil,
        path: String,
        systemImage: String
    ) -> some View {
        let isSelected = selectedWorkspacePath == path
        let indicatorState = statusProvider?(path) ?? .idle

        return Button {
            selectedWorkspacePath = path
        } label: {
            WorkspaceSelectionRow(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                isSelected: isSelected,
                indicatorColor: Self.indicatorColor(for: indicatorState, isSelected: isSelected)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.worktreeRow(name: title))
        .contextMenu {
            Button {
                onOpenRightSidebarPane?(.editor, path)
            } label: {
                Label("Open Code Editor in Right Sidebar", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .disabled(onOpenRightSidebarPane == nil)

            Button {
                onOpenRightSidebarPane?(.changes, path)
            } label: {
                Label("Open Changes in Right Sidebar", systemImage: "arrow.triangle.branch")
            }
            .disabled(onOpenRightSidebarPane == nil)

            Button {
                onOpenRightSidebarPane?(.gitHistory, path)
            } label: {
                Label("Open Git History in Right Sidebar", systemImage: "clock.arrow.circlepath")
            }
            .disabled(onOpenRightSidebarPane == nil)

            Button {
                onOpenRightSidebarPane?(.browser, path)
            } label: {
                Label("Open Browser in Right Sidebar", systemImage: "globe")
            }
            .disabled(onOpenRightSidebarPane == nil)

            Divider()

            Button {
                onExportWorkspace?(path)
            } label: {
                Label("Export ZIP…", systemImage: "square.and.arrow.up")
            }
            .disabled(onExportWorkspace == nil)
        }
    }

    private func toggleExpanded(_ repoPath: String) {
        if expandedRepoPaths.contains(repoPath) {
            expandedRepoPaths.remove(repoPath)
        } else {
            expandedRepoPaths.insert(repoPath)
        }
    }

    private static func indicatorColor(for state: WorkspaceIndicatorState, isSelected: Bool) -> Color {
        switch state {
        case .waitingPermission:
            return .orange
        case .running:
            return .green
        case .idle:
            return isSelected ? .accentColor : .secondary.opacity(0.45)
        }
    }

    private func reloadCredentialsMetadata() {
        if let freshAccounts = try? forgeAccountStore.listAccounts() {
            accounts = freshAccounts
        }
        if let freshKeys = try? sshKeyManager.listKeys() {
            sshKeys = freshKeys
        }
    }

    public func refreshWorkspaces() async {
        isLoading = true
        defer { isLoading = false }

        do {
            let layout = try appGroupContainer.prepareDirectoryLayout()
            accounts = try forgeAccountStore.listAccounts()
            sshKeys = try sshKeyManager.listKeys()

            let entries = try FileManager.default.contentsOfDirectory(
                at: layout.repos,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )

            var loaded: [WorkspaceRepositoryItem] = []
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard Self.shouldIncludeRepositoryDirectory(named: entry.lastPathComponent) else { continue }
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
                guard values?.isDirectory == true else { continue }
                let worktrees = await onFetchWorktrees(entry.path)
                loaded.append(
                    WorkspaceRepositoryItem(
                        name: entry.lastPathComponent,
                        path: entry.path,
                        worktrees: worktrees
                    )
                )
            }
            for repo in loaded where !knownRepoPaths.contains(repo.path) {
                knownRepoPaths.insert(repo.path)
                expandedRepoPaths.insert(repo.path)
            }
            repositories = loaded
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct WorkspaceSelectionRow: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let isSelected: Bool
    let indicatorColor: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 7, height: 7)
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Clone Repository Sheet

private struct CloneRepositorySheet: View {
    @Environment(\.dismiss) private var dismiss

    let forgeAccountStore: ForgeAccountStore
    let sshKeyManager: SSHKeyManager
    let githubClient: GitHubForgeClient
    let gitlabClient: GitLabForgeClient
    let onClone: @Sendable (String, String, ForgeAccount?, SSHKeyMetadata?) async throws -> Void

    @State private var currentAccounts: [ForgeAccount]
    @State private var currentSSHKeys: [SSHKeyMetadata]
    @State private var selectedAccountID: UUID?
    @State private var remoteRepos: [ForgeRepository] = []
    @State private var cloneURL = ""
    @State private var destinationName = ""
    @State private var lastAutoFilledName = ""
    @State private var useSSH = false
    @State private var selectedSSHKeyID: UUID?
    @State private var isLoadingRemoteRepos = false
    @State private var isCloning = false
    @State private var errorText: String?

    init(
        accounts: [ForgeAccount],
        sshKeys: [SSHKeyMetadata],
        forgeAccountStore: ForgeAccountStore,
        sshKeyManager: SSHKeyManager,
        githubClient: GitHubForgeClient,
        gitlabClient: GitLabForgeClient,
        onClone: @escaping @Sendable (String, String, ForgeAccount?, SSHKeyMetadata?) async throws -> Void
    ) {
        self.forgeAccountStore = forgeAccountStore
        self.sshKeyManager = sshKeyManager
        self.githubClient = githubClient
        self.gitlabClient = gitlabClient
        self.onClone = onClone
        self._currentAccounts = State(initialValue: accounts)
        self._currentSSHKeys = State(initialValue: sshKeys)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorText {
                    Section {
                        Text(errorText)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }

                if !currentAccounts.isEmpty {
                    Section("Pick From Connected Forge") {
                        Picker("Account", selection: $selectedAccountID) {
                            Text("Manual URL").tag(UUID?.none)
                            ForEach(currentAccounts) { account in
                                Text("\(account.kind.rawValue): @\(account.username)").tag(Optional(account.id))
                            }
                        }

                        if let account = selectedAccount {
                            Button {
                                Task { await loadRemoteRepositories(for: account) }
                            } label: {
                                if isLoadingRemoteRepos {
                                    ProgressView()
                                } else {
                                    Label("Load Repositories", systemImage: "arrow.down.circle")
                                }
                            }
                        }

                        Toggle("Prefer SSH Clone URL", isOn: $useSSH)
                            .onChange(of: useSSH) { _, prefersSSH in
                                if prefersSSH, selectedSSHKeyID == nil {
                                    selectedSSHKeyID = currentSSHKeys.first?.id
                                }
                            }

                        ForEach(remoteRepos) { repo in
                            Button {
                                cloneURL = useSSH ? repo.cloneURLSSH : repo.cloneURLHTTPS
                                destinationName = repo.name
                                lastAutoFilledName = repo.name
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(repo.fullName)
                                        .font(.subheadline.weight(.medium))
                                    Text(useSSH ? repo.cloneURLSSH : repo.cloneURLHTTPS)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Repository Details") {
                    TextField("Clone URL (https:// or git@...)", text: $cloneURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onChange(of: cloneURL) { _, newURL in
                            let currentTrimmed = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
                            if currentTrimmed.isEmpty || destinationName == lastAutoFilledName {
                                let inferred = WorkspacePathValidator.inferRepositoryName(from: newURL) ?? ""
                                destinationName = inferred
                                lastAutoFilledName = inferred
                            }
                            if Self.isSSHCloneURL(newURL), selectedSSHKeyID == nil {
                                selectedSSHKeyID = currentSSHKeys.first?.id
                            }
                        }
                    TextField("Folder Name", text: $destinationName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif

                    if !currentSSHKeys.isEmpty {
                        Picker("SSH Key (optional)", selection: $selectedSSHKeyID) {
                            Text("None").tag(UUID?.none)
                            ForEach(currentSSHKeys) { key in
                                Text("\(key.label) (\(key.algorithm.rawValue))").tag(Optional(key.id))
                            }
                        }
                    } else if Self.isSSHCloneURL(cloneURL) || useSSH {
                        Text("No SSH key found. Generate one in Settings → Git & Forges → SSH Keys and add the public key to GitHub/GitLab.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .onAppear {
                if let freshAccounts = try? forgeAccountStore.listAccounts() {
                    currentAccounts = freshAccounts
                }
                if let freshKeys = try? sshKeyManager.listKeys() {
                    currentSSHKeys = freshKeys
                }
                if let selectedAccountID,
                   !currentAccounts.contains(where: { $0.id == selectedAccountID })
                {
                    self.selectedAccountID = nil
                }
                if let selectedSSHKeyID,
                   !currentSSHKeys.contains(where: { $0.id == selectedSSHKeyID })
                {
                    self.selectedSSHKeyID = nil
                }
                if (Self.isSSHCloneURL(cloneURL) || useSSH), selectedSSHKeyID == nil {
                    selectedSSHKeyID = currentSSHKeys.first?.id
                }
            }
            .navigationTitle("Clone Repository")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clone") {
                        Task { await performClone() }
                    }
                    .disabled(cloneURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCloning)
                }
            }
        }
    }

    private static func isSSHCloneURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("ssh://") || lower.hasPrefix("git+ssh://") {
            return true
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("file://") || lower.hasPrefix("git://")
            || trimmed.hasPrefix("/")
        {
            return false
        }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let prefix = trimmed[..<colonIndex]
            return !prefix.isEmpty && !prefix.contains("/")
        }
        return false
    }

    private var selectedAccount: ForgeAccount? {
        currentAccounts.first { $0.id == selectedAccountID }
    }

    private var selectedSSHKey: SSHKeyMetadata? {
        currentSSHKeys.first { $0.id == selectedSSHKeyID }
    }

    private func loadRemoteRepositories(for account: ForgeAccount) async {
        isLoadingRemoteRepos = true
        defer { isLoadingRemoteRepos = false }
        errorText = nil

        do {
            guard let token = try forgeAccountStore.loadToken(for: account) else {
                errorText = "Missing token in Keychain for @\(account.username)."
                return
            }
            switch account.kind {
            case .github:
                remoteRepos = try await githubClient.listRepositories(token: token)
            case .gitlab:
                remoteRepos = try await gitlabClient.listProjects(
                    hostURL: account.hostURL,
                    token: token,
                    allowInsecureLocalLAN: account.hostURL.hasPrefix("http://")
                )
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func performClone() async {
        let trimmedURL = cloneURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let inferredName = WorkspacePathValidator.inferRepositoryName(from: trimmedURL) ?? "repo"
        let rawName = destinationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? inferredName
            : destinationName

        let finalName: String
        do {
            finalName = try WorkspacePathValidator.validateDirectoryComponent(rawName, kind: "folder name")
        } catch {
            errorText = error.localizedDescription
            return
        }

        isCloning = true
        defer { isCloning = false }
        errorText = nil

        do {
            try await onClone(trimmedURL, finalName, selectedAccount, selectedSSHKey)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - New Worktree Sheet

private struct NewWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss

    let repositories: [WorkspaceRepositoryItem]
    let initialRepositoryPath: String?
    let onFetchBranches: @Sendable (_ repoPath: String) async -> [GitBranchOption]
    let onCreate: @Sendable (String, String, String, Bool) async throws -> Void

    @FocusState private var isWorktreeNameFocused: Bool

    @State private var selectedRepoPath: String = ""
    @State private var worktreeName = ""
    @State private var createBranch = true
    @State private var branchType: WorktreeBranchType = .feature
    @State private var branchName = ""
    @State private var lastAutoGeneratedBranchName = ""
    @State private var hasManuallyEditedBranchName = false

    @State private var branches: [GitBranchOption] = []
    @State private var selectedExistingBranch: GitBranchOption?
    @State private var isLoadingBranches = false
    @State private var branchesLoadGeneration = 0

    @State private var isCreating = false
    @State private var errorText: String?

    init(
        repositories: [WorkspaceRepositoryItem],
        initialRepositoryPath: String? = nil,
        onFetchBranches: @escaping @Sendable (_ repoPath: String) async -> [GitBranchOption] = { _ in [] },
        onCreate: @escaping @Sendable (String, String, String, Bool) async throws -> Void
    ) {
        self.repositories = repositories
        self.initialRepositoryPath = initialRepositoryPath
        self.onFetchBranches = onFetchBranches
        self.onCreate = onCreate
    }

    private var isCreateDisabled: Bool {
        isCreating
            || selectedRepoPath.isEmpty
            || WorktreeBranchNaming.worktreeFolderName(from: worktreeName).isEmpty
            || (createBranch && branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || (!createBranch && (selectedExistingBranch == nil || selectedExistingBranch?.isCheckedOutInWorktree == true))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorText {
                    Section {
                        Text(errorText)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }

                Section("Worktree") {
                    Picker("Repository", selection: $selectedRepoPath) {
                        ForEach(repositories) { repo in
                            Text(repo.name).tag(repo.path)
                        }
                    }

                    TextField("Worktree Name", text: $worktreeName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .focused($isWorktreeNameFocused)
                        .accessibilityIdentifier(VibeArborAccessibilityID.NewWorktree.worktreeNameField)
                }

                Section {
                    Toggle("Create New Branch", isOn: $createBranch)

                    if createBranch {
                        Picker("Branch Type", selection: $branchType) {
                            ForEach(WorktreeBranchType.allCases) { type in
                                Text(type.displayName).tag(type)
                            }
                        }

                        HStack(spacing: 8) {
                            TextField(
                                "Branch Name",
                                text: $branchName,
                                prompt: Text("\(branchType.prefix)/new-ui-design")
                            )
                            .font(.body.monospaced())
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .accessibilityIdentifier(VibeArborAccessibilityID.NewWorktree.branchNameField)

                            if hasManuallyEditedBranchName {
                                Button {
                                    hasManuallyEditedBranchName = false
                                    let auto = WorktreeBranchNaming.conventionalBranchName(
                                        type: branchType,
                                        worktreeName: worktreeName
                                    )
                                    lastAutoGeneratedBranchName = auto
                                    branchName = auto
                                } label: {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 32, minHeight: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Reset Branch Name from Worktree Name")
                                .help("Reset Branch Name from Worktree Name")
                            }
                        }
                    } else {
                        NavigationLink {
                            BranchPickerView(
                                branches: branches,
                                isLoading: isLoadingBranches,
                                selectedBranch: $selectedExistingBranch,
                                onSelectBranch: { option in
                                    selectedExistingBranch = option
                                    if worktreeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        worktreeName = WorktreeBranchNaming.defaultWorktreeName(forBranch: option)
                                    }
                                },
                                onRefresh: {
                                    await loadBranches(for: selectedRepoPath)
                                }
                            )
                        } label: {
                            HStack(spacing: 8) {
                                Text("Branch")
                                Spacer(minLength: 8)
                                if isLoadingBranches && branches.isEmpty {
                                    ProgressView()
                                        .controlSize(.small)
                                } else if let selected = selectedExistingBranch {
                                    HStack(spacing: 5) {
                                        Image(systemName: selected.isRemote ? "icloud" : "arrow.triangle.branch")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(selected.name)
                                            .font(.subheadline.monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                } else {
                                    Text("Select a branch…")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    }
                } header: {
                    Text("Branch")
                } footer: {
                    branchSectionFooter
                }
            }
            .navigationTitle("New Worktree")
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(VibeArborAccessibilityID.NewWorktree.sheet)
            .onAppear {
                if selectedRepoPath.isEmpty {
                    if let initialRepositoryPath,
                       repositories.contains(where: { $0.path == initialRepositoryPath })
                    {
                        selectedRepoPath = initialRepositoryPath
                    } else {
                        selectedRepoPath = repositories.first?.path ?? ""
                    }
                }
                isWorktreeNameFocused = true
            }
            .task(id: selectedRepoPath) {
                await loadBranches(for: selectedRepoPath)
            }
            .onChange(of: worktreeName) { _, newValue in
                guard !hasManuallyEditedBranchName else { return }
                let auto = WorktreeBranchNaming.conventionalBranchName(
                    type: branchType,
                    worktreeName: newValue
                )
                lastAutoGeneratedBranchName = auto
                branchName = auto
            }
            .onChange(of: branchType) { _, newType in
                let updated = WorktreeBranchNaming.updatingBranchType(
                    in: branchName,
                    to: newType,
                    worktreeName: worktreeName,
                    hasManualEdit: hasManuallyEditedBranchName
                )
                if !hasManuallyEditedBranchName {
                    lastAutoGeneratedBranchName = updated
                }
                branchName = updated
            }
            .onChange(of: branchName) { _, newValue in
                if newValue != lastAutoGeneratedBranchName {
                    hasManuallyEditedBranchName = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier(VibeArborAccessibilityID.NewWorktree.cancelButton)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task { await create() }
                    }
                    .disabled(isCreateDisabled)
                    .accessibilityIdentifier(VibeArborAccessibilityID.NewWorktree.createButton)
                }
            }
        }
    }

    @ViewBuilder
    private var branchSectionFooter: some View {
        if !createBranch, let branch = selectedExistingBranch {
            if branch.isCheckedOutInWorktree {
                Text("Branch '\(branch.localBranchName)' is already checked out in another worktree.")
                    .foregroundStyle(.orange)
            } else if branch.isRemote {
                if branches.contains(where: { !$0.isRemote && $0.localBranchName == branch.localBranchName }) {
                    Text("Will check out existing local branch '\(branch.localBranchName)'.")
                } else {
                    Text("Will create and switch to local branch '\(branch.localBranchName)' tracking '\(branch.name)'.")
                }
            }
        }
    }

    private func loadBranches(for repoPath: String) async {
        branchesLoadGeneration &+= 1
        let generation = branchesLoadGeneration
        guard !repoPath.isEmpty else {
            branches = []
            selectedExistingBranch = nil
            isLoadingBranches = false
            return
        }

        isLoadingBranches = true
        let fetched = await onFetchBranches(repoPath)
        guard generation == branchesLoadGeneration, selectedRepoPath == repoPath else {
            return
        }
        branches = fetched
        isLoadingBranches = false
        if let selected = selectedExistingBranch,
           let refreshed = fetched.first(where: { $0.id == selected.id })
        {
            selectedExistingBranch = refreshed
        } else {
            selectedExistingBranch = nil
        }
    }

    private func create() async {
        let sanitizedWorktree = WorktreeBranchNaming.worktreeFolderName(from: worktreeName)
        let finalName: String
        do {
            finalName = try WorkspacePathValidator.validateDirectoryComponent(sanitizedWorktree, kind: "worktree name")
        } catch {
            errorText = error.localizedDescription
            return
        }

        let targetBranch = createBranch
            ? branchName.trimmingCharacters(in: .whitespacesAndNewlines)
            : (selectedExistingBranch?.fullRefName ?? "")

        guard !targetBranch.isEmpty else {
            errorText = "Select or enter a branch name."
            return
        }

        isCreating = true
        defer { isCreating = false }
        errorText = nil

        do {
            try await onCreate(selectedRepoPath, targetBranch, finalName, createBranch)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct BranchPickerView: View {
    @Environment(\.dismiss) private var dismiss

    let branches: [GitBranchOption]
    let isLoading: Bool
    @Binding var selectedBranch: GitBranchOption?
    let onSelectBranch: (GitBranchOption) -> Void
    let onRefresh: () async -> Void

    @State private var filterQuery = ""

    private var filteredBranches: [GitBranchOption] {
        WorktreeBranchNaming.filterBranches(branches, query: filterQuery)
    }

    private var localBranches: [GitBranchOption] {
        filteredBranches.filter { !$0.isRemote }
    }

    private var remoteBranches: [GitBranchOption] {
        filteredBranches.filter { $0.isRemote }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Filter branches…", text: $filterQuery)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if !filterQuery.isEmpty {
                    Button {
                        filterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Branch Filter")
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            if isLoading && branches.isEmpty {
                ProgressView("Loading branches…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredBranches.isEmpty {
                ContentUnavailableView.search(text: filterQuery)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !localBranches.isEmpty {
                        Section("Local Branches") {
                            ForEach(localBranches) { option in
                                branchRow(option)
                            }
                        }
                    }

                    if !remoteBranches.isEmpty {
                        Section("Remote Branches") {
                            ForEach(remoteBranches) { option in
                                branchRow(option)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Select Branch")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await onRefresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Refresh Branches")
            }
        }
    }

    private func branchRow(_ option: GitBranchOption) -> some View {
        let isSelected = selectedBranch?.id == option.id
        return Button {
            onSelectBranch(option)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: option.isRemote ? "icloud" : "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.name)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if option.isRemote {
                        Text("→ local: \(option.localBranchName)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                if option.isCheckedOutInWorktree {
                    Text("In use")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Checkout PR as Worktree Sheet

private struct CheckoutPRWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss

    let repositories: [WorkspaceRepositoryItem]
    let initialRepositoryPath: String?
    let forgeAccountStore: ForgeAccountStore
    let githubClient: GitHubForgeClient
    let gitlabClient: GitLabForgeClient
    let onCheckout: @Sendable (String, ForgePullRequest, ForgeAccount?) async throws -> Void

    @State private var currentAccounts: [ForgeAccount]
    @State private var selectedRepoPath = ""
    @State private var selectedAccountID: UUID?
    @State private var remoteRepoSlug = ""
    @State private var pullRequests: [ForgePullRequest] = []
    @State private var isLoadingPRs = false
    @State private var isCheckingOut = false
    @State private var errorText: String?

    init(
        repositories: [WorkspaceRepositoryItem],
        initialRepositoryPath: String? = nil,
        accounts: [ForgeAccount],
        forgeAccountStore: ForgeAccountStore,
        githubClient: GitHubForgeClient,
        gitlabClient: GitLabForgeClient,
        onCheckout: @escaping @Sendable (String, ForgePullRequest, ForgeAccount?) async throws -> Void
    ) {
        self.repositories = repositories
        self.initialRepositoryPath = initialRepositoryPath
        self.forgeAccountStore = forgeAccountStore
        self.githubClient = githubClient
        self.gitlabClient = gitlabClient
        self.onCheckout = onCheckout
        self._currentAccounts = State(initialValue: accounts)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorText {
                    Text(errorText)
                        .foregroundStyle(.red)
                        .font(.caption)
                }

                Section("Target Local Repository") {
                    Picker("Local Repo", selection: $selectedRepoPath) {
                        ForEach(repositories) { repo in
                            Text(repo.name).tag(repo.path)
                        }
                    }

                    if currentAccounts.isEmpty {
                        Text("No forge account configured. Add GitHub or GitLab in Settings → Git & Forges.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Picker("Forge Account", selection: $selectedAccountID) {
                            ForEach(currentAccounts) { account in
                                Text("\(account.kind.rawValue): @\(account.username)").tag(Optional(account.id))
                            }
                        }
                    }

                    TextField("Remote Slug (owner/repo)", text: $remoteRepoSlug)
                        .autocorrectionDisabled()

                    Button {
                        Task { await loadPullRequests() }
                    } label: {
                        if isLoadingPRs {
                            ProgressView()
                        } else {
                            Label("Load Open PRs / MRs", systemImage: "arrow.triangle.pull")
                        }
                    }
                    .disabled(remoteRepoSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedAccount == nil)
                }

                Section("Open Pull / Merge Requests") {
                    if pullRequests.isEmpty {
                        Text("Load PRs/MRs above to pick a branch to checkout into a dedicated worktree.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(pullRequests) { pr in
                            Button {
                                Task { await checkout(pr) }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("#\(pr.number) · \(pr.title)")
                                        .font(.subheadline.weight(.medium))
                                    Text("\(pr.sourceBranch) → \(pr.targetBranch) · @\(pr.author)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isCheckingOut)
                        }
                    }
                }
            }
            .navigationTitle("Checkout PR as Worktree")
            .onAppear {
                if let freshAccounts = try? forgeAccountStore.listAccounts() {
                    currentAccounts = freshAccounts
                }
                if selectedRepoPath.isEmpty {
                    if let initialRepositoryPath,
                       repositories.contains(where: { $0.path == initialRepositoryPath })
                    {
                        selectedRepoPath = initialRepositoryPath
                    } else {
                        selectedRepoPath = repositories.first?.path ?? ""
                    }
                }
                if let selectedAccountID,
                   !currentAccounts.contains(where: { $0.id == selectedAccountID })
                {
                    self.selectedAccountID = nil
                }
                if selectedAccountID == nil {
                    selectedAccountID = currentAccounts.first?.id
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private var selectedAccount: ForgeAccount? {
        currentAccounts.first { $0.id == selectedAccountID }
    }

    private func loadPullRequests() async {
        guard let account = selectedAccount else { return }
        let slug = remoteRepoSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty else { return }

        isLoadingPRs = true
        defer { isLoadingPRs = false }
        errorText = nil

        do {
            guard let token = try forgeAccountStore.loadToken(for: account) else {
                errorText = "Missing token in Keychain for @\(account.username)."
                return
            }
            switch account.kind {
            case .github:
                let parts = slug.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2 else {
                    errorText = "Enter GitHub slug as owner/repo."
                    return
                }
                pullRequests = try await githubClient.listPullRequests(
                    owner: parts[0],
                    repo: parts[1],
                    token: token
                )
            case .gitlab:
                pullRequests = try await gitlabClient.listMergeRequests(
                    hostURL: account.hostURL,
                    projectIDOrPath: slug,
                    token: token,
                    allowInsecureLocalLAN: account.hostURL.hasPrefix("http://")
                )
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func checkout(_ pr: ForgePullRequest) async {
        isCheckingOut = true
        defer { isCheckingOut = false }
        errorText = nil

        do {
            try await onCheckout(selectedRepoPath, pr, selectedAccount)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
