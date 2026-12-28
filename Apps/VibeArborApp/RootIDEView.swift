import Foundation
import OSLog
import SwiftUI
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Primary iPadOS IDE workspace shell uniting Workspaces, SwiftTerm + Rust Shell, Loopback Browser, Settings, and Diagnostics.
struct RootIDEView: View {
    enum SectionDestination: String, CaseIterable, Identifiable {
        case terminal = "Terminal"
        case browser = "Browser"
        case settings = "Settings"
        #if DEBUG
        case diagnostics = "Diagnostics"
        #endif

        var id: String { rawValue }

        var systemImage: String {
            switch self {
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
    private let githubClient = GitHubForgeClient()
    private let gitlabClient = GitLabForgeClient()
    private let nativeGit = NativeGitService()

    private static let m1SmokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m1-smoke")
    private nonisolated static let gitNetworkSubcommands: Set<String> = ["clone", "fetch", "pull", "push", "ls-remote", "remote"]

    @State private var bunWorkerHost = BunWorkerHost()
    @State private var gitWorkerHost = GitWorkerHost()
    @State private var shellSessionManager = ShellSessionManager()

    @State private var selectedSection: SectionDestination = .terminal
    @State private var selectedWorkspacePath: String = ""
    @State private var shellBridge: NativeShellRuntimeBridge?
    @State private var reloadToken: Int = 0
    @State private var consoleEntries: [ConsoleLogEntry] = []
    @State private var isConsoleExpanded: Bool = true
    @State private var activeSmokeStatus: String?

    init() {
        let container = AppGroupContainer()
        let keychain = SecurityKeychainStore()
        self.appGroupContainer = container
        self.keychainStore = keychain
        self.sshKeyManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        self.forgeAccountStore = ForgeAccountStore(keychain: keychain, appGroupContainer: container)
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .task {
            await bootstrapWorkspaceShell()
            #if DEBUG
            await runAutoM1SmokeIfRequested()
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
            .frame(maxHeight: 240)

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
            .opacity(selectedSection == .terminal ? 1 : 0)
            .allowsHitTesting(selectedSection == .terminal)
            .accessibilityHidden(selectedSection != .terminal)
            .zIndex(selectedSection == .terminal ? 1 : 0)

            if selectedSection != .terminal {
                nonTerminalDetailContent
                    .zIndex(2)
            }
        }
    }

    @ViewBuilder
    private var nonTerminalDetailContent: some View {
        switch selectedSection {
        case .terminal:
            EmptyView()

        case .browser:
            browserPane

        case .settings:
            SettingsView(
                sshKeyManager: sshKeyManager,
                forgeAccountStore: forgeAccountStore,
                githubClient: githubClient,
                gitlabClient: gitlabClient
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

    // MARK: - Helpers & Shell / Git Orchestration

    private var currentLoopbackURL: URL? {
        guard let port = bunWorkerHost.boundServerPort else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    private var selectedWorkspaceTitle: String {
        let name = URL(fileURLWithPath: selectedWorkspacePath).lastPathComponent
        return name.isEmpty ? "Shell" : name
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

        let router = CompositeExternalCommandRouter(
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
                if let output = await bunWorkerHost.runDiagnosticCommand(argv: argv, cwd: cwd, env: [:]) {
                    return output
                }
                return (1, "", "Bun worker command failed.\n")
            }
        )

        let sandboxRoot = layout?.internalRoot.path ?? appGroupContainer.layoutURLs().internalRoot.path
        let bridge = NativeShellRuntimeBridge(
            initialCwd: initialCwd,
            sandboxRoot: sandboxRoot,
            router: router
        )
        _ = await shellSessionManager.createSession(title: "Main", initialCwd: initialCwd, bridge: bridge)
        shellBridge = bridge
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

            // 1. Discover both BunRuntimeWorker & GitCommandWorker
            await bunWorkerHost.discoverWorkers()
            await gitWorkerHost.discoverWorkers()
            logger.notice("Bun discovered: \(bunWorkerHost.discoveredBundleIDs.joined(separator: ","), privacy: .public)")
            logger.notice("Git discovered: \(gitWorkerHost.discoveredBundleIDs.joined(separator: ","), privacy: .public)")
            guard !bunWorkerHost.discoveredBundleIDs.isEmpty, !gitWorkerHost.discoveredBundleIDs.isEmpty else {
                throw SmokeFailure.step("Discovery failed — missing bun or git extension")
            }

            // 2. Spawn GitCommandWorker & verify ping
            await gitWorkerHost.spawnWorker()
            guard case let .running(gitVer, gitPID, _) = gitWorkerHost.state else {
                throw SmokeFailure.step("GitCommandWorker failed to reach .running state: \(String(describing: gitWorkerHost.state))")
            }
            logger.notice("GitCommandWorker running PID=\(gitPID) version=\(gitVer, privacy: .public)")

            // 3. Git init + commit + worktree add + worktree list --porcelain in temp dir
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
            logger.notice("Git CLI worktree flow OK:\n\(wtListOut.stdout, privacy: .public)")

            // 4. VibeArborShellFFI: rg, echo | jq, docker compose up stub, varbor version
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
            logger.notice("Shell docker stub exit=\(dockerResult.exitCode) out=\(dockerResult.stdout, privacy: .public) err=\(dockerResult.stderr, privacy: .public)")
            guard dockerResult.exitCode != 0 || !dockerResult.stdout.isEmpty || !dockerResult.stderr.isEmpty else {
                throw SmokeFailure.step("Shell docker compose stub produced empty output")
            }

            let varborResult = await bridge.eval("varbor version")
            guard varborResult.exitCode == 0, varborResult.stdout.contains("VibeArbor CLI") else {
                throw SmokeFailure.step("Shell varbor version failed (exit \(varborResult.exitCode)): \(varborResult.stdout) \(varborResult.stderr)")
            }
            logger.notice("Shell FFI checks OK")

            // 5. Generate Ed25519 SSH key via SSHKeyManager (SecurityKeychainStore or Simulator fallback)
            let sshMeta: SSHKeyMetadata
            do {
                let secManager = SSHKeyManager(keychain: SecurityKeychainStore(), appGroupContainer: appGroupContainer)
                sshMeta = try secManager.generateKey(label: "m1-smoke-ed25519", algorithm: .ed25519, requireBiometrics: false)
                logger.notice("SSHKeyManager stored key in SecurityKeychainStore")
            } catch {
                logger.notice("SecurityKeychainStore unavailable on unsigned Simulator (\(error.localizedDescription, privacy: .public)); falling back to InMemoryKeychainStore")
                let memManager = SSHKeyManager(keychain: InMemoryKeychainStore(), appGroupContainer: appGroupContainer)
                sshMeta = try memManager.generateKey(label: "m1-smoke-ed25519", algorithm: .ed25519, requireBiometrics: false)
            }

            guard sshMeta.publicKeyOpenSSH.hasPrefix("ssh-ed25519 "),
                  sshMeta.fingerprintSHA256.hasPrefix("SHA256:")
            else {
                throw SmokeFailure.step("Invalid SSH key format: \(sshMeta.publicKeyOpenSSH) \(sshMeta.fingerprintSHA256)")
            }
            logger.notice("SSH key OK: \(sshMeta.fingerprintSHA256, privacy: .public)")

            activeSmokeStatus = "M1_SMOKE_ALL_PASS"
            logger.notice("M1_SMOKE_ALL_PASS")
        } catch {
            let message = "M1_SMOKE_FAIL: \(error.localizedDescription)"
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
