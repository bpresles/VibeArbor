import Foundation
import OSLog
import SwiftUI
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Primary iPadOS IDE workspace shell uniting Workspaces, Agent (`omp acp`), SwiftTerm + Rust Shell,
/// Loopback Browser, Settings (SSH, Forges, AI Providers), WASIHost, and Diagnostics.
struct RootIDEView: View {
    enum SectionDestination: String, CaseIterable, Identifiable {
        case agent = "Agent (Oh My Pi)"
        case terminal = "Terminal"
        case browser = "Browser"
        case settings = "Settings"
        #if DEBUG
        case diagnostics = "Diagnostics"
        #endif

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .agent: return "sparkles"
            case .terminal: return "terminal.fill"
            case .browser: return "globe"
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

    private static let m1SmokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m1-smoke")
    private static let m2SmokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m2-smoke")
    private nonisolated static let gitNetworkSubcommands: Set<String> = ["clone", "fetch", "pull", "push", "ls-remote", "remote"]

    @State private var bunWorkerHost = BunWorkerHost()
    @State private var gitWorkerHost = GitWorkerHost()
    @State private var agentWorkerHost = AgentWorkerHost()
    @State private var acpOrchestrator: ACPOrchestrator
    @State private var wasiHost = WASIHost()
    @State private var shellSessionManager = ShellSessionManager()

    @State private var selectedSection: SectionDestination = .agent
    @State private var selectedWorkspacePath: String = ""
    @State private var shellBridge: NativeShellRuntimeBridge?
    @State private var llmProviders: [LLMProviderConfig] = []
    @State private var selectedProviderID: UUID?
    @State private var reloadToken: Int = 0
    @State private var consoleEntries: [ConsoleLogEntry] = []
    @State private var isConsoleExpanded: Bool = true
    @State private var activeSmokeStatus: String?

    init() {
        let container = AppGroupContainer()
        let keychain = SecurityKeychainStore()
        let policy = ACPPermissionPolicy(appGroupContainer: container)
        let providerStore = LLMProviderStore(keychain: keychain, appGroupContainer: container)

        self.appGroupContainer = container
        self.keychainStore = keychain
        self.sshKeyManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        self.forgeAccountStore = ForgeAccountStore(keychain: keychain, appGroupContainer: container)
        self.llmProviderStore = providerStore
        self.permissionPolicy = policy
        let initialOrchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(),
            permissionPolicy: policy
        )
        self.liveOrchestratorBox = LiveOrchestratorBox(initialOrchestrator)
        self._acpOrchestrator = State(initialValue: initialOrchestrator)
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
            reloadLLMProviders()
            await bootstrapWorkspaceShell()
            #if DEBUG
            await runAutoM1SmokeIfRequested()
            await runAutoM2SmokeIfRequested()
            #endif
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            List {
                Section("IDE Panes") {
                    ForEach(SectionDestination.allCases) { destination in
                        Button {
                            selectedSection = destination
                        } label: {
                            HStack {
                                Label(destination.rawValue, systemImage: destination.systemImage)
                                Spacer()
                                if selectedSection == destination {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            selectedSection == destination
                                ? Color.accentColor.opacity(0.14)
                                : Color.clear
                        )
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(maxHeight: 270)

            Divider()

            WorkspacesSidebarView(
                appGroupContainer: appGroupContainer,
                forgeAccountStore: forgeAccountStore,
                sshKeyManager: sshKeyManager,
                githubClient: githubClient,
                gitlabClient: gitlabClient,
                selectedWorkspacePath: $selectedWorkspacePath,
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
    }

    // MARK: - Detail Content

    private var detailContent: some View {
        ZStack {
            Group {
                if let shellBridge {
                    TerminalPaneView(
                        title: selectedWorkspaceTitle,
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
            .opacity(isTerminalVisible ? 1 : 0)
            .allowsHitTesting(isTerminalVisible)
            .accessibilityHidden(!isTerminalVisible)
            .zIndex(isTerminalVisible ? 2 : 0)

            if selectedSection != .terminal {
                nonTerminalDetailContent
                    .zIndex(1)
            }
        }
    }

    private var isTerminalVisible: Bool {
        selectedSection == .terminal || (selectedSection == .agent && acpOrchestrator.mode == .terminalTUI)
    }

    @ViewBuilder
    private var nonTerminalDetailContent: some View {
        switch selectedSection {
        case .agent:
            ChatPaneView(
                orchestrator: acpOrchestrator,
                providers: llmProviders,
                selectedProviderID: $selectedProviderID,
                activeWorktreePath: selectedWorkspacePath,
                loadAPIKey: { [llmProviderStore] provider in
                    try? llmProviderStore.loadAPIKey(for: provider)
                },
                tuiContent: {
                    Color.clear
                }
            )

        case .terminal:
            EmptyView()

        case .browser:
            browserPane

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

    private var browserPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .foregroundStyle(.secondary)
                    Text(currentLoopbackURL?.absoluteString ?? "http://127.0.0.1:<stopped>")
                        .font(.subheadline.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

                Button("Reload") {
                    reloadToken &+= 1
                }
                .buttonStyle(.bordered)
                .disabled(currentLoopbackURL == nil)
            }
            .padding(10)

            Divider()

            if let serverURL = currentLoopbackURL {
                LoopbackWebView(
                    url: serverURL,
                    reloadToken: reloadToken,
                    onConsoleMessage: { entry in
                        consoleEntries.append(entry)
                        if consoleEntries.count > 200 {
                            consoleEntries.removeFirst(consoleEntries.count - 200)
                        }
                    },
                    onNavigationFinished: { _ in },
                    onNavigationError: { errorText in
                        consoleEntries.append(ConsoleLogEntry(level: .error, message: errorText))
                    }
                )
            } else {
                ContentUnavailableView(
                    "Loopback Preview Stopped",
                    systemImage: "globe",
                    description: Text("Start a Bun dev server from the Terminal (`bun ...`) or Diagnostics pane to preview it here.")
                )
            }

            Divider()

            VStack(spacing: 0) {
                HStack {
                    Button {
                        isConsoleExpanded.toggle()
                    } label: {
                        Label("JS Console (\(consoleEntries.count))", systemImage: isConsoleExpanded ? "chevron.down" : "chevron.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button("Clear") {
                        consoleEntries.removeAll()
                    }
                    .font(.caption)
                    .disabled(consoleEntries.isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))

                if isConsoleExpanded {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(consoleEntries) { entry in
                                Text("[\(entry.level.badgeText)] \(entry.message)")
                                    .font(.caption2.monospaced())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: 150)
                }
            }
        }
        .navigationTitle("Browser")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Helpers & Shell / Git / Agent Orchestration

    private var currentLoopbackURL: URL? {
        guard let port = bunWorkerHost.boundServerPort else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    private var selectedWorkspaceTitle: String {
        let name = URL(fileURLWithPath: selectedWorkspacePath).lastPathComponent
        return name.isEmpty ? "Shell" : name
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

        let cliRouter = InternalCLIRouter(
            appGroupContainer: appGroupContainer,
            sshKeyManager: sshKeyManager,
            terminalSessionsProvider: { [shellSessionManager] in
                await shellSessionManager.listSessions()
            }
        )

        let fallbackSandboxRoot = layout?.repos.path ?? initialCwd
        let baseRouter = CompositeExternalCommandRouter(
            internalCLIRouter: cliRouter,
            gitHandler: { [gitWorkerHost, sshKeyManager] argv, cwd, _ in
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
            bunHandler: { [bunWorkerHost] argv, cwd, _ in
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
            }
        )

        let bridge = NativeShellRuntimeBridge(
            initialCwd: initialCwd,
            sandboxRoot: fallbackSandboxRoot,
            router: rootRouter
        )
        _ = await shellSessionManager.createSession(title: "Main", initialCwd: initialCwd, bridge: bridge)
        shellBridge = bridge

        // Wire live out-of-process tools for ACPOrchestrator
        let wiredOrchestrator = ACPOrchestrator(
            llmClient: llmClient,
            permissionPolicy: permissionPolicy,
            toolExecutor: { [agentWorkerHost, gitWorkerHost, bunWorkerHost] toolCall, worktreeRoot in
                try await Self.executeACPTool(
                    toolCall: toolCall,
                    worktreeRoot: worktreeRoot,
                    agentWorkerHost: agentWorkerHost,
                    gitWorkerHost: gitWorkerHost,
                    bunWorkerHost: bunWorkerHost,
                    externalRouter: rootRouter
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
        externalRouter: ExternalCommandRouting
    ) async throws -> ACPToolExecutionOutput {
        let kind = ACPOrchestrator.inferToolKind(from: toolCall.name)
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
    }

    private func createWorktree(
        repoPath: String,
        branch: String,
        worktreeName: String,
        createBranch: Bool
    ) async throws {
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
    }

    private func checkoutPRAsWorktree(
        repoPath: String,
        pullRequest: ForgePullRequest,
        account: ForgeAccount?
    ) async throws {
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

    private enum SmokeFailure: LocalizedError {
        case step(String)
        var errorDescription: String? {
            if case let .step(msg) = self { return msg }
            return nil
        }
    }
    #endif
}

@MainActor
private final class LiveOrchestratorBox {
    var current: ACPOrchestrator

    init(_ initial: ACPOrchestrator) {
        self.current = initial
    }
}

private struct RootExternalCommandRouter: ExternalCommandRouting {
    let composite: CompositeExternalCommandRouter
    let agentWorkerHost: AgentWorkerHost
    let orchestratorProvider: @MainActor () -> (AgentSessionState, AgentInteractionMode)

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        if argv.first?.lowercased() == "omp" {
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
