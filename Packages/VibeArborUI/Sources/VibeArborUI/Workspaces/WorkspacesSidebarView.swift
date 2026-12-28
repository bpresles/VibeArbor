import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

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

/// Sidebar displaying local repositories, Git worktrees, Clone Repository, + New Worktree, and Checkout PR as Worktree.
public struct WorkspacesSidebarView: View {
    private let appGroupContainer: AppGroupContainer
    private let forgeAccountStore: ForgeAccountStore
    private let sshKeyManager: SSHKeyManager
    private let githubClient: GitHubForgeClient
    private let gitlabClient: GitLabForgeClient

    @Binding private var selectedWorkspacePath: String
    public let isReadOnly: Bool
    private let onFetchWorktrees: @Sendable (_ repoPath: String) async -> [GitWorktreeInfo]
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

    @State private var isShowingCloneSheet = false
    @State private var isShowingNewWorktreeSheet = false
    @State private var isShowingCheckoutPRSheet = false

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        forgeAccountStore: ForgeAccountStore = ForgeAccountStore(),
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        githubClient: GitHubForgeClient = GitHubForgeClient(),
        gitlabClient: GitLabForgeClient = GitLabForgeClient(),
        selectedWorkspacePath: Binding<String>,
        isReadOnly: Bool = false,
        onFetchWorktrees: @escaping @Sendable (_ repoPath: String) async -> [GitWorktreeInfo] = { _ in [] },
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
        self.onFetchWorktrees = onFetchWorktrees
        self.onCloneRepository = onCloneRepository
        self.onCreateWorktree = onCreateWorktree
        self.onCheckoutPRAsWorktree = onCheckoutPRAsWorktree
    }

    public var body: some View {
        List {
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    isShowingCloneSheet = true
                } label: {
                    Label("Clone Repository…", systemImage: "square.and.arrow.down")
                }
                .disabled(isReadOnly)
                .opacity(isReadOnly ? 0.45 : 1.0)

                Button {
                    isShowingNewWorktreeSheet = true
                } label: {
                    Label("New Worktree…", systemImage: "plus.rectangle.on.folder")
                }
                .disabled(isReadOnly || repositories.isEmpty)
                .opacity(isReadOnly || repositories.isEmpty ? 0.45 : 1.0)

                Button {
                    isShowingCheckoutPRSheet = true
                } label: {
                    Label("Checkout PR as Worktree…", systemImage: "arrow.triangle.pull")
                }
                .disabled(isReadOnly || repositories.isEmpty || accounts.isEmpty)
                .opacity(isReadOnly || repositories.isEmpty || accounts.isEmpty ? 0.45 : 1.0)
            } header: {
                Text("Workspace Actions")
            }

            Section {
                if repositories.isEmpty && !isLoading {
                    Text("No cloned repositories in VibeArborInternal.noindex/repos yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(repositories) { repo in
                        DisclosureGroup {
                            Button {
                                selectedWorkspacePath = repo.path
                            } label: {
                                WorkspaceSelectionRow(
                                    title: "Main (\(repo.name))",
                                    subtitle: repo.path,
                                    systemImage: "folder.fill",
                                    isSelected: selectedWorkspacePath == repo.path
                                )
                            }
                            .buttonStyle(.plain)

                            ForEach(repo.worktrees) { wt in
                                Button {
                                    selectedWorkspacePath = wt.path
                                } label: {
                                    WorkspaceSelectionRow(
                                        title: wt.branch ?? wt.name,
                                        subtitle: wt.path,
                                        systemImage: "arrow.triangle.branch",
                                        isSelected: selectedWorkspacePath == wt.path
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        } label: {
                            HStack {
                                Label(repo.name, systemImage: "shippingbox.fill")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("\(repo.worktrees.count)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Repositories & Worktrees")
                    Spacer()
                    Button {
                        Task { await refreshWorkspaces() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .task {
            await refreshWorkspaces()
        }
        .sheet(isPresented: $isShowingCloneSheet) {
            CloneRepositorySheet(
                accounts: accounts,
                sshKeys: sshKeys,
                forgeAccountStore: forgeAccountStore,
                githubClient: githubClient,
                gitlabClient: gitlabClient
            ) { url, name, account, sshKey in
                try await onCloneRepository(url, name, account, sshKey)
                await refreshWorkspaces()
            }
        }
        .sheet(isPresented: $isShowingNewWorktreeSheet) {
            NewWorktreeSheet(repositories: repositories) { repoPath, branch, wtName, createBranch in
                try await onCreateWorktree(repoPath, branch, wtName, createBranch)
                await refreshWorkspaces()
            }
        }
        .sheet(isPresented: $isShowingCheckoutPRSheet) {
            CheckoutPRWorktreeSheet(
                repositories: repositories,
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
            repositories = loaded
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct WorkspaceSelectionRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                Text(subtitle)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Clone Repository Sheet

private struct CloneRepositorySheet: View {
    @Environment(\.dismiss) private var dismiss

    let accounts: [ForgeAccount]
    let sshKeys: [SSHKeyMetadata]
    let forgeAccountStore: ForgeAccountStore
    let githubClient: GitHubForgeClient
    let gitlabClient: GitLabForgeClient
    let onClone: @Sendable (String, String, ForgeAccount?, SSHKeyMetadata?) async throws -> Void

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

                if !accounts.isEmpty {
                    Section("Pick From Connected Forge") {
                        Picker("Account", selection: $selectedAccountID) {
                            Text("Manual URL").tag(UUID?.none)
                            ForEach(accounts) { account in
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
                                    selectedSSHKeyID = sshKeys.first?.id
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
                                selectedSSHKeyID = sshKeys.first?.id
                            }
                        }
                    TextField("Folder Name", text: $destinationName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif

                    if !sshKeys.isEmpty {
                        Picker("SSH Key (optional)", selection: $selectedSSHKeyID) {
                            Text("None").tag(UUID?.none)
                            ForEach(sshKeys) { key in
                                Text("\(key.label) (\(key.algorithm.rawValue))").tag(Optional(key.id))
                            }
                        }
                    } else if Self.isSSHCloneURL(cloneURL) || useSSH {
                        Text("No SSH key found. Generate one in Settings → SSH Keys and add the public key to GitHub/GitLab.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .onAppear {
                if (Self.isSSHCloneURL(cloneURL) || useSSH), selectedSSHKeyID == nil {
                    selectedSSHKeyID = sshKeys.first?.id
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
        accounts.first { $0.id == selectedAccountID }
    }

    private var selectedSSHKey: SSHKeyMetadata? {
        sshKeys.first { $0.id == selectedSSHKeyID }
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
    let onCreate: @Sendable (String, String, String, Bool) async throws -> Void

    @State private var selectedRepoPath: String = ""
    @State private var branchName = ""
    @State private var worktreeName = ""
    @State private var createBranch = true
    @State private var isCreating = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                if let errorText {
                    Text(errorText)
                        .foregroundStyle(.red)
                        .font(.caption)
                }

                Picker("Repository", selection: $selectedRepoPath) {
                    ForEach(repositories) { repo in
                        Text(repo.name).tag(repo.path)
                    }
                }

                TextField("Branch Name (e.g. feat/terminal)", text: $branchName)
                    .autocorrectionDisabled()
                TextField("Worktree Folder Name", text: $worktreeName)
                    .autocorrectionDisabled()
                Toggle("Create New Branch (-b)", isOn: $createBranch)
            }
            .navigationTitle("New Worktree")
            .onAppear {
                if selectedRepoPath.isEmpty {
                    selectedRepoPath = repositories.first?.path ?? ""
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task { await create() }
                    }
                    .disabled(selectedRepoPath.isEmpty || branchName.isEmpty || isCreating)
                }
            }
        }
    }

    private func create() async {
        let finalBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedFallback = finalBranch.replacingOccurrences(of: "/", with: "-")
        let rawName = worktreeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? sanitizedFallback
            : worktreeName

        let finalName: String
        do {
            finalName = try WorkspacePathValidator.validateDirectoryComponent(rawName, kind: "worktree name")
        } catch {
            errorText = error.localizedDescription
            return
        }

        isCreating = true
        defer { isCreating = false }
        errorText = nil

        do {
            try await onCreate(selectedRepoPath, finalBranch, finalName, createBranch)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Checkout PR as Worktree Sheet

private struct CheckoutPRWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss

    let repositories: [WorkspaceRepositoryItem]
    let accounts: [ForgeAccount]
    let forgeAccountStore: ForgeAccountStore
    let githubClient: GitHubForgeClient
    let gitlabClient: GitLabForgeClient
    let onCheckout: @Sendable (String, ForgePullRequest, ForgeAccount?) async throws -> Void

    @State private var selectedRepoPath = ""
    @State private var selectedAccountID: UUID?
    @State private var remoteRepoSlug = ""
    @State private var pullRequests: [ForgePullRequest] = []
    @State private var isLoadingPRs = false
    @State private var isCheckingOut = false
    @State private var errorText: String?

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

                    Picker("Forge Account", selection: $selectedAccountID) {
                        ForEach(accounts) { account in
                            Text("\(account.kind.rawValue): @\(account.username)").tag(Optional(account.id))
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
                if selectedRepoPath.isEmpty {
                    selectedRepoPath = repositories.first?.path ?? ""
                }
                if selectedAccountID == nil {
                    selectedAccountID = accounts.first?.id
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
        accounts.first { $0.id == selectedAccountID }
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
