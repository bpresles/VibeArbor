import Foundation
import OSLog
import SwiftUI
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Primary iPadOS IDE workspace shell uniting Workspaces, Split-Pane Workspace, Agent (`omp acp`),
/// SwiftTerm + Rust Shell, Code Editor, Changes, Enhanced Browser, Local Pages, Settings, and Diagnostics.
struct RootIDEView: View {
    enum SectionDestination: String, CaseIterable, Identifiable {
        case workspace = "Workspace (Split)"
        case agent = "Agent (Oh My Pi)"
        case terminal = "Terminal"
        case editor = "Editor"
        case changes = "Changes"
        case browser = "Browser"
        case pages = "Pages"
        case settings = "Settings"
        #if DEBUG
        case diagnostics = "Diagnostics"
        #endif

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .workspace: return "square.split.2x1"
            case .agent: return "sparkles"
            case .terminal: return "terminal.fill"
            case .editor: return "chevron.left.forwardslash.chevron.right"
            case .changes: return "arrow.triangle.branch"
            case .browser: return "globe"
            case .pages: return "doc.richtext"
            case .settings: return "gearshape.fill"
            #if DEBUG
            case .diagnostics: return "ladybug.fill"
            #endif
            }
        }
    }

    private let appGroupContainer: AppGroupContainer
    private let keychainStore: KeychainStoring
    private let sshKeyManager: SSHKeyManager
    private let forgeAccountStore: ForgeAccountStore
    private let llmProviderStore: LLMProviderStore
    private let llmClient = UnifiedLLMClient()
    private let permissionPolicy: ACPPermissionPolicy
    private let liveOrchestratorBox: LiveOrchestratorBox
    private let githubClient = GitHubForgeClient()
    private let gitlabClient = GitLabForgeClient()
    private let nativeGit = NativeGitService()
    private let diagnosticsService = TypeScriptDiagnosticsService()
    private let workspaceExporter = WorkspaceExporter()
    private let fileProviderSyncNotifier = FileProviderSyncNotifier()
    private let localPageStore: LocalPageStore

    private static let m1SmokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m1-smoke")
    private static let m2SmokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m2-smoke")
    private static let persistenceLogger = Logger(subsystem: "app.vibearbor.ios", category: "persistence")
    private nonisolated static let readOnlyMutationMessage =
        "Read & Export Only mode — unlock VibeArbor Pro to modify files or repositories."
    fileprivate nonisolated static let readOnlyExecuteMessage =
        "Read & Export Only mode — unlock VibeArbor Pro to execute commands.\n"
    private nonisolated static let readOnlyAgentToolMessage =
        "Read & Export Only mode — unlock VibeArbor Pro to run agent tools."
    private nonisolated static let gitNetworkSubcommands: Set<String> = ["clone", "fetch", "pull", "push", "ls-remote", "remote"]

    @Environment(\.scenePhase) private var scenePhase

    @State private var bunWorkerHost = BunWorkerHost()
    @State private var gitWorkerHost = GitWorkerHost()
    @State private var agentWorkerHost = AgentWorkerHost()
    @State private var acpOrchestrator: ACPOrchestrator
    @State private var wasiHost = WASIHost()
    @State private var shellSessionManager = ShellSessionManager()
    @State private var entitlementGate = EntitlementGate()
    @State private var browserBridge = BrowserBridge()

    @State private var selectedSection: SectionDestination = .agent
    @State private var selectedWorkspacePath: String = ""
    @State private var activeWorkspaceID: UUID
    @State private var workspaceLayout: WorkspaceLayoutState
    @State private var focusedPaneID: UUID?
    @State private var detectedPorts: [PortConfig] = []
    @State private var primaryBrowserPaneID = UUID()
    @State private var database: VibeArborDatabase?
    @State private var internalCLIRouter: InternalCLIRouter?

    @State private var shellBridge: (any ShellRuntimeBridge)?
    @State private var entitlementExpiryTask: Task<Void, Never>?
    @State private var llmProviders: [LLMProviderConfig] = []
    @State private var selectedProviderID: UUID?
    @State private var isShowingPaywallSheet: Bool = false
    @State private var isExportingWorkspace: Bool = false
    @State private var exportedArchiveItem: ExportedArchiveItem?
    @State private var alertMessage: String?
    @State private var activeSmokeStatus: String?

    init() {
        let container = AppGroupContainer()
        let keychain = SecurityKeychainStore()
        let policy = ACPPermissionPolicy(appGroupContainer: container)
        let providerStore = LLMProviderStore(keychain: keychain, appGroupContainer: container)
        let pagesRoot = container.layoutURLs().internalRoot
            .appendingPathComponent("pages", isDirectory: true)

        self.appGroupContainer = container
        self.keychainStore = keychain
        self.sshKeyManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        self.forgeAccountStore = ForgeAccountStore(keychain: keychain, appGroupContainer: container)
        self.llmProviderStore = providerStore
        self.permissionPolicy = policy
        self.localPageStore = LocalPageStore(pagesRoot: pagesRoot)

        let initialOrchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(),
            permissionPolicy: policy
        )
        self.liveOrchestratorBox = LiveOrchestratorBox(initialOrchestrator)
        self._acpOrchestrator = State(initialValue: initialOrchestrator)

        let initialWorkspaceID = UUID()
        let initialPane = PaneDescriptor(kind: .terminal, title: "Terminal")
        let initialLayout = SplitPaneTreeEngine.initialLayout(
            workspaceID: initialWorkspaceID,
            initialPane: initialPane
        )
        self._activeWorkspaceID = State(initialValue: initialWorkspaceID)
        self._workspaceLayout = State(initialValue: initialLayout)
        self._focusedPaneID = State(initialValue: initialPane.id)
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .background(alignment: .bottomTrailing) {
            // Keep headless 1x1 WebKit WASIHost mounted in the active window hierarchy for JIT Wasm execution.
            WASIHostView(host: wasiHost)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task {
            entitlementGate.startTransactionListener()
            await entitlementGate.refreshAll()
            scheduleEntitlementExpiryRefresh()
            _ = await fileProviderSyncNotifier.registerDomainIfNeeded()
            reloadLLMProviders()
            await bootstrapWorkspaceShell()
            #if DEBUG
            await runAutoM1SmokeIfRequested()
            await runAutoM2SmokeIfRequested()
            await runAutoM3SmokeIfRequested()
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await entitlementGate.refreshEntitlements()
                }
            }
        }
        .onChange(of: entitlementGate.status) { _, _ in
            scheduleEntitlementExpiryRefresh()
        }
        .onDisappear {
            entitlementExpiryTask?.cancel()
            entitlementExpiryTask = nil
        }
        .onChange(of: selectedWorkspacePath) { _, newPath in
            reloadDetectedPorts(for: newPath)
        }
        .onChange(of: bunWorkerHost.boundServerPort) { _, newPort in
            guard let newPort else { return }
            let targetURL = "http://127.0.0.1:\(newPort)/"
            try? browserBridge.navigate(
                workspaceID: activeWorkspaceID,
                paneID: primaryBrowserPaneID,
                urlString: targetURL
            )
        }
        .sheet(isPresented: $isShowingPaywallSheet) {
            OnboardingPaywallView(
                entitlementGate: entitlementGate,
                onContinueReadOnly: {
                    isShowingPaywallSheet = false
                },
                onUnlocked: {
                    isShowingPaywallSheet = false
                }
            )
        }
        .sheet(item: $exportedArchiveItem) { item in
            ExportArchiveSheet(archiveURL: item.url)
        }
        .alert(
            "VibeArbor",
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                alertMessage = nil
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("IDE Panes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)

                ForEach(SectionDestination.allCases) { destination in
                    let isSelected = selectedSection == destination
                    Button {
                        selectedSection = destination
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: destination.systemImage)
                                .frame(width: 20)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            Text(destination.rawValue)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.accentColor : .primary)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .background(Color(.secondarySystemGroupedBackground))

            Divider()

            WorkspacesSidebarView(
                appGroupContainer: appGroupContainer,
                forgeAccountStore: forgeAccountStore,
                sshKeyManager: sshKeyManager,
                githubClient: githubClient,
                gitlabClient: gitlabClient,
                selectedWorkspacePath: $selectedWorkspacePath,
                isReadOnly: entitlementGate.isReadOnly,
                onFetchWorktrees: { repoPath in
                    await fetchWorktrees(repoPath: repoPath)
                },
                onCloneRepository: { cloneURL, destinationName, account, sshKey in
                    try await cloneRepository(
                        cloneURL: cloneURL,
                        destinationName: destinationName,
                        account: account,
                        sshKey: sshKey
                    )
                },
                onCreateWorktree: { repoPath, branch, worktreeName, createBranch in
                    try await createWorktree(
                        repoPath: repoPath,
                        branch: branch,
                        worktreeName: worktreeName,
                        createBranch: createBranch
                    )
                },
                onCheckoutPRAsWorktree: { repoPath, pr, account in
                    try await checkoutPRAsWorktree(repoPath: repoPath, pullRequest: pr, account: account)
                }
            )
        }
        .navigationTitle("VibeArbor")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingPaywallSheet = true
                } label: {
                    Label(
                        entitlementGate.isReadOnly ? "VibeArbor Pro" : entitlementGate.status.badgeText,
                        systemImage: entitlementGate.isReadOnly ? "crown" : "checkmark.seal.fill"
                    )
                }
            }
        }
    }

    // MARK: - Detail Content

    private var detailContent: some View {
        VStack(spacing: 0) {
            ReadOnlyBannerView(
                entitlementGate: entitlementGate,
                isExporting: isExportingWorkspace,
                onExport: {
                    Task { await exportCurrentWorkspace() }
                },
                onUpgrade: {
                    isShowingPaywallSheet = true
                }
            )

            ZStack {
                gatedTerminalPaneView(title: selectedWorkspaceTitle)
                    .opacity(isTerminalVisible ? 1 : 0)
                    .allowsHitTesting(isTerminalVisible)
                    .accessibilityHidden(!isTerminalVisible)
                    .zIndex(isTerminalVisible ? 2 : 0)

                if selectedSection != .terminal {
                    nonTerminalDetailContent
                        .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var isTerminalVisible: Bool {
        selectedSection == .terminal || (selectedSection == .agent && acpOrchestrator.mode == .terminalTUI)
    }

    @ViewBuilder
    private var nonTerminalDetailContent: some View {
        switch selectedSection {
        case .workspace:
            SplitPaneTreeView(
                layout: $workspaceLayout,
                focusedPaneID: $focusedPaneID,
                onCreatePane: { kind in
                    makePaneDescriptor(for: kind)
                },
                paneContent: { descriptor, _ in
                    splitPaneContent(for: descriptor)
                }
            )

        case .agent:
            gatedChatPaneView {
                Color.clear
            }

        case .terminal:
            EmptyView()

        case .editor:
            makeCodeEditorPaneView(initialFilePath: nil)
                .id(selectedWorkspacePath)

        case .changes:
            makeChangesPaneView()
                .id(selectedWorkspacePath)

        case .browser:
            EnhancedBrowserPaneView(
                paneID: primaryBrowserPaneID,
                workspaceID: activeWorkspaceID,
                title: "Browser",
                initialURLString: currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString,
                detectedPorts: detectedPorts,
                browserBridge: browserBridge
            )

        case .pages:
            PagesPaneView(
                pageStore: localPageStore,
                workspaceID: activeWorkspaceID,
                isReadOnly: entitlementGate.isReadOnly
            )

        case .settings:
            SettingsView(
                sshKeyManager: sshKeyManager,
                forgeAccountStore: forgeAccountStore,
                llmProviderStore: llmProviderStore,
                githubClient: githubClient,
                gitlabClient: gitlabClient,
                llmClient: llmClient,
                onCredentialsChanged: {
                    Task { @MainActor in
                        reloadLLMProviders()
                    }
                }
            )

        #if DEBUG
        case .diagnostics:
            M0SpikeDashboardView()
        #endif
        }
    }

    @ViewBuilder
    private func splitPaneContent(for descriptor: PaneDescriptor) -> some View {
        switch descriptor.kind {
        case .terminal:
            gatedTerminalPaneView(title: descriptor.title)

        case .chatACP:
            gatedChatPaneView {
                EmptyView()
            }

        case .editor:
            makeCodeEditorPaneView(initialFilePath: descriptor.filePath)

        case .changes:
            makeChangesPaneView()

        case .browser:
            EnhancedBrowserPaneView(
                paneID: descriptor.id,
                workspaceID: activeWorkspaceID,
                title: descriptor.title,
                initialURLString: descriptor.urlString ?? currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString,
                detectedPorts: detectedPorts,
                browserBridge: browserBridge
            )

        case .pages:
            PagesPaneView(
                pageStore: localPageStore,
                workspaceID: activeWorkspaceID,
                initialSlug: descriptor.pageSlug,
                isReadOnly: entitlementGate.isReadOnly
            )
        }
    }

    @ViewBuilder
    private func gatedTerminalPaneView(title: String) -> some View {
        ZStack {
            Group {
                if let shellBridge {
                    TerminalPaneView(
                        title: title,
                        initialCwd: selectedWorkspacePath,
                        shellBridge: shellBridge,
                        onCwdChanged: { updatedCwd in
                            selectedWorkspacePath = updatedCwd
                        }
                    )
                } else {
                    ProgressView("Initializing VibeArbor Shell…")
                }
            }
            .opacity(entitlementGate.isReadOnly ? 0.15 : 1)
            .allowsHitTesting(!entitlementGate.isReadOnly)
            .accessibilityHidden(entitlementGate.isReadOnly)

            if entitlementGate.isReadOnly {
                readOnlyExecutionLockOverlay(
                    title: "Terminal Locked in Read & Export Only Mode",
                    subtitle: "Interactive shell, Bun, Git, and Oh My Pi execution require an active VibeArbor Pro trial or subscription. Existing terminal scrollback stays preserved.",
                    systemImage: "terminal.fill"
                )
            }
        }
    }

    @ViewBuilder
    private func gatedChatPaneView<TUIContent: View>(
        @ViewBuilder tuiContent: @escaping () -> TUIContent
    ) -> some View {
        let isLocked = !entitlementGate.canExecute || !entitlementGate.canMutate
        ZStack {
            ChatPaneView(
                orchestrator: acpOrchestrator,
                providers: llmProviders,
                selectedProviderID: $selectedProviderID,
                activeWorktreePath: selectedWorkspacePath,
                loadAPIKey: { [llmProviderStore] provider in
                    try? llmProviderStore.loadAPIKey(for: provider)
                },
                tuiContent: tuiContent
            )
            .opacity(isLocked ? 0.15 : 1)
            .allowsHitTesting(!isLocked)
            .accessibilityHidden(isLocked)

            if isLocked {
                readOnlyExecutionLockOverlay(
                    title: "Oh My Pi Agent Locked in Read & Export Only Mode",
                    subtitle: "Running AI agent turns and executing workspace tools require an active VibeArbor Pro trial or subscription.",
                    systemImage: "sparkles"
                )
            }
        }
    }

    @ViewBuilder
    private func readOnlyExecutionLockOverlay(
        title: String,
        subtitle: String,
        systemImage: String
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            VStack(spacing: 16) {
                Image(systemName: systemImage)
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(.orange)

                Label("Read & Export Only", systemImage: "lock.fill")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                    .foregroundStyle(.orange)

                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                HStack(spacing: 12) {
                    Button {
                        Task { await exportCurrentWorkspace() }
                    } label: {
                        if isExportingWorkspace {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("Export ZIP", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isExportingWorkspace)

                    Button {
                        isShowingPaywallSheet = true
                    } label: {
                        Label("Unlock Pro", systemImage: "crown.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
            .padding(24)
        }
    }

    private func makeCodeEditorPaneView(initialFilePath: String?) -> CodeEditorPaneView {
        CodeEditorPaneView(
            worktreePath: selectedWorkspacePath,
            initialFilePath: initialFilePath,
            isReadOnly: entitlementGate.isReadOnly,
            diagnosticsService: diagnosticsService,
            onSaveFile: { filePath, content in
                guard entitlementGate.canMutate else {
                    throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
                }
                try content.write(toFile: filePath, atomically: true, encoding: .utf8)
                await fileProviderSyncNotifier.scheduleWorkingSetSignal()
            }
        )
    }

    private func makeChangesPaneView() -> ChangesPaneView {
        ChangesPaneView(
            isReadOnly: entitlementGate.isReadOnly,
            defaultBaseBranch: "main",
            onRefresh: {
                let repoPath = await MainActor.run { self.selectedWorkspacePath }
                guard !repoPath.isEmpty else {
                    return (nil, [], "No workspace selected.")
                }
                switch nativeGit.status(repoPath: repoPath) {
                case let .success(status):
                    switch nativeGit.diff(repoPath: repoPath) {
                    case let .success(diffs):
                        return (status, diffs, nil)
                    case let .failure(diffError):
                        return (status, [], diffError.localizedDescription)
                    }
                case let .failure(statusError):
                    return (nil, [], statusError.localizedDescription)
                }
            },
            onStageAll: {
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let repoPath = await MainActor.run { self.selectedWorkspacePath }
                guard !repoPath.isEmpty else { return "No workspace selected." }

                do {
                    let output = try await gitWorkerHost.runGitCLI(argv: ["add", "-A"], cwd: repoPath)
                    if output.exitCode == 0 {
                        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                        return nil
                    }
                    return output.stderr.isEmpty ? output.stdout : output.stderr
                } catch {
                    return error.localizedDescription
                }
            },
            onCommit: { message in
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let repoPath = await MainActor.run { self.selectedWorkspacePath }
                guard !repoPath.isEmpty else { return "No workspace selected." }

                do {
                    let output = try await gitWorkerHost.runGitCLI(
                        argv: ["commit", "-m", message],
                        cwd: repoPath
                    )
                    if output.exitCode == 0 {
                        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                        return nil
                    }
                    return output.stderr.isEmpty ? output.stdout : output.stderr
                } catch {
                    return error.localizedDescription
                }
            },
            onPush: {
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let repoPath = await MainActor.run { self.selectedWorkspacePath }
                guard !repoPath.isEmpty else { return "No workspace selected." }

                let sshKey = (try? sshKeyManager.listKeys())?.first
                let pem = sshKey.flatMap { try? sshKeyManager.loadPrivateKeyPEM(for: $0.id) }
                let account = (try? forgeAccountStore.listAccounts())?.first
                let token = account.flatMap { try? forgeAccountStore.loadToken(for: $0) }

                do {
                    let output = try await gitWorkerHost.runGitCLI(
                        argv: ["push"],
                        cwd: repoPath,
                        sshPrivateKeyPEM: pem,
                        sshPublicKey: sshKey?.publicKeyOpenSSH,
                        httpsUsername: account?.username,
                        httpsToken: token
                    )
                    return output.exitCode == 0
                        ? nil
                        : (output.stderr.isEmpty ? output.stdout : output.stderr)
                } catch {
                    return error.localizedDescription
                }
            },
            onCreatePR: { title, body, baseBranch in
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else {
                    return .failure(ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage))
                }

                let repoPath = await MainActor.run { self.selectedWorkspacePath }
                guard !repoPath.isEmpty else {
                    return .failure(ReadOnlyMutationError.blocked("No workspace selected."))
                }

                do {
                    let accounts = try forgeAccountStore.listAccounts()
                    guard let account = accounts.first else {
                        return .failure(
                            ReadOnlyMutationError.blocked(
                                "No GitHub or GitLab account configured in Settings."
                            )
                        )
                    }
                    guard let token = try forgeAccountStore.loadToken(for: account) else {
                        return .failure(
                            ReadOnlyMutationError.blocked(
                                "Missing forge token in Keychain for @\(account.username)."
                            )
                        )
                    }

                    let sourceBranch: String
                    switch nativeGit.status(repoPath: repoPath) {
                    case let .success(status) where !status.isDetached && !status.branch.isEmpty:
                        sourceBranch = status.branch
                    default:
                        return .failure(
                            ReadOnlyMutationError.blocked(
                                "Unable to determine current branch for Pull Request creation."
                            )
                        )
                    }

                    let remoteOut = try await gitWorkerHost.runGitCLI(
                        argv: ["remote", "get-url", "origin"],
                        cwd: repoPath
                    )
                    guard remoteOut.exitCode == 0,
                          let slug = Self.parseRemoteSlug(from: remoteOut.stdout)
                    else {
                        return .failure(
                            ReadOnlyMutationError.blocked(
                                "Unable to resolve 'origin' remote repository slug."
                            )
                        )
                    }

                    switch account.kind {
                    case .github:
                        let pr = try await githubClient.createPullRequest(
                            owner: slug.owner,
                            repo: slug.repo,
                            title: title,
                            head: sourceBranch,
                            base: baseBranch,
                            body: body,
                            token: token
                        )
                        return .success(pr)

                    case .gitlab:
                        let mr = try await gitlabClient.createMergeRequest(
                            hostURL: account.hostURL,
                            projectIDOrPath: slug.fullPath,
                            title: title,
                            sourceBranch: sourceBranch,
                            targetBranch: baseBranch,
                            description: body,
                            token: token,
                            allowInsecureLocalLAN: account.hostURL.hasPrefix("http://")
                        )
                        return .success(mr)
                    }
                } catch {
                    return .failure(error)
                }
            }
        )
    }

    // MARK: - Helpers & Shell / Git / Agent Orchestration

    private var currentLoopbackURL: URL? {
        guard let port = bunWorkerHost.boundServerPort else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    private var defaultDetectedPreviewURLString: String {
        if let port = detectedPorts.first(where: \.preview)?.defaultPort ?? detectedPorts.first?.defaultPort {
            return "http://127.0.0.1:\(port)"
        }
        return "http://127.0.0.1:3000"
    }

    private var selectedWorkspaceTitle: String {
        let name = URL(fileURLWithPath: selectedWorkspacePath).lastPathComponent
        return name.isEmpty ? "Shell" : name
    }

    private func makePaneDescriptor(for kind: PaneKind) -> PaneDescriptor {
        switch kind {
        case .terminal:
            return PaneDescriptor(kind: .terminal, title: "Terminal")
        case .chatACP:
            return PaneDescriptor(kind: .chatACP, title: "Agent (Oh My Pi)")
        case .editor:
            return PaneDescriptor(kind: .editor, title: "Code Editor")
        case .changes:
            return PaneDescriptor(kind: .changes, title: "Changes")
        case .browser:
            return PaneDescriptor(
                kind: .browser,
                title: "Browser",
                urlString: currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString
            )
        case .pages:
            return PaneDescriptor(kind: .pages, title: "Pages")
        }
    }

    private func reloadDetectedPorts(for workspacePath: String) {
        guard !workspacePath.isEmpty else {
            detectedPorts = []
            return
        }
        let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
        if let config = try? ConfigTomlParser.load(from: rootURL) {
            detectedPorts = config.ports.values.sorted { $0.defaultPort < $1.defaultPort }
        } else {
            detectedPorts = []
        }
    }

    private func exportCurrentWorkspace() async {
        guard !isExportingWorkspace else { return }
        isExportingWorkspace = true
        defer { isExportingWorkspace = false }

        let targetPath: String = {
            if !selectedWorkspacePath.isEmpty {
                return selectedWorkspacePath
            }
            return appGroupContainer.layoutURLs().repos.path
        }()
        let workspaceURL = URL(fileURLWithPath: targetPath, isDirectory: true)

        do {
            let zipURL = try workspaceExporter.exportWorkspaceToZIP(workspaceURL: workspaceURL)
            exportedArchiveItem = ExportedArchiveItem(url: zipURL)
        } catch {
            alertMessage = "Workspace export failed: \(error.localizedDescription)"
        }
    }

    private func scheduleEntitlementExpiryRefresh() {
        entitlementExpiryTask?.cancel()
        entitlementExpiryTask = nil

        let expirationDate: Date?
        switch entitlementGate.status {
        case let .activeTrial(_, exp, _), let .activeSubscription(_, exp, _):
            expirationDate = exp
        case .lifetimeUnlocked, .readAndExportOnly:
            expirationDate = nil
        }

        guard let expirationDate else { return }

        let rawDelay = max(1.0, expirationDate.timeIntervalSinceNow + 1.0)
        let cappedDelay = min(rawDelay, 86_400.0)

        entitlementExpiryTask = Task {
            do {
                try await Task.sleep(for: .seconds(cappedDelay))
                guard !Task.isCancelled else { return }
                await entitlementGate.refreshEntitlements()
                scheduleEntitlementExpiryRefresh()
            } catch {
                // Task cancelled when status changed or view disappeared.
            }
        }
    }

    private func reloadLLMProviders() {
        llmProviders = (try? llmProviderStore.listProviders()) ?? []
        if selectedProviderID == nil || !llmProviders.contains(where: { $0.id == selectedProviderID }) {
            selectedProviderID = llmProviders.first?.id
        }
    }

    private func bootstrapWorkspaceShell() async {
        let layout = try? appGroupContainer.prepareDirectoryLayout()
        let initialCwd = layout?.repos.path ?? appGroupContainer.rootURL.path
        if selectedWorkspacePath.isEmpty {
            selectedWorkspacePath = initialCwd
        }
        reloadDetectedPorts(for: selectedWorkspacePath)

        do {
            database = try VibeArborDatabase(appGroupContainer: appGroupContainer)
        } catch {
            database = nil
        }

        let cliRouter = InternalCLIRouter(
            appGroupContainer: appGroupContainer,
            sshKeyManager: sshKeyManager,
            terminalSessionsProvider: { [shellSessionManager] in
                await shellSessionManager.listSessions()
            },
            panesHandler: { args, cwd in
                await self.handlePanesCLI(args: args, cwd: cwd)
            },
            browserHandler: { args, cwd in
                await self.handleBrowserCLI(args: args, cwd: cwd)
            },
            pagesHandler: { args, cwd in
                await self.handlePagesCLI(args: args, cwd: cwd)
            },
            tasksHandler: { args, cwd in
                await self.handleTasksCLI(args: args, cwd: cwd)
            }
        )
        internalCLIRouter = cliRouter

        let canExecute: @Sendable () async -> Bool = { [entitlementGate] in
            await MainActor.run { entitlementGate.canExecute }
        }

        let fallbackSandboxRoot = layout?.repos.path ?? initialCwd
        let baseRouter = CompositeExternalCommandRouter(
            internalCLIRouter: cliRouter,
            gitHandler: { [gitWorkerHost, sshKeyManager, canExecute] argv, cwd, _ in
                guard await canExecute() else {
                    return (1, "", Self.readOnlyExecuteMessage)
                }

                let requiresNetworkCredentials = Self.isGitNetworkCommand(argv)
                let preferredKey: SSHKeyMetadata?
                let pem: String?
                if requiresNetworkCredentials {
                    let keys = (try? sshKeyManager.listKeys()) ?? []
                    preferredKey = keys.first
                    pem = preferredKey.flatMap { try? sshKeyManager.loadPrivateKeyPEM(for: $0.id) }
                } else {
                    preferredKey = nil
                    pem = nil
                }

                do {
                    let output = try await gitWorkerHost.runGitCLI(
                        argv: argv,
                        cwd: cwd,
                        sshPrivateKeyPEM: pem,
                        sshPublicKey: preferredKey?.publicKeyOpenSSH
                    )
                    return (output.exitCode, output.stdout, output.stderr)
                } catch {
                    return (1, "", "Git worker error: \(error.localizedDescription)\n")
                }
            },
            bunHandler: { [bunWorkerHost, canExecute] argv, cwd, _ in
                guard await canExecute() else {
                    return (1, "", Self.readOnlyExecuteMessage)
                }

                await bunWorkerHost.ensureWorkerRunning()
                let scopedSandbox = await MainActor.run {
                    self.resolveBunSandboxRoot(preferredPath: cwd, fallback: fallbackSandboxRoot, layout: layout)
                }
                if let output = await bunWorkerHost.runDiagnosticCommand(
                    argv: argv,
                    cwd: cwd,
                    env: ["VIBEARBOR_SANDBOX_ROOT": scopedSandbox]
                ) {
                    return output
                }
                return (1, "", "Bun worker command failed.\n")
            }
        )

        let rootRouter = RootExternalCommandRouter(
            composite: baseRouter,
            agentWorkerHost: agentWorkerHost,
            orchestratorProvider: { [liveOrchestratorBox] in
                (liveOrchestratorBox.current.state, liveOrchestratorBox.current.mode)
            },
            canExecute: canExecute
        )

        let nativeBridge = NativeShellRuntimeBridge(
            initialCwd: initialCwd,
            sandboxRoot: fallbackSandboxRoot,
            router: rootRouter
        )
        let gatedBridge = GatedShellRuntimeBridge(
            underlying: nativeBridge,
            initialCwd: initialCwd,
            canExecute: canExecute
        )
        _ = await shellSessionManager.createSession(title: "Main", initialCwd: initialCwd, bridge: gatedBridge)
        shellBridge = gatedBridge

        // Wire live out-of-process tools for ACPOrchestrator
        let wiredOrchestrator = ACPOrchestrator(
            llmClient: llmClient,
            permissionPolicy: permissionPolicy,
            toolExecutor: { [agentWorkerHost, gitWorkerHost, bunWorkerHost, entitlementGate] toolCall, worktreeRoot in
                try await Self.executeACPTool(
                    toolCall: toolCall,
                    worktreeRoot: worktreeRoot,
                    agentWorkerHost: agentWorkerHost,
                    gitWorkerHost: gitWorkerHost,
                    bunWorkerHost: bunWorkerHost,
                    externalRouter: rootRouter,
                    entitlementGate: entitlementGate
                )
            }
        )
        liveOrchestratorBox.current = wiredOrchestrator
        acpOrchestrator = wiredOrchestrator
    }

    private func resolveBunSandboxRoot(
        preferredPath: String,
        fallback: String,
        layout: AppGroupContainer.LayoutURLs?
    ) -> String {
        let candidate = !selectedWorkspacePath.isEmpty ? selectedWorkspacePath : preferredPath
        guard let layout else { return fallback }
        let reposPrefix = layout.repos.standardizedFileURL.path
        let worktreesPrefix = layout.worktrees.standardizedFileURL.path
        let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
        if standardized.hasPrefix(reposPrefix) || standardized.hasPrefix(worktreesPrefix) {
            return standardized
        }
        return fallback
    }

    private static func executeACPTool(
        toolCall: LLMToolCall,
        worktreeRoot: String,
        agentWorkerHost: AgentWorkerHost,
        gitWorkerHost: GitWorkerHost,
        bunWorkerHost: BunWorkerHost,
        externalRouter: ExternalCommandRouting,
        entitlementGate: EntitlementGate
    ) async throws -> ACPToolExecutionOutput {
        let kind = ACPOrchestrator.inferToolKind(from: toolCall.name)
        let isAllowed = await MainActor.run {
            entitlementGate.canMutate && entitlementGate.canExecute
        }
        guard isAllowed else {
            return ACPToolExecutionOutput(
                toolKind: kind,
                title: toolCall.name,
                outputSummary: Self.readOnlyAgentToolMessage,
                diffPatch: nil,
                status: "failed"
            )
        }

        let args = (try? JSONSerialization.jsonObject(with: Data(toolCall.argumentsJSON.utf8)) as? [String: Any]) ?? [:]

        switch kind {
        case .readFile:
            let path = (args["path"] as? String) ?? (args["relativePath"] as? String) ?? ""
            let result = try await agentWorkerHost.hashLineReadFile(worktreePath: worktreeRoot, relativePath: path)
            return ACPToolExecutionOutput(
                toolKind: .readFile,
                title: "Read \(path)",
                outputSummary: result.stdout.isEmpty ? result.stderr : result.stdout,
                diffPatch: nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )

        case .editFileHashline:
            let path = (args["path"] as? String) ?? (args["relativePath"] as? String) ?? ""
            let editsJSON: String = {
                if let str = args["editsJSON"] as? String { return str }
                if let arr = args["edits"],
                   let data = try? JSONSerialization.data(withJSONObject: arr),
                   let str = String(data: data, encoding: .utf8)
                {
                    return str
                }
                return "[]"
            }()
            let result = try await agentWorkerHost.hashLineApplyEdit(
                worktreePath: worktreeRoot,
                relativePath: path,
                editsJSON: editsJSON
            )
            return ACPToolExecutionOutput(
                toolKind: .editFileHashline,
                title: "Edit \(path)",
                outputSummary: result.exitCode == 0 ? "Applied atomic hashline edit." : result.stderr,
                diffPatch: result.exitCode == 0 ? result.stdout : nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )

        case .gitCommand:
            let command = (args["command"] as? String) ?? "status"
            let rawArgv = command.split(whereSeparator: \.isWhitespace).map(String.init)
            let argv = rawArgv.first?.lowercased() == "git" ? Array(rawArgv.dropFirst()) : rawArgv
            let out = try await gitWorkerHost.runGitCLI(argv: argv, cwd: worktreeRoot)
            return ACPToolExecutionOutput(
                toolKind: .gitCommand,
                title: "git \(argv.joined(separator: " "))",
                outputSummary: out.stdout + out.stderr,
                diffPatch: nil,
                status: out.exitCode == 0 ? "completed" : "failed"
            )

        case .bunCommand:
            let command = (args["command"] as? String) ?? "--version"
            let argv = command.split(whereSeparator: \.isWhitespace).map(String.init)
            await bunWorkerHost.ensureWorkerRunning()
            if let out = await bunWorkerHost.runDiagnosticCommand(argv: argv, cwd: worktreeRoot, env: [:]) {
                return ACPToolExecutionOutput(
                    toolKind: .bunCommand,
                    title: "bun \(argv.joined(separator: " "))",
                    outputSummary: out.stdout + out.stderr,
                    diffPatch: nil,
                    status: out.exitCode == 0 ? "completed" : "failed"
                )
            }
            return ACPToolExecutionOutput(
                toolKind: .bunCommand,
                title: command,
                outputSummary: "Bun worker unavailable.",
                diffPatch: nil,
                status: "failed"
            )

        default:
            let command = (args["command"] as? String) ?? ""
            let scopedBridge = NativeShellRuntimeBridge(
                initialCwd: worktreeRoot,
                sandboxRoot: worktreeRoot,
                router: externalRouter
            )
            let result = await scopedBridge.eval(command)
            return ACPToolExecutionOutput(
                toolKind: kind,
                title: command.isEmpty ? toolCall.name : command,
                outputSummary: result.stdout + result.stderr,
                diffPatch: nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )
        }
    }

    private nonisolated static func isGitNetworkCommand(_ argv: [String]) -> Bool {
        var index = 0
        while index < argv.count {
            let arg = argv[index]
            if arg == "-C" || arg == "-c" || arg == "--git-dir" || arg == "--work-tree" {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            return gitNetworkSubcommands.contains(arg.lowercased())
        }
        return false
    }

    private func fetchWorktrees(repoPath: String) async -> [GitWorktreeInfo] {
        switch nativeGit.worktreeList(repoPath: repoPath) {
        case let .success(list):
            return list
        case .failure:
            return []
        }
    }

    private func cloneRepository(
        cloneURL: String,
        destinationName: String,
        account: ForgeAccount?,
        sshKey: SSHKeyMetadata?
    ) async throws {
        guard entitlementGate.canMutate else {
            throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
        }

        let layout = try appGroupContainer.prepareDirectoryLayout()
        let destinationURL = try WorkspacePathValidator.resolveValidatedChildDirectory(
            named: destinationName,
            inside: layout.repos,
            kind: "repository folder"
        )
        let destination = destinationURL.path

        let pem = try sshKey.flatMap { try sshKeyManager.loadPrivateKeyPEM(for: $0.id) }
        let token = try account.flatMap { try forgeAccountStore.loadToken(for: $0) }

        let output = try await gitWorkerHost.runGitCLI(
            argv: ["clone", cloneURL, destination],
            cwd: layout.repos.path,
            sshPrivateKeyPEM: pem,
            sshPublicKey: sshKey?.publicKeyOpenSSH,
            httpsUsername: account?.username,
            httpsToken: token
        )
        guard output.exitCode == 0 else {
            throw NSError(
                domain: "VibeArborGitClone",
                code: Int(output.exitCode),
                userInfo: [NSLocalizedDescriptionKey: output.stderr.isEmpty ? output.stdout : output.stderr]
            )
        }
        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
    }

    private func createWorktree(
        repoPath: String,
        branch: String,
        worktreeName: String,
        createBranch: Bool
    ) async throws {
        guard entitlementGate.canMutate else {
            throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
        }

        let layout = try appGroupContainer.prepareDirectoryLayout()
        let repoName = URL(fileURLWithPath: repoPath).lastPathComponent
        let repoWorktreesRoot = try WorkspacePathValidator.resolveValidatedChildDirectory(
            named: repoName,
            inside: layout.worktrees,
            kind: "repository worktree group"
        )
        let wtURL = try WorkspacePathValidator.resolveValidatedChildDirectory(
            named: worktreeName,
            inside: repoWorktreesRoot,
            kind: "worktree folder"
        )
        try FileManager.default.createDirectory(
            at: repoWorktreesRoot,
            withIntermediateDirectories: true
        )

        let output = nativeGit.worktreeAdd(
            repoPath: repoPath,
            name: worktreeName,
            worktreePath: wtURL.path,
            branch: branch,
            createBranch: createBranch
        )
        guard output.exitCode == 0 else {
            throw NSError(
                domain: "VibeArborWorktree",
                code: Int(output.exitCode),
                userInfo: [NSLocalizedDescriptionKey: output.stderr.isEmpty ? output.stdout : output.stderr]
            )
        }
        selectedWorkspacePath = wtURL.path
        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
    }

    private func checkoutPRAsWorktree(
        repoPath: String,
        pullRequest: ForgePullRequest,
        account: ForgeAccount?
    ) async throws {
        guard entitlementGate.canMutate else {
            throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
        }

        let token = try account.flatMap { try forgeAccountStore.loadToken(for: $0) }
        let fetchResult = try await gitWorkerHost.runGitCLI(
            argv: ["fetch", "origin", pullRequest.sourceBranch],
            cwd: repoPath,
            httpsUsername: account?.username,
            httpsToken: token
        )
        guard fetchResult.exitCode == 0 else {
            throw NSError(
                domain: "VibeArborPRCheckout",
                code: Int(fetchResult.exitCode),
                userInfo: [NSLocalizedDescriptionKey: fetchResult.stderr]
            )
        }
        try await createWorktree(
            repoPath: repoPath,
            branch: pullRequest.sourceBranch,
            worktreeName: "pr-\(pullRequest.number)",
            createBranch: false
        )
    }

    // MARK: - InternalCLIRouter M3 Handlers

    private func handlePanesCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        return await MainActor.run {
            switch action {
            case "list":
                let panes = SplitPaneTreeEngine.allPanes(in: workspaceLayout)
                var lines = [
                    "Panes (\(panes.count)) sidebarOpen=\(workspaceLayout.sidebar.open) sidebarFullScreen=\(workspaceLayout.sidebar.fullScreen):",
                ]
                for pane in panes {
                    let marker = pane.id == focusedPaneID ? "*" : "-"
                    lines.append("\(marker) \(pane.id.uuidString) | \(pane.kind.rawValue) | \(pane.title)")
                }
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: lines.joined(separator: "\n") + "\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "equalize":
                workspaceLayout = SplitPaneTreeEngine.equalize(in: workspaceLayout)
                return ShellExecutionResult(exitCode: 0, stdout: "Equalized splits.\n", stderr: "", updatedCwd: cwd)

            case "sidebar":
                let sub = rest.first?.lowercased() ?? "toggle"
                switch sub {
                case "show", "open":
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(in: workspaceLayout, open: true)
                case "hide", "close":
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(in: workspaceLayout, open: false, fullScreen: false)
                case "fullscreen":
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(in: workspaceLayout, open: true, fullScreen: true)
                case "normal", "exit-fullscreen":
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(in: workspaceLayout, open: true, fullScreen: false)
                case "toggle":
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(in: workspaceLayout, open: !workspaceLayout.sidebar.open)
                default:
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: panes sidebar <show|hide|fullscreen|normal|toggle>\n",
                        updatedCwd: cwd
                    )
                }
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Sidebar open=\(workspaceLayout.sidebar.open) fullScreen=\(workspaceLayout.sidebar.fullScreen)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "open":
                let rawKind = rest.first?.lowercased() ?? "changes"
                guard let kind = Self.parsePaneKind(rawKind) else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Unknown pane kind '\(rawKind)'. Expected: changes|editor|browser|pages|terminal|agent\n",
                        updatedCwd: cwd
                    )
                }
                let targetArg = rest.dropFirst().first
                let validatedURL: String? = if kind == .browser, let targetArg {
                    (try? BrowserURLPolicy.validateAndNormalize(targetArg))?.absoluteString
                } else {
                    nil
                }
                if kind == .browser, targetArg != nil, validatedURL == nil {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Disallowed or invalid browser URL.\n",
                        updatedCwd: cwd
                    )
                }

                let descriptor = makePaneDescriptor(for: kind)
                let result = SplitPaneTreeEngine.openSidebarPane(
                    in: workspaceLayout,
                    kind: kind,
                    title: descriptor.title,
                    filePath: kind == .editor ? targetArg : nil,
                    urlString: kind == .browser ? (validatedURL ?? descriptor.urlString) : nil,
                    pageSlug: kind == .pages ? targetArg : nil
                )
                workspaceLayout = result.state
                focusedPaneID = result.paneID
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Opened \(kind.rawValue) pane \(result.paneID.uuidString)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "split":
                let dirRaw = rest.first?.lowercased() ?? "right"
                let direction: SplitInsertionDirection
                let kindIndex: Int
                if let parsed = Self.parseSplitDirection(dirRaw) {
                    direction = parsed
                    kindIndex = 1
                } else {
                    direction = .right
                    kindIndex = 0
                }
                let kindRaw = rest.dropFirst(kindIndex).first?.lowercased() ?? "terminal"
                guard let kind = Self.parsePaneKind(kindRaw) else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Unknown pane kind '\(kindRaw)'\n",
                        updatedCwd: cwd
                    )
                }
                let newPane = makePaneDescriptor(for: kind)
                if let targetID = focusedPaneID ?? workspaceLayout.tabs.first?.panes.first?.id {
                    workspaceLayout = SplitPaneTreeEngine.split(
                        in: workspaceLayout,
                        paneID: targetID,
                        direction: direction,
                        newPane: newPane
                    )
                } else {
                    let result = SplitPaneTreeEngine.newTab(in: workspaceLayout, pane: newPane)
                    workspaceLayout = result.state
                }
                focusedPaneID = newPane.id
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Split \(direction.rawValue) with \(kind.rawValue) pane \(newPane.id.uuidString)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "new-tab":
                let inSidebar = rest.contains("--sidebar")
                let nonFlags = rest.filter { !$0.hasPrefix("--") }
                let kindRaw = nonFlags.first?.lowercased() ?? "terminal"
                guard let kind = Self.parsePaneKind(kindRaw) else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Unknown pane kind '\(kindRaw)'\n",
                        updatedCwd: cwd
                    )
                }
                let pane = makePaneDescriptor(for: kind)
                let result = SplitPaneTreeEngine.newTab(in: workspaceLayout, pane: pane, inSidebar: inSidebar)
                workspaceLayout = result.state
                focusedPaneID = pane.id
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Created tab \(result.tabID.uuidString) with pane \(pane.id.uuidString)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "close":
                let explicitID = rest.first.flatMap(UUID.init(uuidString:))
                guard let targetID = explicitID ?? focusedPaneID else {
                    return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No pane to close.\n", updatedCwd: cwd)
                }
                workspaceLayout = SplitPaneTreeEngine.close(in: workspaceLayout, paneID: targetID)
                if focusedPaneID == targetID {
                    focusedPaneID = SplitPaneTreeEngine.allPanes(in: workspaceLayout).first?.id
                }
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Closed pane \(targetID.uuidString)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "resize":
                guard let first = rest.first else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: panes resize [paneID] <ratio>\n",
                        updatedCwd: cwd
                    )
                }
                let targetID: UUID?
                let ratioVal: Double?
                if let parsedID = UUID(uuidString: first), rest.count >= 2 {
                    targetID = parsedID
                    ratioVal = Double(rest[1])
                } else {
                    targetID = focusedPaneID ?? workspaceLayout.tabs.first?.panes.first?.id
                    ratioVal = Double(first)
                }
                guard let paneID = targetID, let ratio = ratioVal else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: panes resize [paneID] <ratio>\n",
                        updatedCwd: cwd
                    )
                }
                workspaceLayout = SplitPaneTreeEngine.resize(in: workspaceLayout, paneID: paneID, ratio: ratio)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Resized pane \(paneID.uuidString) to \(ratio)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "swap":
                guard rest.count >= 2,
                      let paneA = UUID(uuidString: rest[0]),
                      let paneB = UUID(uuidString: rest[1])
                else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: panes swap <paneA-uuid> <paneB-uuid>\n",
                        updatedCwd: cwd
                    )
                }
                workspaceLayout = SplitPaneTreeEngine.swap(in: workspaceLayout, paneA: paneA, paneB: paneB)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Swapped panes \(paneA.uuidString) and \(paneB.uuidString)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            default:
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Unknown panes action '\(action)'\n",
                    updatedCwd: cwd
                )
            }
        }
    }

    private func handleBrowserCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        if ["open", "navigate", "eval", "screenshot"].contains(action) {
            let canExecute = await MainActor.run { entitlementGate.canExecute }
            guard canExecute else {
                return ShellExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: Self.readOnlyExecuteMessage,
                    updatedCwd: cwd
                )
            }
        }

        switch action {
        case "list":
            let output: String = await MainActor.run {
                let panes = browserBridge.listPanes(workspaceID: activeWorkspaceID)
                if panes.isEmpty {
                    return "Browser panes: 0\n"
                }
                let lines = panes.map { pane in
                    "- \(pane.paneID.uuidString) | \(pane.title) | \(pane.currentURL ?? "<none>") | lan=\(pane.allowLAN)"
                }
                return "Browser panes (\(panes.count)):\n" + lines.joined(separator: "\n") + "\n"
            }
            return ShellExecutionResult(exitCode: 0, stdout: output, stderr: "", updatedCwd: cwd)

        case "open":
            guard let urlArg = rest.first else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: browser open <url> [--lan]\n",
                    updatedCwd: cwd
                )
            }
            let allowLAN = rest.contains("--lan")
            return await MainActor.run {
                do {
                    let summary = try browserBridge.open(
                        workspaceID: activeWorkspaceID,
                        urlString: urlArg,
                        allowLAN: allowLAN
                    )
                    return ShellExecutionResult(
                        exitCode: 0,
                        stdout: "Opened browser pane \(summary.paneID.uuidString) -> \(summary.currentURL ?? urlArg)\n",
                        stderr: "",
                        updatedCwd: cwd
                    )
                } catch {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "\(error.localizedDescription)\n",
                        updatedCwd: cwd
                    )
                }
            }

        case "navigate":
            guard !rest.isEmpty else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: browser navigate [paneID] <url>\n",
                    updatedCwd: cwd
                )
            }
            return await MainActor.run {
                do {
                    let targetPaneID: UUID
                    let urlString: String
                    if rest.count >= 2, let parsed = UUID(uuidString: rest[0]) {
                        targetPaneID = parsed
                        urlString = rest[1]
                    } else if let firstPane = browserBridge.listPanes(workspaceID: activeWorkspaceID).first {
                        targetPaneID = firstPane.paneID
                        urlString = rest[0]
                    } else {
                        return ShellExecutionResult(
                            exitCode: 1,
                            stdout: "",
                            stderr: "No browser pane open in active workspace.\n",
                            updatedCwd: cwd
                        )
                    }
                    try browserBridge.navigate(workspaceID: activeWorkspaceID, paneID: targetPaneID, urlString: urlString)
                    return ShellExecutionResult(
                        exitCode: 0,
                        stdout: "Navigated pane \(targetPaneID.uuidString) to \(urlString)\n",
                        stderr: "",
                        updatedCwd: cwd
                    )
                } catch {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "\(error.localizedDescription)\n",
                        updatedCwd: cwd
                    )
                }
            }

        case "console":
            let output: ShellExecutionResult = await MainActor.run {
                let explicitID = rest.first.flatMap(UUID.init(uuidString:))
                guard let paneID = explicitID ?? browserBridge.listPanes(workspaceID: activeWorkspaceID).first?.paneID else {
                    return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No browser pane available.\n", updatedCwd: cwd)
                }
                let logs = browserBridge.consoleLogs(workspaceID: activeWorkspaceID, paneID: paneID, maxLines: 100)
                if logs.isEmpty {
                    return ShellExecutionResult(exitCode: 0, stdout: "Console logs: 0\n", stderr: "", updatedCwd: cwd)
                }
                let formatted = logs.map { "[\($0.level.badgeText)] \($0.message)" }.joined(separator: "\n")
                return ShellExecutionResult(exitCode: 0, stdout: formatted + "\n", stderr: "", updatedCwd: cwd)
            }
            return output

        case "network":
            let output: ShellExecutionResult = await MainActor.run {
                let explicitID = rest.first.flatMap(UUID.init(uuidString:))
                guard let paneID = explicitID ?? browserBridge.listPanes(workspaceID: activeWorkspaceID).first?.paneID else {
                    return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No browser pane available.\n", updatedCwd: cwd)
                }
                let logs = browserBridge.networkLogs(workspaceID: activeWorkspaceID, paneID: paneID, maxLines: 100)
                if logs.isEmpty {
                    return ShellExecutionResult(exitCode: 0, stdout: "Network logs: 0\n", stderr: "", updatedCwd: cwd)
                }
                let formatted = logs.map { entry in
                    "\(entry.kind.rawValue.uppercased()) \(entry.method) \(entry.statusCode.map(String.init) ?? "-") \(entry.url)"
                }.joined(separator: "\n")
                return ShellExecutionResult(exitCode: 0, stdout: formatted + "\n", stderr: "", updatedCwd: cwd)
            }
            return output

        case "eval":
            guard !rest.isEmpty else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: browser eval [paneID] <js-code>\n",
                    updatedCwd: cwd
                )
            }
            let resolved: (UUID, String, UUID)? = await MainActor.run {
                let wsID = activeWorkspaceID
                if rest.count >= 2, let parsed = UUID(uuidString: rest[0]) {
                    return (wsID, rest.dropFirst().joined(separator: " "), parsed)
                }
                if let first = browserBridge.listPanes(workspaceID: wsID).first {
                    return (wsID, rest.joined(separator: " "), first.paneID)
                }
                return nil
            }
            guard let (wsID, code, paneID) = resolved else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No browser pane available.\n", updatedCwd: cwd)
            }
            guard BrowserURLPolicy.isAllowedReadOnlyAutomatedEval(code) else {
                return ShellExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "Blocked automated browser eval: only safe read-only DOM inspection expressions are permitted.\n",
                    updatedCwd: cwd
                )
            }
            do {
                let result = try await browserBridge.evaluateJS(
                    workspaceID: wsID,
                    paneID: paneID,
                    code: code,
                    enforceAutomatedPolicy: true
                )
                return ShellExecutionResult(exitCode: 0, stdout: result + "\n", stderr: "", updatedCwd: cwd)
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        case "screenshot":
            let resolved: (UUID, UUID)? = await MainActor.run {
                let explicitID = rest.first.flatMap(UUID.init(uuidString:))
                guard let paneID = explicitID ?? browserBridge.listPanes(workspaceID: activeWorkspaceID).first?.paneID else {
                    return nil
                }
                return (activeWorkspaceID, paneID)
            }
            guard let (wsID, paneID) = resolved else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No browser pane available.\n", updatedCwd: cwd)
            }
            do {
                let png = try await browserBridge.captureScreenshotPNG(workspaceID: wsID, paneID: paneID)
                let layout = try appGroupContainer.prepareDirectoryLayout()
                let outURL = layout.run.appendingPathComponent("browser-screenshot-\(Int(Date().timeIntervalSince1970)).png")
                try png.write(to: outURL, options: .atomic)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Saved screenshot (\(png.count) bytes) to \(outURL.path)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown browser action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handlePagesCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        switch action {
        case "list":
            let pages = localPageStore.listPages()
            if pages.isEmpty {
                return ShellExecutionResult(exitCode: 0, stdout: "Local pages: 0\n", stderr: "", updatedCwd: cwd)
            }
            let lines = pages.map { "- \($0.slug) | \($0.title) | \($0.directoryPath)" }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Local pages (\(pages.count)):\n" + lines.joined(separator: "\n") + "\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "publish":
            let canMutate = await MainActor.run { entitlementGate.canMutate }
            guard canMutate else {
                return ShellExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "\(Self.readOnlyMutationMessage)\n",
                    updatedCwd: cwd
                )
            }
            guard rest.count >= 2 else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: pages publish <slug> [title] <html>\n",
                    updatedCwd: cwd
                )
            }
            let slug = rest[0]
            let title = rest.count >= 3 ? rest[1] : slug
            let html = rest.count >= 3 ? rest.dropFirst(2).joined(separator: " ") : rest[1]
            let wsID = await MainActor.run { activeWorkspaceID }
            let db = await MainActor.run { database }
            do {
                let record = try localPageStore.publish(
                    slug: slug,
                    title: title,
                    htmlContent: html,
                    workspaceID: wsID
                )
                if let db {
                    do {
                        try await db.upsertLocalPage(record)
                    } catch {
                        Self.persistenceLogger.error(
                            "Failed to persist local page '\(record.slug, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Published page '\(record.slug)' at \(record.directoryPath)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown pages action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handleTasksCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())
        let db = await MainActor.run { database }

        guard let db else {
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "VibeArborDatabase is unavailable.\n",
                updatedCwd: cwd
            )
        }

        do {
            switch action {
            case "list":
                let tasks = try await db.listAllTasks()
                if tasks.isEmpty {
                    return ShellExecutionResult(exitCode: 0, stdout: "Tasks: 0\n", stderr: "", updatedCwd: cwd)
                }
                let lines = tasks.map { "- \($0.id.uuidString) | [\($0.status.rawValue)] \($0.title)" }
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Tasks (\(tasks.count)):\n" + lines.joined(separator: "\n") + "\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "create":
                let canMutate = await MainActor.run { entitlementGate.canMutate }
                guard canMutate else {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "\(Self.readOnlyMutationMessage)\n",
                        updatedCwd: cwd
                    )
                }
                let title = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: tasks create <title>\n",
                        updatedCwd: cwd
                    )
                }
                let project: ProjectRecord
                if let existing = try await db.listProjects().first {
                    project = existing
                } else {
                    let workspacePath = await MainActor.run { selectedWorkspacePath }
                    let fallbackPath = workspacePath.isEmpty ? cwd : workspacePath
                    let name = URL(fileURLWithPath: fallbackPath).lastPathComponent
                    let created = ProjectRecord(
                        name: name.isEmpty ? "default" : name,
                        rootPath: fallbackPath,
                        forgeKind: "local"
                    )
                    try await db.upsertProject(created)
                    project = created
                }

                let task = TaskRecord(projectID: project.id, title: title)
                try await db.upsertTask(task)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Created task \(task.id.uuidString) [\(task.status.rawValue)] \(task.title)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            case "update":
                let canMutate = await MainActor.run { entitlementGate.canMutate }
                guard canMutate else {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "\(Self.readOnlyMutationMessage)\n",
                        updatedCwd: cwd
                    )
                }
                guard rest.count >= 2,
                      let taskID = UUID(uuidString: rest[0]),
                      let status = Self.parseTaskStatus(rest[1])
                else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Usage: tasks update <taskID> <todo|inProgress|done|blocked> [title...]\n",
                        updatedCwd: cwd
                    )
                }
                guard let existing = try await db.fetchTask(id: taskID) else {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Task \(taskID.uuidString) not found.\n",
                        updatedCwd: cwd
                    )
                }
                let updatedTitle = rest.count >= 3 ? rest.dropFirst(2).joined(separator: " ") : existing.title
                let updated = TaskRecord(
                    id: existing.id,
                    projectID: existing.projectID,
                    workspaceID: existing.workspaceID,
                    title: updatedTitle,
                    description: existing.description,
                    status: status,
                    dependenciesJSON: existing.dependenciesJSON,
                    updatedAt: Date()
                )
                try await db.upsertTask(updated)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Updated task \(updated.id.uuidString) -> [\(updated.status.rawValue)] \(updated.title)\n",
                    stderr: "",
                    updatedCwd: cwd
                )

            default:
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Unknown tasks action '\(action)'\n",
                    updatedCwd: cwd
                )
            }
        } catch {
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "\(error.localizedDescription)\n",
                updatedCwd: cwd
            )
        }
    }

    private nonisolated static func parsePaneKind(_ raw: String) -> PaneKind? {
        switch raw.lowercased() {
        case "terminal", "term":
            return .terminal
        case "agent", "chat", "chatacp", "acp":
            return .chatACP
        case "editor", "code":
            return .editor
        case "changes", "diff", "git":
            return .changes
        case "browser", "web":
            return .browser
        case "pages", "page":
            return .pages
        default:
            return nil
        }
    }

    private nonisolated static func parseSplitDirection(_ raw: String) -> SplitInsertionDirection? {
        switch raw.lowercased() {
        case "left": return .left
        case "right": return .right
        case "up": return .up
        case "down": return .down
        default: return nil
        }
    }

    private nonisolated static func parseTaskStatus(_ raw: String) -> TaskStatus? {
        switch raw.lowercased() {
        case "todo": return .todo
        case "inprogress", "in_progress", "in-progress": return .inProgress
        case "done": return .done
        case "blocked": return .blocked
        default: return nil
        }
    }

    private nonisolated static func parseRemoteSlug(from rawRemoteURL: String) -> (owner: String, repo: String, fullPath: String)? {
        let trimmed = rawRemoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let rawPath: String
        if let url = URL(string: trimmed), url.scheme != nil {
            rawPath = url.path
        } else if let colonIdx = trimmed.firstIndex(of: ":") {
            rawPath = String(trimmed[trimmed.index(after: colonIdx)...])
        } else {
            rawPath = trimmed
        }

        var cleaned = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleaned.hasSuffix(".git") {
            cleaned = String(cleaned.dropLast(4))
        }
        let segments = cleaned.split(separator: "/").map(String.init)
        guard segments.count >= 2 else { return nil }
        return (owner: segments[0], repo: segments[1], fullPath: segments.joined(separator: "/"))
    }

    // MARK: - M1 Automated Simulator Smoke Hook

    #if DEBUG
    private func runAutoM1SmokeIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m1-smoke") else {
            return
        }

        let logger = Self.m1SmokeLogger
        logger.notice("Starting --auto-m1-smoke verification…")

        do {
            let layout = try appGroupContainer.prepareDirectoryLayout()

            await bunWorkerHost.discoverWorkers()
            await gitWorkerHost.discoverWorkers()
            logger.notice("Bun discovered: \(bunWorkerHost.discoveredBundleIDs.joined(separator: ","), privacy: .public)")
            logger.notice("Git discovered: \(gitWorkerHost.discoveredBundleIDs.joined(separator: ","), privacy: .public)")
            guard !bunWorkerHost.discoveredBundleIDs.isEmpty, !gitWorkerHost.discoveredBundleIDs.isEmpty else {
                throw SmokeFailure.step("Discovery failed — missing bun or git extension")
            }

            await gitWorkerHost.spawnWorker()
            guard case let .running(gitVer, gitPID, _) = gitWorkerHost.state else {
                throw SmokeFailure.step("GitCommandWorker failed to reach .running state: \(String(describing: gitWorkerHost.state))")
            }
            logger.notice("GitCommandWorker running PID=\(gitPID) version=\(gitVer, privacy: .public)")

            let smokeRoot = layout.worktrees.appendingPathComponent("m1-smoke-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let repoDir = smokeRoot.appendingPathComponent("repo", isDirectory: true)
            let wtDir = smokeRoot.appendingPathComponent("wt-feat-smoke", isDirectory: true)
            try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

            let initOut = try await gitWorkerHost.runGitCLI(argv: ["init"], cwd: repoDir.path)
            guard initOut.exitCode == 0 else {
                throw SmokeFailure.step("git init failed: \(initOut.stderr)")
            }

            let indexURL = repoDir.appendingPathComponent("index.ts")
            try Data("export const hello = \"vibearbor\";\n".utf8).write(to: indexURL)

            let addOut = try await gitWorkerHost.runGitCLI(argv: ["add", "."], cwd: repoDir.path)
            guard addOut.exitCode == 0 else {
                throw SmokeFailure.step("git add failed: \(addOut.stderr)")
            }

            let commitOut = try await gitWorkerHost.runGitCLI(
                argv: ["-c", "user.name=VibeArbor Smoke", "-c", "user.email=smoke@vibearbor.app", "commit", "-m", "init"],
                cwd: repoDir.path
            )
            guard commitOut.exitCode == 0 else {
                throw SmokeFailure.step("git commit failed: \(commitOut.stderr)")
            }

            let wtAddOut = try await gitWorkerHost.runGitCLI(
                argv: ["worktree", "add", "-b", "feat/smoke", wtDir.path],
                cwd: repoDir.path
            )
            guard wtAddOut.exitCode == 0 else {
                throw SmokeFailure.step("git worktree add failed: \(wtAddOut.stderr)")
            }

            let wtListOut = try await gitWorkerHost.runGitCLI(
                argv: ["worktree", "list", "--porcelain"],
                cwd: repoDir.path
            )
            guard wtListOut.exitCode == 0, wtListOut.stdout.contains("feat/smoke") else {
                throw SmokeFailure.step("git worktree list failed: \(wtListOut.stdout) \(wtListOut.stderr)")
            }

            guard let bridge = shellBridge else {
                throw SmokeFailure.step("NativeShellRuntimeBridge not initialized")
            }

            let rgResult = await bridge.eval("cd \(repoDir.path) && rg vibearbor index.ts")
            guard rgResult.exitCode == 0, rgResult.stdout.contains("vibearbor") else {
                throw SmokeFailure.step("Shell rg failed (exit \(rgResult.exitCode)): \(rgResult.stdout) \(rgResult.stderr)")
            }

            let jqResult = await bridge.eval("echo '{\"ok\":true}' | jq -r .ok")
            guard jqResult.exitCode == 0, jqResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" else {
                throw SmokeFailure.step("Shell jq failed (exit \(jqResult.exitCode)): \(jqResult.stdout) \(jqResult.stderr)")
            }

            let dockerResult = await bridge.eval("docker compose up")
            guard dockerResult.exitCode != 0 || !dockerResult.stdout.isEmpty || !dockerResult.stderr.isEmpty else {
                throw SmokeFailure.step("Shell docker compose stub produced empty output")
            }

            let varborResult = await bridge.eval("varbor version")
            guard varborResult.exitCode == 0, varborResult.stdout.contains("VibeArbor CLI") else {
                throw SmokeFailure.step("Shell varbor version failed (exit \(varborResult.exitCode)): \(varborResult.stdout) \(varborResult.stderr)")
            }

            let sshMeta: SSHKeyMetadata
            do {
                let secManager = SSHKeyManager(keychain: SecurityKeychainStore(), appGroupContainer: appGroupContainer)
                sshMeta = try secManager.generateKey(label: "m1-smoke-ed25519", algorithm: .ed25519, requireBiometrics: false)
            } catch {
                let memManager = SSHKeyManager(keychain: InMemoryKeychainStore(), appGroupContainer: appGroupContainer)
                sshMeta = try memManager.generateKey(label: "m1-smoke-ed25519", algorithm: .ed25519, requireBiometrics: false)
            }

            guard sshMeta.publicKeyOpenSSH.hasPrefix("ssh-ed25519 "),
                  sshMeta.fingerprintSHA256.hasPrefix("SHA256:")
            else {
                throw SmokeFailure.step("Invalid SSH key format")
            }

            activeSmokeStatus = "M1_SMOKE_ALL_PASS"
            logger.notice("M1_SMOKE_ALL_PASS")
        } catch {
            let message = "M1_SMOKE_FAIL: \(error.localizedDescription)"
            activeSmokeStatus = message
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - M2 Automated Simulator Smoke Hook

    private func runAutoM2SmokeIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m2-smoke") else {
            return
        }

        let logger = Self.m2SmokeLogger
        logger.notice("Starting --auto-m2-smoke verification…")

        do {
            let layout = try appGroupContainer.prepareDirectoryLayout()

            // 1. Discover all 3 ExtensionFoundation workers
            await bunWorkerHost.discoverWorkers()
            await gitWorkerHost.discoverWorkers()
            await agentWorkerHost.discoverWorkers()
            logger.notice("Discovered Bun=\(bunWorkerHost.discoveredBundleIDs, privacy: .public) Git=\(gitWorkerHost.discoveredBundleIDs, privacy: .public) Agent=\(agentWorkerHost.discoveredBundleIDs, privacy: .public)")

            guard !bunWorkerHost.discoveredBundleIDs.isEmpty,
                  !gitWorkerHost.discoveredBundleIDs.isEmpty,
                  !agentWorkerHost.discoveredBundleIDs.isEmpty
            else {
                throw SmokeFailure.step("Missing one or more ExtensionFoundation workers during discovery")
            }

            // 2. Spawn AgentRuntimeWorker, ping, and execute out-of-process hashline read + atomic edit + unified diff
            await agentWorkerHost.spawnWorker()
            guard case let .running(agentVer, agentPID, _) = agentWorkerHost.state else {
                throw SmokeFailure.step("AgentRuntimeWorker failed to reach .running: \(String(describing: agentWorkerHost.state))")
            }
            logger.notice("AgentRuntimeWorker running PID=\(agentPID) version=\(agentVer, privacy: .public)")

            let m2Worktree = layout.worktrees.appendingPathComponent("m2-smoke", isDirectory: true)
            try FileManager.default.createDirectory(at: m2Worktree, withIntermediateDirectories: true)
            let helloURL = m2Worktree.appendingPathComponent("hello.ts")
            try Data("export const greeting = \"old\";\n".utf8).write(to: helloURL)

            let readRes = try await agentWorkerHost.hashLineReadFile(
                worktreePath: m2Worktree.path,
                relativePath: "hello.ts"
            )
            guard readRes.exitCode == 0,
                  let firstLine = readRes.stdout.components(separatedBy: .newlines).first,
                  let anchor = firstLine.split(separator: "|", maxSplits: 1).first.map(String.init),
                  anchor.contains("#")
            else {
                throw SmokeFailure.step("hashLineReadFile failed: exit=\(readRes.exitCode) out=\(readRes.stdout) err=\(readRes.stderr)")
            }

            let editsPayload = [
                [
                    "op": "replace",
                    "anchor": anchor,
                    "content": "export const greeting: string = \"VibeArbor\";",
                ],
            ]
            let editsData = try JSONSerialization.data(withJSONObject: editsPayload)
            let editsJSON = String(data: editsData, encoding: .utf8) ?? "[]"

            let applyRes = try await agentWorkerHost.hashLineApplyEdit(
                worktreePath: m2Worktree.path,
                relativePath: "hello.ts",
                editsJSON: editsJSON
            )
            guard applyRes.exitCode == 0, applyRes.stdout.contains("+export const greeting") else {
                throw SmokeFailure.step("hashLineApplyEdit failed: exit=\(applyRes.exitCode) out=\(applyRes.stdout) err=\(applyRes.stderr)")
            }
            let updatedHello = try String(contentsOf: helloURL, encoding: .utf8)
            guard updatedHello.contains("VibeArbor") else {
                throw SmokeFailure.step("hello.ts was not updated atomically")
            }
            logger.notice("AgentRuntimeWorker hashline read/edit + diff OK:\n\(applyRes.stdout, privacy: .public)")

            // 3. BunRuntimeWorker: --version, JS/TS + bun:sqlite, bun test, and shim resolution
            await bunWorkerHost.ensureWorkerRunning()
            guard let verOut = await bunWorkerHost.runDiagnosticCommand(
                argv: ["--version"],
                cwd: m2Worktree.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": layout.internalRoot.path]
            ), verOut.exitCode == 0 else {
                throw SmokeFailure.step("Bun --version failed")
            }
            logger.notice("Bun version: \(verOut.stdout, privacy: .public)")

            let sqliteScriptURL = m2Worktree.appendingPathComponent("sqlite-smoke.ts")
            let sqliteScript = """
            import { Database } from "bun:sqlite";
            const db = new Database(":memory:");
            db.exec("CREATE TABLE t(id INTEGER, name TEXT); INSERT INTO t VALUES (1, 'VibeArbor');");
            const row = db.query("SELECT name FROM t").get() as { name: string };
            console.log(row.name);
            """
            try Data(sqliteScript.utf8).write(to: sqliteScriptURL)

            let sqliteOut = await bunWorkerHost.runDiagnosticCommand(
                argv: ["run", "sqlite-smoke.ts"],
                cwd: m2Worktree.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": m2Worktree.path]
            )
            guard let sqliteOut, sqliteOut.exitCode == 0, sqliteOut.stdout.contains("VibeArbor") else {
                throw SmokeFailure.step(
                    "Bun bun:sqlite smoke failed (exit=\(sqliteOut?.exitCode ?? -1) out=\(sqliteOut?.stdout ?? "") err=\(sqliteOut?.stderr ?? ""))"
                )
            }

            let bunTestURL = m2Worktree.appendingPathComponent("math.test.ts")
            let bunTestScript = """
            import { describe, expect, test } from "bun:test";
            describe("smoke", () => {
              test("adds", () => {
                expect(2 + 2).toBe(4);
              });
            });
            """
            try Data(bunTestScript.utf8).write(to: bunTestURL)

            let testOut = await bunWorkerHost.runDiagnosticCommand(
                argv: ["test", "math.test.ts"],
                cwd: m2Worktree.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": m2Worktree.path]
            )
            guard let testOut, testOut.exitCode == 0 else {
                throw SmokeFailure.step(
                    "Bun test smoke failed (exit=\(testOut?.exitCode ?? -1) out=\(testOut?.stdout ?? "") err=\(testOut?.stderr ?? ""))"
                )
            }

            let shimResolution = BunShimResolver.resolveDependencies([
                "esbuild": "^0.24.0",
                "better-sqlite3": "^11.0.0",
            ])
            guard shimResolution.resolvedPackages["esbuild-wasm"] != nil,
                  shimResolution.resolvedPackages["bun:sqlite"] != nil
            else {
                throw SmokeFailure.step("BunShimResolver failed to rewrite esbuild / better-sqlite3")
            }
            let toolchains = ToolchainRegistry.mvpToolchains()
            guard !toolchains.isEmpty, ToolchainRegistry.rustWASIPlaceholder.id == "rust-wasi-v2" else {
                throw SmokeFailure.step("ToolchainRegistry check failed")
            }
            logger.notice("Bun JS/TS + bun:sqlite + bun test + BunShimResolver OK")

            // 4. Execute WASIHost Preview 1 module inside WebKit Wasm engine
            let wasiResult = await wasiHost.runModule(
                WASIExecutionRequest(
                    moduleName: "smoke",
                    wasmBase64: WASIHostConstants.smokeTestWasmBase64,
                    args: [],
                    env: [:]
                )
            )
            guard wasiResult.exitCode == 0, wasiResult.stdout.contains("WASI_OK") else {
                throw SmokeFailure.step("WASIHost smoke failed (exit=\(wasiResult.exitCode)): \(wasiResult.stdout) \(wasiResult.stderr)")
            }
            logger.notice("WASIHost execution OK: \(wasiResult.stdout, privacy: .public)")

            // 5. Verify ACPPermissionPolicy
            let policy = ACPPermissionPolicy(appGroupContainer: appGroupContainer)
            guard policy.evaluate(
                ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "hello.ts"),
                worktreeRoot: m2Worktree.path
            ).decision == .autoApprove else {
                throw SmokeFailure.step("ACPPermissionPolicy failed auto-approve for local edit")
            }

            let pushEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push --force origin main"),
                worktreeRoot: m2Worktree.path
            )
            guard case .requireUserConfirmation = pushEval.decision, pushEval.isDestructive else {
                throw SmokeFailure.step("ACPPermissionPolicy failed destructive confirmation on git push --force")
            }

            let envEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .readFile, targetPath: ".env"),
                worktreeRoot: m2Worktree.path
            )
            guard case .requireUserConfirmation = envEval.decision else {
                throw SmokeFailure.step("ACPPermissionPolicy failed confirmation on .env")
            }

            let dbEscapeEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .readFile, targetPath: "../../db/ssh-keys.json"),
                worktreeRoot: m2Worktree.path
            )
            guard case .deny = dbEscapeEval.decision else {
                throw SmokeFailure.step("ACPPermissionPolicy failed deny on ../../db/ssh-keys.json")
            }
            logger.notice("ACPPermissionPolicy checks OK")

            activeSmokeStatus = "M2_SMOKE_ALL_PASS"
            logger.notice("M2_SMOKE_ALL_PASS")
        } catch {
            let message = "M2_SMOKE_FAIL: \(error.localizedDescription)"
            activeSmokeStatus = message
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - M3 Automated Simulator Smoke Hook

    private func runAutoM3SmokeIfRequested() async {
        let context = M3SmokeContext(
            appGroupContainer: appGroupContainer,
            bunWorkerHost: bunWorkerHost,
            entitlementGate: entitlementGate,
            browserBridge: browserBridge,
            diagnosticsService: diagnosticsService,
            workspaceExporter: workspaceExporter,
            localPageStore: localPageStore,
            internalCLIRouter: internalCLIRouter,
            activeWorkspaceID: activeWorkspaceID,
            setSelectedSection: { destination in
                selectedSection = destination
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M3SmokeRunner.runIfRequested(context: context)
    }

    private enum SmokeFailure: LocalizedError {
        case step(String)
        var errorDescription: String? {
            if case let .step(msg) = self { return msg }
            return nil
        }
    }
    #endif
}

private struct ExportedArchiveItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ExportArchiveSheet: View {
    @Environment(\.dismiss) private var dismiss
    let archiveURL: URL

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "archivebox.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)

                Text("Workspace Exported")
                    .font(.title2.bold())

                Text(archiveURL.lastPathComponent)
                    .font(.subheadline.monospaced())
                    .multilineTextAlignment(.center)

                Text(archiveURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)

                ShareLink(item: archiveURL) {
                    Label("Share or Save ZIP…", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
            }
            .padding(24)
            .frame(maxWidth: 460)
            .navigationTitle("Export Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private enum ReadOnlyMutationError: LocalizedError {
    case blocked(String)

    var errorDescription: String? {
        if case let .blocked(message) = self {
            return message
        }
        return nil
    }
}

@MainActor
private final class LiveOrchestratorBox {
    var current: ACPOrchestrator

    init(_ initial: ACPOrchestrator) {
        self.current = initial
    }
}

private final class GatedShellRuntimeBridge: ShellRuntimeBridge, @unchecked Sendable {
    private let underlying: any ShellRuntimeBridge
    private let canExecute: @Sendable () async -> Bool
    private let cwdLock = NSLock()
    private var lastKnownCwd: String

    init(
        underlying: any ShellRuntimeBridge,
        initialCwd: String,
        canExecute: @escaping @Sendable () async -> Bool
    ) {
        self.underlying = underlying
        self.lastKnownCwd = initialCwd
        self.canExecute = canExecute
    }

    func version() async -> String {
        await underlying.version()
    }

    func interrupt() async {
        await underlying.interrupt()
    }

    func eval(_ commandLine: String) async -> ShellExecutionResult {
        guard await canExecute() else {
            let cwd = cwdLock.withLock { lastKnownCwd }
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: RootIDEView.readOnlyExecuteMessage,
                updatedCwd: cwd
            )
        }
        let result = await underlying.eval(commandLine)
        if !result.updatedCwd.isEmpty {
            cwdLock.withLock {
                lastKnownCwd = result.updatedCwd
            }
        }
        return result
    }
}

private struct RootExternalCommandRouter: ExternalCommandRouting {
    let composite: CompositeExternalCommandRouter
    let agentWorkerHost: AgentWorkerHost
    let orchestratorProvider: @MainActor () -> (AgentSessionState, AgentInteractionMode)
    let canExecute: @Sendable () async -> Bool

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let command = argv.first?.lowercased() ?? ""
        if !InternalCLIRouter.handlesCommand(command) {
            guard await canExecute() else {
                return (1, "", RootIDEView.readOnlyExecuteMessage)
            }
        }

        if command == "omp" {
            let sub = argv.dropFirst().first?.lowercased() ?? "status"
            switch sub {
            case "version", "--version", "-v":
                return (0, "\(ToolchainRegistry.ompAgent.id) \(ToolchainRegistry.ompAgent.version)\n", "")
            case "status":
                let (state, mode) = await orchestratorProvider()
                let workerState = await MainActor.run { String(describing: agentWorkerHost.state) }
                return (0, "omp mode=\(mode.rawValue) session=\(state.rawValue) worker=\(workerState)\n", "")
            default:
                return (0, "Oh My Pi (omp acp): switch to the Agent pane or pass `omp status` / `omp version`.\n", "")
            }
        }
        return await composite.executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin)
    }
}
