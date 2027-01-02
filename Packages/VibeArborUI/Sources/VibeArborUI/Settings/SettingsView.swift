import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Top-level categories displayed in the modular iPadOS Settings split view.
public enum SettingsCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case codeEditor
    case gitAndForges
    case ohMyPi
    case runtimeAndNetwork
    case subscription
    case diagnostics

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general:
            return "General & Appearance"
        case .codeEditor:
            return "Code Editor"
        case .gitAndForges:
            return "Git & Forges"
        case .ohMyPi:
            return "Oh My Pi (AI Agent)"
        case .runtimeAndNetwork:
            return "Runtime & Local Network"
        case .subscription:
            return "VibeArbor Pro"
        case .diagnostics:
            return "Diagnostics & Memory"
        }
    }

    public var systemImage: String {
        switch self {
        case .general:
            return "gear"
        case .codeEditor:
            return "chevron.left.forwardslash.chevron.right"
        case .gitAndForges:
            return "arrow.triangle.branch"
        case .ohMyPi:
            return "sparkles"
        case .runtimeAndNetwork:
            return "bolt.horizontal.fill"
        case .subscription:
            return "crown.fill"
        case .diagnostics:
            return "waveform.path.ecg"
        }
    }

    public var badgeColor: Color {
        switch self {
        case .general:
            return .gray
        case .codeEditor:
            return .indigo
        case .gitAndForges:
            return .orange
        case .ohMyPi:
            return .purple
        case .runtimeAndNetwork:
            return .blue
        case .subscription:
            return .yellow
        case .diagnostics:
            return .green
        }
    }

    public var group: String {
        switch self {
        case .general:
            return "Appearance"
        case .codeEditor, .gitAndForges, .ohMyPi, .runtimeAndNetwork:
            return "Development"
        case .subscription, .diagnostics:
            return "Account & System"
        }
    }

    public var searchKeywords: [String] {
        switch self {
        case .general:
            return [
                "theme", "dark", "light", "appearance", "screen", "awake",
                "font", "terminal", "size", "hack", "menlo", "sf mono",
                "option", "alt", "meta", "keyboard", "azerty",
            ]
        case .codeEditor:
            return [
                "editor", "code", "typography", "font", "size", "sf mono", "hack", "menlo",
                "format", "formatter", "biome", "prettier", "format on save",
                "ai", "byok", "lan", "autocomplete", "inline", "ghost",
                "completion", "sensitive", "env", "debounce", "model",
            ]
        case .gitAndForges:
            return [
                "git", "identity", "user.name", "user.email", "ssh", "key",
                "face id", "known_hosts", "tofu", "github", "gitlab", "oauth", "pat", "token",
            ]
        case .ohMyPi:
            return [
                "omp", "oh my pi", "ai", "agent", "llm", "provider", "openrouter",
                "anthropic", "openai", "gemini", "mistral", "ollama", "lan", "web search",
                "brave", "tavily", "exa", "rtk", "compression", "tokens", "statusline",
                "thinking", "cost", "budget", "mcp", "http", "sse", "permission",
                "network", "audit", "roles",
                "agents", "skills", "prompts", "agents.md", "claude.md",
                "overrides", "context", "profile", "export", "import",
                "zip", "preset", "rules", "composer", "claude code", "shape", "input",
                "yolo", "always-ask", "always-ask-cached", "approval mode", "manual", "auto", "write", "launch mode",
            ]
        case .runtimeAndNetwork:
            return [
                "bun", "cache", "purge", "dev server", "lan", "0.0.0.0",
                "pglite", "wasm", "oxc", "tailwind",
            ]
        case .subscription:
            return [
                "pro", "subscription", "trial", "lifetime", "storekit",
                "restore", "offer", "promo", "code", "paywall",
            ]
        case .diagnostics:
            return [
                "memory", "jetsam", "metrickit", "governor", "workers",
                "diagnostics", "export", "json", "license", "open source", "spike",
            ]
        }
    }

    public func matches(searchQuery: String) -> Bool {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let query = trimmed.lowercased()
        if title.lowercased().contains(query) || group.lowercased().contains(query) {
            return true
        }
        return searchKeywords.contains { $0.lowercased().contains(query) }
    }
}

public extension AppAppearanceMode {
    var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}

/// Modular iPadOS Settings view organized into a searchable `NavigationSplitView`.
public struct SettingsView: View {
    private static let groupOrder = ["Appearance", "Development", "Account & System"]

    @Environment(\.dismiss) private var dismiss

    private let providedPreferencesStore: AppPreferencesStore?
    private let sshKeyManager: SSHKeyManager
    private let knownHostsStore: KnownHostsStore
    private let forgeAccountStore: ForgeAccountStore
    private let llmProviderStore: LLMProviderStore
    private let webSearchStore: WebSearchConfigStore
    private let mcpServerStore: MCPServerStore
    private let ompConfigStore: OmpConfigurationStore
    private let githubClient: GitHubForgeClient
    private let gitlabClient: GitLabForgeClient
    private let inlineCompletionClient: BYOKInlineCompletionClient
    private let llmClient: UnifiedLLMClient
    private let modelCatalogService: ProviderModelCatalogService
    private let rtkFilter: any RTKOutputFiltering
    private let permissionPolicy: ACPPermissionPolicy
    private let networkAuditLog: NetworkAuditLog
    private let runtimeMaintenanceService: RuntimeMaintenanceService
    private let entitlementGate: EntitlementGate?
    private let memoryGovernor: MemoryGovernor?
    private let telemetryStore: MetricKitTelemetryStore?
    private let activeWorktreePath: String
    private let devServerStatus: DevServerStatus?
    private let isReadOnly: Bool
    private let onStopDevServer: (@MainActor () async -> Void)?
    private let onSuspendIdleServers: (@MainActor () async -> Void)?
    private let onOpenPaywall: (@MainActor () -> Void)?
    private let onOpenDiagnosticsSpike: (@MainActor () -> Void)?
    private let onCredentialsChanged: @Sendable () -> Void
    private let onMCPServersChanged: @Sendable () -> Void
    private let onRTKChanged: @Sendable () -> Void
    private let onOmpConfigChanged: @Sendable () -> Void
    private let onOmpAppearanceChanged: (@Sendable () -> Void)?
    private let onDismiss: @MainActor () -> Void

    @State private var fallbackPreferencesStore = AppPreferencesStore()
    @State private var selectedCategory: SettingsCategory?
    @State private var searchText = ""
    @State private var llmProvidersCount = 0
    @State private var sshKeysCount = 0
    @State private var forgeAccountsCount = 0

    public init(
        initialCategory: SettingsCategory = .general,
        preferencesStore: AppPreferencesStore? = nil,
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        knownHostsStore: KnownHostsStore = KnownHostsStore(),
        forgeAccountStore: ForgeAccountStore = ForgeAccountStore(),
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        webSearchStore: WebSearchConfigStore = WebSearchConfigStore(),
        mcpServerStore: MCPServerStore = MCPServerStore(),
        ompConfigStore: OmpConfigurationStore = OmpConfigurationStore(),
        githubClient: GitHubForgeClient = GitHubForgeClient(),
        gitlabClient: GitLabForgeClient = GitLabForgeClient(),
        inlineCompletionClient: BYOKInlineCompletionClient = BYOKInlineCompletionClient(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        rtkFilter: any RTKOutputFiltering = FallbackRTKOutputFilter(),
        permissionPolicy: ACPPermissionPolicy = ACPPermissionPolicy(),
        networkAuditLog: NetworkAuditLog = NetworkAuditLog(),
        runtimeMaintenanceService: RuntimeMaintenanceService = RuntimeMaintenanceService(),
        entitlementGate: EntitlementGate? = nil,
        memoryGovernor: MemoryGovernor? = nil,
        telemetryStore: MetricKitTelemetryStore? = nil,
        activeWorktreePath: String = "",
        devServerStatus: DevServerStatus? = nil,
        isReadOnly: Bool = false,
        onStopDevServer: (@MainActor () async -> Void)? = nil,
        onSuspendIdleServers: (@MainActor () async -> Void)? = nil,
        onOpenPaywall: (@MainActor () -> Void)? = nil,
        onOpenDiagnosticsSpike: (@MainActor () -> Void)? = nil,
        onCredentialsChanged: @escaping @Sendable () -> Void = {},
        onMCPServersChanged: @escaping @Sendable () -> Void = {},
        onRTKChanged: @escaping @Sendable () -> Void = {},
        onOmpConfigChanged: @escaping @Sendable () -> Void = {},
        onOmpAppearanceChanged: (@Sendable () -> Void)? = nil,
        onDismiss: @escaping @MainActor () -> Void = {}
    ) {
        self._selectedCategory = State(initialValue: initialCategory)
        self.providedPreferencesStore = preferencesStore
        self.sshKeyManager = sshKeyManager
        self.knownHostsStore = knownHostsStore
        self.forgeAccountStore = forgeAccountStore
        self.llmProviderStore = llmProviderStore
        self.webSearchStore = webSearchStore
        self.mcpServerStore = mcpServerStore
        self.ompConfigStore = ompConfigStore
        self.githubClient = githubClient
        self.gitlabClient = gitlabClient
        self.inlineCompletionClient = inlineCompletionClient
        self.llmClient = llmClient
        self.modelCatalogService = modelCatalogService
        self.rtkFilter = rtkFilter
        self.permissionPolicy = permissionPolicy
        self.networkAuditLog = networkAuditLog
        self.runtimeMaintenanceService = runtimeMaintenanceService
        self.entitlementGate = entitlementGate
        self.memoryGovernor = memoryGovernor
        self.telemetryStore = telemetryStore
        self.activeWorktreePath = activeWorktreePath
        self.devServerStatus = devServerStatus
        self.isReadOnly = isReadOnly
        self.onStopDevServer = onStopDevServer
        self.onSuspendIdleServers = onSuspendIdleServers
        self.onOpenPaywall = onOpenPaywall
        self.onOpenDiagnosticsSpike = onOpenDiagnosticsSpike
        self.onCredentialsChanged = onCredentialsChanged
        self.onMCPServersChanged = onMCPServersChanged
        self.onRTKChanged = onRTKChanged
        self.onOmpConfigChanged = onOmpConfigChanged
        self.onOmpAppearanceChanged = onOmpAppearanceChanged
        self.onDismiss = onDismiss
    }

    private var activePreferencesStore: AppPreferencesStore {
        providedPreferencesStore ?? fallbackPreferencesStore
    }

    private var filteredCategories: [SettingsCategory] {
        SettingsCategory.allCases.filter { $0.matches(searchQuery: searchText) }
    }

    public var body: some View {
        NavigationSplitView {
            sidebarContent
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .task {
            refreshSidebarCounts()
        }
        .onChange(of: searchText) { _, _ in
            let matches = filteredCategories
            if let current = selectedCategory {
                if !matches.contains(current), let first = matches.first {
                    selectedCategory = first
                }
            } else if let first = matches.first {
                selectedCategory = first
            }
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        List(selection: $selectedCategory) {
            if filteredCategories.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                ForEach(Self.groupOrder, id: \.self) { groupName in
                    let items = filteredCategories.filter { $0.group == groupName }
                    if !items.isEmpty {
                        Section(groupName) {
                            ForEach(items) { category in
                                sidebarRow(for: category)
                                    .tag(category)
                                    .accessibilityIdentifier(VibeArborAccessibilityID.Settings.categoryRow(id: category.rawValue))
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Settings")
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                TextField("Search Settings", text: $searchText)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled(true)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Settings.searchField)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func sidebarRow(for category: SettingsCategory) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(category.badgeColor)
                    .frame(width: 28, height: 28)

                Image(systemName: category.systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(category.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let subtitle = sidebarSubtitle(for: category) {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if let trailingBadge = sidebarTrailingBadge(for: category) {
                Text(trailingBadge)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func sidebarSubtitle(for category: SettingsCategory) -> String? {
        switch category {
        case .general:
            return "\(activePreferencesStore.appearanceMode.displayName) · \(Int(activePreferencesStore.terminalFontSize)) pt"
        case .codeEditor:
            return "\(activePreferencesStore.editorFont.displayName) · \(Int(activePreferencesStore.editorFontSize)) pt"
        case .gitAndForges:
            let total = sshKeysCount + forgeAccountsCount
            return total > 0 ? "\(sshKeysCount) keys · \(forgeAccountsCount) accounts" : "Identity · SSH · Forges"
        case .ohMyPi:
            return llmProvidersCount > 0 ? "BYOK · MCP · RTK" : "No provider configured"
        case .runtimeAndNetwork:
            if let devServerStatus, devServerStatus.running {
                return "Dev server :\(devServerStatus.port)"
            }
            return "Bun · Dev Server · PGlite"
        case .subscription:
            return "Plan & Restore"
        case .diagnostics:
            return "Memory · Diagnostics · Licenses"
        }
    }

    private func sidebarTrailingBadge(for category: SettingsCategory) -> String? {
        switch category {
        case .ohMyPi:
            return "\(llmProvidersCount)"
        case .subscription:
            return entitlementGate?.status.badgeText
        default:
            return nil
        }
    }

    // MARK: - Detail

    private var detailContent: some View {
        NavigationStack {
            Group {
                switch selectedCategory ?? .general {
                case .general:
                    GeneralSettingsSectionView(preferencesStore: activePreferencesStore)
                case .codeEditor:
                    CodeEditorSettingsSectionView(
                        preferencesStore: activePreferencesStore,
                        llmProviderStore: llmProviderStore,
                        inlineCompletionClient: inlineCompletionClient,
                        llmClient: llmClient,
                        modelCatalogService: modelCatalogService,
                        onCredentialsChanged: {
                            onCredentialsChanged()
                            Task { @MainActor in
                                refreshSidebarCounts()
                            }
                        }
                    )
                case .gitAndForges:
                    GitForgesSettingsSectionView(
                        preferencesStore: activePreferencesStore,
                        sshKeyManager: sshKeyManager,
                        knownHostsStore: knownHostsStore,
                        forgeAccountStore: forgeAccountStore,
                        githubClient: githubClient,
                        gitlabClient: gitlabClient,
                        onCredentialsChanged: {
                            onCredentialsChanged()
                            Task { @MainActor in
                                refreshSidebarCounts()
                            }
                        }
                    )
                case .ohMyPi:
                    OhMyPiSettingsSectionView(
                        preferencesStore: activePreferencesStore,
                        llmProviderStore: llmProviderStore,
                        llmClient: llmClient,
                        modelCatalogService: modelCatalogService,
                        webSearchStore: webSearchStore,
                        mcpServerStore: mcpServerStore,
                        ompConfigStore: ompConfigStore,
                        rtkFilter: rtkFilter,
                        permissionPolicy: permissionPolicy,
                        networkAuditLog: networkAuditLog,
                        activeWorktreePath: activeWorktreePath,
                        isReadOnly: isReadOnly,
                        onCredentialsChanged: {
                            onCredentialsChanged()
                            Task { @MainActor in
                                refreshSidebarCounts()
                            }
                        },
                        onMCPServersChanged: onMCPServersChanged,
                        onRTKChanged: onRTKChanged,
                        onOmpConfigChanged: onOmpConfigChanged,
                        onOmpAppearanceChanged: onOmpAppearanceChanged
                    )
                case .runtimeAndNetwork:
                    RuntimeNetworkSettingsSectionView(
                        preferencesStore: activePreferencesStore,
                        runtimeMaintenanceService: runtimeMaintenanceService,
                        devServerStatus: devServerStatus,
                        isReadOnly: isReadOnly,
                        onStopDevServer: onStopDevServer
                    )
                case .subscription:
                    SubscriptionSettingsSectionView(
                        entitlementGate: entitlementGate,
                        onOpenPaywall: onOpenPaywall
                    )
                case .diagnostics:
                    DiagnosticsSettingsSectionView(
                        memoryGovernor: memoryGovernor,
                        telemetryStore: telemetryStore,
                        rtkFilter: rtkFilter,
                        networkAuditLog: networkAuditLog,
                        runtimeMaintenanceService: runtimeMaintenanceService,
                        devServerStatus: devServerStatus,
                        isReadOnly: isReadOnly,
                        onSuspendIdleServers: onSuspendIdleServers,
                        onOpenDiagnosticsSpike: onOpenDiagnosticsSpike
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                        onDismiss()
                    }
                    .accessibilityIdentifier(VibeArborAccessibilityID.Settings.doneButton)
                }
            }
        }
        .id(selectedCategory ?? .general)
    }

    // MARK: - Helpers

    private func refreshSidebarCounts() {
        llmProvidersCount = (try? llmProviderStore.listProviders().count) ?? 0
        sshKeysCount = (try? sshKeyManager.listKeys().count) ?? 0
        forgeAccountsCount = (try? forgeAccountStore.listAccounts().count) ?? 0
    }
}
