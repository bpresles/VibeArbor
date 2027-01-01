import Foundation
import OSLog
import SwiftUI
#if os(iOS)
import UIKit
#endif
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Primary iPadOS IDE workspace shell uniting Workspaces, Split-Pane Workspace, Agent (Oh My Pi TUI),
/// SwiftTerm + Rust Shell, Code Editor, Changes, Enhanced Browser, Local Pages, Settings, and Diagnostics.
struct RootIDEView: View {
    /// Compatibility routing enum preserved for M3–M11 automated smoke runner contexts.
    /// Left sidebar navigation uses `WorkspacesSidebarView` exclusively (Paradev Desktop layout).
    enum SectionDestination: String, CaseIterable, Identifiable {
        case orchestration = "Orchestration"
        case workspace = "Workspace (Split)"
        case agent = "Agent (Oh My Pi)"
        case terminal = "Terminal"
        case editor = "Editor"
        case changes = "Changes"
        case browser = "Browser"
        #if DEBUG
        case diagnostics = "Diagnostics"
        #endif

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .workspace: return "square.split.2x1"
            case .agent: return "sparkles"
            case .orchestration: return "cpu.fill"
            case .terminal: return "terminal.fill"
            case .editor: return "chevron.left.forwardslash.chevron.right"
            case .changes: return "arrow.triangle.branch"
            case .browser: return "globe"
            #if DEBUG
            case .diagnostics: return "ladybug.fill"
            #endif
            }
        }
    }

    private let appGroupContainer: AppGroupContainer
    private let keychainStore: KeychainStoring
    private let sshKeyManager: SSHKeyManager
    private let knownHostsStore: KnownHostsStore
    private let forgeAccountStore: ForgeAccountStore
    private let llmProviderStore: LLMProviderStore
    private let providerModelCatalogService: ProviderModelCatalogService
    private let mcpServerStore: MCPServerStore
    @State private var ompConfigStore: OmpConfigurationStore
    private let runtimeMaintenanceService: RuntimeMaintenanceService
    private let llmClient: UnifiedLLMClient
    private let webFetchService = WebFetchService()
    private let networkAuditLog: NetworkAuditLog
    private let copilotAuthStore: GitHubCopilotAuthStore
    private let copilotClient: GitHubCopilotClient
    @State private var permissionPolicy: ACPPermissionPolicy
    private let liveOrchestratorBox: LiveOrchestratorBox
    private let githubClient = GitHubForgeClient()
    private let gitlabClient = GitLabForgeClient()
    private let nativeGit = NativeGitService()
    #if os(iOS)
    private static let sharedRTKFilter: any RTKOutputFiltering = NativeRTKOutputFilter()
    #else
    private static let sharedRTKFilter: any RTKOutputFiltering = FallbackRTKOutputFilter()
    #endif
    private let diagnosticsService = TypeScriptDiagnosticsService(moduleCompiler: RustRuntimeFFIAdapter())
    private let biomeEngine = RustBiomeFFIAdapter()
    private let moduleCompiler = RustRuntimeFFIAdapter()
    private let workspaceExporter = WorkspaceExporter()
    private let fileProviderSyncNotifier = FileProviderSyncNotifier()
    private let telemetryStore: MetricKitTelemetryStore
    private let memoryGovernor = MemoryGovernor()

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
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openExternalURL
    @Environment(\.colorScheme) private var colorScheme

    @State private var bunWorkerHost = BunWorkerHost()
    @State private var hostBunRuntime = HostBunRuntimeEngine()
    @State private var gitWorkerHost = GitWorkerHost()
    @State private var agentWorkerHost = AgentWorkerHost()
    @State private var acpOrchestrator: ACPOrchestrator
    @State private var wasiHost = WASIHost()
    #if os(iOS)
    @State private var ompHost: OmpWebKitHost
    #endif
    @State private var tuiRoutingSink = OmpTUIRoutingSink()
    @State private var shellSessionManager = ShellSessionManager()
    @State private var rtkFilter: any RTKOutputFiltering = RootIDEView.sharedRTKFilter
    @State private var entitlementGate = EntitlementGate()
    @State private var browserBridge = BrowserBridge()
    @State private var backgroundRunGuardian: BackgroundRunGuardian
    @State private var multiSceneSyncCoordinator: MultiSceneSyncCoordinator
    @State private var orchestrationCoordinator: AgentOrchestrationCoordinator?
    @State private var orchestrationSnapshot: OrchestrationSnapshot
    @State private var totalJetsamExits: Int = 0
    @State private var latestTelemetryReport: TelemetryMemoryReport?

    @State private var isLeftSidebarOpen: Bool = true
    @State private var hasMainMaximizeSnapshot: Bool = false
    @State private var savedLeftSidebarBeforeMaximize: Bool = true
    @State private var savedRightSidebarBeforeMaximize: Bool = false
    @State private var leftSidebarWidth: CGFloat
    @State private var selectedSection: SectionDestination = .agent
    @State private var selectedWorkspacePath: String
    @State private var activeShellCwd: String
    @State private var lastActivatedWorkspacePath: String
    @State private var activeWorkspaceID: UUID
    @State private var workspaceLayout: WorkspaceLayoutState
    @State private var focusedPaneID: UUID?
    @State private var layoutsByWorkspacePath: [String: WorkspaceLayoutState]
    @State private var workspaceIDsByPath: [String: UUID]
    @State private var vcsRefreshGeneration: UInt64 = 0
    @State private var detectedPorts: [PortConfig] = []
    @State private var primaryBrowserPaneID = UUID()
    @State private var database: VibeArborDatabase?
    @State private var internalCLIRouter: InternalCLIRouter?
    @State private var externalCommandRouter: (any ExternalCommandRouting)?

    @State private var shellBridge: (any ShellRuntimeBridge)?
    @State private var ompStatsServer: OmpStatsServer?
    @State private var ompStatsURL: URL?
    @State private var terminalBridgeRegistry = TerminalPaneBridgeRegistry()
    @State private var terminalSessionStore = TerminalSessionStore()
    @State private var editorPaneStateStore = EditorPaneStateStore()
    @State private var changesPaneStateStore = ChangesPaneStateStore()
    @State private var gitHistoryPaneStateStore = GitHistoryPaneStateStore()
    @State private var browserPaneStateStore = BrowserPaneStateStore()
    @State private var entitlementExpiryTask: Task<Void, Never>?
    @State private var llmProviders: [LLMProviderConfig] = []
    @State private var webSearchStore: WebSearchConfigStore
    @State private var webSearchService: WebSearchService
    @State private var selectedProviderID: UUID?
    @State private var activeModelID: String?
    @State private var pendingOmpSyncedProviderID: UUID?
    @State private var suppressNextProviderChangeReset: Bool = false
    @State private var modelCatalogRefreshTask: Task<Void, Never>?
    @State private var modelCatalogRefreshGeneration: Int = 0
    @State private var ompConfigSyncGeneration: UInt64 = 0
    @State private var lastSyncedFromOmpKey: OmpTUIAppearanceSyncKey?
    @State private var biometricUnlockTask: Task<Int, Never>?
    @State private var biometricUnlockID: UUID?
    @State private var needsBiometricUnlockOnActive: Bool = false
    @State private var isShowingPaywallSheet: Bool = false
    @State private var isShowingCommandPalette: Bool = false
    @State private var isShowingSettingsSheet: Bool = false
    @State private var copilotAuthRevision: Int = 0
    @State private var isShowingOrchestrationSheet: Bool = false
    @State private var cloneRequestTrigger: Int = 0
    @State private var newWorktreeRequestTrigger: Int = 0
    @State private var settingsInitialCategory: SettingsCategory = .general
    #if DEBUG
    @State private var isShowingDiagnosticsSpikeSheet: Bool = false
    #endif
    @State private var preferencesStore: AppPreferencesStore
    @State private var isExportingWorkspace: Bool = false
    @State private var exportedArchiveItem: ExportedArchiveItem?
    @State private var alertMessage: String?
    @State private var pendingTerminalLinkURL: URL?
    @State private var changesRefreshToken: Int = 0
    @State private var gitHistoryRefreshToken: Int = 0
    @State private var editorExternalRefreshToken: Int = 0
    @State private var workspaceDiffSummary: GitDiffSummary = .zero
    @State private var diffSummaryRefreshTask: Task<Void, Never>?
    @State private var diffSummaryGeneration: UInt64 = 0
    @State private var workspacePackageScripts: [PackageScriptItem] = []
    @State private var hasWorkspacePackageJSON: Bool = false
    @State private var workspacePackageManager: PackageManagerKind = .bun
    @State private var pendingInitialCommandByPaneID: [UUID: String] = [:]
    @State private var activeSmokeStatus: String?

    init(
        telemetryStore: MetricKitTelemetryStore = MetricKitTelemetryStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        keychainStore: any KeychainStoring = SecurityKeychainStore(),
        preferencesStore: AppPreferencesStore? = nil,
        llmHTTPTransport: (any HTTPTransport)? = nil,
        copilotHTTPTransport: (any HTTPTransport)? = nil
    ) {
        let container = appGroupContainer
        let layoutURLs = container.layoutURLs()
        let keychain = keychainStore
        let auditLog = NetworkAuditLog()
        let policy = ACPPermissionPolicy(appGroupContainer: container)
        let providerStore = LLMProviderStore(keychain: keychain, appGroupContainer: container)
        let searchStore = WebSearchConfigStore(keychain: keychain, appGroupContainer: container)
        let resolvedCopilotAuthStore = GitHubCopilotAuthStore(keychain: keychain, appGroupContainer: container)
        let resolvedCopilotClient = GitHubCopilotClient(
            transport: copilotHTTPTransport ?? URLSessionHTTPTransport(),
            authStore: resolvedCopilotAuthStore,
            auditLog: auditLog
        )
        let ompConfigRoot = layoutURLs.internalRoot
            .appendingPathComponent("omp", isDirectory: true)
        let resolvedLLMClient = llmHTTPTransport.map { UnifiedLLMClient(transport: $0) } ?? UnifiedLLMClient()

        self.appGroupContainer = container
        self.keychainStore = keychain
        self.networkAuditLog = auditLog
        self.copilotAuthStore = resolvedCopilotAuthStore
        self.copilotClient = resolvedCopilotClient
        self.sshKeyManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        self.knownHostsStore = KnownHostsStore(appGroupContainer: container)
        self.forgeAccountStore = ForgeAccountStore(keychain: keychain, appGroupContainer: container)
        self.llmProviderStore = providerStore
        self.providerModelCatalogService = ProviderModelCatalogService(
            transport: llmHTTPTransport,
            appGroupContainer: container
        )
        self.llmClient = resolvedLLMClient
        self.mcpServerStore = MCPServerStore(
            keychain: keychain,
            metadataFileURL: layoutURLs.db.appendingPathComponent("mcp-servers.json", isDirectory: false),
            ompConfigRoot: ompConfigRoot
        )
        #if os(iOS)
        let vfsBridge = OmpVfsBridge(appGroupContainer: container, permissionPolicy: policy)
        let host = OmpWebKitHost(llmClient: resolvedLLMClient, vfsBridge: vfsBridge)
        self._ompHost = State(initialValue: host)
        let resolvedOmpConfigStore = OmpConfigurationStore(ompConfigRoot: host.vfsBridge.ompConfigRoot)
        self._ompConfigStore = State(initialValue: resolvedOmpConfigStore)
        #else
        let resolvedOmpConfigStore = OmpConfigurationStore(ompConfigRoot: ompConfigRoot)
        self._ompConfigStore = State(initialValue: resolvedOmpConfigStore)
        #endif
        if let initialApprovalMode = try? resolvedOmpConfigStore.loadApprovalMode() {
            policy.setApprovalMode(initialApprovalMode)
        } else {
            policy.setApprovalMode(.defaultMode)
        }
        self.runtimeMaintenanceService = RuntimeMaintenanceService(appGroupContainer: container)
        self._webSearchStore = State(initialValue: searchStore)
        self._webSearchService = State(initialValue: WebSearchService(configStore: searchStore))
        self._permissionPolicy = State(initialValue: policy)
        self.telemetryStore = telemetryStore

        let initialOrchestrator = ACPOrchestrator(
            llmClient: resolvedLLMClient,
            permissionPolicy: policy
        )
        self.liveOrchestratorBox = LiveOrchestratorBox(initialOrchestrator)
        self._acpOrchestrator = State(initialValue: initialOrchestrator)

        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let memoryTier = MemoryTier.classify(physicalMemoryBytes: physicalBytes)
        self._orchestrationSnapshot = State(
            initialValue: OrchestrationSnapshot(
                memoryTier: memoryTier,
                maxHeavyWorkers: memoryTier.recommendedMaxHeavyWorkers,
                activeHeavyWorkers: 0,
                queuedCount: 0,
                suspendedDevServerCount: 0,
                sessions: []
            )
        )

        #if canImport(ActivityKit) && os(iOS)
        let liveActivityManager: any LiveActivityManaging = ActivityKitLiveActivityManager()
        #else
        let liveActivityManager: any LiveActivityManaging = NoOpLiveActivityManager()
        #endif
        self._backgroundRunGuardian = State(
            initialValue: BackgroundRunGuardian(
                lifecycleController: UIKitApplicationLifecycleController(),
                notificationScheduler: UserNotificationsScheduler(),
                liveActivityManager: liveActivityManager
            )
        )
        self._multiSceneSyncCoordinator = State(
            initialValue: MultiSceneSyncCoordinator(sceneID: "ide-main-\(UUID().uuidString.prefix(8))")
        )

        let initialPreferencesStore = preferencesStore ?? AppPreferencesStore()
        self._preferencesStore = State(initialValue: initialPreferencesStore)
        self._leftSidebarWidth = State(initialValue: CGFloat(initialPreferencesStore.leftSidebarWidth))

        let initialWorkspacePath = layoutURLs.repos.path
        let initialWorkspaceID = UUID()
        let initialLayout = SplitPaneTreeEngine.resizeSidebar(
            in: SplitPaneTreeEngine.emptyWorkspaceLayout(workspaceID: initialWorkspaceID),
            widthFraction: initialPreferencesStore.rightSidebarWidthFraction
        )
        self._selectedWorkspacePath = State(initialValue: initialWorkspacePath)
        self._activeShellCwd = State(initialValue: initialWorkspacePath)
        self._lastActivatedWorkspacePath = State(initialValue: initialWorkspacePath)
        self._activeWorkspaceID = State(initialValue: initialWorkspaceID)
        self._workspaceLayout = State(initialValue: initialLayout)
        self._focusedPaneID = State(initialValue: nil)
        self._layoutsByWorkspacePath = State(initialValue: [initialWorkspacePath: initialLayout])
        self._workspaceIDsByPath = State(initialValue: [initialWorkspacePath: initialWorkspaceID])
    }

    private struct OmpTUIAppearanceSyncKey: Equatable {
        let statuslineEnabled: Bool
        let showThinkingBlocks: Bool
        let warnCostUSD: Double
        let maxCostUSD: Double
    }

    private var ompTUIAppearanceSyncKey: OmpTUIAppearanceSyncKey {
        OmpTUIAppearanceSyncKey(
            statuslineEnabled: preferencesStore.ompStatuslineEnabled,
            showThinkingBlocks: preferencesStore.ompShowThinkingBlocks,
            warnCostUSD: preferencesStore.ompSessionWarnCostUSD,
            maxCostUSD: preferencesStore.ompSessionMaxCostUSD
        )
    }

    var body: some View {
        applyOmpPreferenceObserver(to: rootSplitViewWithLifecycle)
    }

    @ViewBuilder
    private func applyOmpPreferenceObserver<Content: View>(to content: Content) -> some View {
        content
            .onChange(of: ompTUIAppearanceSyncKey) { _, newKey in
                let suppressedKey = lastSyncedFromOmpKey
                lastSyncedFromOmpKey = nil
                if suppressedKey == newKey {
                    return
                }
                Task {
                    await syncOmpConfigurationToRuntime(reloadDiscovery: false, rehydrateVFS: false)
                }
            }
            .onChange(of: changesRefreshToken) { _, _ in
                scheduleWorkspaceDiffSummaryRefresh()
                reloadWorkspacePackageScripts(for: selectedWorkspacePath)
            }
            .onChange(of: preferencesStore.leftSidebarWidth) { _, newValue in
                let updated = CGFloat(newValue)
                if abs(leftSidebarWidth - updated) > 0.5 {
                    leftSidebarWidth = updated
                }
            }
            .onChange(of: workspaceLayout) { _, _ in
                pruneClosedTerminalBridges()
            }
    }

    @ViewBuilder
    private var resizableRootSplitContainer: some View {
        ZStack(alignment: .top) {
            Color(.secondarySystemBackground)
                .ignoresSafeArea(edges: .top)

            GeometryReader { geometry in
                let split = SplitPaneTreeEngine.computeLeftSidebarLayout(
                    totalWidth: geometry.size.width,
                    sidebarOpen: isLeftSidebarOpen,
                    requestedWidth: leftSidebarWidth,
                    dividerThickness: 10
                )
                Group {
                    if split.useOverlay {
                        ZStack(alignment: .leading) {
                            detailContent
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            if split.showSidebar {
                                Color.black.opacity(0.35)
                                    .ignoresSafeArea(.container, edges: .bottom)
                                    .onTapGesture {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            isLeftSidebarOpen = false
                                        }
                                    }

                                sidebarContent
                                    .frame(width: split.sidebarWidth)
                                    .frame(maxHeight: .infinity)
                                    .shadow(color: .black.opacity(0.28), radius: 12, x: 4, y: 0)
                            }
                        }
                    } else {
                        HStack(spacing: 0) {
                            if split.showSidebar {
                                sidebarContent
                                    .frame(width: split.sidebarWidth)
                                    .frame(maxHeight: .infinity)

                                LeftSidebarResizeHandle(
                                    currentSidebarWidth: split.sidebarWidth,
                                    maxAllowedSidebarWidth: split.maxAllowedSidebarWidth,
                                    onPreviewWidth: { width in
                                        leftSidebarWidth = width
                                    },
                                    onCommitWidth: { width in
                                        leftSidebarWidth = width
                                        preferencesStore.leftSidebarWidth = Double(width)
                                    }
                                )
                            }

                            detailContent
                                .frame(width: split.detailWidth)
                                .frame(maxHeight: .infinity)
                        }
                    }
                }
                .background(Color(.systemBackground), ignoresSafeAreaEdges: .bottom)
            }
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    private var rootSplitViewWithLifecycle: some View {
        resizableRootSplitContainer
        .preferredColorScheme(preferencesStore.appearanceMode.swiftUIColorScheme)
        .background(alignment: .bottomTrailing) {
            // Keep headless 1x1 WebKit hosts mounted in the active window hierarchy for JIT Wasm execution.
            ZStack {
                WASIHostView(host: wasiHost)
                #if os(iOS)
                OmpWebKitHostView(host: ompHost)
                #endif
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        #if os(iOS)
        .onChange(of: colorScheme) { _, newScheme in
            Task {
                await ompHost.setTheme(dark: newScheme == .dark)
            }
        }
        .onChange(of: ompHost.isReady) { _, ready in
            guard ready else { return }
            Task {
                await syncOmpProviders()
                await syncOmpConfigurationToRuntime(reloadDiscovery: false, rehydrateVFS: false)
                let root = currentOmpWorktreeRoot()
                if let snap = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: root) {
                    await ompHost.pushVcsSnapshot(snap)
                }
            }
        }
        .onChange(of: selectedProviderID) { _, newProviderID in
            preferencesStore.lastSelectedProviderID = newProviderID?.uuidString
            if let newProviderID, newProviderID == pendingOmpSyncedProviderID {
                pendingOmpSyncedProviderID = nil
                preferencesStore.lastSelectedModelID = activeModelID
                return
            }
            if suppressNextProviderChangeReset {
                suppressNextProviderChangeReset = false
                preferencesStore.lastSelectedModelID = activeModelID
                Task {
                    await syncOmpProviders()
                }
                return
            }
            if let newProviderID,
               let provider = llmProviders.first(where: { $0.id == newProviderID })
            {
                let trimmedDefault = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                activeModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
            } else {
                activeModelID = nil
            }
            preferencesStore.lastSelectedModelID = activeModelID
            Task {
                await syncOmpProviders()
            }
        }
        #endif
        .background {
            keyboardShortcutsView
        }
        .task {
            backgroundRunGuardian.keepAwakeDuringAgentRuns = preferencesStore.keepAwakeDuringAgentRuns
            reloadLLMProviders()
            if scenePhase == .active {
                needsBiometricUnlockOnActive = false
                _ = triggerSinglePromptBiometricUnlockIfNeeded()
            } else {
                needsBiometricUnlockOnActive = true
            }
            entitlementGate.startTransactionListener()
            await entitlementGate.refreshAll()
            #if DEBUG
            let launchArgs = ProcessInfo.processInfo.arguments
            let isAutomatedSmoke = Self.isAutomatedSmokeLaunch
            if launchArgs.contains("--debug-force-readonly") {
                entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
            } else if !isAutomatedSmoke && entitlementGate.isReadOnly {
                entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
            }
            #endif
            scheduleEntitlementExpiryRefresh()
            multiSceneSyncCoordinator.startObserving()
            _ = await fileProviderSyncNotifier.registerDomainIfNeeded()
            if (try? ompConfigStore.loadRawConfigFiles()["config.yml"]) != nil {
                syncPreferencesFromOmpConfigStore()
            }
            if let mode = try? ompConfigStore.loadApprovalMode() {
                permissionPolicy.setApprovalMode(mode)
            } else {
                permissionPolicy.setApprovalMode(.defaultMode)
            }
            if let rules = try? ompConfigStore.loadApprovalRules() {
                permissionPolicy.setCustomRules(rules)
            }
            await bootstrapWorkspaceShell()
            workspaceLayout = SplitPaneTreeEngine.resizeSidebar(
                in: workspaceLayout,
                widthFraction: preferencesStore.rightSidebarWidthFraction
            )
            await refreshOrchestrationState()
            #if DEBUG
            await runAutoM1SmokeIfRequested()
            await runAutoM2SmokeIfRequested()
            await runAutoM3SmokeIfRequested()
            await runAutoM4SmokeIfRequested()
            await runAutoM5SmokeIfRequested()
            await runAutoM6SmokeIfRequested()
            await runAutoM7SmokeIfRequested()
            await runAutoM8SmokeIfRequested()
            await runAutoM9SmokeIfRequested()
            await runAutoM10SmokeIfRequested()
            await runAutoM11SmokeIfRequested()
            await runAutoM12SmokeIfRequested()
            if launchArgs.contains("--debug-open-omp-tui") {
                applySmokeSectionDestination(.agent)
                acpOrchestrator.mode = .terminalTUI
            }
            #if os(iOS)
            if let sidebarArg = launchArgs.first(where: { $0.hasPrefix("--debug-open-right-sidebar=") }) {
                let rawKind = String(sidebarArg.dropFirst("--debug-open-right-sidebar=".count))
                if let kind = Self.parsePaneKind(rawKind),
                   SplitPaneTreeEngine.rightSidebarPaneKinds.contains(kind)
                {
                    openRightSidebarPane(kind: kind)
                }
            }
            if launchArgs.contains("--debug-open-new-worktree") {
                newWorktreeRequestTrigger &+= 1
            }
            if launchArgs.contains("--debug-open-paywall") {
                if launchArgs.contains("--debug-screenshot-mode") {
                    entitlementGate.setDebugOverrideProducts([
                        EntitlementProductSummary(
                            id: VibeArborProductID.yearly.rawValue,
                            displayName: "VibeArbor Pro Yearly",
                            description: "Annual subscription with a 14-day free introductory trial.",
                            displayPrice: "99.99 €",
                            price: Decimal(string: "99.99")!,
                            introTrialLabel: "14-day free trial",
                            isLifetime: false
                        ),
                        EntitlementProductSummary(
                            id: VibeArborProductID.monthly.rawValue,
                            displayName: "VibeArbor Pro Monthly",
                            description: "Monthly subscription with a 14-day free introductory trial.",
                            displayPrice: "9.99 €",
                            price: Decimal(string: "9.99")!,
                            introTrialLabel: "14-day free trial",
                            isLifetime: false
                        ),
                    ])
                }
                isShowingPaywallSheet = true
            }
            #endif
            if launchArgs.contains("--debug-open-settings") {
                if let categoryArg = launchArgs.first(where: { $0.hasPrefix("--debug-settings-category=") }) {
                    let raw = String(categoryArg.dropFirst("--debug-settings-category=".count))
                    if let parsed = SettingsCategory(rawValue: raw) {
                        settingsInitialCategory = parsed
                    }
                }
                isShowingSettingsSheet = true
            }
            #endif
        }
        .onChange(of: preferencesStore.keepAwakeDuringAgentRuns) { _, newValue in
            backgroundRunGuardian.keepAwakeDuringAgentRuns = newValue
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                biometricUnlockTask?.cancel()
                biometricUnlockTask = nil
                biometricUnlockID = nil
                needsBiometricUnlockOnActive = true
                keychainStore.lockBiometricSession()
                hostBunRuntime.setDevServerWatcherPaused(true)
                bunWorkerHost.setDevServerWatcherPaused(true)
                backgroundRunGuardian.handleSceneDidEnterBackground()
                #if os(iOS)
                Task { @MainActor in
                    @MainActor
                    final class BackgroundTaskHolder {
                        var identifier: UIBackgroundTaskIdentifier = .invalid
                    }

                    let taskHolder = BackgroundTaskHolder()
                    taskHolder.identifier = UIApplication.shared.beginBackgroundTask(
                        withName: "VibeArbor.FlushOmpVFS"
                    ) {
                        Task { @MainActor in
                            let expiredID = taskHolder.identifier
                            taskHolder.identifier = .invalid
                            if expiredID != .invalid {
                                UIApplication.shared.endBackgroundTask(expiredID)
                            }
                        }
                    }
                    await ompHost.flushVfsWrites()
                    let completedID = taskHolder.identifier
                    taskHolder.identifier = .invalid
                    if completedID != .invalid {
                        UIApplication.shared.endBackgroundTask(completedID)
                    }
                }
                #endif
            case .active:
                hostBunRuntime.setDevServerWatcherPaused(false)
                bunWorkerHost.setDevServerWatcherPaused(false)
                backgroundRunGuardian.handleSceneDidBecomeActive()
                if needsBiometricUnlockOnActive {
                    needsBiometricUnlockOnActive = false
                    _ = triggerSinglePromptBiometricUnlockIfNeeded()
                }
                scheduleWorkspaceDiffSummaryRefresh(debounceMs: 200)
                reloadWorkspacePackageScripts(for: selectedWorkspacePath)
                Task {
                    await entitlementGate.refreshEntitlements()
                }
            default:
                break
            }
        }
        .onChange(of: acpOrchestrator.state) { oldState, newState in
            Task {
                await syncACPOrchestratorStateToGuardian(oldState: oldState, newState: newState)
            }
        }
        .onChange(of: entitlementGate.status) { _, _ in
            scheduleEntitlementExpiryRefresh()
        }
        #if os(iOS)
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)
        ) { _ in
            biometricUnlockTask?.cancel()
            biometricUnlockTask = nil
            biometricUnlockID = nil
            needsBiometricUnlockOnActive = true
            keychainStore.lockBiometricSession()
        }
        #endif
        .onDisappear {
            entitlementExpiryTask?.cancel()
            entitlementExpiryTask = nil
            diffSummaryRefreshTask?.cancel()
            diffSummaryRefreshTask = nil
            multiSceneSyncCoordinator.stopObserving()
            ompStatsServer?.stop()
            ompStatsServer = nil
            ompStatsURL = nil
            terminalSessionStore.disposeAll()
            editorPaneStateStore.removeAll()
            changesPaneStateStore.removeAll()
            gitHistoryPaneStateStore.removeAll()
            browserPaneStateStore.removeAll()
        }
        .onChange(of: selectedWorkspacePath) { _, newPath in
            activateWorkspace(path: newPath)
        }
        .onChange(of: activeBoundServerPort) { _, newPort in
            Task {
                if let newPort {
                    await memoryGovernor.registerDevServer(id: "bun-dev-server", port: newPort)
                } else {
                    await memoryGovernor.unregisterDevServer(id: "bun-dev-server")
                }
                multiSceneSyncCoordinator.broadcast(kind: .previewPortChanged, workspaceID: activeWorkspaceID)
                await refreshOrchestrationState()
            }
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
        .sheet(isPresented: $isShowingCommandPalette) {
            CommandPaletteView(
                items: Self.makeCommandPaletteItems(),
                onSelect: { item in
                    handleCommandPaletteSelection(item)
                },
                onDismiss: {
                    isShowingCommandPalette = false
                }
            )
        }
        .sheet(isPresented: $isShowingSettingsSheet) {
            SettingsView(
                initialCategory: settingsInitialCategory,
                preferencesStore: preferencesStore,
                sshKeyManager: sshKeyManager,
                knownHostsStore: knownHostsStore,
                forgeAccountStore: forgeAccountStore,
                llmProviderStore: llmProviderStore,
                webSearchStore: webSearchStore,
                mcpServerStore: mcpServerStore,
                ompConfigStore: ompConfigStore,
                githubClient: githubClient,
                gitlabClient: gitlabClient,
                copilotAuthStore: copilotAuthStore,
                copilotClient: copilotClient,
                llmClient: llmClient,
                modelCatalogService: providerModelCatalogService,
                rtkFilter: rtkFilter,
                permissionPolicy: permissionPolicy,
                networkAuditLog: networkAuditLog,
                runtimeMaintenanceService: runtimeMaintenanceService,
                entitlementGate: entitlementGate,
                memoryGovernor: memoryGovernor,
                telemetryStore: telemetryStore,
                activeWorktreePath: selectedWorkspacePath,
                devServerStatus: activeDevServerStatus,
                isReadOnly: entitlementGate.isReadOnly,
                onStopDevServer: {
                    await stopWorkspaceDevServer(for: selectedWorkspacePath)
                },
                onSuspendIdleServers: {
                    guard entitlementGate.canMutate else { return }
                    _ = await memoryGovernor.suspendIdleDevServers(idleThresholdSeconds: 0)
                    await stopAllDevServers()
                    await refreshOrchestrationState()
                },
                onOpenPaywall: {
                    isShowingSettingsSheet = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        isShowingPaywallSheet = true
                    }
                },
                onOpenDiagnosticsSpike: {
                    #if DEBUG
                    isShowingSettingsSheet = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        isShowingDiagnosticsSpikeSheet = true
                    }
                    #endif
                },
                onCredentialsChanged: {
                    Task { @MainActor in
                        reloadLLMProviders()
                    }
                },
                onMCPServersChanged: {
                    #if os(iOS)
                    Task { @MainActor in
                        await ompHost.rehydrateWorkspace(worktreeRoot: currentOmpWorktreeRoot())
                    }
                    #endif
                },
                onRTKChanged: {},
                onOmpConfigChanged: {
                    Task { @MainActor in
                        await syncOmpConfigurationToRuntime(reloadDiscovery: true, rehydrateVFS: true)
                    }
                },
                onOmpAppearanceChanged: {
                    Task { @MainActor in
                        await syncOmpConfigurationToRuntime(reloadDiscovery: false, rehydrateVFS: false)
                    }
                },
                onDismiss: {
                    copilotAuthRevision &+= 1
                    isShowingSettingsSheet = false
                }
            )
            .presentationSizing(.page)
            .preferredColorScheme(preferencesStore.appearanceMode.swiftUIColorScheme)
        }
        .onChange(of: isShowingSettingsSheet) { wasShowing, isShowing in
            if wasShowing && !isShowing {
                copilotAuthRevision &+= 1
            }
        }
        .sheet(isPresented: $isShowingOrchestrationSheet) {
            NavigationStack {
                OrchestrationMonitorView(
                    snapshot: orchestrationSnapshot,
                    totalJetsamExits: totalJetsamExits,
                    latestReport: latestTelemetryReport,
                    keepAwake: Binding(
                        get: { backgroundRunGuardian.keepAwakeDuringAgentRuns },
                        set: {
                            preferencesStore.keepAwakeDuringAgentRuns = $0
                            backgroundRunGuardian.keepAwakeDuringAgentRuns = $0
                        }
                    ),
                    activeActivity: backgroundRunGuardian.latestActivitySnapshot,
                    isReadOnly: entitlementGate.isReadOnly,
                    showInlineReadOnlyNotice: false,
                    onSuspendIdleServers: {
                        guard entitlementGate.canMutate else { return }
                        Task {
                            _ = await memoryGovernor.suspendIdleDevServers(idleThresholdSeconds: 0)
                            await stopAllDevServers()
                            await refreshOrchestrationState()
                        }
                    },
                    onOpenExternalPreview: {
                        openExternalPreviewWindow()
                    },
                    onRequestNotifications: {
                        Task {
                            _ = await backgroundRunGuardian.requestNotificationPermission()
                        }
                    },
                    onSendMessage: { sessionID, message, mode in
                        guard entitlementGate.canMutate && entitlementGate.canExecute else { return }
                        Task {
                            do {
                                _ = try await orchestrationCoordinator?.sendToSession(
                                    id: sessionID,
                                    prompt: message,
                                    mode: mode
                                )
                            } catch {
                                alertMessage = error.localizedDescription
                            }
                            await refreshOrchestrationState()
                        }
                    },
                    onCloseSession: { sessionID in
                        guard entitlementGate.canMutate else { return }
                        Task {
                            _ = await orchestrationCoordinator?.closeSession(id: sessionID)
                            await refreshOrchestrationState()
                        }
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            isShowingOrchestrationSheet = false
                        }
                    }
                }
            }
            .presentationSizing(.page)
            .preferredColorScheme(preferencesStore.appearanceMode.swiftUIColorScheme)
        }
        #if DEBUG
        .sheet(isPresented: $isShowingDiagnosticsSpikeSheet) {
            NavigationStack {
                M0SpikeDashboardView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                isShowingDiagnosticsSpikeSheet = false
                            }
                        }
                    }
            }
            .presentationSizing(.page)
            .preferredColorScheme(preferencesStore.appearanceMode.swiftUIColorScheme)
        }
        #endif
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
        .confirmationDialog(
            "Open Link",
            isPresented: Binding(
                get: { pendingTerminalLinkURL != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingTerminalLinkURL = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: pendingTerminalLinkURL
        ) { url in
            Button("Open in Right Sidebar Browser") {
                pendingTerminalLinkURL = nil
                openURLInRightSidebarBrowser(url)
            }
            Button("Open in Safari") {
                pendingTerminalLinkURL = nil
                openExternalURL(url)
            }
            #if os(iOS)
            Button("Copy URL") {
                pendingTerminalLinkURL = nil
                UIPasteboard.general.string = url.absoluteString
            }
            #endif
            Button("Cancel", role: .cancel) {
                pendingTerminalLinkURL = nil
            }
        } message: { url in
            Text(url.absoluteString)
        }
    }

    // MARK: - Sidebar

    private var sidebarHeaderBar: some View {
        HStack(spacing: 6) {
            Text("VibeArbor")
                .font(.headline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                PaneIconButton(
                    systemImage: "command",
                    accessibilityLabel: "Command Palette",
                    accessibilityIdentifier: VibeArborAccessibilityID.Sidebar.commandPaletteButton,
                    help: "Command Palette (⌘K)"
                ) {
                    isShowingCommandPalette = true
                }

                #if DEBUG
                if !ProcessInfo.processInfo.arguments.contains("--debug-screenshot-mode") {
                    Menu {
                        Button {
                            isShowingPaywallSheet = true
                        } label: {
                            Label("Open Paywall Sheet", systemImage: "creditcard")
                        }
                        Divider()
                        Button {
                            entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
                        } label: {
                            Label("Dev: Unlock Pro (Lifetime)", systemImage: "checkmark.seal.fill")
                        }
                        Button {
                            entitlementGate.setDebugOverrideStatus(
                                .activeTrial(
                                    productID: VibeArborProductID.yearly.rawValue,
                                    expirationDate: Date().addingTimeInterval(14 * 86_400),
                                    willAutoRenew: true
                                )
                            )
                        } label: {
                            Label("Dev: 14-Day Trial", systemImage: "clock.badge.checkmark")
                        }
                        Button {
                            entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
                        } label: {
                            Label("Dev: Read & Export Only", systemImage: "lock.fill")
                        }
                        Button {
                            entitlementGate.setDebugOverrideStatus(nil)
                        } label: {
                            Label("Dev: Live StoreKit", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        PaneIconMenuLabel(
                            systemImage: entitlementGate.isReadOnly ? "crown" : "checkmark.seal.fill",
                            variant: entitlementGate.isReadOnly ? .warning : .active
                        )
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel(
                        entitlementGate.isReadOnly ? "VibeArbor Pro" : entitlementGate.status.badgeText
                    )
                    .help(
                        entitlementGate.isReadOnly ? "VibeArbor Pro" : entitlementGate.status.badgeText
                    )
                }
                #else
                PaneIconButton(
                    systemImage: entitlementGate.isReadOnly ? "crown" : "checkmark.seal.fill",
                    variant: entitlementGate.isReadOnly ? .warning : .active,
                    isSelected: false,
                    accessibilityLabel: entitlementGate.isReadOnly ? "VibeArbor Pro" : entitlementGate.status.badgeText,
                    help: entitlementGate.isReadOnly ? "VibeArbor Pro" : entitlementGate.status.badgeText
                ) {
                    isShowingPaywallSheet = true
                }
                #endif

                PaneIconButton(
                    systemImage: "sidebar.left",
                    accessibilityLabel: "Hide Projects Sidebar",
                    help: "Hide Projects Sidebar (⌃⌘S)"
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isLeftSidebarOpen = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), ignoresSafeAreaEdges: [])
    }

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            sidebarHeaderBar
            Divider()

            WorkspacesSidebarView(
                appGroupContainer: appGroupContainer,
                forgeAccountStore: forgeAccountStore,
                sshKeyManager: sshKeyManager,
                githubClient: githubClient,
                gitlabClient: gitlabClient,
                selectedWorkspacePath: $selectedWorkspacePath,
                isReadOnly: entitlementGate.isReadOnly,
                cloneRequestTrigger: cloneRequestTrigger,
                newWorktreeRequestTrigger: newWorktreeRequestTrigger,
                statusProvider: { path in
                    workspaceIndicatorState(for: path)
                },
                onOpenRightSidebarPane: { kind, workspacePath in
                    openRightSidebarPane(kind: kind, forWorkspacePath: workspacePath)
                },
                onExportWorkspace: { workspacePath in
                    Task { await exportWorkspace(at: workspacePath) }
                },
                onFetchWorktrees: { repoPath in
                    await fetchWorktrees(repoPath: repoPath)
                },
                onFetchBranches: { repoPath in
                    await fetchBranches(repoPath: repoPath)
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

            Divider()

            HStack(spacing: 8) {
                Button {
                    settingsInitialCategory = .general
                    isShowingSettingsSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(.secondary)
                        Text("Settings")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("⌘,")
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.settingsButton)
                .help("Settings (⌘,)")

                Button {
                    Task { await refreshOrchestrationState() }
                    isShowingOrchestrationSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cpu.fill")
                            .font(.caption.weight(.semibold))
                        Text("\(orchestrationSnapshot.activeHeavyWorkers)/\(orchestrationSnapshot.maxHeavyWorkers)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(
                        Capsule()
                            .fill(
                                orchestrationSnapshot.activeHeavyWorkers > 0
                                    ? Color.green.opacity(0.16)
                                    : Color(.tertiarySystemFill)
                            )
                    )
                    .foregroundStyle(orchestrationSnapshot.activeHeavyWorkers > 0 ? Color.green : Color.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    "Orchestration & Memory Monitor, \(orchestrationSnapshot.activeHeavyWorkers) of \(orchestrationSnapshot.maxHeavyWorkers) active"
                )
                .accessibilityIdentifier(VibeArborAccessibilityID.Sidebar.orchestrationButton)
                .help("Orchestration & Memory Monitor")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .padding(.bottom, 8)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .background(Color(.secondarySystemGroupedBackground))
    }

    @MainActor
    private func scheduleWorkspaceDiffSummaryRefresh(debounceMs: UInt64 = 150) {
        diffSummaryRefreshTask?.cancel()
        diffSummaryGeneration &+= 1
        let generation = diffSummaryGeneration
        let repoPath = selectedWorkspacePath

        guard !repoPath.isEmpty, !isContainerRootWorkspacePath(repoPath) else {
            workspaceDiffSummary = .zero
            return
        }

        let gitService = nativeGit
        diffSummaryRefreshTask = Task { @MainActor in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled,
                  generation == diffSummaryGeneration,
                  selectedWorkspacePath == repoPath
            else {
                return
            }

            let summary = await Task.detached(priority: .utility) { () -> GitDiffSummary in
                switch gitService.status(repoPath: repoPath) {
                case let .success(status):
                    switch gitService.diff(repoPath: repoPath) {
                    case let .success(diffs):
                        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
                            status: status,
                            existingDiffs: diffs,
                            repoPath: repoPath
                        )
                        return GitUntrackedDiffBuilder.summarize(status: status, diffs: merged)
                    case .failure:
                        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
                            status: status,
                            existingDiffs: [],
                            repoPath: repoPath
                        )
                        return GitUntrackedDiffBuilder.summarize(status: status, diffs: merged)
                    }
                case .failure:
                    return .zero
                }
            }.value

            guard !Task.isCancelled,
                  generation == diffSummaryGeneration,
                  selectedWorkspacePath == repoPath
            else {
                return
            }
            workspaceDiffSummary = summary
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

            Group {
                if !isContainerRootWorkspacePath(selectedWorkspacePath) || workspaceLayout.sidebar.open {
                    SplitPaneTreeView(
                        layout: $workspaceLayout,
                        focusedPaneID: $focusedPaneID,
                        mainAllowedPaneKinds: SplitPaneTreeEngine.mainAreaPaneKinds,
                        sidebarAllowedPaneKinds: SplitPaneTreeEngine.rightSidebarPaneKinds,
                        isLeftSidebarOpen: isLeftSidebarOpen,
                        onToggleLeftSidebar: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isLeftSidebarOpen.toggle()
                            }
                        },
                        onToggleMaximizeMainView: {
                            toggleMaximizeMainView()
                        },
                        packageScripts: workspacePackageScripts,
                        hasPackageManifest: hasWorkspacePackageJSON,
                        installCommandLabel: workspacePackageManager.installCommand,
                        isRunScriptDisabled: entitlementGate.isReadOnly,
                        onRunBunInstall: {
                            runBunInstall()
                        },
                        onRunPackageScript: { script in
                            runPackageScript(script)
                        },
                        isOmpStatsActive: isOmpStatsVisibleInRightSidebar,
                        onOpenOmpStats: {
                            Task { @MainActor in
                                do {
                                    _ = try await openOmpStatsDashboard()
                                } catch {
                                    alertMessage = "Failed to open Oh My Pi Stats Dashboard: \(error.localizedDescription)"
                                }
                            }
                        },
                        changesDiffSummary: isContainerRootWorkspacePath(selectedWorkspacePath) ? .zero : workspaceDiffSummary,
                        onQuickOpenSidebarPane: { kind in
                            openRightSidebarPane(kind: kind)
                        },
                        onSidebarWidthFractionChanged: { newFraction in
                            preferencesStore.rightSidebarWidthFraction = newFraction
                        },
                        onCreatePane: { kind in
                            makePaneDescriptor(for: kind)
                        },
                        paneContent: { descriptor, isFocused in
                            splitPaneContent(for: descriptor, isFocused: isFocused)
                        }
                    )
                } else {
                    ContentUnavailableView {
                        Label("No Repository Selected", systemImage: "folder.badge.plus")
                    } description: {
                        Text("Select a project worktree on the left or clone a repository to start working with Oh My Pi.")
                    } actions: {
                        if !entitlementGate.isReadOnly {
                            Button {
                                isLeftSidebarOpen = true
                                cloneRequestTrigger &+= 1
                            } label: {
                                Label("Clone Repository…", systemImage: "square.and.arrow.down")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        Button {
                            settingsInitialCategory = .general
                            isShowingSettingsSheet = true
                        } label: {
                            Label("Settings", systemImage: "gearshape.fill")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                    .overlay(alignment: .topLeading) {
                        if !isLeftSidebarOpen {
                            PaneIconButton(
                                systemImage: "sidebar.left",
                                accessibilityLabel: "Show Projects Sidebar",
                                accessibilityIdentifier: VibeArborAccessibilityID.SplitPane.showLeftSidebarButton,
                                help: "Show Projects Sidebar (⌃⌘S)"
                            ) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isLeftSidebarOpen = true
                                }
                            }
                            .padding(10)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func toggleMaximizeMainView() {
        let isCurrentlyMaximized = !isLeftSidebarOpen && !workspaceLayout.sidebar.open
        withAnimation(.easeInOut(duration: 0.18)) {
            if !isCurrentlyMaximized {
                savedLeftSidebarBeforeMaximize = isLeftSidebarOpen
                savedRightSidebarBeforeMaximize = workspaceLayout.sidebar.open
                hasMainMaximizeSnapshot = true
                isLeftSidebarOpen = false
                if workspaceLayout.sidebar.open || workspaceLayout.sidebar.fullScreen {
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(
                        in: workspaceLayout,
                        open: false,
                        fullScreen: false
                    )
                }
            } else {
                if hasMainMaximizeSnapshot && (savedLeftSidebarBeforeMaximize || savedRightSidebarBeforeMaximize) {
                    isLeftSidebarOpen = savedLeftSidebarBeforeMaximize
                    workspaceLayout = SplitPaneTreeEngine.setSidebar(
                        in: workspaceLayout,
                        open: savedRightSidebarBeforeMaximize,
                        fullScreen: false
                    )
                } else {
                    isLeftSidebarOpen = true
                }
                hasMainMaximizeSnapshot = false
            }
        }
    }

    private func workspaceIndicatorState(for path: String) -> WorkspaceIndicatorState {
        if path == selectedWorkspacePath {
            switch acpOrchestrator.state {
            case .waitingPermission:
                return .waitingPermission
            case .running:
                return .running
            case .queued, .idle, .failed, .cancelled:
                break
            }
        }
        if let workspaceID = workspaceIDsByPath[path] {
            let matching = orchestrationSnapshot.sessions.filter { $0.workspaceID == workspaceID }
            if matching.contains(where: { $0.status == .waitingPermission }) {
                return .waitingPermission
            }
            if matching.contains(where: { $0.status == .running }) {
                return .running
            }
        }
        return .idle
    }

    @ViewBuilder
    private func splitPaneContent(for descriptor: PaneDescriptor, isFocused: Bool) -> some View {
        let paneFocused = isFocused && !isModalOverlayActive
        let requestFocus: @MainActor () -> Void = {
            if focusedPaneID != descriptor.id {
                focusedPaneID = descriptor.id
            }
        }
        switch descriptor.kind {
        case .terminal:
            gatedTerminalPaneView(
                title: descriptor.title,
                paneID: descriptor.id,
                sessionKey: "terminal-\(descriptor.id.uuidString)",
                tuiBridge: makeShellOmpTUIBridge(),
                isFocused: paneFocused,
                initialCommand: pendingInitialCommandByPaneID[descriptor.id],
                onInitialCommandConsumed: {
                    pendingInitialCommandByPaneID.removeValue(forKey: descriptor.id)
                },
                onRequestFocus: requestFocus
            )
            .id("terminal-\(descriptor.id.uuidString)")

        case .omp:
            gatedOmpTUIPaneView(
                paneID: descriptor.id,
                isFocused: paneFocused,
                onRequestFocus: requestFocus
            )

        case .editor:
            makeCodeEditorPaneView(
                paneID: descriptor.id,
                initialFilePath: descriptor.filePath,
                isFocused: paneFocused,
                onRequestFocus: requestFocus
            )

        case .changes:
            makeChangesPaneView(paneID: descriptor.id, isFocused: paneFocused)

        case .gitHistory:
            makeGitHistoryPaneView(paneID: descriptor.id, isFocused: paneFocused)

        case .browser:
            EnhancedBrowserPaneView(
                paneID: descriptor.id,
                workspaceID: activeWorkspaceID,
                title: descriptor.title,
                initialURLString: descriptor.urlString ?? currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString,
                detectedPorts: combinedDetectedPorts,
                allowLAN: descriptor.allowLAN,
                isFocused: paneFocused,
                browserBridge: browserBridge,
                stateStore: browserPaneStateStore,
                devServerStatus: activeDevServerStatus,
                onToggleDevServerLAN: { allowLAN in
                    Task { @MainActor in
                        await restartDevServerWithLAN(allowLAN)
                    }
                },
                onStopDevServer: {
                    Task { @MainActor in
                        await stopWorkspaceDevServer(for: selectedWorkspacePath)
                    }
                },
                onReloadDevServer: {
                    Task { @MainActor in
                        await reloadActiveDevServer()
                    }
                }
            )
            .id("browser-\(descriptor.id.uuidString)-\(activeWorkspaceID.uuidString)")
        }
    }

    @ViewBuilder
    private func gatedOmpTUIPaneView(
        paneID: UUID,
        isFocused: Bool,
        onRequestFocus: (@MainActor () -> Void)? = nil
    ) -> some View {
        gatedTerminalPaneView(
            title: "Oh My Pi · \(selectedWorkspaceTitle)",
            sessionKey: "omp-\(paneID.uuidString)-\(selectedWorkspacePath)",
            tuiBridge: makeDedicatedOmpTUIBridge(),
            isFocused: isFocused,
            onRequestFocus: onRequestFocus
        )
        .id("omp-tui-\(paneID.uuidString)-\(selectedWorkspacePath)")
    }

    @ViewBuilder
    private func gatedTerminalPaneView(
        title: String,
        paneID: UUID? = nil,
        sessionKey: String? = nil,
        tuiBridge: TerminalTUIBridge? = nil,
        isFocused: Bool = true,
        initialCommand: String? = nil,
        onInitialCommandConsumed: @escaping @MainActor () -> Void = {},
        onRequestFocus: (@MainActor () -> Void)? = nil
    ) -> some View {
        let isDedicatedTUI = tuiBridge?.isDedicatedTUI == true
        let resolvedBridge: (any ShellRuntimeBridge)? = if isDedicatedTUI {
            shellBridge
        } else if let paneID {
            makeTerminalPaneBridge(paneID: paneID, worktreePath: selectedWorkspacePath)
        } else {
            shellBridge
        }

        ZStack {
            Group {
                if let resolvedBridge, !(isDedicatedTUI && entitlementGate.isReadOnly) {
                    TerminalPaneView(
                        title: title,
                        initialCwd: selectedWorkspacePath,
                        shellBridge: resolvedBridge,
                        tuiBridge: tuiBridge,
                        fontChoice: preferencesStore.terminalFont,
                        fontSize: CGFloat(preferencesStore.terminalFontSize),
                        optionAsMetaKey: preferencesStore.terminalOptionAsMetaKey,
                        isFocused: isFocused,
                        initialCommand: initialCommand,
                        sessionKey: sessionKey,
                        sessionStore: terminalSessionStore,
                        onInitialCommandConsumed: onInitialCommandConsumed,
                        onCwdChanged: { updatedCwd in
                            activeShellCwd = updatedCwd
                        },
                        onOpenURL: { url in
                            pendingTerminalLinkURL = url
                        },
                        onRequestFocus: onRequestFocus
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
                    title: isDedicatedTUI
                        ? "Oh My Pi Locked in Read & Export Only Mode"
                        : "Terminal Locked in Read & Export Only Mode",
                    subtitle: "Interactive shell, Bun, Git, and Oh My Pi execution require an active VibeArbor Pro trial or subscription. Existing terminal scrollback stays preserved.",
                    systemImage: isDedicatedTUI ? "sparkles" : "terminal.fill"
                )
            }
        }
    }

    @MainActor
    private func makeTerminalPaneBridge(paneID: UUID, worktreePath: String) -> GatedShellRuntimeBridge? {
        guard let router = externalCommandRouter else { return nil }
        let layout = try? appGroupContainer.prepareDirectoryLayout()
        let defaultRoot = layout?.repos.path ?? appGroupContainer.rootURL.path
        let effectiveCwd = worktreePath.isEmpty ? defaultRoot : worktreePath
        let sandboxRoot = isContainerRootWorkspacePath(effectiveCwd) ? defaultRoot : effectiveCwd
        let activeGate = entitlementGate
        let activeRTKFilter = rtkFilter

        return terminalBridgeRegistry.bridge(for: paneID, worktreePath: effectiveCwd) {
            let native = NativeShellRuntimeBridge(
                initialCwd: effectiveCwd,
                sandboxRoot: sandboxRoot,
                environment: ["HOME": effectiveCwd],
                router: router
            )
            return GatedShellRuntimeBridge(
                underlying: native,
                initialCwd: effectiveCwd,
                canExecute: { [activeGate] in
                    await MainActor.run { activeGate.canExecute }
                },
                rtkFilter: activeRTKFilter
            )
        }
    }

    @MainActor
    private func pruneClosedTerminalBridges() {
        let currentPanes = SplitPaneTreeEngine.allPanes(in: workspaceLayout)
        var activeIDs = Set(currentPanes.map(\.id))
        var activeSessionKeys = Set<String>()
        var activeBrowserKeys = Set<BrowserPaneStateKey>()
        for pane in currentPanes {
            switch pane.kind {
            case .terminal:
                activeSessionKeys.insert("terminal-\(pane.id.uuidString)")
            case .omp:
                activeSessionKeys.insert("omp-\(pane.id.uuidString)-\(selectedWorkspacePath)")
            case .browser:
                activeBrowserKeys.insert(BrowserPaneStateKey(paneID: pane.id, workspaceID: activeWorkspaceID))
            default:
                break
            }
        }
        for (path, savedLayout) in layoutsByWorkspacePath where path != selectedWorkspacePath {
            let savedPanes = SplitPaneTreeEngine.allPanes(in: savedLayout)
            let savedWorkspaceID = workspaceIDsByPath[path] ?? savedLayout.workspaceID
            activeIDs.formUnion(savedPanes.map(\.id))
            for pane in savedPanes {
                switch pane.kind {
                case .terminal:
                    activeSessionKeys.insert("terminal-\(pane.id.uuidString)")
                case .browser:
                    activeBrowserKeys.insert(BrowserPaneStateKey(paneID: pane.id, workspaceID: savedWorkspaceID))
                default:
                    break
                }
            }
        }
        terminalBridgeRegistry.prune(keeping: activeIDs)
        terminalSessionStore.prune(keeping: activeSessionKeys)
        editorPaneStateStore.prune(keeping: activeIDs)
        changesPaneStateStore.prune(keeping: activeIDs)
        gitHistoryPaneStateStore.prune(keeping: activeIDs)
        browserPaneStateStore.prune(keeping: activeBrowserKeys)
        pendingInitialCommandByPaneID = pendingInitialCommandByPaneID.filter { activeIDs.contains($0.key) }
    }

    @MainActor
    private func reloadWorkspacePackageScripts(for path: String) {
        guard !path.isEmpty, !isContainerRootWorkspacePath(path) else {
            hasWorkspacePackageJSON = false
            workspacePackageScripts = []
            workspacePackageManager = .bun
            return
        }
        let manifestURL = URL(fileURLWithPath: path).appendingPathComponent("package.json")
        var isDirectory: ObjCBool = false
        hasWorkspacePackageJSON = FileManager.default.fileExists(atPath: manifestURL.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
        workspacePackageScripts = PackageScriptParser.orderedPackageScripts(at: path)
        workspacePackageManager = PackageManagerDetector.detect(at: path)
    }

    @MainActor
    private func runBunInstall() {
        guard !entitlementGate.isReadOnly,
              !isContainerRootWorkspacePath(selectedWorkspacePath),
              hasWorkspacePackageJSON
        else {
            return
        }
        let command = workspacePackageManager.installCommand
        runWorkspaceTerminalCommand(title: command, command: command)
    }

    @MainActor
    private func runPackageScript(_ script: PackageScriptItem) {
        guard !entitlementGate.isReadOnly,
              !isContainerRootWorkspacePath(selectedWorkspacePath),
              let command = PackageScriptParser.shellCommand(
                  forScriptName: script.name,
                  manager: workspacePackageManager
              )
        else {
            return
        }
        runWorkspaceTerminalCommand(title: "\(workspacePackageManager.runPrefix) \(script.name)", command: command)
    }

    @MainActor
    private func runWorkspaceTerminalCommand(title: String, command: String) {
        let newPane = PaneDescriptor(kind: .terminal, title: title)
        pendingInitialCommandByPaneID[newPane.id] = command

        let activeMainTab = workspaceLayout.tabs.first(where: { $0.id == workspaceLayout.activeTabID })
            ?? workspaceLayout.tabs.first
        let targetPaneID: UUID? = {
            if let focusedPaneID,
               let activeMainTab,
               activeMainTab.panes.contains(where: { $0.id == focusedPaneID })
            {
                return focusedPaneID
            }
            return activeMainTab?.panes.first?.id
        }()

        if let targetPaneID {
            workspaceLayout = SplitPaneTreeEngine.split(
                in: workspaceLayout,
                paneID: targetPaneID,
                direction: .down,
                newPane: newPane
            )
        } else {
            let result = SplitPaneTreeEngine.newTab(
                in: workspaceLayout,
                pane: newPane,
                title: newPane.title,
                inSidebar: false
            )
            workspaceLayout = result.state
        }
        focusedPaneID = newPane.id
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

    private func makeCodeEditorPaneView(
        paneID: UUID,
        initialFilePath: String?,
        isFocused: Bool,
        onRequestFocus: @escaping @MainActor () -> Void
    ) -> CodeEditorPaneView {
        let workspacePath = selectedWorkspacePath
        let gitService = nativeGit
        return CodeEditorPaneView(
            paneID: paneID,
            stateStore: editorPaneStateStore,
            worktreePath: workspacePath,
            initialFilePath: initialFilePath,
            isReadOnly: entitlementGate.isReadOnly,
            editorFont: preferencesStore.editorFont,
            fontSize: CGFloat(preferencesStore.editorFontSize),
            isFocused: isFocused,
            externalRefreshToken: editorExternalRefreshToken,
            diagnosticsService: diagnosticsService,
            biomeEngine: biomeEngine,
            moduleCompiler: moduleCompiler,
            formatterPreference: preferencesStore.editorFormatter,
            formatOnSave: preferencesStore.editorFormatOnSave,
            copilotEnabled: preferencesStore.editorCopilotEnabled,
            copilotModel: preferencesStore.editorCopilotModel,
            copilotDebounceMs: preferencesStore.editorCopilotDebounceMs,
            copilotBlockSensitiveFiles: preferencesStore.editorCopilotBlockSensitiveFiles,
            copilotAuthStore: copilotAuthStore,
            copilotClient: copilotClient,
            copilotAuthRevision: copilotAuthRevision,
            onOpenCodeEditorSettings: {
                settingsInitialCategory = .codeEditor
                isShowingSettingsSheet = true
            },
            gitStatusProvider: {
                guard !workspacePath.isEmpty else { return [:] }
                switch gitService.status(repoPath: workspacePath) {
                case let .success(status):
                    return WorktreeFileTreeEngine.gitBadges(from: status)
                case .failure:
                    return [:]
                }
            },
            onWorkspaceFilesMutated: { paths in
                changesRefreshToken &+= 1
                await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                if !hostBunRuntime.runningDevServers().isEmpty || hostBunRuntime.boundServerPort != nil {
                    Task {
                        _ = await hostBunRuntime.notifyFilesChanged(paths: paths, rootPath: workspacePath)
                    }
                }
                if bunWorkerHost.boundServerPort != nil {
                    Task {
                        _ = await bunWorkerHost.notifyFilesChanged(paths: paths)
                    }
                }
                #if os(iOS)
                if !workspacePath.isEmpty, !isContainerRootWorkspacePath(workspacePath) {
                    if let snap = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: workspacePath) {
                        guard selectedWorkspacePath == workspacePath else { return }
                        await ompHost.pushVcsSnapshot(snap)
                    }
                }
                #endif
            },
            onSaveFile: { filePath, content in
                guard entitlementGate.canMutate else {
                    throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
                }
                try content.write(toFile: filePath, atomically: true, encoding: .utf8)
                changesRefreshToken &+= 1
                await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                if hostBunRuntime.boundServerPort != nil {
                    Task {
                        _ = await hostBunRuntime.notifyFilesChanged(paths: [filePath])
                    }
                }
                if bunWorkerHost.boundServerPort != nil {
                    Task {
                        _ = await bunWorkerHost.notifyFilesChanged(paths: [filePath])
                    }
                }
            },
            onRequestFocus: onRequestFocus
        )
    }

    private nonisolated static let noRepositorySelectedMessage =
        "No repository or worktree selected, please select one on \"Repositories & Worktrees\" section on the side panel."

    private func isContainerRootWorkspacePath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let rootPath = appGroupContainer.rootURL.standardizedFileURL.path
        if normalized == rootPath { return true }
        if let layout = try? appGroupContainer.prepareDirectoryLayout() {
            if normalized == layout.repos.standardizedFileURL.path ||
                normalized == layout.worktrees.standardizedFileURL.path {
                return true
            }
        }
        return false
    }

    private func makeChangesPaneView(paneID: UUID, isFocused: Bool) -> ChangesPaneView {
        ChangesPaneView(
            paneID: paneID,
            stateStore: changesPaneStateStore,
            isReadOnly: entitlementGate.isReadOnly,
            isFocused: isFocused,
            defaultBaseBranch: "main",
            workspacePath: selectedWorkspacePath,
            refreshTrigger: changesRefreshToken,
            onRefresh: { [nativeGit] in
                let (repoPath, isContainerRoot, generation) = await MainActor.run {
                    self.diffSummaryRefreshTask?.cancel()
                    self.diffSummaryRefreshTask = nil
                    self.diffSummaryGeneration &+= 1
                    return (
                        self.selectedWorkspacePath,
                        self.isContainerRootWorkspacePath(self.selectedWorkspacePath),
                        self.diffSummaryGeneration
                    )
                }
                guard !isContainerRoot else {
                    await MainActor.run {
                        if self.diffSummaryGeneration == generation && self.selectedWorkspacePath == repoPath {
                            self.workspaceDiffSummary = .zero
                        }
                    }
                    return (nil, [], Self.noRepositorySelectedMessage)
                }
                let result: (GitRepoStatus?, [GitDiffEntry], String?, GitDiffSummary) = await Task.detached(priority: .userInitiated) {
                    switch nativeGit.status(repoPath: repoPath) {
                    case let .success(status):
                        switch nativeGit.diff(repoPath: repoPath) {
                        case let .success(diffs):
                            let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
                                status: status,
                                existingDiffs: diffs,
                                repoPath: repoPath
                            )
                            let summary = GitUntrackedDiffBuilder.summarize(status: status, diffs: merged)
                            return (status, merged, nil, summary)
                        case let .failure(diffError):
                            let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
                                status: status,
                                existingDiffs: [],
                                repoPath: repoPath
                            )
                            let summary = GitUntrackedDiffBuilder.summarize(status: status, diffs: merged)
                            return (status, merged, diffError.localizedDescription, summary)
                        }
                    case let .failure(statusError):
                        let lower = statusError.localizedDescription.lowercased()
                        if lower.contains("could not find repository") || lower.contains("not a git repository") {
                            return (nil, [], Self.noRepositorySelectedMessage, .zero)
                        }
                        return (nil, [], statusError.localizedDescription, .zero)
                    }
                }.value
                await MainActor.run {
                    if self.diffSummaryGeneration == generation && self.selectedWorkspacePath == repoPath {
                        self.workspaceDiffSummary = result.3
                    }
                }
                return (result.0, result.1, result.2)
            },
            onStageAll: {
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let (repoPath, isContainerRoot) = await MainActor.run {
                    (self.selectedWorkspacePath, self.isContainerRootWorkspacePath(self.selectedWorkspacePath))
                }
                guard !isContainerRoot else { return Self.noRepositorySelectedMessage }

                let output = await nativeGit.runCLIAsync(argv: ["add", "-A"], cwd: repoPath)
                if output.exitCode == 0 {
                    await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                    await MainActor.run {
                        self.editorExternalRefreshToken &+= 1
                        self.gitHistoryRefreshToken &+= 1
                    }
                    return nil
                }
                return output.stderr.isEmpty ? output.stdout : output.stderr
            },
            onCommit: { message in
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let (repoPath, isContainerRoot, gitUserName, gitUserEmail) = await MainActor.run {
                    (
                        self.selectedWorkspacePath,
                        self.isContainerRootWorkspacePath(self.selectedWorkspacePath),
                        self.preferencesStore.gitUserName,
                        self.preferencesStore.gitUserEmail
                    )
                }
                guard !isContainerRoot else { return Self.noRepositorySelectedMessage }

                let commitArgv = GitIdentityInjector.injectIfNeeded(
                    argv: ["commit", "-m", message],
                    repoPath: repoPath,
                    userName: gitUserName,
                    userEmail: gitUserEmail
                )
                let output = await nativeGit.runCLIAsync(
                    argv: commitArgv,
                    cwd: repoPath
                )
                if output.exitCode == 0 {
                    await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                    await MainActor.run {
                        self.editorExternalRefreshToken &+= 1
                        self.gitHistoryRefreshToken &+= 1
                    }
                    return nil
                }
                return output.stderr.isEmpty ? output.stdout : output.stderr
            },
            onPush: {
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let (repoPath, isContainerRoot) = await MainActor.run {
                    (self.selectedWorkspacePath, self.isContainerRootWorkspacePath(self.selectedWorkspacePath))
                }
                guard !isContainerRoot else { return Self.noRepositorySelectedMessage }

                let sshKey = (try? sshKeyManager.listKeys())?.first
                let pem = sshKey.flatMap { try? sshKeyManager.loadPrivateKeyPEM(for: $0.id) }
                let account = (try? forgeAccountStore.listAccounts())?.first
                let token = account.flatMap { try? forgeAccountStore.loadToken(for: $0) }

                let output = await nativeGit.runCLIAsync(
                    argv: ["push"],
                    cwd: repoPath,
                    sshPrivateKeyPEM: pem,
                    sshPublicKey: sshKey?.publicKeyOpenSSH,
                    httpsUsername: account?.username,
                    httpsToken: token
                )
                if output.exitCode == 0 {
                    await MainActor.run {
                        self.gitHistoryRefreshToken &+= 1
                    }
                    return nil
                }
                return output.stderr.isEmpty ? output.stdout : output.stderr
            },
            onCreatePR: { title, body, baseBranch in
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else {
                    return .failure(ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage))
                }

                let (repoPath, isContainerRoot) = await MainActor.run {
                    (self.selectedWorkspacePath, self.isContainerRootWorkspacePath(self.selectedWorkspacePath))
                }
                guard !isContainerRoot else {
                    return .failure(ReadOnlyMutationError.blocked(Self.noRepositorySelectedMessage))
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

                    let remoteOut = await nativeGit.runCLIAsync(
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
            },
            onDiscardFile: { [nativeGit] path, oldPath in
                let allowed = await MainActor.run { self.entitlementGate.canMutate }
                guard allowed else { return Self.readOnlyMutationMessage }

                let (repoPath, isContainerRoot) = await MainActor.run {
                    (self.selectedWorkspacePath, self.isContainerRootWorkspacePath(self.selectedWorkspacePath))
                }
                guard !isContainerRoot else { return Self.noRepositorySelectedMessage }

                let statusResult = await Task.detached(priority: .userInitiated) {
                    nativeGit.status(repoPath: repoPath)
                }.value

                let repoStatus: GitRepoStatus
                switch statusResult {
                case let .success(status):
                    repoStatus = status
                case let .failure(error):
                    return error.localizedDescription
                }

                let hasHead = repoStatus.headOID != nil
                let changes = repoStatus.changes.filter { $0.path == path }
                let cliError: (GitCommandOutput) -> String = { output in
                    let message = output.stderr.isEmpty ? output.stdout : output.stderr
                    return message.isEmpty ? "Git command failed (exit \(output.exitCode))." : message
                }

                if let oldPath, !oldPath.isEmpty, oldPath != path {
                    if hasHead {
                        let restoreOld = await nativeGit.runCLIAsync(
                            argv: ["restore", "--staged", "--worktree", "--source=HEAD", "--", oldPath],
                            cwd: repoPath
                        )
                        if restoreOld.exitCode != 0 {
                            return cliError(restoreOld)
                        }
                        let restoreNew = await nativeGit.runCLIAsync(
                            argv: ["restore", "--staged", "--worktree", "--source=HEAD", "--", path],
                            cwd: repoPath
                        )
                        if restoreNew.exitCode != 0 {
                            _ = await nativeGit.runCLIAsync(
                                argv: ["restore", "--staged", "--", path],
                                cwd: repoPath
                            )
                            if let deleteError = Self.safeDeleteRepoRelativeFile(
                                repoPath: repoPath,
                                relativePath: path
                            ) {
                                return deleteError
                            }
                        }
                    } else {
                        _ = await nativeGit.runCLIAsync(
                            argv: ["restore", "--staged", "--", oldPath],
                            cwd: repoPath
                        )
                        _ = await nativeGit.runCLIAsync(
                            argv: ["restore", "--staged", "--", path],
                            cwd: repoPath
                        )
                        if let deleteError = Self.safeDeleteRepoRelativeFile(
                            repoPath: repoPath,
                            relativePath: path
                        ) {
                            return deleteError
                        }
                    }
                } else if !changes.isEmpty && changes.allSatisfy({ $0.status == .untracked && !$0.staged }) {
                    if let deleteError = Self.safeDeleteRepoRelativeFile(
                        repoPath: repoPath,
                        relativePath: path
                    ) {
                        return deleteError
                    }
                } else if !hasHead || changes.contains(where: { $0.staged && $0.status == .added }) {
                    if changes.contains(where: { $0.staged }) {
                        let unstageOut = await nativeGit.runCLIAsync(
                            argv: ["restore", "--staged", "--", path],
                            cwd: repoPath
                        )
                        if unstageOut.exitCode != 0 {
                            return cliError(unstageOut)
                        }
                    }
                    if let deleteError = Self.safeDeleteRepoRelativeFile(
                        repoPath: repoPath,
                        relativePath: path
                    ) {
                        return deleteError
                    }
                } else {
                    let restoreOut = await nativeGit.runCLIAsync(
                        argv: ["restore", "--staged", "--worktree", "--source=HEAD", "--", path],
                        cwd: repoPath
                    )
                    if restoreOut.exitCode != 0 {
                        let errMsg = cliError(restoreOut)
                        if changes.contains(where: { $0.status == .conflicted })
                            && errMsg.contains("did not match any file(s) known to git")
                        {
                            _ = await nativeGit.runCLIAsync(
                                argv: ["restore", "--staged", "--", path],
                                cwd: repoPath
                            )
                            if let deleteError = Self.safeDeleteRepoRelativeFile(
                                repoPath: repoPath,
                                relativePath: path
                            ) {
                                return deleteError
                            }
                        } else {
                            return errMsg
                        }
                    }
                }

                await fileProviderSyncNotifier.scheduleWorkingSetSignal()
                await MainActor.run {
                    self.reloadWorkspacePackageScripts(for: repoPath)
                    self.editorExternalRefreshToken &+= 1
                    self.gitHistoryRefreshToken &+= 1
                }
                return nil
            }
        )
    }

    private func makeGitHistoryPaneView(paneID: UUID, isFocused: Bool) -> GitHistoryPaneView {
        GitHistoryPaneView(
            paneID: paneID,
            stateStore: gitHistoryPaneStateStore,
            isFocused: isFocused,
            workspacePath: selectedWorkspacePath,
            refreshTrigger: gitHistoryRefreshToken,
            onFetchRefs: { [nativeGit] repoPath in
                let isContainerRoot = await MainActor.run {
                    self.isContainerRootWorkspacePath(repoPath)
                }
                guard !isContainerRoot else {
                    return .failure(ReadOnlyMutationError.blocked(Self.noRepositorySelectedMessage))
                }
                let result = await nativeGit.refsAsync(repoPath: repoPath)
                return Self.normalizeGitHistoryError(result)
            },
            onFetchLogGraph: { [nativeGit] repoPath, query in
                let isContainerRoot = await MainActor.run {
                    self.isContainerRootWorkspacePath(repoPath)
                }
                guard !isContainerRoot else {
                    return .failure(ReadOnlyMutationError.blocked(Self.noRepositorySelectedMessage))
                }
                let result = await nativeGit.logGraphAsync(repoPath: repoPath, query: query)
                return Self.normalizeGitHistoryError(result)
            },
            onFetchCommitDetail: { [nativeGit] repoPath, oid, parentIndex in
                let isContainerRoot = await MainActor.run {
                    self.isContainerRootWorkspacePath(repoPath)
                }
                guard !isContainerRoot else {
                    return .failure(ReadOnlyMutationError.blocked(Self.noRepositorySelectedMessage))
                }
                let result = await nativeGit.commitDetailAsync(
                    repoPath: repoPath,
                    oid: oid,
                    parentIndex: parentIndex
                )
                return Self.normalizeGitHistoryError(result)
            }
        )
    }

    private nonisolated static func normalizeGitHistoryError<T>(_ result: Result<T, Error>) -> Result<T, Error> {
        switch result {
        case .success:
            return result
        case let .failure(error):
            let lower = error.localizedDescription.lowercased()
            if lower.contains("could not find repository") || lower.contains("not a git repository") {
                return .failure(ReadOnlyMutationError.blocked(Self.noRepositorySelectedMessage))
            }
            return .failure(error)
        }
    }

    // MARK: - Helpers & Shell / Git / Agent Orchestration

    private nonisolated static func safeDeleteRepoRelativeFile(
        repoPath: String,
        relativePath: String
    ) -> String? {
        guard !relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !relativePath.hasPrefix("/")
        else {
            return "Refusing to delete invalid relative path '\(relativePath)'."
        }
        var normalizedRelative = relativePath
        while normalizedRelative.hasPrefix("./") {
            normalizedRelative.removeFirst(2)
        }
        let components = normalizedRelative
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !components.isEmpty,
              !components.contains(""),
              !components.contains("."),
              !components.contains(".."),
              !components.contains(where: { $0.lowercased() == ".git" })
        else {
            return "Refusing to delete unsafe repository path '\(relativePath)'."
        }

        let canonRepoURL = URL(fileURLWithPath: repoPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let canonRepoPath = canonRepoURL.path
        let targetURL = canonRepoURL.appendingPathComponent(normalizedRelative)
        let canonParentURL = targetURL
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let canonParentPath = canonParentURL.path

        guard canonParentPath == canonRepoPath || canonParentPath.hasPrefix(canonRepoPath + "/") else {
            return "Refusing to delete path outside repository '\(relativePath)'."
        }

        let resolvedTargetURL = canonParentURL.appendingPathComponent(targetURL.lastPathComponent)
        guard resolvedTargetURL.path != canonRepoPath else {
            return "Refusing to delete repository root."
        }

        var st = stat()
        if lstat(resolvedTargetURL.path, &st) != 0 {
            if errno == ENOENT {
                return nil
            }
            return "Failed to inspect '\(relativePath)': \(String(cString: strerror(errno)))"
        }

        if (st.st_mode & S_IFMT) == S_IFDIR {
            return "Refusing to delete directory '\(relativePath)'."
        }

        do {
            try FileManager.default.removeItem(at: resolvedTargetURL)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private var activeDevServerStatus: DevServerStatus? {
        if let hostStatus = hostBunRuntime.devServerStatus(forRootPath: selectedWorkspacePath) {
            return hostStatus
        }
        if let workerStatus = bunWorkerHost.devServerStatus,
           !selectedWorkspacePath.isEmpty,
           !workerStatus.rootPath.isEmpty,
           Self.canonicalPath(workerStatus.rootPath) == Self.canonicalPath(selectedWorkspacePath)
        {
            return workerStatus
        }
        return nil
    }

    private var activeBoundServerPort: UInt16? {
        guard let status = activeDevServerStatus, status.running, status.port > 0 else {
            return nil
        }
        return status.port
    }

    private func stopWorkspaceDevServer(for rootPath: String) async {
        let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await hostBunRuntime.stopDevServer(forRootPath: trimmed)
        if let workerStatus = bunWorkerHost.devServerStatus,
           !workerStatus.rootPath.isEmpty,
           Self.canonicalPath(workerStatus.rootPath) == Self.canonicalPath(trimmed),
           bunWorkerHost.boundServerPort != nil || workerStatus.running
        {
            await bunWorkerHost.stopDevServer()
        }
    }

    private func stopAllDevServers() async {
        if hostBunRuntime.boundServerPort != nil
            || hostBunRuntime.devServerStatus?.running == true
            || !hostBunRuntime.runningDevServers().isEmpty
        {
            await hostBunRuntime.stopDevServer()
        }
        if bunWorkerHost.boundServerPort != nil || bunWorkerHost.devServerStatus?.running == true {
            await bunWorkerHost.stopDevServer()
        }
    }

    private var combinedDetectedPorts: [PortConfig] {
        var result: [PortConfig] = []
        var seenPorts: Set<UInt16> = []

        if let activeStatus = activeDevServerStatus, activeStatus.running, activeStatus.port > 0 {
            let name = URL(fileURLWithPath: activeStatus.rootPath).lastPathComponent
            let label = name.isEmpty ? "Current Dev Server" : "\(name) (Active)"
            if seenPorts.insert(activeStatus.port).inserted {
                result.append(PortConfig(defaultPort: activeStatus.port, label: label, preview: true))
            }
        }

        for running in hostBunRuntime.runningDevServers() where running.running && running.port > 0 {
            guard seenPorts.insert(running.port).inserted else { continue }
            let name = URL(fileURLWithPath: running.rootPath).lastPathComponent
            let label = name.isEmpty ? "Dev Server" : name
            result.append(PortConfig(defaultPort: running.port, label: label, preview: false))
        }

        for port in detectedPorts {
            if seenPorts.insert(port.defaultPort).inserted {
                result.append(port)
            }
        }

        return result
    }

    private var currentLoopbackURL: URL? {
        guard let port = activeBoundServerPort else { return nil }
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
        case .omp:
            return PaneDescriptor(kind: .omp, title: "Oh My Pi")
        case .editor:
            return PaneDescriptor(kind: .editor, title: "Code Editor")
        case .changes:
            return PaneDescriptor(kind: .changes, title: "Changes")
        case .gitHistory:
            return PaneDescriptor(kind: .gitHistory, title: "Git History")
        case .browser:
            return PaneDescriptor(
                kind: .browser,
                title: "Browser",
                urlString: currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString,
                allowLAN: preferencesStore.defaultDevServerAllowLAN
            )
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
        let targetPath: String = {
            if !selectedWorkspacePath.isEmpty {
                return selectedWorkspacePath
            }
            return appGroupContainer.layoutURLs().repos.path
        }()
        await exportWorkspace(at: targetPath)
    }

    private func exportWorkspace(at targetPath: String) async {
        guard !isExportingWorkspace else { return }
        isExportingWorkspace = true
        defer { isExportingWorkspace = false }

        let resolvedPath = targetPath.isEmpty ? appGroupContainer.layoutURLs().repos.path : targetPath
        let workspaceURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)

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
        let previousProviders = llmProviders
        let previousSelectedID = selectedProviderID

        llmProviders = (try? llmProviderStore.listProviders()) ?? []
        var restoredPersistedSelection = false
        if selectedProviderID == nil {
            if let persistedID = preferencesStore.lastSelectedProviderID,
               let persistedUUID = UUID(uuidString: persistedID),
               llmProviders.contains(where: { $0.id == persistedUUID })
            {
                restoredPersistedSelection = true
                suppressNextProviderChangeReset = true
                selectedProviderID = persistedUUID
            } else if let firstID = llmProviders.first?.id {
                selectedProviderID = firstID
            }
        } else if !llmProviders.contains(where: { $0.id == selectedProviderID }) {
            selectedProviderID = llmProviders.first?.id
        }

        let previousProvider = previousSelectedID.flatMap { id in
            previousProviders.first(where: { $0.id == id })
        }
        if let currentProvider = llmProviders.first(where: { $0.id == selectedProviderID }) {
            if restoredPersistedSelection {
                if let persistedModel = preferencesStore.lastSelectedModelID,
                   !persistedModel.isEmpty
                {
                    activeModelID = persistedModel
                } else {
                    let trimmedDefault = currentProvider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    activeModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
                }
            } else {
                let providerChanged = selectedProviderID != previousSelectedID
                let defaultModelChanged = previousProvider.map { $0.defaultModel != currentProvider.defaultModel } ?? true
                if activeModelID == nil || activeModelID?.isEmpty == true || providerChanged || defaultModelChanged {
                    let trimmedDefault = currentProvider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    activeModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
                }
            }
        } else {
            activeModelID = nil
        }

        preferencesStore.lastSelectedProviderID = selectedProviderID?.uuidString
        preferencesStore.lastSelectedModelID = activeModelID

        #if os(iOS)
        if ompHost.isReady {
            Task {
                await syncOmpProviders()
            }
        }
        refreshStaleModelCatalogsIfNeeded()
        #endif
    }

    private func applyOmpModelSelection(providerID: String, modelID: String) {
        let cleanProviderID = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        var matchedProvider: LLMProviderConfig?
        if let uuid = UUID(uuidString: cleanProviderID),
           let provider = llmProviders.first(where: { $0.id == uuid })
        {
            matchedProvider = provider
        } else if let provider = llmProviders.first(where: { $0.kind.rawValue == cleanProviderID }) {
            matchedProvider = provider
        }
        if let matchedProvider, selectedProviderID != matchedProvider.id {
            pendingOmpSyncedProviderID = matchedProvider.id
            selectedProviderID = matchedProvider.id
        }
        if !cleanModelID.isEmpty {
            activeModelID = cleanModelID
        } else if let matchedProvider {
            let trimmedDefault = matchedProvider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            activeModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
        } else if let current = llmProviders.first(where: { $0.id == selectedProviderID }) {
            let trimmedDefault = current.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            activeModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
        }
        preferencesStore.lastSelectedProviderID = selectedProviderID?.uuidString
        preferencesStore.lastSelectedModelID = activeModelID
    }

    #if os(iOS)
    private func syncOmpProviders() async {
        let descriptors: [[String: Any]] = llmProviders.map { provider in
            let hasKey = llmProviderStore.hasStoredAPIKey(for: provider)
            let cachedModels = providerModelCatalogService.cachedCatalog(for: provider.id)?.models ?? []
            return Self.buildOmpProviderDescriptor(
                for: provider,
                hasKey: hasKey,
                cachedModels: cachedModels
            )
        }
        await ompHost.syncProviders(
            descriptors,
            selectedProviderID: selectedProviderID?.uuidString,
            selectedModelID: activeModelID
        )
    }

    private func syncOmpConfigurationToRuntime(reloadDiscovery: Bool, rehydrateVFS: Bool) async {
        ompConfigSyncGeneration &+= 1
        let generation = ompConfigSyncGeneration
        let approvalMode = (try? ompConfigStore.loadApprovalMode()) ?? .defaultMode
        permissionPolicy.setApprovalMode(approvalMode)
        permissionPolicy.setSessionApprovalModeOverride(nil)
        if let rules = try? ompConfigStore.loadApprovalRules() {
            permissionPolicy.setCustomRules(rules)
        }
        #if os(iOS)
        if rehydrateVFS {
            await ompHost.rehydrateWorkspace(worktreeRoot: currentOmpWorktreeRoot())
            guard generation == ompConfigSyncGeneration else { return }
        }
        let payload = ompConfigStore.buildJSConfigSyncPayload(
            appPreferences: preferencesStore.snapshot(),
            reloadDiscovery: reloadDiscovery
        )
        await ompHost.syncOmpConfiguration(payload, reloadDiscovery: reloadDiscovery)
        #endif
    }

    @MainActor
    private func syncPreferencesFromOmpConfigStore() {
        guard let snapshot = try? ompConfigStore.loadSnapshot() else {
            return
        }
        permissionPolicy.setApprovalMode(snapshot.approvalMode)
        let loaded = snapshot.appearance
        let maxCost = AppSettingsSnapshot.clampSessionCostUSD(max(0, loaded.sessionMaxCostUSD ?? 0), fallback: 0)
        let rawWarn = AppSettingsSnapshot.clampSessionCostUSD(max(0, loaded.sessionWarnCostUSD ?? 0), fallback: 0)
        let clampedWarn = maxCost > 0 ? min(rawWarn, maxCost) : rawWarn
        let newKey = OmpTUIAppearanceSyncKey(
            statuslineEnabled: preferencesStore.ompStatuslineEnabled,
            showThinkingBlocks: !loaded.hideThinkingBlock,
            warnCostUSD: clampedWarn,
            maxCostUSD: maxCost
        )
        guard newKey != ompTUIAppearanceSyncKey else { return }
        lastSyncedFromOmpKey = newKey
        preferencesStore.ompShowThinkingBlocks = newKey.showThinkingBlocks
        preferencesStore.ompSessionMaxCostUSD = newKey.maxCostUSD
        preferencesStore.ompSessionWarnCostUSD = newKey.warnCostUSD
    }

    @MainActor
    private func collectAllConfiguredKeychainTags() -> [String] {
        var tags: [String] = []
        tags.append(contentsOf: llmProviders.map(\.keychainTag))
        if let webConfigs = try? webSearchStore.listProviders() {
            tags.append(contentsOf: webConfigs.map(\.keychainRef))
        }
        if let mcpRecords = try? mcpServerStore.listServers() {
            for record in mcpRecords {
                if let explicitTag = record.authHeaderKeychainTag, !explicitTag.isEmpty {
                    tags.append(explicitTag)
                } else if let headerName = record.authHeaderName, !headerName.isEmpty {
                    tags.append(MCPServerStore.keychainTag(for: record.id, headerName: headerName))
                }
            }
        }
        if let forgeAccounts = try? forgeAccountStore.listAccounts() {
            tags.append(contentsOf: forgeAccounts.map(\.keychainTag))
        }
        if let sshKeys = try? sshKeyManager.listKeys() {
            tags.append(contentsOf: sshKeys.map(\.keychainTag))
        }
        var seen = Set<String>()
        return tags.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    @MainActor
    @discardableResult
    private func triggerSinglePromptBiometricUnlockIfNeeded(
        reason: String = "Unlock your saved VibeArbor API keys and credentials"
    ) -> Task<Int, Never> {
        #if DEBUG
        if Self.isAutomatedSmokeLaunch {
            return Task { 0 }
        }
        #endif
        if let existing = biometricUnlockTask {
            return existing
        }
        let tags = collectAllConfiguredKeychainTags()
        guard !tags.isEmpty else {
            return Task { 0 }
        }
        let store = keychainStore
        let unlockID = UUID()
        biometricUnlockID = unlockID
        let task = Task<Int, Never> { @MainActor in
            let unlocked = await store.unlockBiometricTags(tags, reason: reason)
            guard self.biometricUnlockID == unlockID else { return 0 }
            self.biometricUnlockTask = nil
            self.biometricUnlockID = nil
            guard !Task.isCancelled else { return 0 }
            if unlocked > 0 {
                self.refreshStaleModelCatalogsIfNeeded()
                #if os(iOS)
                if self.ompHost.isReady {
                    await self.syncOmpProviders()
                }
                #endif
            }
            return unlocked
        }
        biometricUnlockTask = task
        return task
    }

    private func refreshStaleModelCatalogsIfNeeded() {
        #if DEBUG
        if Self.isAutomatedSmokeLaunch {
            return
        }
        #endif

        modelCatalogRefreshTask?.cancel()
        modelCatalogRefreshGeneration &+= 1
        let generation = modelCatalogRefreshGeneration
        let providersSnapshot = llmProviders
        let catalogService = providerModelCatalogService
        let providerStore = llmProviderStore
        let staleThresholdMs: Int64 = 21_600_000
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        var targets: [CatalogRefreshTarget] = []
        for provider in providersSnapshot {
            let hasKey = providerStore.hasStoredAPIKey(for: provider)
            guard hasKey || provider.isLANEndpoint else { continue }
            if let cached = catalogService.cachedCatalog(for: provider.id),
               (nowMs - cached.fetchedAtMs) < staleThresholdMs
            {
                continue
            }
            let apiKey: String?
            if hasKey {
                guard let nonInteractiveKey = (try? providerStore.loadAPIKeyNonInteractive(for: provider)) ?? nil else {
                    continue
                }
                apiKey = nonInteractiveKey
            } else {
                apiKey = nil
            }
            targets.append(CatalogRefreshTarget(provider: provider, apiKey: apiKey))
        }

        guard !targets.isEmpty else { return }

        modelCatalogRefreshTask = Task {
            let refreshedAny = await Self.refreshCatalogTargetsOffMainActor(
                targets,
                catalogService: catalogService
            )

            guard !Task.isCancelled,
                  generation == modelCatalogRefreshGeneration,
                  refreshedAny,
                  ompHost.isReady
            else {
                return
            }
            await syncOmpProviders()
        }
    }

    private struct CatalogRefreshTarget: Sendable {
        let provider: LLMProviderConfig
        let apiKey: String?
    }

    private nonisolated static func refreshCatalogTargetsOffMainActor(
        _ targets: [CatalogRefreshTarget],
        catalogService: ProviderModelCatalogService
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            var didRefresh = false
            for target in targets {
                if Task.isCancelled { break }
                if (try? await catalogService.refreshModels(for: target.provider, apiKey: target.apiKey)) != nil {
                    didRefresh = true
                }
            }
            return didRefresh
        }.value
    }

    nonisolated static func buildOmpProviderDescriptor(
        for provider: LLMProviderConfig,
        hasKey: Bool,
        cachedModels: [DiscoveredModelMetadata]
    ) -> [String: Any] {
        var descriptor: [String: Any] = [
            "id": provider.id.uuidString,
            "kind": provider.kind.rawValue,
            "displayName": provider.displayName,
            "baseURL": provider.baseURL,
            "defaultModel": provider.defaultModel,
            "isLANEndpoint": provider.isLANEndpoint,
            "hasKey": hasKey,
        ]
        if !cachedModels.isEmpty {
            var modelIDs = cachedModels.map(\.id)
            let trimmedDefault = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDefault.isEmpty && !modelIDs.contains(trimmedDefault) {
                modelIDs.insert(trimmedDefault, at: 0)
            }
            descriptor["models"] = modelIDs
            descriptor["modelCatalog"] = cachedModels.map(mapModelCatalogEntry)
        } else {
            descriptor["models"] = curatedModels(for: provider)
        }
        return descriptor
    }

    private nonisolated static func mapModelCatalogEntry(_ model: DiscoveredModelMetadata) -> [String: Any] {
        var entry: [String: Any] = [
            "id": model.id,
            "name": model.name,
        ]
        if let contextWindow = model.contextWindow {
            entry["contextWindow"] = contextWindow
        }
        if let maxOutputTokens = model.maxOutputTokens {
            entry["maxTokens"] = maxOutputTokens
        }
        if let supportsReasoning = model.supportsReasoning {
            entry["reasoning"] = supportsReasoning
        }
        if let supportsVision = model.supportsVision {
            entry["vision"] = supportsVision
        }
        if let inputCost = model.inputCostPerMillionUSD {
            entry["inputCostPerMillion"] = inputCost
        }
        if let outputCost = model.outputCostPerMillionUSD {
            entry["outputCostPerMillion"] = outputCost
        }
        if let cacheReadCost = model.cacheReadCostPerMillionUSD {
            entry["cacheReadCostPerMillion"] = cacheReadCost
        }
        if let cacheWriteCost = model.cacheWriteCostPerMillionUSD {
            entry["cacheWriteCostPerMillion"] = cacheWriteCost
        }
        return entry
    }

    private nonisolated static func curatedModels(for provider: LLMProviderConfig) -> [String] {
        let base: [String]
        switch provider.kind {
        case .anthropic:
            base = ["claude-sonnet-4-5", "claude-opus-4-1", "claude-haiku-4-5"]
        case .openAI:
            base = ["gpt-5", "gpt-5-mini", "o4-mini", "gpt-4.1"]
        case .googleGemini:
            base = ["gemini-2.5-pro", "gemini-2.5-flash"]
        case .openRouter:
            base = ["anthropic/claude-sonnet-4.5", "openai/gpt-5", "google/gemini-2.5-pro"]
        case .mistral:
            base = ["codestral-latest", "mistral-large-latest"]
        case .customOpenAILAN:
            base = []
        }
        var models: [String] = []
        let trimmedDefault = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDefault.isEmpty {
            models.append(trimmedDefault)
        }
        for model in base where !models.contains(model) {
            models.append(model)
        }
        return models
    }
    #endif

    private func bootstrapWorkspaceShell() async {
        let layout = try? appGroupContainer.prepareDirectoryLayout()
        let initialCwd = layout?.repos.path ?? appGroupContainer.rootURL.path
        if selectedWorkspacePath.isEmpty {
            selectedWorkspacePath = initialCwd
        }
        if isContainerRootWorkspacePath(selectedWorkspacePath), let reposURL = layout?.repos {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: reposURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let validRepos = entries
                .filter { entry in
                    guard WorkspacesSidebarView.shouldIncludeRepositoryDirectory(named: entry.lastPathComponent) else {
                        return false
                    }
                    let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    return isDir
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            if let firstRepo = validRepos.first {
                activateWorkspace(path: firstRepo.path, forceRefresh: true)
            }
        }
        if activeShellCwd.isEmpty {
            activeShellCwd = selectedWorkspacePath
        }
        reloadDetectedPorts(for: selectedWorkspacePath)

        do {
            database = try VibeArborDatabase(appGroupContainer: appGroupContainer)
        } catch {
            database = nil
        }

        let currentSceneID = multiSceneSyncCoordinator.sceneID
        multiSceneSyncCoordinator.stopObserving()
        let syncedCoordinator = MultiSceneSyncCoordinator(sceneID: currentSceneID, database: database)
        syncedCoordinator.onExternalSyncEvent = { _ in
            await refreshOrchestrationState()
        }
        syncedCoordinator.startObserving()
        multiSceneSyncCoordinator = syncedCoordinator

        let coordinator = AgentOrchestrationCoordinator(
            memoryGovernor: memoryGovernor,
            database: database,
            worktreeCreator: { name, branch in
                try await createOrchestratedWorktree(name: name, branch: branch)
            },
            agentRunner: { [agentWorkerHost] summary in
                await runOrchestratedAgentSession(summary, agentWorkerHost: agentWorkerHost)
            }
        )
        await coordinator.setOnSessionStateChanged { summary in
            await handleOrchestratedSessionStateChanged(summary, coordinator: coordinator)
        }
        orchestrationCoordinator = coordinator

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
            tasksHandler: { args, cwd in
                await self.handleTasksCLI(args: args, cwd: cwd)
            },
            workspacesHandler: { args, cwd in
                await self.handleWorkspacesCLI(args: args, cwd: cwd)
            },
            terminalsActionHandler: { args, cwd in
                await self.handleTerminalsCLI(args: args, cwd: cwd)
            },
            agentsHandler: { args, cwd in
                await self.handleAgentsCLI(args: args, cwd: cwd)
            },
            sessionsHandler: { args, cwd in
                await self.handleSessionsCLI(args: args, cwd: cwd)
            },
            snapshotHandler: { args, cwd in
                await self.handleSnapshotCLI(args: args, cwd: cwd)
            },
            notificationsHandler: { args, cwd in
                await self.handleNotificationsCLI(args: args, cwd: cwd)
            },
            devServerHandler: { args, cwd in
                await self.handleDevServerCLI(args: args, cwd: cwd)
            }
        )
        internalCLIRouter = cliRouter

        let canExecute: @Sendable () async -> Bool = { [entitlementGate] in
            await MainActor.run { entitlementGate.canExecute }
        }

        let fallbackSandboxRoot = layout?.repos.path ?? initialCwd
        let sharedPkgStoreDir = layout?.internalRoot
            .appendingPathComponent("pkg-store/sha512", isDirectory: true)
            .path
        let sharedPnpmStoreDir = layout?.internalRoot
            .appendingPathComponent("pnpm/store/v10", isDirectory: true)
            .path
        let sharedNpmCacheDir = layout?.internalRoot
            .appendingPathComponent("bun/install/cache", isDirectory: true)
            .path
        let executeHostBun: CompositeExternalCommandRouter.StreamingCommandHandler = { [weak hostBunRuntime, canExecute] argv, cwd, _, onStreamOutput in
            guard await canExecute() else {
                return (1, "", Self.readOnlyExecuteMessage)
            }
            guard let hostBunRuntime else {
                return (1, "", "Host Bun runtime is no longer available.\n")
            }

            let scopedSandbox = await MainActor.run {
                self.resolveBunSandboxRoot(preferredPath: cwd, fallback: fallbackSandboxRoot, layout: layout)
            }

            var bunEnv = ["VIBEARBOR_SANDBOX_ROOT": scopedSandbox]
            if let sharedPkgStoreDir, !sharedPkgStoreDir.isEmpty {
                bunEnv["VIBEARBOR_SHARED_PKG_STORE_DIR"] = sharedPkgStoreDir
            }
            if let sharedPnpmStoreDir, !sharedPnpmStoreDir.isEmpty {
                bunEnv["VIBEARBOR_PNPM_STORE_DIR"] = sharedPnpmStoreDir
            }
            if let sharedNpmCacheDir, !sharedNpmCacheDir.isEmpty {
                bunEnv["VIBEARBOR_NPM_CACHE_DIR"] = sharedNpmCacheDir
            }

            return await hostBunRuntime.runCommand(
                argv: argv,
                cwd: cwd,
                env: bunEnv,
                onStreamOutput: onStreamOutput
            )
        }
        let executeGit: @Sendable (
            _ argv: [String],
            _ cwd: String,
            _ stdin: String?,
            _ context: ExternalCommandContext
        ) async -> ExternalCommandExecutionResult = { [nativeGit, sshKeyManager, canExecute] argv, cwd, _, context in
            guard await canExecute() else {
                return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, wantsPager: false)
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

            let (gitUserName, gitUserEmail) = await MainActor.run {
                (self.preferencesStore.gitUserName, self.preferencesStore.gitUserEmail)
            }
            let effectiveArgv = GitIdentityInjector.injectIfNeeded(
                argv: argv,
                repoPath: cwd,
                userName: gitUserName,
                userEmail: gitUserEmail
            )

            let output = await nativeGit.runCLIAsyncEx(
                argv: effectiveArgv,
                cwd: cwd,
                sshPrivateKeyPEM: pem,
                sshPublicKey: preferredKey?.publicKeyOpenSSH,
                stdoutIsTTY: context.stdoutIsTTY,
                noColor: context.noColor,
                termCols: context.termCols,
                pagerPolicy: context.pagerPolicy
            )
            if output.exitCode == 0, Self.isMutatingGitCommand(argv) {
                await MainActor.run {
                    self.changesRefreshToken &+= 1
                    self.gitHistoryRefreshToken &+= 1
                }
            }
            return ExternalCommandExecutionResult(
                exitCode: output.exitCode,
                stdout: output.stdout,
                stderr: output.stderr,
                wantsPager: output.wantsPager
            )
        }
        let baseRouter = CompositeExternalCommandRouter(
            internalCLIRouter: cliRouter,
            gitHandler: { argv, cwd, stdin in
                let res = await executeGit(argv, cwd, stdin, ExternalCommandContext())
                return (res.exitCode, res.stdout, res.stderr)
            },
            ttyGitHandler: executeGit,
            bunHandler: { argv, cwd, stdin in
                await executeHostBun(argv, cwd, stdin, nil)
            },
            streamingBunHandler: executeHostBun,
            curlHandler: { [webFetchService, networkAuditLog, canExecute] argv, cwd, _ in
                guard await canExecute() else {
                    return (1, "", Self.readOnlyExecuteMessage)
                }
                let sandbox = SandboxPolicy(sandboxRoot: cwd)
                return await webFetchService.executeCurl(
                    argv: argv,
                    cwd: cwd,
                    sandbox: sandbox,
                    allowLoopback: true,
                    allowPlaintextHTTP: false,
                    allowLANHosts: false,
                    permissionEvaluator: nil,
                    auditLog: networkAuditLog
                )
            },
            sshKeygenHandler: { [sshKeyManager, entitlementGate] argv, _, _ in
                await Self.handleSSHKeygenCLI(
                    argv: argv,
                    sshKeyManager: sshKeyManager,
                    entitlementGate: entitlementGate
                )
            }
        )
        hostBunRuntime.setExternalCommandHandler { argv, cwd, _, stdin in
            let res = await baseRouter.executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin)
            return JSExecutionResult(exitCode: res.exitCode, stdout: res.stdout, stderr: res.stderr)
        }

        let policy = permissionPolicy
        #if os(iOS)
        let hostForRouter = ompHost
        let rootRouter = RootExternalCommandRouter(
            composite: baseRouter,
            agentWorkerHost: agentWorkerHost,
            orchestratorBox: liveOrchestratorBox,
            ompHost: ompHost,
            providerResolver: {
                let provider = llmProviders.first { $0.id == selectedProviderID } ?? llmProviders.first
                let apiKey = provider.flatMap { try? llmProviderStore.loadAPIKey(for: $0) }
                return (provider, apiKey)
            },
            activeModelResolver: { activeModelID },
            canExecute: canExecute,
            configuredApprovalMode: { policy.approvalMode() },
            effectiveApprovalMode: { policy.effectiveApprovalMode() },
            setSessionOverride: { mode in
                policy.setSessionApprovalModeOverride(mode)
                await hostForRouter.setApprovalModeOverride(mode)
            },
            currentSessionOverride: { policy.sessionApprovalModeOverride() }
        )
        #else
        let rootRouter = RootExternalCommandRouter(
            composite: baseRouter,
            agentWorkerHost: agentWorkerHost,
            orchestratorBox: liveOrchestratorBox,
            providerResolver: {
                let provider = llmProviders.first { $0.id == selectedProviderID } ?? llmProviders.first
                let apiKey = provider.flatMap { try? llmProviderStore.loadAPIKey(for: $0) }
                return (provider, apiKey)
            },
            activeModelResolver: { activeModelID },
            canExecute: canExecute,
            configuredApprovalMode: { policy.approvalMode() },
            effectiveApprovalMode: { policy.effectiveApprovalMode() },
            setSessionOverride: { mode in
                policy.setSessionApprovalModeOverride(mode)
            },
            currentSessionOverride: { policy.sessionApprovalModeOverride() }
        )
        #endif
        externalCommandRouter = rootRouter

        let activeRTKFilter = rtkFilter
        if let layout {
            let ompDirectory = layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
            try? FileManager.default.createDirectory(at: ompDirectory, withIntermediateDirectories: true)
            let rtkStatsPath = ompDirectory.appendingPathComponent("rtk-stats.json", isDirectory: false).path
            activeRTKFilter.setStatsPath(rtkStatsPath)
        }

        let resolvedShellCwd = selectedWorkspacePath.isEmpty ? initialCwd : selectedWorkspacePath
        let globalSandboxRoot: String = {
            if let layout {
                let reposPath = layout.repos.standardizedFileURL.path
                let worktreesPath = layout.worktrees.standardizedFileURL.path
                let stdCwd = URL(fileURLWithPath: resolvedShellCwd).standardizedFileURL.path
                if stdCwd == reposPath || stdCwd.hasPrefix(reposPath + "/") {
                    return reposPath
                }
                if stdCwd == worktreesPath || stdCwd.hasPrefix(worktreesPath + "/") {
                    return worktreesPath
                }
            }
            return resolvedShellCwd
        }()

        let nativeBridge = NativeShellRuntimeBridge(
            initialCwd: resolvedShellCwd,
            sandboxRoot: globalSandboxRoot,
            environment: ["HOME": resolvedShellCwd],
            router: rootRouter
        )
        let gatedBridge = GatedShellRuntimeBridge(
            underlying: nativeBridge,
            initialCwd: resolvedShellCwd,
            canExecute: canExecute,
            rtkFilter: activeRTKFilter
        )
        _ = await shellSessionManager.createSession(title: "Main", initialCwd: resolvedShellCwd, bridge: gatedBridge)
        shellBridge = gatedBridge

        #if os(iOS)
        ompHost.llmClient = llmClient
        ompHost.providerResolver = { providerID in
            #if DEBUG
            if providerID == "m9-smoke-probe" {
                return nil
            }
            #endif
            let targetUUID = UUID(uuidString: providerID)
            let matched = targetUUID.flatMap { id in
                llmProviders.first(where: { $0.id == id })
            }
            let fallback = selectedProviderID.flatMap { id in
                llmProviders.first(where: { $0.id == id })
            } ?? llmProviders.first
            guard let provider = matched ?? fallback else {
                return nil
            }
            let apiKey = try? llmProviderStore.loadAPIKey(for: provider)
            return (provider, apiKey)
        }
        let openRouterKeyClient = OpenRouterKeyInfoClient()
        ompHost.openRouterKeyInfoFetcher = { [llmProviderStore] in
            if let pendingUnlock = await MainActor.run(body: { self.biometricUnlockTask }) {
                _ = await pendingUnlock.value
            }
            let (apiKey, hasStoredOpenRouterKey): (String?, Bool) = await MainActor.run {
                let openRouterProviders = self.llmProviders.filter { $0.kind == .openRouter }
                let hasAnyStored = openRouterProviders.contains { llmProviderStore.hasStoredAPIKey(for: $0) }
                if let selectedID = self.selectedProviderID,
                   let selected = openRouterProviders.first(where: { $0.id == selectedID }),
                   let key = try? llmProviderStore.loadAPIKeyNonInteractive(for: selected)?
                       .trimmingCharacters(in: .whitespacesAndNewlines),
                   !key.isEmpty
                {
                    return (key, hasAnyStored)
                }
                for provider in openRouterProviders {
                    if let key = try? llmProviderStore.loadAPIKeyNonInteractive(for: provider)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !key.isEmpty
                    {
                        return (key, hasAnyStored)
                    }
                }
                return (nil, hasAnyStored)
            }
            guard let apiKey else {
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: 0,
                    sanitizedJSON: nil,
                    error: hasStoredOpenRouterKey ? "OpenRouter key locked (Face ID)" : "no OpenRouter key"
                )
            }
            return await openRouterKeyClient.fetchKeyInfo(apiKey: apiKey)
        }
        let orchestrator = acpOrchestrator
        ompHost.toolExecutor = { [
            agentWorkerHost,
            nativeGit,
            hostBunRuntime,
            appGroupContainer,
            webFetchService,
            webSearchStore,
            webSearchService,
            networkAuditLog,
            entitlementGate,
            permissionPolicy,
            activeRTKFilter,
            weak orchestrator
        ] toolName, argumentsJSON, toolCallID, requestedWorktreeRoot in
            let isAllowed = await MainActor.run {
                entitlementGate.canMutate && entitlementGate.canExecute
            }
            guard isAllowed else {
                return (
                    ok: false,
                    title: toolName,
                    outputSummary: Self.readOnlyAgentToolMessage,
                    diffPatch: nil,
                    isError: true
                )
            }

            let worktreeRoot = await MainActor.run {
                self.resolveOmpToolWorktreeRoot(requestedWorktreeRoot)
            }
            let normalizedArgsJSON = Self.normalizeOmpToolArguments(
                toolName: toolName,
                argumentsJSON: argumentsJSON
            )
            let call = LLMToolCall(
                id: toolCallID,
                name: toolName,
                argumentsJSON: normalizedArgsJSON
            )
            let action = Self.actionDescriptor(from: call, webSearchStore: webSearchStore)
            let curlTargets = action.toolKind == .runShell
                ? ACPPermissionPolicy.extractCurlTargets(from: action.commandLine)
                : []
            let networkTargetHost: String? = if action.toolKind == .webFetch || action.toolKind == .webSearch {
                action.host ?? ACPPermissionPolicy.extractHost(fromCommandLine: action.commandLine)
            } else if action.toolKind == .runShell {
                ACPPermissionPolicy.extractCurlHost(from: action.commandLine)
            } else {
                nil
            }
            let evaluation = permissionPolicy.evaluate(action, worktreeRoot: worktreeRoot)
            switch evaluation.decision {
            case .autoApprove:
                break
            case let .deny(reason):
                Self.recordDeniedNetworkAuditEntries(
                    for: call,
                    action: action,
                    curlTargets: curlTargets,
                    fallbackHost: networkTargetHost,
                    reason: reason,
                    auditLog: networkAuditLog
                )
                return (
                    ok: false,
                    title: toolName,
                    outputSummary: "Denied by ACPPermissionPolicy: \(reason)",
                    diffPatch: nil,
                    isError: true
                )
            case let .requireUserConfirmation(reason):
                guard let orchestrator else {
                    return (
                        ok: false,
                        title: toolName,
                        outputSummary: "Denied by user: \(reason)",
                        diffPatch: nil,
                        isError: true
                    )
                }
                let decision = await orchestrator.requestExternalPermission(
                    toolCallID: toolCallID,
                    toolName: toolName,
                    argumentsJSON: normalizedArgsJSON,
                    reason: reason,
                    recheckAutoApproved: {
                        permissionPolicy.evaluate(action, worktreeRoot: worktreeRoot).decision == .autoApprove
                    },
                    onDecision: { response in
                        if response == .approveForWorktree {
                            if action.toolKind == .webFetch || action.toolKind == .webSearch {
                                permissionPolicy.recordApproval(
                                    for: action.toolKind,
                                    response: .approveForWorktree,
                                    worktreeRoot: worktreeRoot,
                                    host: networkTargetHost
                                )
                            } else if action.toolKind == .runShell, let curlHost = networkTargetHost {
                                permissionPolicy.recordApproval(
                                    for: .webFetch,
                                    response: .approveForWorktree,
                                    worktreeRoot: worktreeRoot,
                                    host: curlHost
                                )
                            } else if action.toolKind == .readFile
                                || action.toolKind == .searchFiles
                                || action.toolKind == .writeFile
                                || action.toolKind == .editFileHashline
                            {
                                permissionPolicy.recordApproval(
                                    for: action.toolKind,
                                    response: .approveForWorktree,
                                    worktreeRoot: worktreeRoot,
                                    targetPath: evaluation.resolvedTargetPath ?? action.targetPath
                                )
                            } else {
                                permissionPolicy.recordApproval(
                                    for: action.toolKind,
                                    response: .approveForWorktree,
                                    worktreeRoot: worktreeRoot
                                )
                            }
                        }
                    }
                )
                switch decision {
                case .approveOnce, .approveForWorktree:
                    break
                case .deny:
                    Self.recordDeniedNetworkAuditEntries(
                        for: call,
                        action: action,
                        curlTargets: curlTargets,
                        fallbackHost: networkTargetHost,
                        reason: reason,
                        auditLog: networkAuditLog
                    )
                    return (
                        ok: false,
                        title: toolName,
                        outputSummary: "Denied by user: \(reason)",
                        diffPatch: nil,
                        isError: true
                    )
                }
            }

            do {
                let output = try await Self.executeACPTool(
                    toolCall: call,
                    worktreeRoot: worktreeRoot,
                    agentWorkerHost: agentWorkerHost,
                    nativeGit: nativeGit,
                    hostBunRuntime: hostBunRuntime,
                    appGroupContainer: appGroupContainer,
                    externalRouter: rootRouter,
                    entitlementGate: entitlementGate,
                    rtkFilter: activeRTKFilter,
                    webFetchService: webFetchService,
                    webSearchService: webSearchService,
                    networkAuditLog: networkAuditLog,
                    permissionPolicy: permissionPolicy
                )
                let succeeded = output.status == "completed" || output.status == "ok"
                return (
                    ok: succeeded,
                    title: output.title,
                    outputSummary: output.outputSummary,
                    diffPatch: output.diffPatch,
                    isError: !succeeded
                )
            } catch {
                return (
                    ok: false,
                    title: toolName,
                    outputSummary: error.localizedDescription,
                    diffPatch: nil,
                    isError: true
                )
            }
        }
        ompHost.currentWorktreeRootProvider = {
            self.currentOmpWorktreeRoot()
        }
        ompHost.canMutateWorktreeProvider = { [entitlementGate] in
            entitlementGate.canMutate && entitlementGate.canExecute
        }
        ompHost.ompConfigProvider = {
            self.ompConfigStore.buildJSConfigSyncPayload(
                appPreferences: self.preferencesStore.snapshot(),
                reloadDiscovery: false
            )
        }
        ompHost.vfsBridge.onFilesMutated = { [hostBunRuntime, bunWorkerHost] paths in
            Task { @MainActor in
                changesRefreshToken &+= 1
                if !hostBunRuntime.runningDevServers().isEmpty || hostBunRuntime.boundServerPort != nil {
                    _ = await hostBunRuntime.notifyFilesChanged(paths: paths)
                }
                if bunWorkerHost.boundServerPort != nil {
                    _ = await bunWorkerHost.notifyFilesChanged(paths: paths)
                }
            }
        }
        ompHost.vfsBridge.onOmpConfigMutated = { paths in
            guard paths.contains(where: { URL(fileURLWithPath: $0).lastPathComponent == "config.yml" }) else {
                return
            }
            Task { @MainActor in
                self.syncPreferencesFromOmpConfigStore()
            }
        }
        ompHost.vfsBridge.onOmpSessionsMutated = {
            Task { @MainActor in
                self.ompStatsServer?.requestSync()
            }
        }
        ompHost.statsDashboardLauncher = { requestedPort in
            try await self.openOmpStatsDashboard(requestedPort: requestedPort)
        }
        ompHost.workspaceFileListProvider = { worktreeRoot in
            let validatedRoot = await MainActor.run {
                self.resolveOmpToolWorktreeRoot(worktreeRoot)
            }
            return await Self.listWorkspaceRelativeFiles(at: validatedRoot)
        }

        let mcpClient = OmpMCPClient(
            keychain: keychainStore,
            canExecute: { [entitlementGate] in
                await MainActor.run { entitlementGate.canExecute }
            },
            endpointSpecAugmenter: { [mcpServerStore] url, transport in
                mcpServerStore.lookupMetadataForEndpoint(url: url, transport: transport)
            }
        )
        ompHost.mcpClient = mcpClient
        ompHost.mcpPermissionChecker = { [entitlementGate, permissionPolicy, weak orchestrator] serverID, toolName, argumentsJSON in
            let canExec = await MainActor.run { entitlementGate.canExecute }
            guard canExec else { return false }
            let worktreeRoot = await MainActor.run {
                self.currentOmpWorktreeRoot()
            }
            let scopedMCPHost = "mcp:\(serverID)"
            let action = ACPActionDescriptor(
                toolKind: .webFetch,
                commandLine: "\(serverID)::\(toolName)",
                host: scopedMCPHost
            )
            let evaluation = permissionPolicy.evaluate(action, worktreeRoot: worktreeRoot)
            switch evaluation.decision {
            case .autoApprove:
                return true
            case .deny:
                return false
            case .requireUserConfirmation:
                guard let orchestrator else { return false }
                let mcpReason = "MCP server '\(serverID)' tool '\(toolName)' requires confirmation."
                let decision = await orchestrator.requestExternalPermission(
                    toolCallID: "mcp-\(UUID().uuidString)",
                    toolName: "mcp.\(serverID).\(toolName)",
                    argumentsJSON: argumentsJSON,
                    reason: mcpReason,
                    recheckAutoApproved: {
                        permissionPolicy.evaluate(action, worktreeRoot: worktreeRoot).decision == .autoApprove
                    },
                    onDecision: { response in
                        if response == .approveForWorktree {
                            permissionPolicy.recordApproval(
                                for: .webFetch,
                                response: .approveForWorktree,
                                worktreeRoot: worktreeRoot,
                                host: scopedMCPHost
                            )
                        }
                    }
                )
                return decision != .deny
            }
        }

        ompHost.vcsSnapshotCache.loader = { [nativeGit, entitlementGate] requestedRoot in
            let validatedRoot = await MainActor.run {
                self.resolveOmpToolWorktreeRoot(requestedRoot)
            }
            return await Self.loadOmpVcsSnapshot(
                worktreeRoot: validatedRoot,
                nativeGit: nativeGit,
                entitlementGate: entitlementGate
            )
        }

        ompHost.vcsGitExecHandler = { [nativeGit, sshKeyManager, entitlementGate] requestedRoot, argv in
            let canExecute = await MainActor.run { entitlementGate.canExecute }
            guard canExecute else {
                return (1, "", Self.readOnlyExecuteMessage)
            }
            guard !argv.isEmpty else {
                return (2, "", "git argv cannot be empty.\n")
            }
            let (worktreeRoot, gitUserName, gitUserEmail) = await MainActor.run {
                (
                    self.resolveOmpToolWorktreeRoot(requestedRoot),
                    self.preferencesStore.gitUserName,
                    self.preferencesStore.gitUserEmail
                )
            }
            let effectiveArgv = GitIdentityInjector.injectIfNeeded(
                argv: argv,
                repoPath: worktreeRoot,
                userName: gitUserName,
                userEmail: gitUserEmail
            )
            let requiresNetworkCredentials = Self.isGitNetworkCommand(effectiveArgv)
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
            let output = await nativeGit.runCLIAsync(
                argv: effectiveArgv,
                cwd: worktreeRoot,
                sshPrivateKeyPEM: pem,
                sshPublicKey: preferredKey?.publicKeyOpenSSH
            )
            return (output.exitCode, output.stdout, output.stderr)
        }

        ompHost.agentsHandler = { [coordinator, database, entitlementGate, appGroupContainer] action, payload in
            let workspaceIDRaw = (payload["workspaceId"] as? String) ?? (payload["workspaceID"] as? String)
            let tag = payload["tag"] as? String
            let nameRaw = (payload["name"] as? String) ?? (payload["workspaceName"] as? String)
            let branchRaw = payload["branch"] as? String
            let presetRaw = (payload["agentPresetId"] as? String)
                ?? (payload["agentPresetID"] as? String)
                ?? (payload["preset"] as? String)
            let kindRaw = payload["kind"] as? String
            let promptRaw = (payload["prompt"] as? String) ?? (payload["message"] as? String)
            let tags = payload["tags"] as? [String]
            let sessionIDRaw = (payload["sessionId"] as? String)
                ?? (payload["sessionID"] as? String)
                ?? (payload["id"] as? String)
            let modeRaw = payload["mode"] as? String

            switch action {
            case "list":
                let workspaceUUID = workspaceIDRaw.flatMap(UUID.init(uuidString:))
                let sessions = await coordinator.listSessions(workspaceID: workspaceUUID, tag: tag)
                let serialized = Self.encodeJSONObjectForJS(sessions) ?? []
                return (ok: true, error: nil, data: ["sessions": serialized])

            case "snapshot":
                let snap = await coordinator.snapshot()
                let serialized = Self.encodeJSONObjectForJS(snap)
                return (ok: true, error: nil, data: serialized)

            case "spawn":
                let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
                guard allowed else {
                    return (ok: false, error: Self.readOnlyExecuteMessage, data: nil)
                }
                let prompt = (promptRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    return (ok: false, error: "agents.spawn requires a non-empty prompt.", data: nil)
                }
                let name = (nameRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? nameRaw!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : "agent-\(UUID().uuidString.prefix(6).lowercased())"
                let branch = (branchRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? branchRaw!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : "feat/\(name)"
                let preset = (presetRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? presetRaw!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : "omp"
                let kind = kindRaw.flatMap(OrchestrationWorkerKind.init(rawValue:)) ?? .chat

                let validatedWorktreePath: String?
                if let rawWorktreeValue = payload["worktreePath"], !(rawWorktreeValue is NSNull) {
                    guard let rawWorktreeString = rawWorktreeValue as? String,
                          let sandboxedPath = Self.validateSpawnWorktreePath(
                              rawWorktreeString,
                              appGroupContainer: appGroupContainer
                          )
                    else {
                        return (ok: false, error: "Worktree path escapes VibeArbor sandbox.", data: nil)
                    }
                    validatedWorktreePath = sandboxedPath
                } else {
                    validatedWorktreePath = nil
                }

                do {
                    let projectID: UUID
                    if let database {
                        if let existing = try await database.listProjects().first {
                            projectID = existing.id
                        } else {
                            let fallbackPath = await MainActor.run { self.currentOmpWorktreeRoot() }
                            let project = ProjectRecord(
                                name: URL(fileURLWithPath: fallbackPath).lastPathComponent,
                                rootPath: fallbackPath,
                                forgeKind: "local"
                            )
                            try await database.upsertProject(project)
                            projectID = project.id
                        }
                    } else {
                        projectID = UUID()
                    }
                    let summary = try await coordinator.createWorkspaceAndAgent(
                        projectID: projectID,
                        name: name,
                        branch: branch,
                        tags: tags ?? [preset],
                        agentPresetID: preset,
                        kind: kind,
                        prompt: prompt,
                        worktreePath: validatedWorktreePath
                    )
                    return (ok: true, error: nil, data: Self.encodeJSONObjectForJS(summary))
                } catch {
                    return (ok: false, error: error.localizedDescription, data: nil)
                }

            case "send":
                let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
                guard allowed else {
                    return (ok: false, error: Self.readOnlyExecuteMessage, data: nil)
                }
                guard let sessionIDRaw, let sessionID = UUID(uuidString: sessionIDRaw) else {
                    return (ok: false, error: "agents.send requires a valid sessionId.", data: nil)
                }
                let prompt = (promptRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    return (ok: false, error: "agents.send requires a non-empty prompt.", data: nil)
                }
                let mode = modeRaw.flatMap(OrchestrationSendMode.init(rawValue:)) ?? .steer
                do {
                    let result = try await coordinator.sendToSession(id: sessionID, prompt: prompt, mode: mode)
                    let payloadOut: [String: Any] = [
                        "queued": result.queued,
                        "steered": result.steered,
                        "summary": Self.encodeJSONObjectForJS(result.summary) ?? [:],
                    ]
                    return (ok: true, error: nil, data: payloadOut)
                } catch {
                    return (ok: false, error: error.localizedDescription, data: nil)
                }

            case "close":
                let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
                guard allowed else {
                    return (ok: false, error: Self.readOnlyExecuteMessage, data: nil)
                }
                guard let sessionIDRaw, let sessionID = UUID(uuidString: sessionIDRaw) else {
                    return (ok: false, error: "agents.close requires a valid sessionId.", data: nil)
                }
                guard let closed = await coordinator.closeSession(id: sessionID) else {
                    return (ok: false, error: "Session '\(sessionID.uuidString)' not found.", data: nil)
                }
                return (ok: true, error: nil, data: Self.encodeJSONObjectForJS(closed))

            default:
                return (ok: false, error: "Unknown agents action '\(action)'.", data: nil)
            }
        }

        ompHost.onModelChanged = { providerID, modelID in
            applyOmpModelSelection(providerID: providerID, modelID: modelID)
        }
        ompHost.onPermissionResolved = { [liveOrchestratorBox] permissionID, decision in
            let cleanID = permissionID.trimmingCharacters(in: .whitespacesAndNewlines)
            let orchestrator = liveOrchestratorBox.current
            guard !cleanID.isEmpty, let pending = orchestrator.pendingPermission else {
                return
            }
            let matchesExternalID = orchestrator.activeExternalTUIPermissionID == cleanID
            let matchesPendingUUID = UUID(uuidString: cleanID) == pending.id
            guard matchesExternalID || matchesPendingUUID else {
                return
            }
            let response: ACPPermissionResponse
            switch decision {
            case "allowOnce":
                response = .approveOnce
            case "allowSession":
                response = .approveForWorktree
            default:
                response = .deny
            }
            orchestrator.respondToPermission(response)
        }
        ompHost.onTUIOutput = { [tuiRoutingSink] ansi in
            tuiRoutingSink.emitOutput(ansi)
        }
        ompHost.onTUIExit = { [tuiRoutingSink] in
            tuiRoutingSink.emitExit()
        }
        ompHost.onRuntimeTerminated = { [weak orchestrator, tuiRoutingSink] in
            orchestrator?.handleOmpRuntimeTerminated()
            tuiRoutingSink.emitAllTerminated()
        }
        ompHost.onTUIPermissionReply = { [liveOrchestratorBox] decision in
            let orchestrator = liveOrchestratorBox.current
            guard orchestrator.activeExternalTUIPermissionID == nil else {
                return
            }
            let response: ACPPermissionResponse
            switch decision {
            case "allowOnce":
                response = .approveOnce
            case "allowSession":
                response = .approveForWorktree
            default:
                response = .deny
            }
            orchestrator.respondToPermission(response)
        }
        #endif

        // Wire live out-of-process tools onto the existing @State ACPOrchestrator and attach OmpWebKitHost.
        acpOrchestrator.setToolExecutor { [agentWorkerHost, nativeGit, hostBunRuntime, appGroupContainer, webFetchService, webSearchService, networkAuditLog, permissionPolicy, entitlementGate, activeRTKFilter] toolCall, worktreeRoot in
            try await Self.executeACPTool(
                toolCall: toolCall,
                worktreeRoot: worktreeRoot,
                agentWorkerHost: agentWorkerHost,
                nativeGit: nativeGit,
                hostBunRuntime: hostBunRuntime,
                appGroupContainer: appGroupContainer,
                externalRouter: rootRouter,
                entitlementGate: entitlementGate,
                rtkFilter: activeRTKFilter,
                webFetchService: webFetchService,
                webSearchService: webSearchService,
                networkAuditLog: networkAuditLog,
                permissionPolicy: permissionPolicy
            )
        }
        #if os(iOS)
        acpOrchestrator.onModelChanged = { providerID, modelID in
            applyOmpModelSelection(providerID: providerID, modelID: modelID)
        }
        acpOrchestrator.onExternalPermissionResponded = { [weak ompHost] permissionID, decision in
            guard let ompHost, ompHost.isReady else { return }
            Task { @MainActor in
                await ompHost.resolvePermission(permissionID: permissionID, decision: decision)
            }
        }
        acpOrchestrator.attachOmpHost(ompHost)
        let orchestratorAgentEventHandler = ompHost.onAgentEvent
        ompHost.onAgentEvent = { [weak ompHost] event in
            orchestratorAgentEventHandler?(event)
            if (event["eventType"] as? String) == "tool_end" {
                let toolName = (event["toolName"] as? String ?? "").lowercased()
                let isMutating = ["write", "edit", "hashline", "patch", "rm", "mv", "bash", "shell", "run", "git"]
                    .contains(where: { toolName.contains($0) })
                if isMutating, let ompHost {
                    let root = self.currentOmpWorktreeRoot()
                    Task {
                        if let snap = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: root) {
                            await ompHost.pushVcsSnapshot(snap)
                        }
                    }
                }
            }
        }
        if ompHost.isReady {
            await syncOmpProviders()
            await syncOmpConfigurationToRuntime(reloadDiscovery: false, rehydrateVFS: false)
        }
        if let initialSnapshot = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: currentOmpWorktreeRoot()) {
            await ompHost.pushVcsSnapshot(initialSnapshot)
        }
        #endif
        liveOrchestratorBox.current = acpOrchestrator
    }

    #if os(iOS)
    private nonisolated static func validateSpawnWorktreePath(
        _ rawPath: String,
        appGroupContainer: AppGroupContainer
    ) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else {
            return nil
        }
        let layout = appGroupContainer.layoutURLs()
        let containment = OmpPathContainment(
            ompConfigRoot: layout.internalRoot.appendingPathComponent("omp", isDirectory: true),
            allowedWorktreeRoots: [layout.repos, layout.worktrees],
            protectedDBURL: layout.db
        )
        return containment.canonicalizeAllowedWorktreeRoot(trimmed)?.path
    }

    private nonisolated static func encodeJSONObjectForJS<T: Encodable>(_ value: T) -> Any? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private nonisolated static func loadOmpVcsSnapshot(
        worktreeRoot: String,
        nativeGit: NativeGitService,
        entitlementGate: EntitlementGate
    ) async -> OmpVcsSnapshot? {
        guard case let .success(status) = nativeGit.status(repoPath: worktreeRoot) else {
            return nil
        }

        let worktrees: [OmpVcsWorktree]
        switch nativeGit.worktreeList(repoPath: worktreeRoot) {
        case let .success(items) where !items.isEmpty:
            worktrees = items.map { wt in
                OmpVcsWorktree(
                    path: wt.path,
                    branch: wt.branch,
                    headSha: wt.headOID.map { String($0.prefix(7)) },
                    isMain: wt.isMain
                )
            }
        default:
            worktrees = [
                OmpVcsWorktree(
                    path: worktreeRoot,
                    branch: status.branch.isEmpty ? nil : status.branch,
                    headSha: status.headOID.map { String($0.prefix(7)) },
                    isMain: true
                ),
            ]
        }

        let repoRoot = worktrees.first(where: \.isMain)?.path ?? worktreeRoot
        let stagedCount = status.changes.filter(\.staged).count
        let dirtyCount = status.changes.filter { !$0.staged }.count
        let headShortSha = status.headOID.map { String($0.prefix(7)) }
        let branch: String? = status.branch.isEmpty ? nil : status.branch

        var ahead = 0
        var behind = 0
        let canQueryUpstream = await MainActor.run {
            entitlementGate.canExecute
        }
        if canQueryUpstream {
            let revList = await nativeGit.runCLIAsync(
                argv: ["rev-list", "--left-right", "--count", "@{upstream}...HEAD"],
                cwd: worktreeRoot
            )
            if revList.exitCode == 0 {
                let parts = revList.stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: \.isWhitespace)
                if parts.count == 2 {
                    behind = Int(parts[0]) ?? 0
                    ahead = Int(parts[1]) ?? 0
                }
            }
        }

        return OmpVcsSnapshot(
            repoRoot: repoRoot,
            branch: branch,
            headShortSha: headShortSha,
            dirtyCount: dirtyCount,
            stagedCount: stagedCount,
            ahead: ahead,
            behind: behind,
            worktrees: worktrees,
            updatedAtMs: Date().timeIntervalSince1970 * 1000.0
        )
    }
    #endif

    private func currentOmpWorktreeRoot() -> String {
        if !selectedWorkspacePath.isEmpty {
            return selectedWorkspacePath
        }
        return appGroupContainer.layoutURLs().repos.path
    }

    private func resolveOmpToolWorktreeRoot(_ requestedWorktreeRoot: String?) -> String {
        let fallback = currentOmpWorktreeRoot()
        guard let raw = requestedWorktreeRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return fallback
        }
        guard let canonicalCandidate = ACPPermissionPolicy.canonicalizePath(raw, relativeTo: nil)?
            .resolvingSymlinksInPath().standardizedFileURL
        else {
            return fallback
        }
        let layout = appGroupContainer.layoutURLs()
        let allowedRoots = [layout.repos, layout.worktrees].compactMap { root -> URL? in
            ACPPermissionPolicy.canonicalizePath(root.path, relativeTo: nil)?
                .resolvingSymlinksInPath().standardizedFileURL
        }
        let candPath = canonicalCandidate.path
        for root in allowedRoots {
            let rootPath = root.path
            let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if candPath == rootPath || candPath.hasPrefix(rootPrefix) {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candPath, isDirectory: &isDir), isDir.boolValue {
                    return candPath
                }
            }
        }
        return fallback
    }

    private func makeShellOmpTUIBridge() -> TerminalTUIBridge? {
        makeOmpTUIBridge(isDedicatedTUI: false)
    }

    private func makeDedicatedOmpTUIBridge() -> TerminalTUIBridge? {
        makeOmpTUIBridge(isDedicatedTUI: true)
    }

    private func makeOmpTUIBridge(isDedicatedTUI: Bool) -> TerminalTUIBridge? {
        #if os(iOS)
        let token = UUID()
        return TerminalTUIBridge(
            isDedicatedTUI: isDedicatedTUI,
            start: { cols, rows, dark, approvalModeOverride, onOutput, onExit in
                guard entitlementGate.canExecute, !Task.isCancelled else {
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    return false
                }
                let ready = ompHost.isReady ? true : await ompHost.waitUntilReady(timeoutSeconds: 15)
                guard ready, !Task.isCancelled else {
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    return false
                }
                let worktreeRoot = currentOmpWorktreeRoot()
                let files = await Self.listWorkspaceRelativeFiles(at: worktreeRoot)
                guard !Task.isCancelled else {
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    return false
                }
                let wrappedOnExit: @MainActor () -> Void = { [permissionPolicy] in
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    onExit()
                }
                if isDedicatedTUI {
                    tuiRoutingSink.registerDedicated(
                        token: token,
                        onOutput: onOutput,
                        onExit: wrappedOnExit
                    )
                } else {
                    tuiRoutingSink.registerShell(
                        token: token,
                        onOutput: onOutput,
                        onExit: wrappedOnExit
                    )
                }
                let configuredMode = (try? ompConfigStore.loadApprovalMode()) ?? .defaultMode
                let effectiveMode = approvalModeOverride ?? configuredMode
                permissionPolicy.setApprovalMode(configuredMode)
                permissionPolicy.setSessionApprovalModeOverride(approvalModeOverride)
                let provider = llmProviders.first { $0.id == selectedProviderID } ?? llmProviders.first
                let modelID = activeModelID ?? provider?.defaultModel ?? "unconfigured"
                let started = await ompHost.startTUI(
                    columns: cols,
                    rows: rows,
                    dark: dark,
                    modelID: modelID,
                    worktreeRoot: worktreeRoot,
                    files: files,
                    approvalMode: effectiveMode,
                    isApprovalModeOverride: approvalModeOverride != nil
                )
                if !started {
                    _ = tuiRoutingSink.unregister(isDedicated: isDedicatedTUI, token: token)
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    return false
                }
                if Task.isCancelled {
                    let shouldStop = tuiRoutingSink.unregister(isDedicated: isDedicatedTUI, token: token)
                    if shouldStop {
                        permissionPolicy.setSessionApprovalModeOverride(nil)
                        await ompHost.stopTUI()
                    }
                    return false
                }
                return true
            },
            sendRawInput: { data in
                Task {
                    await ompHost.sendTUIInput(data)
                }
            },
            resize: { cols, rows in
                Task {
                    await ompHost.resizeTUI(columns: cols, rows: rows)
                }
            },
            setDark: { dark in
                Task {
                    await ompHost.setTheme(dark: dark)
                }
            },
            stop: {
                let shouldStopBackend = tuiRoutingSink.unregister(isDedicated: isDedicatedTUI, token: token)
                if shouldStopBackend {
                    permissionPolicy.setSessionApprovalModeOverride(nil)
                    Task {
                        await ompHost.stopTUI()
                    }
                }
            }
        )
        #else
        return nil
        #endif
    }

    private nonisolated static func listWorkspaceRelativeFiles(
        at worktreeRoot: String,
        limit: Int = 500
    ) async -> [String] {
        await Task.detached(priority: .utility) {
            listWorkspaceFilesSync(rootPath: worktreeRoot, limit: limit)
        }.value
    }

    private nonisolated static func listWorkspaceFilesSync(
        rootPath: String,
        limit: Int
    ) -> [String] {
        let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let rootURL = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let skippedDirs: Set<String> = [".git", "node_modules", ".build", "target", "DerivedData"]
        let rootPathPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var collected: [String] = []
        let scanCap = max(limit * 4, limit)

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [],
            errorHandler: nil
        ) else {
            return []
        }

        while let itemURL = enumerator.nextObject() as? URL {
            let name = itemURL.lastPathComponent
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                if skippedDirs.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            let standardizedPath = itemURL.standardizedFileURL.path
            let relative: String
            if standardizedPath.hasPrefix(rootPathPrefix) {
                relative = String(standardizedPath.dropFirst(rootPathPrefix.count))
            } else {
                relative = name
            }
            if !relative.isEmpty {
                collected.append(relative)
                if collected.count >= scanCap {
                    break
                }
            }
        }

        collected.sort()
        return Array(collected.prefix(limit))
    }

    private nonisolated static func normalizeOmpToolArguments(
        toolName: String,
        argumentsJSON: String
    ) -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return argumentsJSON
        }
        let lower = toolName.lowercased()
        if let argsArray = obj["args"] as? [String] {
            var changed = false
            let resolvedArgv: [String] = if lower == "varbor" {
                argsArray.first?.lowercased() == "varbor" ? argsArray : (["varbor"] + argsArray)
            } else {
                argsArray
            }
            if obj["argv"] == nil {
                obj["argv"] = resolvedArgv
                changed = true
            }
            if obj["command"] == nil {
                obj["command"] = resolvedArgv.joined(separator: " ")
                changed = true
            }
            if changed,
               let updated = try? JSONSerialization.data(withJSONObject: obj),
               let jsonString = String(data: updated, encoding: .utf8)
            {
                return jsonString
            }
        }
        return argumentsJSON
    }

    private nonisolated static func resolveToolKind(from toolName: String) -> ACPToolKind {
        let lower = toolName.lowercased()
        if lower == "find" || lower == "find_files" {
            return .searchFiles
        }
        if lower == "web_fetch" || lower == "webfetch" {
            return .webFetch
        }
        if lower == "web_search" || lower == "websearch" {
            return .webSearch
        }
        return ACPOrchestrator.inferToolKind(from: toolName)
    }

    private nonisolated static func recordDeniedNetworkAuditEntries(
        for toolCall: LLMToolCall,
        action: ACPActionDescriptor,
        curlTargets: [CurlCommandParser.ExtractedTarget],
        fallbackHost: String?,
        reason: String,
        auditLog: NetworkAuditLog
    ) {
        if action.toolKind == .webFetch {
            let args = (try? JSONSerialization.jsonObject(with: Data(toolCall.argumentsJSON.utf8)) as? [String: Any]) ?? [:]
            let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            auditLog.record(
                tool: "web_fetch",
                method: "GET",
                url: rawURL.isEmpty ? (fallbackHost ?? "") : rawURL,
                host: fallbackHost,
                decision: .denied,
                errorSummary: reason
            )
            return
        }
        if action.toolKind == .webSearch {
            let providerName = fallbackHost?
                .replacingOccurrences(of: "web-search:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "brave"
            let provider = WebSearchProviderKind(rawValue: providerName) ?? .brave
            auditLog.record(
                tool: "web_search",
                method: provider == .brave ? "GET" : "POST",
                url: provider.endpointURL.absoluteString,
                host: provider.endpointURL.host,
                decision: .denied,
                errorSummary: reason
            )
            return
        }
        if !curlTargets.isEmpty {
            for target in curlTargets {
                auditLog.record(
                    tool: "curl",
                    method: "GET",
                    url: target.url,
                    host: target.host,
                    decision: .denied,
                    errorSummary: reason
                )
            }
            return
        }
        if let commandLine = action.commandLine,
           CurlCommandParser.splitShellSegments(commandLine).contains(where: {
               CurlCommandParser.isCurlBinary(CurlCommandParser.shellSplitTokens($0).first ?? "")
           })
        {
            auditLog.record(
                tool: "curl",
                method: "GET",
                url: commandLine,
                host: fallbackHost,
                decision: .denied,
                errorSummary: reason
            )
        }
    }

    nonisolated static func actionDescriptor(
        from toolCall: LLMToolCall,
        webSearchStore: WebSearchConfigStore? = nil
    ) -> ACPActionDescriptor {
        let kind = resolveToolKind(from: toolCall.name)
        let args = (try? JSONSerialization.jsonObject(with: Data(toolCall.argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let targetPath = (args["path"] as? String)
            ?? (args["relativePath"] as? String)
            ?? (args["file"] as? String)
        let commandLine = (args["command"] as? String)
            ?? (args["cmd"] as? String)
            ?? ((args["argv"] as? [String])?.joined(separator: " "))
        let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedURLHost = rawURL.flatMap { URL(string: $0)?.host }.flatMap(ACPPermissionPolicy.normalizeHost)
        let host: String? = if kind == .webFetch {
            parsedURLHost
        } else if kind == .webSearch {
            WebSearchService.scopedPolicyHost(fromArguments: args, store: webSearchStore)
        } else {
            parsedURLHost ?? (args["host"] as? String).flatMap(ACPPermissionPolicy.normalizeHost)
        }
        let subAgentCount = args["subAgentCount"] as? Int ?? 1

        return ACPActionDescriptor(
            toolKind: kind,
            targetPath: targetPath,
            commandLine: commandLine,
            subAgentCount: subAgentCount,
            host: host
        )
    }

    private struct ContainedWorkspacePath {
        let canonicalRoot: URL
        let fileURL: URL
        let relativePath: String
    }

    private nonisolated static func resolveContainedPath(
        _ rawPath: String,
        inside worktreeRoot: String,
        allowRoot: Bool = false
    ) throws -> ContainedWorkspacePath {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceNameValidationError.emptyName(kind: "file path")
        }
        guard !trimmed.contains("\0") else {
            throw WorkspaceNameValidationError.invalidCharacters(kind: "file path", name: trimmed)
        }
        guard let canonicalRoot = ACPPermissionPolicy.canonicalizePath(worktreeRoot, relativeTo: nil)?
            .resolvingSymlinksInPath().standardizedFileURL
        else {
            throw WorkspaceNameValidationError.escapesSandboxDirectory(
                resolvedPath: rawPath,
                baseDirectory: worktreeRoot
            )
        }
        guard let candidate = ACPPermissionPolicy.canonicalizePath(trimmed, relativeTo: canonicalRoot)?
            .resolvingSymlinksInPath().standardizedFileURL
        else {
            throw WorkspaceNameValidationError.escapesSandboxDirectory(
                resolvedPath: trimmed,
                baseDirectory: canonicalRoot.path
            )
        }

        let rootPath = canonicalRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let isRoot = candidate.path == rootPath
        let isDescendant = candidate.path.hasPrefix(rootPrefix)

        guard (allowRoot && isRoot) || isDescendant else {
            throw WorkspaceNameValidationError.escapesSandboxDirectory(
                resolvedPath: candidate.path,
                baseDirectory: rootPath
            )
        }

        let relativePath = isRoot ? "." : String(candidate.path.dropFirst(rootPrefix.count))
        return ContainedWorkspacePath(
            canonicalRoot: canonicalRoot,
            fileURL: candidate,
            relativePath: relativePath
        )
    }

    private nonisolated static func globToRegex(_ query: String) -> NSRegularExpression? {
        var regex = query.contains("/") ? "^" : "(?:^|/)"
        for ch in query {
            switch ch {
            case "*":
                regex.append(".*")
            case "?":
                regex.append(".")
            default:
                regex.append(NSRegularExpression.escapedPattern(for: String(ch)))
            }
        }
        regex.append("$")
        return try? NSRegularExpression(pattern: regex, options: [.caseInsensitive])
    }

    private nonisolated static func compactUnifiedDiff(
        relativePath: String,
        original: String,
        matchRange: Range<String.Index>,
        oldText: String,
        newText: String
    ) -> String {
        let startLine = original[..<matchRange.lowerBound].reduce(into: 1) { count, ch in
            if ch == "\n" { count += 1 }
        }
        let oldLines = oldText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = newText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var lines = [
            "--- a/\(relativePath)",
            "+++ b/\(relativePath)",
            "@@ -\(startLine),\(oldLines.count) +\(startLine),\(newLines.count) @@",
        ]
        lines.append(contentsOf: oldLines.map { "-\($0)" })
        lines.append(contentsOf: newLines.map { "+\($0)" })
        if lines.count > 80 {
            let omitted = lines.count - 80
            lines = Array(lines.prefix(80)) + ["... (\(omitted) more lines)"]
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func grepWorkspace(
        pattern: String,
        searchTarget: ContainedWorkspacePath,
        maxMatches: Int = 100
    ) -> [String] {
        let fm = FileManager.default
        let skippedDirs: Set<String> = [".git", "node_modules", ".build", "target", "DerivedData"]
        let maxFileBytes = 2_000_000
        let regex = try? NSRegularExpression(pattern: pattern, options: [])
        let rootPath = searchTarget.canonicalRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        var results: [String] = []

        func scanFile(_ fileURL: URL) {
            guard results.count < maxMatches else { return }
            let resolvedFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedFile.path.hasPrefix(rootPrefix) else { return }
            if let size = (try? resolvedFile.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               size > maxFileBytes
            {
                return
            }
            guard let content = try? String(contentsOf: resolvedFile, encoding: .utf8) else {
                return
            }
            let relPath = String(resolvedFile.path.dropFirst(rootPrefix.count))
            var lineNumber = 0
            content.enumerateLines { line, stop in
                lineNumber += 1
                let matched: Bool
                if let regex {
                    let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    matched = regex.firstMatch(in: line, options: [], range: nsRange) != nil
                } else {
                    matched = line.range(of: pattern) != nil
                }
                if matched {
                    results.append("\(relPath):\(lineNumber): \(line)")
                    if results.count >= maxMatches {
                        stop = true
                    }
                }
            }
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: searchTarget.fileURL.path, isDirectory: &isDir) else {
            return []
        }
        if !isDir.boolValue {
            scanFile(searchTarget.fileURL)
            return results
        }

        guard let enumerator = fm.enumerator(
            at: searchTarget.fileURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: nil
        ) else {
            return []
        }

        while let itemURL = enumerator.nextObject() as? URL {
            if results.count >= maxMatches {
                break
            }
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values?.isDirectory == true {
                if skippedDirs.contains(itemURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            scanFile(itemURL)
        }
        return results
    }

    private func resolveBunSandboxRoot(
        preferredPath: String,
        fallback: String,
        layout: AppGroupContainer.LayoutURLs?
    ) -> String {
        let candidate = !selectedWorkspacePath.isEmpty ? selectedWorkspacePath : preferredPath
        return Self.resolveBunSandboxRoot(for: candidate, fallback: fallback, layout: layout)
    }

    private nonisolated static func resolveBunSandboxRoot(
        for candidatePath: String,
        fallback: String,
        layout: AppGroupContainer.LayoutURLs?
    ) -> String {
        guard let layout else { return fallback }
        let reposPrefix = layout.repos.standardizedFileURL.path
        let worktreesPrefix = layout.worktrees.standardizedFileURL.path
        let standardized = URL(fileURLWithPath: candidatePath).standardizedFileURL.path
        if standardized == reposPrefix
            || standardized.hasPrefix(reposPrefix + "/")
            || standardized == worktreesPrefix
            || standardized.hasPrefix(worktreesPrefix + "/")
        {
            return standardized
        }
        return fallback
    }

    private nonisolated static func filterToolOutput(
        _ output: String,
        commandLabel: String,
        toolName: String,
        toolKind: ACPToolKind,
        rtkFilter: (any RTKOutputFiltering)?
    ) -> String {
        switch toolKind {
        case .readFile:
            // Preserve exact file reads (trailing spaces, blank lines, JSON indentation)
            // for hashline/edit tools, applying only a pure UTF-8-safe char cap above 48k.
            return RTKToolLimits.truncatePreservingFormatting(
                output,
                maxChars: RTKToolLimits.readMaxChars
            )
        case .writeFile, .editFileHashline:
            // Keep short write/edit confirmations verbatim and never alter diffPatch.
            guard let rtkFilter, output.count > RTKToolLimits.defaultMaxChars else {
                return output
            }
            return rtkFilter.compress(
                command: commandLabel,
                output: output,
                maxChars: RTKToolLimits.defaultMaxChars,
                forceEnable: false
            ).output
        case .runShell where RTKToolLimits.invokesRTKBuiltin(commandLabel):
            // Bypass RTK filtering for `rtk` builtin invocations (`rtk status`, `rtk gain`, `rtk reset`).
            return output
        default:
            guard let rtkFilter else { return output }
            return rtkFilter.compress(
                command: commandLabel,
                output: output,
                maxChars: RTKToolLimits.maxChars(forToolName: toolName),
                forceEnable: false
            ).output
        }
    }

    private static func executeACPTool(
        toolCall: LLMToolCall,
        worktreeRoot: String,
        agentWorkerHost: AgentWorkerHost,
        nativeGit: NativeGitService,
        hostBunRuntime: HostBunRuntimeEngine,
        appGroupContainer: AppGroupContainer,
        externalRouter: ExternalCommandRouting,
        entitlementGate: EntitlementGate,
        rtkFilter: (any RTKOutputFiltering)? = nil,
        webFetchService: WebFetchService = WebFetchService(),
        webSearchService: WebSearchService = WebSearchService(),
        networkAuditLog: NetworkAuditLog? = nil,
        permissionPolicy: ACPPermissionPolicy? = nil
    ) async throws -> ACPToolExecutionOutput {
        let kind = resolveToolKind(from: toolCall.name)
        let (canMutate, canExecute) = await MainActor.run {
            (entitlementGate.canMutate, entitlementGate.canExecute)
        }
        guard canMutate && canExecute else {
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
            let path = (args["path"] as? String)
                ?? (args["relativePath"] as? String)
                ?? (args["file"] as? String)
                ?? ""
            let resolved = try resolveContainedPath(path, inside: worktreeRoot)
            let result = try await agentWorkerHost.hashLineReadFile(
                worktreePath: resolved.canonicalRoot.path,
                relativePath: resolved.relativePath
            )
            let rawOutput = result.stdout.isEmpty ? result.stderr : result.stdout
            let filteredOutput = Self.filterToolOutput(
                rawOutput,
                commandLabel: "read",
                toolName: toolCall.name,
                toolKind: .readFile,
                rtkFilter: rtkFilter
            )
            return ACPToolExecutionOutput(
                toolKind: .readFile,
                title: "Read \(resolved.relativePath)",
                outputSummary: filteredOutput,
                diffPatch: nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )

        case .writeFile:
            guard canMutate else {
                return ACPToolExecutionOutput(
                    toolKind: .writeFile,
                    title: toolCall.name,
                    outputSummary: Self.readOnlyMutationMessage,
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let path = (args["path"] as? String)
                ?? (args["relativePath"] as? String)
                ?? (args["file"] as? String)
                ?? ""
            guard let content = args["content"] as? String else {
                return ACPToolExecutionOutput(
                    toolKind: .writeFile,
                    title: "Write \(path)",
                    outputSummary: "Missing required 'content' string for write.",
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let resolved = try resolveContainedPath(path, inside: worktreeRoot)
            let parentURL = resolved.fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
            let verifiedURL = resolved.fileURL.resolvingSymlinksInPath().standardizedFileURL
            let rootPrefix = resolved.canonicalRoot.path.hasSuffix("/")
                ? resolved.canonicalRoot.path
                : resolved.canonicalRoot.path + "/"
            guard verifiedURL.path.hasPrefix(rootPrefix) else {
                throw WorkspaceNameValidationError.escapesSandboxDirectory(
                    resolvedPath: verifiedURL.path,
                    baseDirectory: resolved.canonicalRoot.path
                )
            }
            let data = Data(content.utf8)
            try data.write(to: verifiedURL, options: .atomic)
            return ACPToolExecutionOutput(
                toolKind: .writeFile,
                title: "Write \(resolved.relativePath)",
                outputSummary: "Wrote \(data.count) bytes to \(resolved.relativePath)",
                diffPatch: nil,
                status: "completed"
            )

        case .editFileHashline:
            guard canMutate else {
                return ACPToolExecutionOutput(
                    toolKind: .editFileHashline,
                    title: toolCall.name,
                    outputSummary: Self.readOnlyMutationMessage,
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let path = (args["path"] as? String)
                ?? (args["relativePath"] as? String)
                ?? (args["file"] as? String)
                ?? ""
            let resolved = try resolveContainedPath(path, inside: worktreeRoot)

            if let oldText = args["oldText"] as? String,
               let newText = args["newText"] as? String
            {
                guard !oldText.isEmpty else {
                    return ACPToolExecutionOutput(
                        toolKind: .editFileHashline,
                        title: "Edit \(resolved.relativePath)",
                        outputSummary: "oldText must not be empty.",
                        diffPatch: nil,
                        status: "failed"
                    )
                }
                guard FileManager.default.fileExists(atPath: resolved.fileURL.path) else {
                    return ACPToolExecutionOutput(
                        toolKind: .editFileHashline,
                        title: "Edit \(resolved.relativePath)",
                        outputSummary: "File not found: \(resolved.relativePath)",
                        diffPatch: nil,
                        status: "failed"
                    )
                }
                let original = try String(contentsOf: resolved.fileURL, encoding: .utf8)
                guard let range = original.range(of: oldText) else {
                    return ACPToolExecutionOutput(
                        toolKind: .editFileHashline,
                        title: "Edit \(resolved.relativePath)",
                        outputSummary: "oldText not found in \(resolved.relativePath).",
                        diffPatch: nil,
                        status: "failed"
                    )
                }
                var updated = original
                updated.replaceSubrange(range, with: newText)
                try Data(updated.utf8).write(to: resolved.fileURL, options: .atomic)
                let diffPatch = compactUnifiedDiff(
                    relativePath: resolved.relativePath,
                    original: original,
                    matchRange: range,
                    oldText: oldText,
                    newText: newText
                )
                return ACPToolExecutionOutput(
                    toolKind: .editFileHashline,
                    title: "Edit \(resolved.relativePath)",
                    outputSummary: "Edited \(resolved.relativePath).",
                    diffPatch: diffPatch,
                    status: "completed"
                )
            }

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
                worktreePath: resolved.canonicalRoot.path,
                relativePath: resolved.relativePath,
                editsJSON: editsJSON
            )
            return ACPToolExecutionOutput(
                toolKind: .editFileHashline,
                title: "Edit \(resolved.relativePath)",
                outputSummary: result.exitCode == 0 ? "Applied atomic hashline edit." : result.stderr,
                diffPatch: result.exitCode == 0 ? result.stdout : nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )

        case .searchFiles:
            let isFind = toolCall.name.lowercased() == "find"
                || toolCall.name.lowercased() == "find_files"
                || (args["query"] != nil && args["pattern"] == nil)
            if isFind {
                let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let allFiles = Self.listWorkspaceFilesSync(rootPath: worktreeRoot, limit: 500)
                let matches: [String]
                if query.isEmpty {
                    matches = allFiles
                } else if query.contains("*") || query.contains("?") {
                    let regex = Self.globToRegex(query)
                    matches = allFiles.filter { path in
                        if path.localizedCaseInsensitiveContains(query) {
                            return true
                        }
                        guard let regex else { return false }
                        let range = NSRange(path.startIndex..<path.endIndex, in: path)
                        return regex.firstMatch(in: path, options: [], range: range) != nil
                    }
                } else {
                    matches = allFiles.filter { $0.localizedCaseInsensitiveContains(query) }
                }
                let findOutput = matches.isEmpty
                    ? "No matching files."
                    : Self.filterToolOutput(
                        matches.joined(separator: "\n"),
                        commandLabel: query.isEmpty ? "find ." : "find \(query)",
                        toolName: toolCall.name,
                        toolKind: .searchFiles,
                        rtkFilter: rtkFilter
                    )
                return ACPToolExecutionOutput(
                    toolKind: .searchFiles,
                    title: query.isEmpty ? "Find files" : "Find \(query)",
                    outputSummary: findOutput,
                    diffPatch: nil,
                    status: "completed"
                )
            }

            let pattern = ((args["pattern"] as? String) ?? (args["query"] as? String) ?? "")
                .trimmingCharacters(in: .newlines)
            guard !pattern.isEmpty else {
                return ACPToolExecutionOutput(
                    toolKind: .searchFiles,
                    title: "Grep",
                    outputSummary: "Missing required 'pattern' for grep.",
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let rawSubpath = ((args["path"] as? String) ?? (args["relativePath"] as? String) ?? ".")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let searchTarget = try resolveContainedPath(
                rawSubpath.isEmpty ? "." : rawSubpath,
                inside: worktreeRoot,
                allowRoot: true
            )
            let matches = Self.grepWorkspace(pattern: pattern, searchTarget: searchTarget, maxMatches: 100)
            let grepOutput = matches.isEmpty
                ? "No matches found."
                : Self.filterToolOutput(
                    matches.joined(separator: "\n"),
                    commandLabel: "grep \(pattern)",
                    toolName: toolCall.name,
                    toolKind: .searchFiles,
                    rtkFilter: rtkFilter
                )
            return ACPToolExecutionOutput(
                toolKind: .searchFiles,
                title: "Grep \(pattern)",
                outputSummary: grepOutput,
                diffPatch: nil,
                status: "completed"
            )

        case .gitCommand:
            let rawArgv: [String]
            if let explicitArgv = (args["argv"] as? [String]) ?? (args["args"] as? [String]) {
                rawArgv = explicitArgv.isEmpty ? ["status"] : explicitArgv
            } else {
                let command = (args["command"] as? String) ?? "status"
                rawArgv = command.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            let argv = rawArgv.first?.lowercased() == "git" ? Array(rawArgv.dropFirst()) : rawArgv
            let out = await nativeGit.runCLIAsync(argv: argv, cwd: worktreeRoot)
            let gitCommandLabel = "git \(argv.joined(separator: " "))"
            let gitOutput = Self.filterToolOutput(
                out.stdout + out.stderr,
                commandLabel: gitCommandLabel,
                toolName: toolCall.name,
                toolKind: .gitCommand,
                rtkFilter: rtkFilter
            )
            return ACPToolExecutionOutput(
                toolKind: .gitCommand,
                title: gitCommandLabel,
                outputSummary: gitOutput,
                diffPatch: nil,
                status: out.exitCode == 0 ? "completed" : "failed"
            )

        case .bunCommand:
            let argv: [String]
            if let explicitArgv = (args["argv"] as? [String]) ?? (args["args"] as? [String]) {
                argv = explicitArgv.isEmpty ? ["--version"] : explicitArgv
            } else {
                let command = (args["command"] as? String) ?? "--version"
                argv = command.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            let layout = try? appGroupContainer.prepareDirectoryLayout()
            let fallbackSandboxRoot = layout?.repos.path ?? appGroupContainer.rootURL.path
            let scopedSandbox = Self.resolveBunSandboxRoot(
                for: worktreeRoot,
                fallback: fallbackSandboxRoot,
                layout: layout
            )
            var bunEnv = ["VIBEARBOR_SANDBOX_ROOT": scopedSandbox]
            if let sharedPkgStoreDir = layout?.internalRoot
                .appendingPathComponent("pkg-store/sha512", isDirectory: true)
                .path,
               !sharedPkgStoreDir.isEmpty
            {
                bunEnv["VIBEARBOR_SHARED_PKG_STORE_DIR"] = sharedPkgStoreDir
            }
            if let sharedPnpmStoreDir = layout?.internalRoot
                .appendingPathComponent("pnpm/store/v10", isDirectory: true)
                .path,
               !sharedPnpmStoreDir.isEmpty
            {
                bunEnv["VIBEARBOR_PNPM_STORE_DIR"] = sharedPnpmStoreDir
            }
            if let sharedNpmCacheDir = layout?.internalRoot
                .appendingPathComponent("bun/install/cache", isDirectory: true)
                .path,
               !sharedNpmCacheDir.isEmpty
            {
                bunEnv["VIBEARBOR_NPM_CACHE_DIR"] = sharedNpmCacheDir
            }
            let out = await hostBunRuntime.runCommand(argv: argv, cwd: worktreeRoot, env: bunEnv)
            let bunCommandLabel = "bun \(argv.joined(separator: " "))"
            let bunOutput = Self.filterToolOutput(
                out.stdout + out.stderr,
                commandLabel: bunCommandLabel,
                toolName: toolCall.name,
                toolKind: .bunCommand,
                rtkFilter: rtkFilter
            )
            return ACPToolExecutionOutput(
                toolKind: .bunCommand,
                title: bunCommandLabel,
                outputSummary: bunOutput,
                diffPatch: nil,
                status: out.exitCode == 0 ? "completed" : "failed"
            )

        case .webFetch:
            let rawURL = (args["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawURL.isEmpty else {
                return ACPToolExecutionOutput(
                    toolKind: .webFetch,
                    title: "web_fetch",
                    outputSummary: "Missing required 'url' string for web_fetch.",
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let rawFormat = (args["format"] as? String)?.lowercased() ?? "markdown"
            let format = WebFetchFormat(rawValue: rawFormat) ?? .markdown
            let requestedMaxChars = (args["maxChars"] as? Int)
                ?? (args["max_chars"] as? Int)
                ?? (args["maxChars"] as? Double).map(Int.init)
                ?? RTKToolLimits.defaultMaxChars
            let effectiveMaxChars = max(256, min(requestedMaxChars, RTKToolLimits.defaultMaxChars))
            let hostLabel = URL(string: rawURL)?.host ?? rawURL
            do {
                let result = try await webFetchService.fetch(
                    urlString: rawURL,
                    format: format,
                    maxChars: effectiveMaxChars,
                    allowPlaintextHTTP: false,
                    allowLoopback: false,
                    allowLANHosts: false,
                    auditLog: networkAuditLog
                )
                let outputText: String
                if format == .raw {
                    outputText = RTKToolLimits.truncatePreservingFormatting(result.content, maxChars: effectiveMaxChars)
                } else {
                    let filtered = Self.filterToolOutput(
                        result.content,
                        commandLabel: "web_fetch \(result.finalURL)",
                        toolName: toolCall.name,
                        toolKind: .webFetch,
                        rtkFilter: rtkFilter
                    )
                    outputText = RTKToolLimits.truncatePreservingFormatting(filtered, maxChars: effectiveMaxChars)
                }
                return ACPToolExecutionOutput(
                    toolKind: .webFetch,
                    title: "Fetch \(hostLabel)",
                    outputSummary: outputText,
                    diffPatch: nil,
                    status: "completed"
                )
            } catch {
                return ACPToolExecutionOutput(
                    toolKind: .webFetch,
                    title: "Fetch \(hostLabel)",
                    outputSummary: error.localizedDescription,
                    diffPatch: nil,
                    status: "failed"
                )
            }

        case .webSearch:
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return ACPToolExecutionOutput(
                    toolKind: .webSearch,
                    title: "web_search",
                    outputSummary: "Missing required 'query' string for web_search.",
                    diffPatch: nil,
                    status: "failed"
                )
            }
            let maxResults = (args["maxResults"] as? Int)
                ?? (args["max_results"] as? Int)
                ?? (args["maxResults"] as? Double).map(Int.init)
                ?? WebSearchService.defaultMaxResults
            let rawProvider = (args["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let requestedProvider = rawProvider.flatMap(WebSearchProviderKind.init(rawValue:))
            if let rawProvider, !rawProvider.isEmpty, requestedProvider == nil {
                return ACPToolExecutionOutput(
                    toolKind: .webSearch,
                    title: "web_search",
                    outputSummary: "Unsupported web_search provider '\(rawProvider)'. Supported providers: brave, tavily, exa.",
                    diffPatch: nil,
                    status: "failed"
                )
            }
            do {
                let response = try await webSearchService.search(
                    query: query,
                    maxResults: maxResults,
                    provider: requestedProvider,
                    auditLog: networkAuditLog
                )
                let markdown = WebSearchService.formatMarkdown(
                    response,
                    maxChars: RTKToolLimits.defaultMaxChars
                )
                let filtered = Self.filterToolOutput(
                    markdown,
                    commandLabel: "web_search \(response.provider.rawValue)",
                    toolName: toolCall.name,
                    toolKind: .webSearch,
                    rtkFilter: rtkFilter
                )
                let capped = RTKToolLimits.truncatePreservingFormatting(
                    filtered,
                    maxChars: RTKToolLimits.defaultMaxChars
                )
                return ACPToolExecutionOutput(
                    toolKind: .webSearch,
                    title: "Web Search (\(response.provider.displayName))",
                    outputSummary: capped,
                    diffPatch: nil,
                    status: "completed"
                )
            } catch {
                return ACPToolExecutionOutput(
                    toolKind: .webSearch,
                    title: "Web Search",
                    outputSummary: error.localizedDescription,
                    diffPatch: nil,
                    status: "failed"
                )
            }

        default:
            if toolCall.name.lowercased() == "varbor",
               let explicitArgv = (args["argv"] as? [String]) ?? (args["args"] as? [String])
            {
                let argv = explicitArgv.first?.lowercased() == "varbor"
                    ? explicitArgv
                    : (["varbor"] + explicitArgv)
                let out = await externalRouter.executeExternalCommand(argv: argv, cwd: worktreeRoot, stdin: nil)
                let varborTitle = argv.joined(separator: " ")
                let varborOutput = Self.filterToolOutput(
                    out.stdout + out.stderr,
                    commandLabel: varborTitle,
                    toolName: toolCall.name,
                    toolKind: kind,
                    rtkFilter: rtkFilter
                )
                return ACPToolExecutionOutput(
                    toolKind: kind,
                    title: varborTitle,
                    outputSummary: varborOutput,
                    diffPatch: nil,
                    status: out.exitCode == 0 ? "completed" : "failed"
                )
            }
            let command = (args["command"] as? String) ?? (args["cmd"] as? String) ?? ""
            let approvedStaticHosts = Set(
                ACPPermissionPolicy.extractCurlTargets(from: command).compactMap(\.host)
            )
            let agentRouter = AgentScopedExternalCommandRouter(
                underlying: externalRouter,
                webFetchService: webFetchService,
                networkAuditLog: networkAuditLog,
                permissionPolicy: permissionPolicy,
                worktreeRoot: worktreeRoot,
                approvedStaticHosts: approvedStaticHosts
            )
            let scopedBridge = NativeShellRuntimeBridge(
                initialCwd: worktreeRoot,
                sandboxRoot: worktreeRoot,
                router: agentRouter
            )
            let result = await scopedBridge.eval(command)
            GatedShellRuntimeBridge.syncRTKPreferenceIfNeeded(for: command, rtkFilter: rtkFilter)
            let shellTitle = command.isEmpty ? toolCall.name : command
            let shellOutput = Self.filterToolOutput(
                result.stdout + result.stderr,
                commandLabel: shellTitle,
                toolName: toolCall.name,
                toolKind: kind,
                rtkFilter: rtkFilter
            )
            return ACPToolExecutionOutput(
                toolKind: kind,
                title: shellTitle,
                outputSummary: shellOutput,
                diffPatch: nil,
                status: result.exitCode == 0 ? "completed" : "failed"
            )
        }
    }

    private nonisolated static func firstGitSubcommand(_ argv: [String]) -> String? {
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
            return arg.lowercased()
        }
        return nil
    }

    private nonisolated static func isGitNetworkCommand(_ argv: [String]) -> Bool {
        guard let subcommand = firstGitSubcommand(argv) else { return false }
        return gitNetworkSubcommands.contains(subcommand)
    }

    private func fetchWorktrees(repoPath: String) async -> [GitWorktreeInfo] {
        switch nativeGit.worktreeList(repoPath: repoPath) {
        case let .success(list):
            return list
        case .failure:
            return []
        }
    }

    private func fetchBranches(repoPath: String) async -> [GitBranchOption] {
        let gitService = nativeGit
        return await Task.detached(priority: .userInitiated) {
            switch gitService.listBranches(repoPath: repoPath) {
            case let .success(branches): return branches
            case .failure: return []
            }
        }.value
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

        let output = await nativeGit.runCLIAsync(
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
        activateWorkspace(path: destinationURL.path, forceRefresh: true)
        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
    }

    private func createWorktree(
        repoPath: String,
        branch: String,
        worktreeName: String,
        createBranch: Bool
    ) async throws {
        _ = try await createWorktreeReturningPath(
            repoPath: repoPath,
            branch: branch,
            worktreeName: worktreeName,
            createBranch: createBranch
        )
        gitHistoryRefreshToken &+= 1
    }

    private func createWorktreeReturningPath(
        repoPath: String,
        branch: String,
        worktreeName: String,
        createBranch: Bool
    ) async throws -> String {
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
        activateWorkspace(path: wtURL.path, forceRefresh: true)
        await fileProviderSyncNotifier.scheduleWorkingSetSignal()
        return wtURL.path
    }

    @MainActor
    private func activateWorkspace(path newPath: String, forceRefresh: Bool = false) {
        let oldPath = lastActivatedWorkspacePath
        let pathChanged = oldPath != newPath

        guard pathChanged || forceRefresh else { return }

        if pathChanged {
            if !oldPath.isEmpty {
                layoutsByWorkspacePath[oldPath] = workspaceLayout
                workspaceIDsByPath[oldPath] = activeWorkspaceID
            }

            if !newPath.isEmpty {
                if let existingLayout = layoutsByWorkspacePath[newPath] {
                    let restoredID = workspaceIDsByPath[newPath] ?? existingLayout.workspaceID
                    let syncedLayout = SplitPaneTreeEngine.resizeSidebar(
                        in: existingLayout,
                        widthFraction: preferencesStore.rightSidebarWidthFraction
                    )
                    workspaceIDsByPath[newPath] = restoredID
                    layoutsByWorkspacePath[newPath] = syncedLayout
                    activeWorkspaceID = restoredID
                    workspaceLayout = syncedLayout
                    let activeTab = syncedLayout.tabs.first(where: { $0.id == syncedLayout.activeTabID })
                        ?? syncedLayout.tabs.first
                    focusedPaneID = activeTab?.panes.first?.id
                        ?? SplitPaneTreeEngine.allPanes(in: syncedLayout).first?.id
                } else {
                    let nextWorkspaceID = workspaceIDsByPath[newPath] ?? UUID()
                    let freshLayout = SplitPaneTreeEngine.resizeSidebar(
                        in: SplitPaneTreeEngine.emptyWorkspaceLayout(workspaceID: nextWorkspaceID),
                        widthFraction: preferencesStore.rightSidebarWidthFraction
                    )
                    workspaceIDsByPath[newPath] = nextWorkspaceID
                    layoutsByWorkspacePath[newPath] = freshLayout
                    activeWorkspaceID = nextWorkspaceID
                    workspaceLayout = freshLayout
                    focusedPaneID = nil
                }
            }

            lastActivatedWorkspacePath = newPath
            activeShellCwd = newPath
            if selectedWorkspacePath != newPath {
                selectedWorkspacePath = newPath
            }
            terminalSessionStore.disposeSessions(withPrefix: "omp-")
            terminalSessionStore.exitTUIPassthroughSessions()
        }

        reloadDetectedPorts(for: newPath)
        reloadWorkspacePackageScripts(for: newPath)
        scheduleWorkspaceDiffSummaryRefresh()

        #if os(iOS)
        if !newPath.isEmpty, !isContainerRootWorkspacePath(newPath) {
            vcsRefreshGeneration &+= 1
            let generation = vcsRefreshGeneration
            Task { @MainActor in
                await ompHost.rehydrateWorkspace(worktreeRoot: newPath)
                if let snap = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: newPath) {
                    guard generation == vcsRefreshGeneration,
                          selectedWorkspacePath == newPath
                    else {
                        return
                    }
                    await ompHost.pushVcsSnapshot(snap)
                }
            }
        }
        #endif
    }

    private func checkoutPRAsWorktree(
        repoPath: String,
        pullRequest: ForgePullRequest,
        account: ForgeAccount?
    ) async throws {
        guard entitlementGate.canMutate else {
            throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
        }

        let sshKey = (try? sshKeyManager.listKeys())?.first
        let pem = sshKey.flatMap { try? sshKeyManager.loadPrivateKeyPEM(for: $0.id) }
        let token = try account.flatMap { try forgeAccountStore.loadToken(for: $0) }
        let fetchResult = await nativeGit.runCLIAsync(
            argv: ["fetch", "origin", pullRequest.sourceBranch],
            cwd: repoPath,
            sshPrivateKeyPEM: pem,
            sshPublicKey: sshKey?.publicKeyOpenSSH,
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
                        stderr: "Unknown pane kind '\(rawKind)'. Expected: changes|editor|browser|terminal|agent\n",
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
                    allowLAN: descriptor.allowLAN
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
                    let mounted = SplitPaneTreeEngine.openSidebarPane(
                        in: workspaceLayout,
                        kind: .browser,
                        title: summary.title,
                        urlString: summary.currentURL,
                        paneID: summary.paneID,
                        allowLAN: allowLAN,
                        background: false
                    )
                    workspaceLayout = mounted.state
                    focusedPaneID = mounted.paneID
                    return ShellExecutionResult(
                        exitCode: 0,
                        stdout: "Opened browser pane \(mounted.paneID.uuidString) -> \(summary.currentURL ?? urlArg)\n",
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
        case "agent", "omp", "oh-my-pi":
            return .omp
        case "editor", "code":
            return .editor
        case "changes", "diff", "git":
            return .changes
        case "githistory", "git-history", "history", "log":
            return .gitHistory
        case "browser", "web":
            return .browser
        default:
            return nil
        }
    }

    private nonisolated static func isMutatingGitCommand(_ argv: [String]) -> Bool {
        guard let subcommand = firstGitSubcommand(argv) else { return false }
        let readOnly: Set<String> = [
            "status", "diff", "log", "show", "ls-files", "rev-parse",
            "cat-file", "describe", "for-each-ref", "shortlog", "blame",
            "grep", "--version", "help", "version",
        ]
        return !readOnly.contains(subcommand)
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

    // MARK: - M4 Orchestration, Multi-Window & Guardian Helpers

    private func openExternalPreviewWindow() {
        let payload = SceneWindowPayload(
            sceneID: "preview-\(UUID().uuidString.prefix(8))",
            workspaceID: activeWorkspaceID,
            workspacePath: selectedWorkspacePath.isEmpty ? nil : selectedWorkspacePath,
            role: .externalPreview,
            initialPreviewURL: currentLoopbackURL?.absoluteString ?? defaultDetectedPreviewURLString
        )
        openWindow(id: "external-preview", value: payload)
    }

    private func refreshOrchestrationState() async {
        if let orchestrationCoordinator {
            orchestrationSnapshot = await orchestrationCoordinator.snapshot()
        } else {
            let active = await memoryGovernor.activeWorkerCount()
            let queued = await memoryGovernor.queuedWorkerCount()
            let suspended = await memoryGovernor.suspendedDevServerCount()
            orchestrationSnapshot = OrchestrationSnapshot(
                memoryTier: memoryGovernor.tier,
                maxHeavyWorkers: memoryGovernor.maxHeavyWorkers,
                activeHeavyWorkers: active,
                queuedCount: queued,
                suspendedDevServerCount: suspended,
                sessions: []
            )
        }
        totalJetsamExits = await telemetryStore.totalJetsamExits()
        latestTelemetryReport = await telemetryStore.latestReport()
    }

    private func createOrchestratedWorktree(name: String, branch: String) async throws -> String {
        let canMutate = await MainActor.run { entitlementGate.canMutate }
        guard canMutate else {
            throw ReadOnlyMutationError.blocked(Self.readOnlyMutationMessage)
        }

        let currentPath = await MainActor.run { selectedWorkspacePath }
        if !currentPath.isEmpty, case .success = nativeGit.status(repoPath: currentPath) {
            return try await createWorktreeReturningPath(
                repoPath: currentPath,
                branch: branch,
                worktreeName: name,
                createBranch: true
            )
        }

        let layout = try appGroupContainer.prepareDirectoryLayout()
        let wtURL = try WorkspacePathValidator.resolveValidatedChildDirectory(
            named: name,
            inside: layout.worktrees,
            kind: "orchestrated workspace"
        )
        try FileManager.default.createDirectory(at: wtURL, withIntermediateDirectories: true)
        return wtURL.path
    }

    private func runOrchestratedAgentSession(
        _ summary: OrchestratedSessionSummary,
        agentWorkerHost: AgentWorkerHost
    ) async -> OrchestratedAgentRunOutcome {
        await agentWorkerHost.ensureWorkerRunning()
        let (workerStateDesc, acpState) = await MainActor.run {
            (String(describing: agentWorkerHost.state), acpOrchestrator.state)
        }
        return OrchestratedAgentRunOutcome(
            status: .completed,
            outputSummary: "Orchestrated \(summary.agentPresetID) (\(summary.kind.rawValue)) in \(summary.workspaceName) [worker=\(workerStateDesc), acp=\(acpState.rawValue)]."
        )
    }

    private func handleOrchestratedSessionStateChanged(
        _ summary: OrchestratedSessionSummary,
        coordinator: AgentOrchestrationCoordinator
    ) async {
        let snap = await coordinator.snapshot()
        await MainActor.run {
            orchestrationSnapshot = snap
        }
        #if os(iOS)
        if let serialized = Self.encodeJSONObjectForJS(snap) {
            await ompHost.pushAgentsChanged(serialized)
        }
        #endif
        totalJetsamExits = await telemetryStore.totalJetsamExits()
        latestTelemetryReport = await telemetryStore.latestReport()

        let phase: AgentActivityPhase
        if snap.sessions.contains(where: { $0.status == .waitingPermission }) {
            phase = .waitingPermission
        } else if snap.activeHeavyWorkers > 0 || snap.sessions.contains(where: { $0.status == .running }) {
            phase = .running
        } else if snap.queuedCount > 0 || snap.sessions.contains(where: { $0.status == .queued }) {
            phase = .queued
        } else if summary.status == .failed {
            phase = .failed
        } else {
            phase = .completed
        }

        let statusSummary = "\(snap.activeHeavyWorkers)/\(snap.maxHeavyWorkers) active · \(snap.queuedCount) queued"
        await backgroundRunGuardian.updateActiveRuns(
            runID: activeWorkspaceID,
            count: snap.activeHeavyWorkers,
            queuedCount: snap.queuedCount,
            workspaceName: summary.workspaceName,
            branchName: summary.branch,
            phase: phase,
            statusSummary: statusSummary,
            pendingPermissionTitle: summary.status == .waitingPermission ? summary.prompt : nil
        )

        if summary.status == .completed {
            await backgroundRunGuardian.notifyAgentCompleted(
                workspaceName: summary.workspaceName,
                summary: summary.lastOutputSummary
            )
        } else if summary.status == .waitingPermission {
            await backgroundRunGuardian.notifyPermissionRequired(
                workspaceName: summary.workspaceName,
                actionTitle: summary.lastOutputSummary.isEmpty ? summary.prompt : summary.lastOutputSummary
            )
        }

        multiSceneSyncCoordinator.broadcast(kind: .agentSessionUpdated, workspaceID: summary.workspaceID)
    }

    private func syncACPOrchestratorStateToGuardian(
        oldState: AgentSessionState,
        newState: AgentSessionState
    ) async {
        let snap = await orchestrationCoordinator?.snapshot()
        let orchestratedActive = snap?.activeHeavyWorkers ?? 0
        let orchestratedQueued = snap?.queuedCount ?? 0

        let acpRunning = (newState == .running || newState == .waitingPermission) ? 1 : 0
        let activeCount = orchestratedActive + acpRunning
        let queuedCount = orchestratedQueued + (newState == .queued ? 1 : 0) + acpOrchestrator.queuedPrompts.count
        let workspaceName = selectedWorkspaceTitle

        let phase: AgentActivityPhase
        let pendingTitle: String?
        let summaryText: String
        switch newState {
        case .waitingPermission:
            phase = .waitingPermission
            pendingTitle = acpOrchestrator.pendingPermission?.summary
            summaryText = pendingTitle ?? "Permission required in \(workspaceName)"
        case .running:
            phase = .running
            pendingTitle = nil
            summaryText = "Oh My Pi active in \(workspaceName)"
        case .queued:
            phase = .queued
            pendingTitle = nil
            summaryText = "\(queuedCount) queued prompt(s)"
        case .failed:
            phase = .failed
            pendingTitle = nil
            summaryText = acpOrchestrator.lastErrorMessage ?? "Agent turn failed"
        case .idle, .cancelled:
            phase = activeCount > 0 ? .running : .completed
            pendingTitle = nil
            summaryText = activeCount > 0 ? "\(activeCount) worker(s) running" : "Agent idle"
        }

        await backgroundRunGuardian.updateActiveRuns(
            runID: activeWorkspaceID,
            count: activeCount,
            queuedCount: queuedCount,
            workspaceName: workspaceName,
            branchName: "main",
            phase: phase,
            statusSummary: summaryText,
            pendingPermissionTitle: pendingTitle
        )

        if newState == .waitingPermission {
            await backgroundRunGuardian.notifyPermissionRequired(
                workspaceName: workspaceName,
                actionTitle: pendingTitle ?? "Agent tool execution approval needed"
            )
        } else if newState == .idle && oldState == .running {
            let lastAssistant = acpOrchestrator.messages.last(where: { $0.role == .assistant })?.content
            await backgroundRunGuardian.notifyAgentCompleted(
                workspaceName: workspaceName,
                summary: lastAssistant ?? "Oh My Pi turn completed."
            )
        }
    }

    // MARK: - InternalCLIRouter M4 Handlers

    private func handleWorkspacesCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        if ["create", "sleep"].contains(action) {
            let allowed = await MainActor.run { entitlementGate.canMutate && entitlementGate.canExecute }
            guard allowed else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(Self.readOnlyMutationMessage)\n", updatedCwd: cwd)
            }
        }

        switch action {
        case "list":
            let layout = appGroupContainer.layoutURLs()
            let repos = (try? FileManager.default.contentsOfDirectory(atPath: layout.repos.path))?.sorted() ?? []
            let worktrees = (try? FileManager.default.contentsOfDirectory(atPath: layout.worktrees.path))?.sorted() ?? []
            var lines = [
                "Workspaces | active=\(selectedWorkspacePath.isEmpty ? cwd : selectedWorkspacePath)",
                "Repositories (\(repos.count)):",
            ]
            lines.append(contentsOf: repos.isEmpty ? ["  (none)"] : repos.map { "  - \($0)" })
            lines.append("Worktrees (\(worktrees.count)):")
            lines.append(contentsOf: worktrees.isEmpty ? ["  (none)"] : worktrees.map { "  - \($0)" })
            return ShellExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "", updatedCwd: cwd)

        case "get":
            guard let target = rest.first, !target.isEmpty else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: workspaces get <id|name>\n", updatedCwd: cwd)
            }
            let sessions = await orchestrationCoordinator?.listSessions() ?? []
            if let match = sessions.first(where: { $0.workspaceID.uuidString.caseInsensitiveCompare(target) == .orderedSame || $0.workspaceName == target }) {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "\(match.workspaceID.uuidString) | \(match.workspaceName) | branch=\(match.branch) | status=\(match.status.rawValue)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            if let db = database, let uuid = UUID(uuidString: target), let ws = try? await db.fetchWorkspace(id: uuid) {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "\(ws.id.uuidString) | \(ws.name) | branch=\(ws.branch) | path=\(ws.worktreePath)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "Workspace '\(target)' not found.\n", updatedCwd: cwd)

        case "create":
            guard let name = rest.first, !name.isEmpty else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: workspaces create <name> [branch]\n", updatedCwd: cwd)
            }
            let branch = rest.dropFirst().first ?? "feat/\(name)"
            do {
                let path = try await createOrchestratedWorktree(name: name, branch: branch)
                return ShellExecutionResult(exitCode: 0, stdout: "Created workspace '\(name)' (\(branch)) at \(path)\n", stderr: "", updatedCwd: cwd)
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        case "sleep":
            let suspended = await memoryGovernor.suspendIdleDevServers(idleThresholdSeconds: 0)
            await stopAllDevServers()
            await refreshOrchestrationState()
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Suspended \(suspended.count) dev server(s).\n",
                stderr: "",
                updatedCwd: cwd
            )

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown workspaces action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handleTerminalsCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        if ["send", "close"].contains(action) {
            let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
            guard allowed else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
            }
        }

        switch action {
        case "list":
            let sessions = await shellSessionManager.listSessions()
            if sessions.isEmpty {
                return ShellExecutionResult(exitCode: 0, stdout: "Active terminals: 0\n", stderr: "", updatedCwd: cwd)
            }
            let lines = sessions.map { "- \($0.id.uuidString) | \($0.title) | cwd: \($0.cwd)" }
            return ShellExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "", updatedCwd: cwd)

        case "read":
            let sessions = await shellSessionManager.listSessions()
            let targetID = rest.first.flatMap(UUID.init(uuidString:)) ?? sessions.first?.id
            guard let targetID, let state = await shellSessionManager.session(for: targetID) else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "Terminal session not found.\n", updatedCwd: cwd)
            }
            let recent = state.history.suffix(20).joined(separator: "\n")
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Terminal \(state.id.uuidString) (\(state.title)) cwd=\(state.cwd)\n\(recent)\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "send":
            guard !rest.isEmpty else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: terminals send [sessionID] <command...>\n", updatedCwd: cwd)
            }
            let sessions = await shellSessionManager.listSessions()
            let targetID: UUID?
            let command: String
            if rest.count >= 2, let parsed = UUID(uuidString: rest[0]) {
                targetID = parsed
                command = rest.dropFirst().joined(separator: " ")
            } else {
                targetID = sessions.first?.id
                command = rest.joined(separator: " ")
            }
            guard let targetID else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "No active terminal session.\n", updatedCwd: cwd)
            }
            return await shellSessionManager.evaluate(commandLine: command, in: targetID)

        case "close":
            guard let idArg = rest.first, let targetID = UUID(uuidString: idArg) else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: terminals close <sessionID>\n", updatedCwd: cwd)
            }
            await shellSessionManager.closeSession(id: targetID)
            return ShellExecutionResult(exitCode: 0, stdout: "Closed terminal \(targetID.uuidString)\n", stderr: "", updatedCwd: cwd)

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown terminals action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handleAgentsCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        let rest = Array(args.dropFirst())

        if ["create", "wait"].contains(action) {
            let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
            guard allowed else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
            }
        }

        guard let coordinator = orchestrationCoordinator else {
            return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "AgentOrchestrationCoordinator is not initialized.\n", updatedCwd: cwd)
        }

        switch action {
        case "list":
            let sessions = await coordinator.listSessions()
            if sessions.isEmpty {
                return ShellExecutionResult(exitCode: 0, stdout: "Orchestrated agents: 0\n", stderr: "", updatedCwd: cwd)
            }
            let lines = sessions.map { session in
                "- \(session.id.uuidString) | \(session.workspaceName) (\(session.branch)) | \(session.agentPresetID) | \(session.status.rawValue)"
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Orchestrated agents (\(sessions.count)):\n" + lines.joined(separator: "\n") + "\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "create":
            guard let name = rest.first, !name.isEmpty else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: agents create <workspaceName> [branch] [preset] [prompt...]\n",
                    updatedCwd: cwd
                )
            }
            let branch = rest.count >= 2 ? rest[1] : "feat/\(name)"
            let preset = rest.count >= 3 ? rest[2] : "omp"
            let prompt = rest.count >= 4 ? rest.dropFirst(3).joined(separator: " ") : "Run orchestrated agent in \(name)"

            do {
                let projectID: UUID
                if let db = database {
                    if let existing = try await db.listProjects().first {
                        projectID = existing.id
                    } else {
                        let fallbackPath = selectedWorkspacePath.isEmpty ? cwd : selectedWorkspacePath
                        let project = ProjectRecord(
                            name: URL(fileURLWithPath: fallbackPath).lastPathComponent,
                            rootPath: fallbackPath,
                            forgeKind: "local"
                        )
                        try await db.upsertProject(project)
                        projectID = project.id
                    }
                } else {
                    projectID = UUID()
                }

                let summary = try await coordinator.createWorkspaceAndAgent(
                    projectID: projectID,
                    name: name,
                    branch: branch,
                    tags: [preset],
                    agentPresetID: preset,
                    kind: .chat,
                    prompt: prompt
                )
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Created orchestrated agent \(summary.id.uuidString) [\(summary.status.rawValue)] in \(summary.workspaceName)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        case "wait":
            guard let idArg = rest.first, let sessionID = UUID(uuidString: idArg) else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: agents wait <sessionID> [timeoutSeconds]\n", updatedCwd: cwd)
            }
            let timeout: TimeInterval
            if let rawTimeout = rest.dropFirst().first {
                guard let parsed = TimeInterval(rawTimeout), parsed.isFinite else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Invalid timeoutSeconds '\(rawTimeout)': must be a finite number (0...86400).\n",
                        updatedCwd: cwd
                    )
                }
                timeout = min(max(parsed, 0), 86_400)
            } else {
                timeout = 30
            }
            do {
                let settled = try await coordinator.waitForSession(id: sessionID, timeoutSeconds: timeout)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Session \(settled.id.uuidString) settled with status=\(settled.status.rawValue): \(settled.lastOutputSummary)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        case "explain":
            guard let idArg = rest.first, let sessionID = UUID(uuidString: idArg) else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: agents explain <sessionID>\n", updatedCwd: cwd)
            }
            let explanation = await coordinator.explainSession(id: sessionID)
            return ShellExecutionResult(exitCode: 0, stdout: explanation + "\n", stderr: "", updatedCwd: cwd)

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown agents action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handleSessionsCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        guard let action = args.first?.lowercased() else {
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: sessions <read|send|close> <sessionID> [...]\n", updatedCwd: cwd)
        }
        let rest = Array(args.dropFirst())

        if ["send", "close"].contains(action) {
            let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
            guard allowed else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
            }
        }

        guard let coordinator = orchestrationCoordinator else {
            return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "AgentOrchestrationCoordinator is not initialized.\n", updatedCwd: cwd)
        }

        guard let idArg = rest.first, let sessionID = UUID(uuidString: idArg) else {
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: sessions \(action) <sessionID> [...]\n", updatedCwd: cwd)
        }

        switch action {
        case "read":
            guard let summary = await coordinator.readSession(id: sessionID) else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "Session \(sessionID.uuidString) not found.\n", updatedCwd: cwd)
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "\(summary.id.uuidString) | \(summary.workspaceName) | \(summary.status.rawValue) | \(summary.lastOutputSummary)\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "send":
            let mode: OrchestrationSendMode = rest.contains("--queue") ? .queue : .steer
            let messageParts = rest.dropFirst().filter { $0 != "--queue" && $0 != "--steer" }
            let message = messageParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else {
                return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: sessions send <sessionID> <message...> [--queue|--steer]\n", updatedCwd: cwd)
            }
            do {
                let result = try await coordinator.sendToSession(id: sessionID, prompt: message, mode: mode)
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "Dispatched to \(result.summary.id.uuidString) (queued=\(result.queued), steered=\(result.steered))\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            } catch {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n", updatedCwd: cwd)
            }

        case "close":
            guard let cancelled = await coordinator.closeSession(id: sessionID) else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "Session \(sessionID.uuidString) not found.\n", updatedCwd: cwd)
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Closed session \(cancelled.id.uuidString) (\(cancelled.status.rawValue))\n",
                stderr: "",
                updatedCwd: cwd
            )

        default:
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Unknown sessions action '\(action)'\n", updatedCwd: cwd)
        }
    }

    private func handleSnapshotCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        _ = args
        await refreshOrchestrationState()
        let memSnap = await memoryGovernor.currentSnapshot()
        let terminals = await shellSessionManager.listSessions()
        let browserPanes = await MainActor.run { browserBridge.listPanes(workspaceID: activeWorkspaceID) }
        let jetsamCount = await telemetryStore.totalJetsamExits()

        let lines = [
            "VibeArbor Snapshot:",
            "  memoryTier=\(memSnap.tier.rawValue) activeHeavy=\(orchestrationSnapshot.activeHeavyWorkers)/\(orchestrationSnapshot.maxHeavyWorkers) queued=\(orchestrationSnapshot.queuedCount) suspendedDevServers=\(orchestrationSnapshot.suspendedDevServerCount)",
            "  jetsamExits=\(jetsamCount) sessions=\(orchestrationSnapshot.sessions.count) terminals=\(terminals.count) browserPanes=\(browserPanes.count)",
            "  sceneID=\(multiSceneSyncCoordinator.sceneID) syncEvents=\(multiSceneSyncCoordinator.receivedEventCount)",
        ]
        return ShellExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "", updatedCwd: cwd)
    }

    private func handleNotificationsCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "show"
        guard action == "show" else {
            return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Usage: notifications show [title] [body...]\n", updatedCwd: cwd)
        }
        let allowed = await MainActor.run { entitlementGate.canExecute && entitlementGate.canMutate }
        guard allowed else {
            return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
        }
        let rest = Array(args.dropFirst())
        let title = rest.first ?? selectedWorkspaceTitle
        let body = rest.count >= 2 ? rest.dropFirst().joined(separator: " ") : "VibeArbor notification"
        await backgroundRunGuardian.notifyAgentCompleted(workspaceName: title, summary: body)
        return ShellExecutionResult(exitCode: 0, stdout: "Scheduled notification for '\(title)': \(body)\n", stderr: "", updatedCwd: cwd)
    }

    private func handleDevServerCLI(args: [String], cwd: String) async -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "status"
        let rest = Array(args.dropFirst())

        switch action {
        case "status":
            let (targetRoot, currentStatus, allRunning) = await MainActor.run {
                _ = hostBunRuntime.refreshDevServerStatus()
                let root = !selectedWorkspacePath.isEmpty ? selectedWorkspacePath : cwd
                let hostStatus = hostBunRuntime.devServerStatus(forRootPath: root)
                let workerStatus: DevServerStatus? = {
                    guard let ws = bunWorkerHost.devServerStatus,
                          !ws.rootPath.isEmpty,
                          Self.canonicalPath(ws.rootPath) == Self.canonicalPath(root)
                    else {
                        return nil
                    }
                    return ws
                }()
                return (root, hostStatus ?? workerStatus, hostBunRuntime.runningDevServers())
            }
            let canonTarget = Self.canonicalPath(targetRoot)
            let otherRunning = allRunning.filter { Self.canonicalPath($0.rootPath) != canonTarget }

            var lines: [String] = []
            if let status = currentStatus, status.running {
                lines.append("Dev server: running")
                lines.append("  port: \(status.port)")
                lines.append("  local: \(status.urlString ?? "http://127.0.0.1:\(status.port)")")
                lines.append("  allowLAN: \(status.allowLAN)")
                lines.append("  hmrClients: \(status.hmrClientCount)")
                lines.append("  root: \(status.rootPath)")
                if let lan = status.lanURLString {
                    lines.append("  network: \(lan)")
                }
            } else {
                let errDetail = currentStatus?.lastError.map { " | lastError=\($0)" } ?? ""
                lines.append("Dev server: stopped\(errDetail)")
            }
            if !otherRunning.isEmpty {
                lines.append("Other running workspace dev servers (\(otherRunning.count)):")
                for other in otherRunning {
                    let name = URL(fileURLWithPath: other.rootPath).lastPathComponent
                    let displayName = name.isEmpty ? other.rootPath : name
                    let url = other.urlString ?? "http://127.0.0.1:\(other.port)"
                    lines.append("  - \(displayName): port \(other.port) · \(url)")
                }
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: lines.joined(separator: "\n") + "\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "start":
            let canExecute = await MainActor.run { entitlementGate.canExecute }
            guard canExecute else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
            }

            var requestedPort: UInt16 = 5173
            var allowLAN = await MainActor.run { preferencesStore.defaultDevServerAllowLAN }
            var requestedRoot: String?
            var idx = 0
            while idx < rest.count {
                let arg = rest[idx]
                if (arg == "--port" || arg == "-p"), idx + 1 < rest.count {
                    if let parsed = UInt16(rest[idx + 1]) {
                        requestedPort = parsed
                    } else {
                        return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Invalid port '\(rest[idx + 1])'\n", updatedCwd: cwd)
                    }
                    idx += 2
                    continue
                }
                if arg.hasPrefix("--port=") {
                    let raw = String(arg.dropFirst("--port=".count))
                    guard let parsed = UInt16(raw) else {
                        return ShellExecutionResult(exitCode: 2, stdout: "", stderr: "Invalid port '\(raw)'\n", updatedCwd: cwd)
                    }
                    requestedPort = parsed
                    idx += 1
                    continue
                }
                if arg == "--local" {
                    allowLAN = false
                    idx += 1
                    continue
                }
                if arg == "--lan" || arg == "--host" {
                    if arg == "--host", idx + 1 < rest.count, !rest[idx + 1].hasPrefix("-") {
                        let val = rest[idx + 1].lowercased()
                        allowLAN = (val == "0.0.0.0" || val == "true" || val == "::")
                        idx += 2
                        continue
                    }
                    allowLAN = true
                    idx += 1
                    continue
                }
                if arg.hasPrefix("--host=") {
                    let val = String(arg.dropFirst("--host=".count)).lowercased()
                    allowLAN = (val.isEmpty || val == "0.0.0.0" || val == "true" || val == "::")
                    idx += 1
                    continue
                }
                if (arg == "--root" || arg == "--cwd"), idx + 1 < rest.count {
                    requestedRoot = rest[idx + 1]
                    idx += 2
                    continue
                }
                if arg.hasPrefix("--root=") {
                    requestedRoot = String(arg.dropFirst("--root=".count))
                    idx += 1
                    continue
                }
                if arg.hasPrefix("--cwd=") {
                    requestedRoot = String(arg.dropFirst("--cwd=".count))
                    idx += 1
                    continue
                }
                idx += 1
            }

            let rawRoot = await MainActor.run { () -> String in
                if let requestedRoot, !requestedRoot.isEmpty {
                    return (requestedRoot as NSString).isAbsolutePath
                        ? requestedRoot
                        : (cwd as NSString).appendingPathComponent(requestedRoot)
                }
                return !selectedWorkspacePath.isEmpty ? selectedWorkspacePath : cwd
            }

            let resolvedURL = URL(fileURLWithPath: rawRoot).resolvingSymlinksInPath().standardizedFileURL
            let appGroupPath = appGroupContainer.rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            let lowerPath = resolvedURL.path.lowercased()
            guard (resolvedURL.path == appGroupPath || resolvedURL.path.hasPrefix(appGroupPath + "/")),
                  !lowerPath.contains("/vibearborinternal.noindex/db")
            else {
                return ShellExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "Sandbox error: dev server root '\(rawRoot)' must reside inside the workspace container.\n",
                    updatedCwd: cwd
                )
            }

            let config = await MainActor.run {
                makeDevServerConfig(rootPath: resolvedURL.path, port: requestedPort, allowLAN: allowLAN)
            }
            let status = await hostBunRuntime.startDevServer(config: config)
            guard status.running else {
                let err = status.lastError ?? "Failed to start dev server."
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: "\(err)\n", updatedCwd: cwd)
            }
            var out = "Dev server started at \(status.urlString ?? "http://127.0.0.1:\(status.port)")\n"
            if let lanURL = status.lanURLString {
                out += "LAN URL: \(lanURL)\n"
            }
            return ShellExecutionResult(exitCode: 0, stdout: out, stderr: "", updatedCwd: cwd)

        case "stop":
            let canExecute = await MainActor.run { entitlementGate.canExecute }
            guard canExecute else {
                return ShellExecutionResult(exitCode: 1, stdout: "", stderr: Self.readOnlyExecuteMessage, updatedCwd: cwd)
            }
            let stopAll = rest.contains("--all") || rest.contains("-a")
            if stopAll {
                await stopAllDevServers()
                return ShellExecutionResult(exitCode: 0, stdout: "All dev servers stopped.\n", stderr: "", updatedCwd: cwd)
            }
            let targetRoot = await MainActor.run { () -> String in
                if hostBunRuntime.devServerStatus(forRootPath: cwd)?.running == true {
                    return cwd
                }
                if let workerStatus = bunWorkerHost.devServerStatus,
                   !workerStatus.rootPath.isEmpty,
                   Self.canonicalPath(workerStatus.rootPath) == Self.canonicalPath(cwd),
                   workerStatus.running || bunWorkerHost.boundServerPort != nil
                {
                    return cwd
                }
                return !selectedWorkspacePath.isEmpty ? selectedWorkspacePath : cwd
            }
            await stopWorkspaceDevServer(for: targetRoot)
            return ShellExecutionResult(exitCode: 0, stdout: "Dev server stopped.\n", stderr: "", updatedCwd: cwd)

        case "logs":
            let (status, logs) = await MainActor.run {
                (hostBunRuntime.devServerStatus, Array(hostBunRuntime.eventLogs.suffix(80)))
            }
            var lines: [String] = []
            if let status {
                lines.append("Status: \(status.running ? "running on :\(status.port)" : "stopped")")
            }
            if logs.isEmpty {
                lines.append("(no dev server logs recorded)")
            } else {
                lines.append(contentsOf: logs)
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: lines.joined(separator: "\n") + "\n",
                stderr: "",
                updatedCwd: cwd
            )

        default:
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Usage: dev-server <status|start|stop|logs>\n",
                updatedCwd: cwd
            )
        }
    }

    @MainActor
    private func makeDevServerConfig(rootPath: String, port: UInt16, allowLAN: Bool) -> DevServerConfig {
        let dotEnv = PackageScriptParser.loadDotEnv(rootPath: rootPath)
        let publicCandidate = (rootPath as NSString).appendingPathComponent("public")
        var isPublicDir: ObjCBool = false
        let publicDir = (FileManager.default.fileExists(atPath: publicCandidate, isDirectory: &isPublicDir) && isPublicDir.boolValue)
            ? publicCandidate
            : nil
        return DevServerConfig(
            rootPath: rootPath,
            port: port,
            allowLAN: allowLAN,
            publicDir: publicDir,
            workspaceRoots: [rootPath],
            defines: dotEnv.browserDefines
        )
    }

    @MainActor
    private func restartDevServerWithLAN(_ allowLAN: Bool) async {
        let currentStatus = activeDevServerStatus
        let rootPath = (currentStatus?.rootPath.isEmpty == false ? currentStatus?.rootPath : nil) ?? selectedWorkspacePath
        guard !rootPath.isEmpty else { return }
        let port = currentStatus?.port ?? activeBoundServerPort ?? 5173
        if let workerStatus = bunWorkerHost.devServerStatus,
           !workerStatus.rootPath.isEmpty,
           Self.canonicalPath(workerStatus.rootPath) == Self.canonicalPath(rootPath),
           bunWorkerHost.boundServerPort != nil || workerStatus.running
        {
            await bunWorkerHost.stopDevServer()
        }
        let config = makeDevServerConfig(rootPath: rootPath, port: port, allowLAN: allowLAN)
        _ = await hostBunRuntime.startDevServer(config: config)
    }

    @MainActor
    private func reloadActiveDevServer() async {
        let rootPath = (activeDevServerStatus?.rootPath.isEmpty == false ? activeDevServerStatus?.rootPath : nil) ?? selectedWorkspacePath
        guard !rootPath.isEmpty, activeBoundServerPort != nil else { return }
        let indexPath = (rootPath as NSString).appendingPathComponent("index.html")
        if hostBunRuntime.devServerStatus(forRootPath: rootPath)?.running == true {
            _ = await hostBunRuntime.notifyFilesChanged(paths: [indexPath], rootPath: rootPath)
        }
        if let workerStatus = bunWorkerHost.devServerStatus,
           !workerStatus.rootPath.isEmpty,
           Self.canonicalPath(workerStatus.rootPath) == Self.canonicalPath(rootPath),
           bunWorkerHost.boundServerPort != nil
        {
            _ = await bunWorkerHost.notifyFilesChanged(paths: [indexPath])
        }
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

    private func applySmokeSectionDestination(_ destination: SectionDestination) {
        selectedSection = destination
        switch destination {
        case .editor:
            isShowingOrchestrationSheet = false
            openRightSidebarPane(kind: .editor)
        case .changes:
            isShowingOrchestrationSheet = false
            openRightSidebarPane(kind: .changes)
        case .browser:
            isShowingOrchestrationSheet = false
            openRightSidebarPane(kind: .browser)
        case .orchestration:
            isShowingOrchestrationSheet = true
            Task { await refreshOrchestrationState() }
        case .workspace, .agent, .terminal:
            isShowingOrchestrationSheet = false
            if let activeMainTab = workspaceLayout.tabs.first(where: { $0.id == workspaceLayout.activeTabID })
                ?? workspaceLayout.tabs.first,
               let firstPane = activeMainTab.panes.first
            {
                focusedPaneID = firstPane.id
            }
        #if DEBUG
        case .diagnostics:
            isShowingDiagnosticsSpikeSheet = true
        #endif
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
            internalCLIRouter: internalCLIRouter,
            activeWorkspaceID: activeWorkspaceID,
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M3SmokeRunner.runIfRequested(context: context)
    }

    // MARK: - M4 Automated Simulator Smoke Hook

    private func runAutoM4SmokeIfRequested() async {
        let context = M4SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            telemetryStore: telemetryStore,
            internalCLIRouter: internalCLIRouter,
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            refreshOrchestrationUI: {
                await refreshOrchestrationState()
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M4SmokeRunner.runIfRequested(context: context)
    }

    // MARK: - M5 Automated Simulator Smoke Hook

    private func runAutoM5SmokeIfRequested() async {
        let context = M5SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            internalCLIRouter: internalCLIRouter,
            commandPaletteItems: Self.makeCommandPaletteItems(),
            getWorkspaceLayout: {
                workspaceLayout
            },
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M5SmokeRunner.runIfRequested(context: context)
    }

    // MARK: - M6 Automated Simulator Smoke Hook

    private func runAutoM6SmokeIfRequested() async {
        #if os(iOS)
        let context = M6SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            acpOrchestrator: acpOrchestrator,
            ompHost: ompHost,
            executeExternalCommand: { argv, cwd in
                if let router = externalCommandRouter {
                    return await router.executeExternalCommand(argv: argv, cwd: cwd, stdin: nil)
                }
                if let cliRouter = internalCLIRouter {
                    let res = await cliRouter.execute(argv: argv, cwd: cwd)
                    return (res.exitCode, res.stdout, res.stderr)
                }
                return (1, "", "No command router initialized.\n")
            },
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M6SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M7 Automated Simulator Smoke Hook

    private func runAutoM7SmokeIfRequested() async {
        #if os(iOS)
        let context = M7SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            acpOrchestrator: acpOrchestrator,
            ompHost: ompHost,
            restoreProviders: {
                await syncOmpProviders()
            },
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M7SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M8 Automated Simulator Smoke Hook

    private func runAutoM8SmokeIfRequested() async {
        #if os(iOS)
        let context = M8SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            bunWorkerHost: bunWorkerHost,
            browserBridge: browserBridge,
            activeWorkspaceID: activeWorkspaceID,
            primaryBrowserPaneID: primaryBrowserPaneID,
            executeExternalCommand: { argv, cwd in
                guard let router = externalCommandRouter else {
                    return (1, "", "External command router is not initialized.\n")
                }
                return await router.executeExternalCommand(argv: argv, cwd: cwd, stdin: nil)
            },
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M8SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M9 Automated Simulator Smoke Hook

    private func runAutoM9SmokeIfRequested() async {
        #if os(iOS)
        let context = M9SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            ompHost: ompHost,
            rtkFilter: rtkFilter,
            webFetchService: webFetchService,
            webSearchStore: webSearchStore,
            webSearchService: webSearchService,
            networkAuditLog: networkAuditLog,
            executeExternalCommand: { argv, cwd in
                guard let router = externalCommandRouter else {
                    return (1, "", "External command router is not initialized.\n")
                }
                return await router.executeExternalCommand(argv: argv, cwd: cwd, stdin: nil)
            },
            evalShellCommand: { command in
                guard let bridge = shellBridge else {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Shell bridge is not initialized.\n",
                        updatedCwd: ""
                    )
                }
                return await bridge.eval(command)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M9SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M10 Automated Simulator Smoke Hook

    private func runAutoM10SmokeIfRequested() async {
        #if os(iOS)
        let context = M10SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            preferencesStore: preferencesStore,
            backgroundRunGuardian: backgroundRunGuardian,
            memoryGovernor: memoryGovernor,
            telemetryStore: telemetryStore,
            rtkFilter: rtkFilter,
            ompHost: ompHost,
            restoreProviders: {
                await syncOmpProviders()
            },
            getSelectedSection: {
                selectedSection
            },
            setSelectedSection: { destination in
                applySmokeSectionDestination(destination)
            },
            getSelectedWorkspacePath: {
                selectedWorkspacePath
            },
            getWorkspaceLayout: {
                workspaceLayout
            },
            setIsShowingSettingsSheet: { isShowing in
                isShowingSettingsSheet = isShowing
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M10SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M11 Automated Simulator Smoke Hook

    private func runAutoM11SmokeIfRequested() async {
        #if os(iOS)
        let context = M11SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            preferencesStore: preferencesStore,
            ompConfigStore: ompConfigStore,
            ompHost: ompHost,
            getSelectedWorkspacePath: {
                selectedWorkspacePath
            },
            restoreProviders: {
                await syncOmpProviders()
            },
            restoreOmpConfig: {
                await syncOmpConfigurationToRuntime(reloadDiscovery: true, rehydrateVFS: true)
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M11SmokeRunner.runIfRequested(context: context)
        #endif
    }

    // MARK: - M12 Automated Simulator Smoke Hook

    private func runAutoM12SmokeIfRequested() async {
        #if os(iOS)
        let context = M12SmokeContext(
            appGroupContainer: appGroupContainer,
            entitlementGate: entitlementGate,
            acpOrchestrator: acpOrchestrator,
            ompHost: ompHost,
            workspaceExporter: workspaceExporter,
            commandPaletteItems: Self.makeCommandPaletteItems(),
            getSelectedWorkspacePath: {
                selectedWorkspacePath
            },
            activateWorkspacePath: { path in
                activateWorkspace(path: path)
            },
            getWorkspaceLayout: {
                workspaceLayout
            },
            openRightSidebarPane: { kind in
                openRightSidebarPane(kind: kind)
            },
            captureWorkspaceSnapshot: {
                M12WorkspaceSnapshot(
                    selectedWorkspacePath: selectedWorkspacePath,
                    activeShellCwd: activeShellCwd,
                    lastActivatedWorkspacePath: lastActivatedWorkspacePath,
                    activeWorkspaceID: activeWorkspaceID,
                    workspaceLayout: workspaceLayout,
                    focusedPaneID: focusedPaneID,
                    layoutsByWorkspacePath: layoutsByWorkspacePath,
                    workspaceIDsByPath: workspaceIDsByPath
                )
            },
            restoreWorkspaceSnapshot: { snapshot in
                selectedWorkspacePath = snapshot.selectedWorkspacePath
                activeShellCwd = snapshot.activeShellCwd
                lastActivatedWorkspacePath = snapshot.lastActivatedWorkspacePath
                activeWorkspaceID = snapshot.activeWorkspaceID
                workspaceLayout = snapshot.workspaceLayout
                focusedPaneID = snapshot.focusedPaneID
                layoutsByWorkspacePath = snapshot.layoutsByWorkspacePath
                workspaceIDsByPath = snapshot.workspaceIDsByPath
                reloadDetectedPorts(for: snapshot.selectedWorkspacePath)
                #if os(iOS)
                if !snapshot.selectedWorkspacePath.isEmpty,
                   !isContainerRootWorkspacePath(snapshot.selectedWorkspacePath)
                {
                    vcsRefreshGeneration &+= 1
                    let generation = vcsRefreshGeneration
                    let targetPath = snapshot.selectedWorkspacePath
                    Task { @MainActor in
                        await ompHost.rehydrateWorkspace(worktreeRoot: targetPath)
                        if let snap = await ompHost.vcsSnapshotCache.refresh(worktreeRoot: targetPath) {
                            guard generation == vcsRefreshGeneration,
                                  selectedWorkspacePath == targetPath
                            else {
                                return
                            }
                            await ompHost.pushVcsSnapshot(snap)
                        }
                    }
                }
                #endif
            },
            executeExternalCommand: { argv, cwd in
                guard let router = externalCommandRouter else {
                    return (1, "", "External command router is not initialized.\n")
                }
                return await router.executeExternalCommand(argv: argv, cwd: cwd, stdin: nil)
            },
            evalTerminalPwd: { paneID, worktreePath in
                defer { pruneClosedTerminalBridges() }
                guard let bridge = makeTerminalPaneBridge(paneID: paneID, worktreePath: worktreePath) else {
                    return ShellExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Terminal bridge could not be created.\n",
                        updatedCwd: worktreePath
                    )
                }
                return await bridge.eval("pwd")
            },
            setActiveSmokeStatus: { status in
                activeSmokeStatus = status
            }
        )
        await M12SmokeRunner.runIfRequested(context: context)
        #endif
    }

    private nonisolated static var isAutomatedSmokeLaunch: Bool {
        let launchArgs = ProcessInfo.processInfo.arguments
        return launchArgs.contains("--auto-m1-smoke")
            || launchArgs.contains("--auto-m2-smoke")
            || launchArgs.contains("--auto-m3-smoke")
            || launchArgs.contains("--auto-m4-smoke")
            || launchArgs.contains("--auto-m5-smoke")
            || launchArgs.contains("--auto-m6-smoke")
            || launchArgs.contains("--auto-m7-smoke")
            || launchArgs.contains("--auto-m8-smoke")
            || launchArgs.contains("--auto-m9-smoke")
            || launchArgs.contains("--auto-m10-smoke")
            || launchArgs.contains("--auto-m11-smoke")
            || launchArgs.contains("--auto-m12-smoke")
    }

    private enum SmokeFailure: LocalizedError {
        case step(String)
        var errorDescription: String? {
            if case let .step(msg) = self { return msg }
            return nil
        }
    }
    #endif

    // MARK: - Magic Keyboard Shortcuts & Command Palette

    private static let rightSidebarShortcutKinds: [(key: Character, title: String, kind: PaneKind)] = [
        ("1", "Open Code Editor (Right Sidebar)", .editor),
        ("2", "Open Changes (Right Sidebar)", .changes),
        ("3", "Open Browser (Right Sidebar)", .browser),
        ("4", "Open Git History (Right Sidebar)", .gitHistory),
    ]

    private var isModalOverlayActive: Bool {
        #if DEBUG
        if isShowingDiagnosticsSpikeSheet { return true }
        #endif
        return isShowingCommandPalette
            || isShowingPaywallSheet
            || isShowingSettingsSheet
            || isShowingOrchestrationSheet
            || exportedArchiveItem != nil
            || alertMessage != nil
            || pendingTerminalLinkURL != nil
    }

    private var keyboardShortcutsView: some View {
        let modalActive = isModalOverlayActive
        return ZStack {
            Button("Command Palette") {
                isShowingCommandPalette.toggle()
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(isShowingPaywallSheet || isShowingSettingsSheet || isShowingOrchestrationSheet)

            Button("New Oh My Pi Tab") {
                openNewWorkspaceMainTab(kind: .omp)
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(modalActive)

            Button("Split Right") {
                splitFocusedWorkspacePane(direction: .right)
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(modalActive)

            Button("Split Down") {
                splitFocusedWorkspacePane(direction: .down)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(modalActive)

            Button("Toggle Projects Sidebar") {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isLeftSidebarOpen.toggle()
                }
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .disabled(modalActive)

            Button("Toggle Right Sidebar") {
                toggleWorkspaceSidebar()
            }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(modalActive)

            ForEach(Self.rightSidebarShortcutKinds, id: \.key) { shortcut in
                Button(shortcut.title) {
                    openRightSidebarPane(kind: shortcut.kind)
                }
                .keyboardShortcut(KeyEquivalent(shortcut.key), modifiers: .command)
                .disabled(modalActive)
            }

            Button("Settings") {
                settingsInitialCategory = .general
                isShowingSettingsSheet.toggle()
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(isShowingCommandPalette || isShowingPaywallSheet || isShowingOrchestrationSheet)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func handleSSHKeygenCLI(
        argv: [String],
        sshKeyManager: SSHKeyManager,
        entitlementGate: EntitlementGate
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let first = argv.first?.lowercased() ?? ""
        if first == "-h" || first == "--help" || first == "help" {
            let usage = """
            usage: ssh-keygen [-t ed25519|ecdsa] [-C <label>]
                   ssh-keygen -l | list
            Generates or lists Keychain-backed SSH keys inside VibeArbor (private keys never touch disk).

            """
            return (0, usage, "")
        }

        if first == "-l" || first == "list" {
            do {
                let keys = try sshKeyManager.listKeys()
                if keys.isEmpty {
                    return (0, "No SSH keys stored in Keychain. Run `ssh-keygen -t ed25519 -C <label>`.\n", "")
                }
                let lines = keys.map {
                    "\($0.algorithm.rawValue) \($0.fingerprintSHA256) \($0.label)\n\($0.publicKeyOpenSSH)"
                }
                return (0, lines.joined(separator: "\n\n") + "\n", "")
            } catch {
                return (1, "", "Failed to list SSH keys: \(error.localizedDescription)\n")
            }
        }

        let canMutate = await MainActor.run { entitlementGate.canMutate }
        guard canMutate else {
            return (1, "", Self.readOnlyMutationMessage)
        }

        var algorithm: SSHKeyAlgorithm = .ed25519
        var label = "vibearbor-ipad"
        var index = 0
        while index < argv.count {
            let arg = argv[index]
            switch arg {
            case "-t":
                guard index + 1 < argv.count else {
                    return (2, "", "ssh-keygen: option requires an argument -- t\n")
                }
                let algRaw = argv[index + 1].lowercased()
                switch algRaw {
                case "ed25519":
                    algorithm = .ed25519
                case "ecdsa", "ecdsa-sha2-nistp256", "p256":
                    algorithm = .ecdsaP256
                default:
                    return (2, "", "ssh-keygen: unsupported key type '\(argv[index + 1])' (use ed25519 or ecdsa)\n")
                }
                index += 2
            case "-C":
                guard index + 1 < argv.count else {
                    return (2, "", "ssh-keygen: option requires an argument -- C\n")
                }
                label = argv[index + 1]
                index += 2
            case "-f":
                return (2, "", "ssh-keygen: -f is unsupported; private keys are stored strictly in the iPadOS Keychain.\n")
            default:
                index += 1
            }
        }

        do {
            let metadata = try sshKeyManager.generateKey(label: label, algorithm: algorithm)
            let out = """
            Generated \(metadata.algorithm.rawValue) key stored securely in iPadOS Keychain.
            Label: \(metadata.label)
            Fingerprint: \(metadata.fingerprintSHA256)
            Public key (add to GitHub/GitLab SSH keys):
            \(metadata.publicKeyOpenSSH)

            """
            return (0, out, "")
        } catch {
            return (1, "", "ssh-keygen failed: \(error.localizedDescription)\n")
        }
    }

    private func openNewWorkspaceMainTab(kind: PaneKind) {
        let resolvedKind: PaneKind = SplitPaneTreeEngine.mainAreaPaneKinds.contains(kind) ? kind : .omp
        let newPane = makePaneDescriptor(for: resolvedKind)
        let result = SplitPaneTreeEngine.newTab(
            in: workspaceLayout,
            pane: newPane,
            title: newPane.title,
            inSidebar: false
        )
        workspaceLayout = result.state
        focusedPaneID = newPane.id
    }

    private func openRightSidebarPane(kind: PaneKind, forWorkspacePath workspacePath: String? = nil) {
        if let workspacePath, !workspacePath.isEmpty, workspacePath != selectedWorkspacePath {
            activateWorkspace(path: workspacePath)
        }

        let resolvedKind: PaneKind = SplitPaneTreeEngine.rightSidebarPaneKinds.contains(kind) ? kind : .changes
        let descriptor = makePaneDescriptor(for: resolvedKind)
        let targetPaneID: UUID = {
            if resolvedKind == .browser,
               !SplitPaneTreeEngine.allPanes(in: workspaceLayout).contains(where: { $0.id == primaryBrowserPaneID })
            {
                return primaryBrowserPaneID
            }
            return descriptor.id
        }()

        let result = SplitPaneTreeEngine.openSidebarPane(
            in: workspaceLayout,
            kind: resolvedKind,
            title: descriptor.title,
            filePath: descriptor.filePath,
            urlString: descriptor.urlString,
            paneID: targetPaneID,
            allowLAN: descriptor.allowLAN
        )
        workspaceLayout = result.state
        focusedPaneID = result.paneID
    }

    private var isOmpStatsVisibleInRightSidebar: Bool {
        guard workspaceLayout.sidebar.open,
              let statsURL = ompStatsURL,
              ompStatsServer?.currentURL != nil
        else {
            return false
        }
        let activeSidebarTab = workspaceLayout.sidebar.tabs.first(where: { $0.id == workspaceLayout.sidebar.activeTabID })
            ?? workspaceLayout.sidebar.tabs.first
        return activeSidebarTab?.panes.contains(where: { pane in
            pane.kind == .browser && pane.urlString == statsURL.absoluteString
        }) == true
    }

    @MainActor
    private func openOmpStatsDashboard(requestedPort: Int? = nil) async throws -> URL {
        #if os(iOS)
        await ompHost.flushVfsWrites()
        let sessionsDir = ompHost.vfsBridge.ompConfigRoot.appendingPathComponent("agent/sessions", isDirectory: true)
        #else
        let baseRoot = appGroupContainer.layout()?.internalRoot ?? FileManager.default.temporaryDirectory
        let sessionsDir = baseRoot.appendingPathComponent("omp/agent/sessions", isDirectory: true)
        #endif

        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let preferredPort: UInt16
        if let requestedPort, (1...65535).contains(requestedPort) {
            preferredPort = UInt16(requestedPort)
        } else {
            preferredPort = 3847
        }

        let server: OmpStatsServer
        if let existing = ompStatsServer, let existingURL = existing.currentURL {
            if requestedPort == nil || existingURL.port == Int(preferredPort) {
                server = existing
            } else {
                existing.stop()
                let replacement = OmpStatsServer(sessionsDirectory: sessionsDir)
                ompStatsServer = replacement
                server = replacement
            }
        } else {
            let created = OmpStatsServer(sessionsDirectory: sessionsDir)
            ompStatsServer = created
            server = created
        }

        let url = try await server.start(preferredPort: preferredPort)
        _ = await server.syncNow()
        ompStatsURL = url
        openURLInRightSidebarBrowser(url)
        return url
    }

    @MainActor
    private func openURLInRightSidebarBrowser(_ url: URL) {
        let defaultPaneID = !SplitPaneTreeEngine.allPanes(in: workspaceLayout)
            .contains(where: { $0.id == primaryBrowserPaneID })
            ? primaryBrowserPaneID
            : UUID()
        let result = SplitPaneTreeEngine.openOrFocusBrowserInSidebar(
            in: workspaceLayout,
            urlString: url.absoluteString,
            title: "Browser",
            defaultPaneID: defaultPaneID,
            allowLAN: preferencesStore.defaultDevServerAllowLAN
        )
        let previousURL = SplitPaneTreeEngine.findPane(in: workspaceLayout, paneID: result.paneID)?.urlString
        workspaceLayout = result.state
        focusedPaneID = result.paneID
        if result.reusedExisting && previousURL == url.absoluteString {
            try? browserBridge.navigate(
                workspaceID: activeWorkspaceID,
                paneID: result.paneID,
                urlString: url.absoluteString
            )
        }
    }

    private func splitFocusedWorkspacePane(direction: SplitInsertionDirection) {
        let newPane = makePaneDescriptor(for: .terminal)
        let activeMainTab = workspaceLayout.tabs.first(where: { $0.id == workspaceLayout.activeTabID })
            ?? workspaceLayout.tabs.first
        let targetID: UUID? = {
            if let focusedPaneID, SplitPaneTreeEngine.findPane(in: workspaceLayout, paneID: focusedPaneID) != nil {
                return focusedPaneID
            }
            return activeMainTab?.panes.first?.id ?? SplitPaneTreeEngine.allPanes(in: workspaceLayout).first?.id
        }()

        if let targetID {
            workspaceLayout = SplitPaneTreeEngine.split(
                in: workspaceLayout,
                paneID: targetID,
                direction: direction,
                newPane: newPane
            )
        } else {
            let result = SplitPaneTreeEngine.newTab(
                in: workspaceLayout,
                pane: newPane,
                title: "Terminal",
                inSidebar: false
            )
            workspaceLayout = result.state
        }
        focusedPaneID = newPane.id
    }

    private func toggleWorkspaceSidebar() {
        workspaceLayout = SplitPaneTreeEngine.setSidebar(
            in: workspaceLayout,
            open: !workspaceLayout.sidebar.open
        )
    }

    static func makeCommandPaletteItems() -> [CommandPaletteItem] {
        var items: [CommandPaletteItem] = [
            CommandPaletteItem(
                id: "workspace.newOmpTab",
                title: "New Oh My Pi Tab",
                subtitle: "Open a new Oh My Pi TUI tab in the main workspace (⌘T)",
                category: "Workspace",
                systemImage: "sparkles",
                shortcutHint: "⌘T"
            ),
            CommandPaletteItem(
                id: "workspace.newTerminalTab",
                title: "New Terminal Tab",
                subtitle: "Open a new Terminal tab in the main workspace",
                category: "Workspace",
                systemImage: "terminal.fill",
                shortcutHint: nil
            ),
            CommandPaletteItem(
                id: "section.editor",
                title: "Open Code Editor (Right Sidebar)",
                subtitle: "Open or focus Code Editor in the Right Sidebar (⌘1)",
                category: "Right Sidebar",
                systemImage: "chevron.left.forwardslash.chevron.right",
                shortcutHint: "⌘1"
            ),
            CommandPaletteItem(
                id: "editor.formatDocument",
                title: "Format Document",
                subtitle: "Format the active file using Biome, Prettier, or ESLint (⇧⌥F)",
                category: "Editor",
                systemImage: "wand.and.stars",
                shortcutHint: "⇧⌥F"
            ),
            CommandPaletteItem(
                id: "editor.organizeImports",
                title: "Organize Imports",
                subtitle: "Sort and clean imports in the active file via Biome",
                category: "Editor",
                systemImage: "arrow.up.arrow.down",
                shortcutHint: nil
            ),
            CommandPaletteItem(
                id: "section.changes",
                title: "Open Changes (Right Sidebar)",
                subtitle: "Open or focus Git Changes in the Right Sidebar (⌘2)",
                category: "Right Sidebar",
                systemImage: "arrow.triangle.branch",
                shortcutHint: "⌘2"
            ),
            CommandPaletteItem(
                id: "section.gitHistory",
                title: "Open Git History (Right Sidebar)",
                subtitle: "Open or focus Git commit history and branch graph (⌘4)",
                category: "Right Sidebar",
                systemImage: "clock.arrow.circlepath",
                shortcutHint: "⌘4"
            ),
            CommandPaletteItem(
                id: "section.browser",
                title: "Open Browser (Right Sidebar)",
                subtitle: "Open a Browser preview tab in the Right Sidebar (⌘3)",
                category: "Right Sidebar",
                systemImage: "globe",
                shortcutHint: "⌘3"
            ),
            CommandPaletteItem(
                id: "section.orchestration",
                title: "Orchestration & Memory Monitor",
                subtitle: "Inspect multi-agent workers, memory limits, and telemetry",
                category: "IDE",
                systemImage: "cpu.fill",
                shortcutHint: nil
            ),
            CommandPaletteItem(
                id: "workspace.toggleSidebar",
                title: "Toggle Right Sidebar",
                subtitle: "Show or hide the workspace right sidebar (⌘B)",
                category: "Workspace",
                systemImage: "sidebar.right",
                shortcutHint: "⌘B"
            ),
            CommandPaletteItem(
                id: "workspace.splitRight",
                title: "Split Right",
                subtitle: "Split the focused workspace pane to the right (⌘D)",
                category: "Workspace",
                systemImage: "rectangle.split.2x1",
                shortcutHint: "⌘D"
            ),
            CommandPaletteItem(
                id: "workspace.splitDown",
                title: "Split Down",
                subtitle: "Split the focused workspace pane downward (⌘⇧D)",
                category: "Workspace",
                systemImage: "rectangle.split.1x2",
                shortcutHint: "⌘⇧D"
            ),
            CommandPaletteItem(
                id: "workspace.externalPreview",
                title: "Open External Preview Window",
                subtitle: "Open a dedicated multi-window browser preview scene",
                category: "Workspace",
                systemImage: "rectangle.badge.plus",
                shortcutHint: nil
            ),
            CommandPaletteItem(
                id: "workspace.exportZip",
                title: "Export ZIP",
                subtitle: "Archive and export the active workspace as a ZIP file",
                category: "Workspace",
                systemImage: "square.and.arrow.up",
                shortcutHint: nil
            ),
            CommandPaletteItem(
                id: "app.settings",
                title: "Settings",
                subtitle: "Open VibeArbor Settings (⌘,)",
                category: "App",
                systemImage: "gearshape.fill",
                shortcutHint: "⌘,"
            ),
            CommandPaletteItem(
                id: "app.paywall",
                title: "VibeArbor Pro / Paywall",
                subtitle: "View VibeArbor Pro trial, subscription, and lifetime unlock options",
                category: "Pro",
                systemImage: "crown.fill",
                shortcutHint: nil
            ),
        ]

        #if DEBUG
        items.append(
            CommandPaletteItem(
                id: "section.diagnostics",
                title: "Diagnostics",
                subtitle: "Open runtime Diagnostics & Memory Spike sheet",
                category: "Debug",
                systemImage: "ladybug.fill",
                shortcutHint: nil
            )
        )
        #endif

        return items
    }

    private func handleCommandPaletteSelection(_ item: CommandPaletteItem) {
        isShowingCommandPalette = false

        switch item.id {
        case "workspace.newOmpTab":
            openNewWorkspaceMainTab(kind: .omp)
        case "workspace.newTerminalTab":
            openNewWorkspaceMainTab(kind: .terminal)
        case "section.editor":
            openRightSidebarPane(kind: .editor)
        case "editor.formatDocument":
            dispatchEditorCommand(VibeArborEditorNotifications.formatDocument)
        case "editor.organizeImports":
            dispatchEditorCommand(VibeArborEditorNotifications.organizeImports)
        case "section.changes":
            openRightSidebarPane(kind: .changes)
        case "section.gitHistory":
            openRightSidebarPane(kind: .gitHistory)
        case "section.browser":
            openRightSidebarPane(kind: .browser)
        case "section.orchestration":
            Task { @MainActor in
                await refreshOrchestrationState()
                try? await Task.sleep(for: .milliseconds(250))
                isShowingOrchestrationSheet = true
            }
        #if DEBUG
        case "section.diagnostics":
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                isShowingDiagnosticsSpikeSheet = true
            }
        #endif
        case "workspace.splitRight":
            splitFocusedWorkspacePane(direction: .right)
        case "workspace.splitDown":
            splitFocusedWorkspacePane(direction: .down)
        case "workspace.toggleSidebar":
            toggleWorkspaceSidebar()
        case "workspace.externalPreview":
            openExternalPreviewWindow()
        case "workspace.exportZip":
            Task { await exportCurrentWorkspace() }
        case "app.settings":
            settingsInitialCategory = .general
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                isShowingSettingsSheet = true
            }
        case "app.paywall":
            isShowingPaywallSheet = true
        default:
            break
        }
    }

    private func dispatchEditorCommand(_ notificationName: Notification.Name) {
        let focusedIsEditor: Bool = {
            guard let focusedPaneID,
                  let pane = SplitPaneTreeEngine.findPane(in: workspaceLayout, paneID: focusedPaneID)
            else {
                return false
            }
            return pane.kind == .editor
        }()

        if focusedIsEditor {
            NotificationCenter.default.post(name: notificationName, object: nil)
        } else {
            openRightSidebarPane(kind: .editor)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                NotificationCenter.default.post(name: notificationName, object: nil)
            }
        }
    }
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
    private let rtkFilter: (any RTKOutputFiltering)?
    private let cwdLock = NSLock()
    private var lastKnownCwd: String

    init(
        underlying: any ShellRuntimeBridge,
        initialCwd: String,
        canExecute: @escaping @Sendable () async -> Bool,
        rtkFilter: (any RTKOutputFiltering)? = nil
    ) {
        self.underlying = underlying
        self.lastKnownCwd = initialCwd
        self.canExecute = canExecute
        self.rtkFilter = rtkFilter
    }

    func version() async -> String {
        await underlying.version()
    }

    func interrupt() async {
        await underlying.interrupt()
    }

    func eval(_ commandLine: String) async -> ShellExecutionResult {
        await eval(commandLine, interactiveTTY: nil, onStreamOutput: nil)
    }

    func eval(
        _ commandLine: String,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult {
        await eval(commandLine, interactiveTTY: nil, onStreamOutput: onStreamOutput)
    }

    func eval(
        _ commandLine: String,
        interactiveTTY: TerminalSize?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult {
        guard await canExecute() else {
            let cwd = cwdLock.withLock { lastKnownCwd }
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: RootIDEView.readOnlyExecuteMessage,
                updatedCwd: cwd
            )
        }
        let result = await underlying.eval(
            commandLine,
            interactiveTTY: interactiveTTY,
            onStreamOutput: onStreamOutput
        )
        if !result.updatedCwd.isEmpty {
            cwdLock.withLock {
                lastKnownCwd = result.updatedCwd
            }
        }
        Self.syncRTKPreferenceIfNeeded(for: commandLine, rtkFilter: rtkFilter)
        return result
    }

    static func syncRTKPreferenceIfNeeded(
        for commandLine: String,
        rtkFilter: (any RTKOutputFiltering)?
    ) {
        guard let rtkFilter else { return }
        let currentEnabled = rtkFilter.isEnabled()
        if RTKToolLimits.invokesRTKBuiltin(commandLine) || currentEnabled != RTKPreferences.isEnabled() {
            RTKPreferences.setEnabled(currentEnabled)
        }
    }
}

@MainActor
private final class TerminalPaneBridgeRegistry {
    private var entries: [UUID: (worktreePath: String, bridge: GatedShellRuntimeBridge)] = [:]

    func bridge(
        for paneID: UUID,
        worktreePath: String,
        factory: () -> GatedShellRuntimeBridge?
    ) -> GatedShellRuntimeBridge? {
        if let cached = entries[paneID], cached.worktreePath == worktreePath {
            return cached.bridge
        }
        guard let created = factory() else {
            return nil
        }
        entries[paneID] = (worktreePath: worktreePath, bridge: created)
        return created
    }

    func prune(keeping activePaneIDs: Set<UUID>) {
        entries = entries.filter { activePaneIDs.contains($0.key) }
    }
}

@MainActor
private final class OmpTUIRoutingSink {
    private var dedicatedToken: UUID?
    private var dedicatedOnOutput: (@MainActor (String) -> Void)?
    private var dedicatedOnExit: (@MainActor () -> Void)?

    private var shellToken: UUID?
    private var shellOnOutput: (@MainActor (String) -> Void)?
    private var shellOnExit: (@MainActor () -> Void)?

    private var activeToken: UUID?

    func registerDedicated(
        token: UUID,
        onOutput: @escaping @MainActor (String) -> Void,
        onExit: @escaping @MainActor () -> Void
    ) {
        let displacedDedicatedExit = (dedicatedToken != nil && dedicatedToken != token) ? dedicatedOnExit : nil
        let displacedShellExit = (shellToken != nil) ? shellOnExit : nil
        shellToken = nil
        shellOnOutput = nil
        shellOnExit = nil
        dedicatedToken = token
        dedicatedOnOutput = onOutput
        dedicatedOnExit = onExit
        activeToken = token
        displacedDedicatedExit?()
        displacedShellExit?()
    }

    func registerShell(
        token: UUID,
        onOutput: @escaping @MainActor (String) -> Void,
        onExit: @escaping @MainActor () -> Void
    ) {
        let displacedShellExit = (shellToken != nil && shellToken != token) ? shellOnExit : nil
        let displacedDedicatedExit = (dedicatedToken != nil) ? dedicatedOnExit : nil
        dedicatedToken = nil
        dedicatedOnOutput = nil
        dedicatedOnExit = nil
        shellToken = token
        shellOnOutput = onOutput
        shellOnExit = onExit
        activeToken = token
        displacedShellExit?()
        displacedDedicatedExit?()
    }

    @discardableResult
    func unregister(isDedicated: Bool, token: UUID) -> Bool {
        let shouldStopBackend = (activeToken == token)
        if shouldStopBackend {
            activeToken = nil
        }

        if isDedicated {
            if dedicatedToken == token {
                dedicatedToken = nil
                dedicatedOnOutput = nil
                dedicatedOnExit = nil
            }
        } else {
            if shellToken == token {
                shellToken = nil
                shellOnOutput = nil
                shellOnExit = nil
            }
            if shouldStopBackend, let dedicatedExit = dedicatedOnExit {
                dedicatedToken = nil
                dedicatedOnOutput = nil
                dedicatedOnExit = nil
                dedicatedExit()
            }
        }
        return shouldStopBackend
    }

    func emitOutput(_ ansi: String) {
        if let activeToken, activeToken == shellToken, let shellOnOutput {
            shellOnOutput(ansi)
        } else if let activeToken, activeToken == dedicatedToken, let dedicatedOnOutput {
            dedicatedOnOutput(ansi)
        } else if let shellOnOutput {
            shellOnOutput(ansi)
        } else {
            dedicatedOnOutput?(ansi)
        }
    }

    func emitExit() {
        let shellExit = shellOnExit
        let dedicatedExit = dedicatedOnExit
        if let shellExit {
            if activeToken == shellToken {
                activeToken = nil
            }
            shellToken = nil
            shellOnOutput = nil
            shellOnExit = nil
            shellExit()

            if let dedicatedExit {
                if activeToken == dedicatedToken {
                    activeToken = nil
                }
                dedicatedToken = nil
                dedicatedOnOutput = nil
                dedicatedOnExit = nil
                dedicatedExit()
            }
        } else if let dedicatedExit {
            if activeToken == dedicatedToken {
                activeToken = nil
            }
            dedicatedToken = nil
            dedicatedOnOutput = nil
            dedicatedOnExit = nil
            dedicatedExit()
        }
    }

    func emitAllTerminated() {
        let shellExit = shellOnExit
        let dedicatedExit = dedicatedOnExit
        shellToken = nil
        shellOnOutput = nil
        shellOnExit = nil
        dedicatedToken = nil
        dedicatedOnOutput = nil
        dedicatedOnExit = nil
        activeToken = nil
        shellExit?()
        dedicatedExit?()
    }
}

private struct RootExternalCommandRouter: ExternalCommandRouting {
    let composite: CompositeExternalCommandRouter
    let agentWorkerHost: AgentWorkerHost
    let orchestratorBox: LiveOrchestratorBox
    #if os(iOS)
    let ompHost: OmpWebKitHost
    #endif
    let providerResolver: @MainActor @Sendable () -> (LLMProviderConfig?, String?)
    let activeModelResolver: @MainActor @Sendable () -> String?
    let canExecute: @Sendable () async -> Bool
    let configuredApprovalMode: @Sendable () -> OmpApprovalMode
    let effectiveApprovalMode: @Sendable () -> OmpApprovalMode
    let setSessionOverride: @Sendable (OmpApprovalMode?) async -> Void
    let currentSessionOverride: @Sendable () -> OmpApprovalMode?

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        await executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin, onStreamOutput: nil)
    }

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let res = await executeExternalCommand(
            argv: argv,
            cwd: cwd,
            stdin: stdin,
            context: ExternalCommandContext(),
            onStreamOutput: onStreamOutput
        )
        return (res.exitCode, res.stdout, res.stderr)
    }

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        context: ExternalCommandContext,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ExternalCommandExecutionResult {
        let command = argv.first?.lowercased() ?? ""
        if !InternalCLIRouter.handlesCommand(command) {
            guard await canExecute() else {
                return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: RootIDEView.readOnlyExecuteMessage, wantsPager: false)
            }
        }

        if command == "omp" {
            let rawArgs = Array(argv.dropFirst())
            let extracted: (modeOverride: OmpApprovalMode?, remainingArgs: [String])
            switch OmpApprovalMode.extractApprovalModeFlags(from: rawArgs) {
            case let .success(ok):
                extracted = ok
            case let .failure(err):
                return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: err.message + "\n", wantsPager: false)
            }

            let args = extracted.remainingArgs
            let sub = args.first?.lowercased() ?? ""
            switch sub {
            case "version", "--version", "-v":
                return ExternalCommandExecutionResult(exitCode: 0, stdout: "oh-my-pi 19.8.15\n", stderr: "", wantsPager: false)

            case "--help", "-h", "help":
                let usage = """
                oh-my-pi 19.8.15
                Usage:
                  omp [--yolo | --approval-mode <mode>]                    Launch interactive oh-my-pi TUI in Terminal
                  omp tui [--yolo | --approval-mode <mode>]                Launch interactive oh-my-pi TUI in Terminal
                  omp -p|--print|ask [--yolo | --approval-mode <mode>] "<prompt>"
                                                                           Run a prompt turn via oh-my-pi
                  omp status                                               Show oh-my-pi runtime & session status
                  omp version                                              Show oh-my-pi version

                Approval modes:
                  always-ask          Always ask — auto-approve read-only tools; ask for write & exec
                  always-ask-cached   Ask and remember — cache file/folder grants for this session
                  write               Write (default) — auto-approve reads & writes; ask for exec
                  yolo                Yolo (--yolo) — auto-approve reads, writes & exec (guards still apply)
                """ + "\n"
                return ExternalCommandExecutionResult(exitCode: 0, stdout: usage, stderr: "", wantsPager: false)

            case "status":
                let effectiveMode = extracted.modeOverride ?? effectiveApprovalMode()
                let (state, mode, messageCount) = await MainActor.run {
                    let orch = orchestratorBox.current
                    return (orch.state, orch.mode, orch.messages.count)
                }
                #if os(iOS)
                let runtimeStatus = await ompHost.refreshStatus()
                let ompVersion = runtimeStatus?.ompVersion ?? "19.8.15"
                let wasmLoaded = runtimeStatus?.wasmLoaded ?? false
                #else
                let ompVersion = "19.8.15"
                let wasmLoaded = false
                #endif
                return ExternalCommandExecutionResult(
                    exitCode: 0,
                    stdout: "ompVersion=\(ompVersion) ready=\(wasmLoaded) session=\(state.rawValue) mode=\(mode.rawValue) approvalMode=\(effectiveMode.rawValue) launchCommand=\"\(effectiveMode.launchCommandLine)\" messages=\(messageCount)\n",
                    stderr: "",
                    wantsPager: false
                )

            case "-p", "--print", "ask":
                guard await canExecute() else {
                    return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: RootIDEView.readOnlyExecuteMessage, wantsPager: false)
                }
                let prompt = args.dropFirst()
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: "Usage: omp \(sub) [--yolo | --approval-mode <mode>] \"<prompt>\"\n", wantsPager: false)
                }
                let (provider, _) = await providerResolver()
                guard let provider else {
                    return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: "No LLM provider configured. Add one in Settings → LLM Providers.\n", wantsPager: false)
                }
                #if os(iOS)
                let resolvedActiveModelID = await activeModelResolver()
                let modelID = resolvedActiveModelID ?? provider.defaultModel
                let isReady = await MainActor.run { ompHost.isReady }
                if !isReady {
                    _ = await ompHost.waitUntilReady(timeoutSeconds: 15)
                }
                let previousOverride = currentSessionOverride()
                let hasOverride = extracted.modeOverride != nil
                if let modeOverride = extracted.modeOverride {
                    await setSessionOverride(modeOverride)
                }
                let result: ExternalCommandExecutionResult
                do {
                    let reply = try await ompHost.sendPrompt(
                        prompt: prompt,
                        providerID: provider.id.uuidString,
                        modelID: modelID,
                        worktreeRoot: cwd,
                        systemPrompt: nil
                    )
                    let output = (reply?.isEmpty == false ? reply! : "No text response.") + "\n"
                    result = ExternalCommandExecutionResult(exitCode: 0, stdout: output, stderr: "", wantsPager: false)
                } catch {
                    result = ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: "omp error: \(error.localizedDescription)\n", wantsPager: false)
                }
                if hasOverride {
                    await setSessionOverride(previousOverride)
                }
                return result
                #else
                return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: "oh-my-pi runtime is only available on iOS/iPadOS.\n", wantsPager: false)
                #endif

            case "", "tui":
                let mode = extracted.modeOverride ?? configuredApprovalMode()
                return ExternalCommandExecutionResult(
                    exitCode: 0,
                    stdout: "Run '\(mode.launchCommandLine)' in Terminal or switch to Agent → Terminal TUI (oh-my-pi 19.8.15).\n",
                    stderr: "",
                    wantsPager: false
                )

            default:
                if sub.hasPrefix("-") {
                    return ExternalCommandExecutionResult(exitCode: 1, stdout: "", stderr: "Unknown option '\(sub)'. Run 'omp --help' for usage.\n", wantsPager: false)
                }
                return ExternalCommandExecutionResult(exitCode: 0, stdout: "Run 'omp tui' in Terminal or switch to Agent → Terminal TUI (oh-my-pi 19.8.15).\n", stderr: "", wantsPager: false)
            }
        }
        return await composite.executeExternalCommand(
            argv: argv,
            cwd: cwd,
            stdin: stdin,
            context: context,
            onStreamOutput: onStreamOutput
        )
    }
}

/// Wraps the host external command router for agent `bash` calls so `curl` strictly enforces `allowLoopback: false`
/// and validates runtime-expanded target hosts against `ACPPermissionPolicy`.
private struct AgentScopedExternalCommandRouter: ExternalCommandRouting {
    let underlying: ExternalCommandRouting
    let webFetchService: WebFetchService
    let networkAuditLog: NetworkAuditLog?
    let permissionPolicy: ACPPermissionPolicy?
    let worktreeRoot: String
    let approvedStaticHosts: Set<String>

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        await executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin, onStreamOutput: nil)
    }

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        if let first = argv.first, CurlCommandParser.isCurlBinary(first) {
            let sandbox = SandboxPolicy(sandboxRoot: cwd)
            let policy = permissionPolicy
            let root = worktreeRoot
            let staticHosts = approvedStaticHosts
            let runtimeEvaluator: (@Sendable (String) async -> ACPPermissionDecision)? = policy.map { policy in
                { @Sendable resolvedHost in
                    guard let normalized = ACPPermissionPolicy.normalizeHost(resolvedHost) else {
                        return .deny(reason: "Invalid curl target host '\(resolvedHost)'.")
                    }
                    if policy.isHostDenied(normalized, forWorktree: root) {
                        return .deny(reason: "Outbound web fetch to '\(normalized)' is denied for this worktree.")
                    }
                    let eval = policy.evaluate(
                        ACPActionDescriptor(toolKind: .webFetch, host: normalized),
                        worktreeRoot: root
                    )
                    if eval.decision == .autoApprove || staticHosts.contains(normalized) {
                        return .autoApprove
                    }
                    return .deny(reason: "Runtime curl target '\(normalized)' was not approved for this command.")
                }
            }
            return await webFetchService.executeCurl(
                argv: Array(argv.dropFirst()),
                cwd: cwd,
                sandbox: sandbox,
                allowLoopback: false,
                allowPlaintextHTTP: false,
                allowLANHosts: false,
                permissionEvaluator: runtimeEvaluator,
                auditLog: networkAuditLog
            )
        }
        return await underlying.executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin)
    }
}

private struct LeftSidebarResizeHandle: View {
    let currentSidebarWidth: CGFloat
    let maxAllowedSidebarWidth: CGFloat
    let onPreviewWidth: (CGFloat) -> Void
    let onCommitWidth: (CGFloat) -> Void

    @State private var dragStartWidth: CGFloat?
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
        .accessibilityLabel("Resize Projects Sidebar")
        .help("Drag to resize projects sidebar; double-tap to reset")
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    let baseWidth = dragStartWidth ?? currentSidebarWidth
                    if dragStartWidth == nil {
                        dragStartWidth = currentSidebarWidth
                    }
                    let updated = clampedWidth(baseWidth + value.translation.width)
                    onPreviewWidth(updated)
                }
                .onEnded { value in
                    let baseWidth = dragStartWidth ?? currentSidebarWidth
                    let finalWidth = clampedWidth(baseWidth + value.translation.width)
                    dragStartWidth = nil
                    onCommitWidth(finalWidth)
                }
        )
        .onTapGesture(count: 2) {
            dragStartWidth = nil
            onCommitWidth(SplitPaneTreeEngine.defaultLeftSidebarWidth)
        }
        .onChange(of: isDragging) { _, dragging in
            if !dragging, dragStartWidth != nil {
                dragStartWidth = nil
                onCommitWidth(currentSidebarWidth)
            }
        }
    }

    private func clampedWidth(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite else {
            return SplitPaneTreeEngine.defaultLeftSidebarWidth
        }
        let upperBound = max(SplitPaneTreeEngine.minimumLeftSidebarWidth, maxAllowedSidebarWidth)
        return min(upperBound, max(SplitPaneTreeEngine.minimumLeftSidebarWidth, raw))
    }
}
