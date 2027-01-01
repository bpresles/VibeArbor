import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Oh My Pi (AI Agent) configuration: BYOK/LAN providers, Web Search, RTK compression,
/// TUI/cost guardrails, MCP servers, permissions, and outbound network audit log.
public struct OhMyPiSettingsSectionView: View {
    @Bindable private var preferencesStore: AppPreferencesStore
    private let llmProviderStore: LLMProviderStore
    private let llmClient: UnifiedLLMClient
    private let modelCatalogService: ProviderModelCatalogService
    private let webSearchStore: WebSearchConfigStore
    private let mcpServerStore: MCPServerStore
    private let ompConfigStore: OmpConfigurationStore
    private let rtkFilter: any RTKOutputFiltering
    private let permissionPolicy: ACPPermissionPolicy
    private let networkAuditLog: NetworkAuditLog
    private let activeWorktreePath: String
    private let isReadOnly: Bool
    private enum LimitField: Hashable {
        case weekly
        case monthly
    }

    private let onCredentialsChanged: @Sendable () -> Void
    private let onMCPServersChanged: @Sendable () -> Void
    private let onRTKChanged: @Sendable () -> Void
    private let onOmpConfigChanged: @Sendable () -> Void
    private let onOmpAppearanceChanged: (@Sendable () -> Void)?

    @State private var providers: [LLMProviderConfig] = []
    @State private var webSearchConfigs: [WebSearchProviderConfig] = []
    @State private var preferredWebSearchProvider: WebSearchProviderKind?
    @State private var selectedWebSearchProvider: WebSearchProviderKind = .brave
    @State private var webSearchAPIKey = ""

    @State private var rtkEnabled = true
    @State private var rtkStats: RTKStatsSnapshot?
    @State private var mcpServers: [MCPServerRecord] = []

    @State private var ompSnapshot = OmpConfigurationSnapshot()
    @State private var approvalMode: OmpApprovalMode = .defaultMode
    @State private var lastPersistedApprovalMode: OmpApprovalMode = .defaultMode
    @State private var hasLoadedApprovalMode = false
    @State private var appearance = OmpTUIAppearanceConfig()
    @State private var weeklyLimitText = ""
    @State private var monthlyLimitText = ""
    @FocusState private var focusedLimitField: LimitField?

    @State private var approvedHosts: [String] = []
    @State private var deniedHosts: [String] = []
    @State private var auditEntryCount: Int = 0
    @State private var isShowingResetAllApprovalsAlert = false

    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var pendingWebSearchConsentRequest: CloudAIConsentRequest?
    @State private var pendingWebSearchConsentKind: WebSearchProviderKind?

    public init(
        preferencesStore: AppPreferencesStore,
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        webSearchStore: WebSearchConfigStore = WebSearchConfigStore(),
        mcpServerStore: MCPServerStore = MCPServerStore(),
        ompConfigStore: OmpConfigurationStore = OmpConfigurationStore(),
        rtkFilter: any RTKOutputFiltering = FallbackRTKOutputFilter(),
        permissionPolicy: ACPPermissionPolicy = ACPPermissionPolicy(),
        networkAuditLog: NetworkAuditLog = NetworkAuditLog(),
        activeWorktreePath: String = "",
        isReadOnly: Bool = false,
        onCredentialsChanged: @escaping @Sendable () -> Void = {},
        onMCPServersChanged: @escaping @Sendable () -> Void = {},
        onRTKChanged: @escaping @Sendable () -> Void = {},
        onOmpConfigChanged: @escaping @Sendable () -> Void = {},
        onOmpAppearanceChanged: (@Sendable () -> Void)? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.llmProviderStore = llmProviderStore
        self.llmClient = llmClient
        self.modelCatalogService = modelCatalogService
        self.webSearchStore = webSearchStore
        self.mcpServerStore = mcpServerStore
        self.ompConfigStore = ompConfigStore
        self.rtkFilter = rtkFilter
        self.permissionPolicy = permissionPolicy
        self.networkAuditLog = networkAuditLog
        self.activeWorktreePath = activeWorktreePath
        self.isReadOnly = isReadOnly
        self.onCredentialsChanged = onCredentialsChanged
        self.onMCPServersChanged = onMCPServersChanged
        self.onRTKChanged = onRTKChanged
        self.onOmpConfigChanged = onOmpConfigChanged
        self.onOmpAppearanceChanged = onOmpAppearanceChanged
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            if let errorBanner {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            aiProvidersSection
            customizationSection
            webSearchSection
            thirdPartyAIDataSharingSection
            rtkSection
            tuiAndStatuslineSection
            mcpServersSection
            permissionsAndAuditSection
        }
        .navigationTitle("Oh My Pi (AI Agent)")
        .task {
            reloadData()
        }
        .alert("Reset All Worktree Approvals?", isPresented: $isShowingResetAllApprovalsAlert) {
            Button("Reset All", role: .destructive) {
                resetAllWorktreeApprovals()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clears all tool and outbound host approvals across every worktree. Future sensitive actions will prompt again.")
        }
        .sheet(item: $pendingWebSearchConsentRequest, onDismiss: {
            pendingWebSearchConsentKind = nil
        }) { request in
            CloudAIDataConsentSheet(
                request: request,
                onAllow: {
                    preferencesStore.grantCloudAIConsent(forHost: request.host)
                    let kind = pendingWebSearchConsentKind ?? selectedWebSearchProvider
                    pendingWebSearchConsentRequest = nil
                    pendingWebSearchConsentKind = nil
                    performSaveWebSearchKey(for: kind)
                },
                onCancel: {
                    pendingWebSearchConsentRequest = nil
                    pendingWebSearchConsentKind = nil
                }
            )
            .presentationSizing(.form)
        }
    }

    // MARK: - AI Providers

    private var aiProvidersSection: some View {
        Section {
            NavigationLink {
                LLMProvidersView(
                    preferencesStore: preferencesStore,
                    providerStore: llmProviderStore,
                    llmClient: llmClient,
                    modelCatalogService: modelCatalogService,
                    onProvidersChanged: {
                        onCredentialsChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("AI Providers (BYOK / LAN)", systemImage: "cpu")
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(providers.count)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                        if let primary = providers.first {
                            Text("#1 \(primary.displayName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Not configured")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.llmProvidersLink)
        } header: {
            Text("Agent Models (Cloud BYOK & Tailscale / LAN)")
        }
    }

    // MARK: - Web Search (BYOK)

    private var webSearchSection: some View {
        Section {
            if webSearchConfigs.isEmpty {
                Text("Optional BYOK keys (Brave, Tavily, or Exa) are stored strictly in device-only Keychain and never enter JavaScript memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(webSearchConfigs) { config in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(config.kind.displayName)
                                    .font(.headline)
                                if preferredWebSearchProvider == config.kind {
                                    Text("Default")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                                }
                            }
                            Text(config.kind.endpointURL.host ?? config.kind.rawValue)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if preferredWebSearchProvider != config.kind {
                            Button("Set Default") {
                                setPreferredWebSearchProvider(config.kind)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button(role: .destructive) {
                            deleteWebSearchProvider(config.kind)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Picker("Provider", selection: $selectedWebSearchProvider) {
                    ForEach(WebSearchProviderKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                SecureField(
                    "\(selectedWebSearchProvider.displayName) API Key (\(selectedWebSearchProvider.apiKeyPlaceholder))",
                    text: $webSearchAPIKey
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

                Button {
                    saveWebSearchKey()
                } label: {
                    Label("Save \(selectedWebSearchProvider.displayName) Key", systemImage: "magnifyingglass.circle.fill")
                }
                .buttonStyle(.bordered)
                .disabled(webSearchAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Web Search (BYOK)")
        }
    }

    // MARK: - Third-Party AI Data Sharing

    private var thirdPartyAIDataSharingSection: some View {
        Section {
            if preferencesStore.consentedCloudAIHosts.isEmpty {
                Text("No cloud AI services authorized")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(preferencesStore.consentedCloudAIHosts, id: \.self) { host in
                    Label(host, systemImage: "checkmark.shield")
                        .font(.subheadline.monospaced())
                }
            }

            Button(role: .destructive) {
                preferencesStore.revokeAllCloudAIConsent()
                statusBanner = "Revoked all cloud AI data sharing permissions."
            } label: {
                Label("Revoke All Cloud AI Consent", systemImage: "hand.raised.slash")
            }
            .disabled(preferencesStore.consentedCloudAIHosts.isEmpty)
        } header: {
            Text("Third-Party AI Data Sharing")
        } footer: {
            Text("Prompts, code snippets, file context, and search queries are transmitted directly from your iPad to the third-party services you authorize using your own API keys. VibeArbor operates no servers and collects zero telemetry. Local LAN endpoints never send data to cloud services.")
        }
    }

    // MARK: - Token Optimization (RTK)

    private var rtkSection: some View {
        Section {
            Toggle(
                "Enable RTK Compression",
                isOn: Binding(
                    get: { rtkEnabled },
                    set: { newValue in
                        rtkEnabled = newValue
                        rtkFilter.setEnabled(newValue)
                        RTKPreferences.setEnabled(newValue)
                        rtkStats = rtkFilter.stats()
                        onRTKChanged()
                    }
                )
            )
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.rtkToggle)

            if let snapshot = rtkStats {
                LabeledContent("Commands Filtered") {
                    Text("\(snapshot.commandsFiltered)")
                        .font(.subheadline.monospacedDigit())
                }
                LabeledContent("Estimated Tokens Saved") {
                    Text("\(snapshot.estimatedTokensSaved)")
                        .font(.subheadline.monospacedDigit())
                }
                LabeledContent("Compression Savings") {
                    Text(String(format: "%.1f%%", snapshot.savingsPercent))
                        .font(.subheadline.monospacedDigit())
                }

                let sortedCategories = snapshot.categories.sorted { $0.key < $1.key }
                if !sortedCategories.isEmpty {
                    ForEach(sortedCategories, id: \.key) { category, catStats in
                        HStack {
                            Text(category.capitalized)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text("\(catStats.commands) cmds · \(catStats.estimatedTokensSaved) tok · \(String(format: "%.1f%%", catStats.savingsPercent))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Button {
                rtkStats = rtkFilter.stats()
            } label: {
                Label("Refresh RTK Statistics", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        } header: {
            Text("Token Optimization (RTK)")
        } footer: {
            Text("RTK strips ANSI escapes, collapses repeated output lines, and caps oversized logs before LLM consumption. Statistics reflect the current runtime session.")
        }
    }

    // MARK: - TUI & Statusline

    private var tuiAndStatuslineSection: some View {
        Section {
            Picker(
                "Statusline Preset",
                selection: Binding(
                    get: { appearance.statuslinePreset },
                    set: { newPreset in
                        appearance.statuslinePreset = newPreset
                        preferencesStore.ompStatuslineEnabled = (newPreset != .hidden)
                        persistAppearanceAndNotify()
                    }
                )
            ) {
                ForEach(OmpStatuslinePreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.statuslineToggle)

            Text(appearance.statuslinePreset.shortDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            if appearance.statuslinePreset == .pastelOpenRouter {
                HStack(spacing: 8) {
                    Text("Weekly Limit (USD)")
                    Spacer()
                    TextField("Auto (OpenRouter key)", text: $weeklyLimitText)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 180)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedLimitField, equals: .weekly)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .onSubmit {
                            commitValidOpenRouterLimits()
                        }
                }
                if !weeklyLimitValidation.valid {
                    Text("Weekly limit must be a positive number (or empty to use live OpenRouter key limits).")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 8) {
                    Text("Monthly Limit (USD)")
                    Spacer()
                    TextField("Auto (OpenRouter key)", text: $monthlyLimitText)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 180)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedLimitField, equals: .monthly)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .onSubmit {
                            commitValidOpenRouterLimits()
                        }
                }
                if !monthlyLimitValidation.valid {
                    Text("Monthly limit must be a positive number (or empty to use live OpenRouter key limits).")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    focusedLimitField = nil
                    commitValidOpenRouterLimits()
                } label: {
                    Label("Apply OpenRouter Limits", systemImage: "checkmark.circle")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!hasPendingValidLimitChanges)
                .onChange(of: focusedLimitField) { oldField, newField in
                    if oldField != nil, oldField != newField {
                        commitValidOpenRouterLimits()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker(
                    "Composer Shape",
                    selection: Binding(
                        get: { appearance.composerShape },
                        set: { newShape in
                            appearance.composerShape = newShape
                            persistAppearanceAndNotify()
                        }
                    )
                ) {
                    ForEach(OmpComposerShape.allCases) { shape in
                        Text(shape.displayName).tag(shape)
                    }
                }
                Text("\(appearance.composerShape.subtitle). Also configurable in the OMP TUI via /settings → Appearance → Composer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker(
                "Symbol Preset",
                selection: Binding(
                    get: { appearance.symbolPreset },
                    set: { newPreset in
                        appearance.symbolPreset = newPreset
                        persistAppearanceAndNotify()
                    }
                )
            ) {
                ForEach(OmpSymbolPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }

            Picker(
                "Dark Theme",
                selection: Binding(
                    get: { appearance.darkTheme },
                    set: { newTheme in
                        appearance.darkTheme = newTheme
                        persistAppearanceAndNotify()
                    }
                )
            ) {
                ForEach(darkThemeOptions, id: \.self) { themeID in
                    Text(Self.themeDisplayName(themeID)).tag(themeID)
                }
            }

            Picker(
                "Light Theme",
                selection: Binding(
                    get: { appearance.lightTheme },
                    set: { newTheme in
                        appearance.lightTheme = newTheme
                        persistAppearanceAndNotify()
                    }
                )
            ) {
                ForEach(lightThemeOptions, id: \.self) { themeID in
                    Text(Self.themeDisplayName(themeID)).tag(themeID)
                }
            }

            Toggle(
                "Show Thinking Blocks",
                isOn: Binding(
                    get: { preferencesStore.ompShowThinkingBlocks },
                    set: { show in
                        preferencesStore.ompShowThinkingBlocks = show
                        appearance.hideThinkingBlock = !show
                        persistAppearanceAndNotify()
                    }
                )
            )
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.thinkingBlocksToggle)

            Stepper(
                value: Binding(
                    get: { preferencesStore.ompSessionWarnCostUSD },
                    set: { newValue in
                        let clamped = preferencesStore.ompSessionMaxCostUSD > 0
                            ? min(newValue, preferencesStore.ompSessionMaxCostUSD)
                            : newValue
                        preferencesStore.ompSessionWarnCostUSD = clamped
                        appearance.sessionWarnCostUSD = clamped > 0 ? clamped : nil
                        persistAppearanceAndNotify()
                    }
                ),
                in: 0.0...(preferencesStore.ompSessionMaxCostUSD > 0
                    ? preferencesStore.ompSessionMaxCostUSD
                    : AppSettingsSnapshot.sessionCostRange.upperBound),
                step: 1.0
            ) {
                HStack {
                    Text("Session Warn Cost")
                    Spacer()
                    if preferencesStore.ompSessionWarnCostUSD <= 0 {
                        Text("$0 (Unlimited)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(preferencesStore.ompSessionWarnCostUSD, format: .currency(code: "USD"))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Stepper(
                value: Binding(
                    get: { preferencesStore.ompSessionMaxCostUSD },
                    set: { newValue in
                        preferencesStore.ompSessionMaxCostUSD = newValue
                        let warn = preferencesStore.ompSessionWarnCostUSD
                        appearance.sessionMaxCostUSD = newValue > 0 ? newValue : nil
                        appearance.sessionWarnCostUSD = warn > 0 ? warn : nil
                        persistAppearanceAndNotify()
                    }
                ),
                in: AppSettingsSnapshot.sessionCostRange,
                step: 1.0
            ) {
                HStack {
                    Text("Session Max Cost")
                    Spacer()
                    if preferencesStore.ompSessionMaxCostUSD <= 0 {
                        Text("$0 (Unlimited)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(preferencesStore.ompSessionMaxCostUSD, format: .currency(code: "USD"))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("TUI, Statusline & Cost Guardrails")
        } footer: {
            Text("Cost caps of $0 mean unlimited (no cap). Leave OpenRouter Weekly/Monthly limits empty to use live OpenRouter API key limits only. Changes apply live to the Oh My Pi TUI runtime.")
        }
    }

    // MARK: - MCP Servers

    private var mcpServersSection: some View {
        Section {
            let enabledCount = mcpServers.filter(\.enabled).count
            NavigationLink {
                MCPServersSettingsView(
                    mcpServerStore: mcpServerStore,
                    onMCPServersChanged: {
                        onMCPServersChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("MCP Servers (HTTP & SSE)", systemImage: "server.rack")
                    Spacer()
                    Text("\(enabledCount)/\(mcpServers.count) enabled")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.mcpServersLink)
        } header: {
            Text("MCP Servers (HTTP Streamable & SSE)")
        }
    }

    // MARK: - Permissions & Outbound Network Audit

    private var permissionsAndAuditSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Default Launch & Approval Mode", selection: $approvalMode) {
                    ForEach(OmpApprovalMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.approvalModePicker)
                .onChange(of: approvalMode) { _, newValue in
                    guard hasLoadedApprovalMode, newValue != lastPersistedApprovalMode else {
                        return
                    }
                    saveApprovalMode(newValue)
                }

                Text(approvalMode.shortDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Launch command: \(approvalMode.launchCommandLine)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Settings.approvalModeLaunchCommand)

                Text("Precedence: Deny > Sensitive Files > Ask > Allow > Default Mode. Override per Terminal launch with `omp --yolo` or `omp --approval-mode <mode>`.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            if activeWorktreePath.isEmpty {
                Text("Open a workspace worktree to inspect per-worktree approved or denied outbound hosts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Active Worktree") {
                    Text(URL(fileURLWithPath: activeWorktreePath).lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                if approvedHosts.isEmpty && deniedHosts.isEmpty {
                    Text("No outbound host approvals or denials recorded for this worktree.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if !approvedHosts.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Approved Hosts")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(approvedHosts, id: \.self) { host in
                                Label(host, systemImage: "checkmark.shield")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    if !deniedHosts.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Denied Hosts")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(deniedHosts, id: \.self) { host in
                                Label(host, systemImage: "xmark.shield")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }

                Button("Clear Network Approvals") {
                    permissionPolicy.clearNetworkApprovals(forWorktree: activeWorktreePath)
                    statusBanner = "Cleared outbound host approvals for active worktree."
                    reloadApprovals()
                }
            }

            Button(role: .destructive) {
                isShowingResetAllApprovalsAlert = true
            } label: {
                Label("Reset All Worktree Approvals", systemImage: "shield.slash")
            }

            NavigationLink {
                OmpApprovalRulesView(
                    ompConfigStore: ompConfigStore,
                    onChanged: {
                        onOmpConfigChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("Fine-Grained Approval Rules", systemImage: "checklist")
                    Spacer()
                    let enabledRuleCount = ompSnapshot.approvalRules.filter(\.enabled).count
                    Text("\(enabledRuleCount) enabled")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.approvalRulesLink)

            NavigationLink {
                NetworkAuditLogView(networkAuditLog: networkAuditLog) {
                    auditEntryCount = networkAuditLog.count
                }
            } label: {
                HStack {
                    Label("Outbound Network Audit Log", systemImage: "list.bullet.rectangle")
                    Spacer()
                    Text("\(auditEntryCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Text("Permissions & Outbound Network Audit")
        }
    }

    // MARK: - Customization (Agents, Roles & Templates)

    private var customizationSection: some View {
        Section {
            NavigationLink {
                OmpModelRolesView(
                    ompConfigStore: ompConfigStore,
                    llmProviderStore: llmProviderStore,
                    modelCatalogService: modelCatalogService,
                    onChanged: {
                        onOmpConfigChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("Model Roles & Metadata Overrides", systemImage: "slider.horizontal.3")
                    Spacer()
                    Text("\(ompSnapshot.modelRoles.count) roles · \(ompSnapshot.modelOverrides.count) overrides")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.modelRolesLink)

            NavigationLink {
                OmpAgentsEditorView(
                    ompConfigStore: ompConfigStore,
                    llmProviderStore: llmProviderStore,
                    modelCatalogService: modelCatalogService,
                    onChanged: {
                        onOmpConfigChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("Custom Agents (agents/*.md)", systemImage: "person.3.sequence")
                    Spacer()
                    Text("\(ompSnapshot.agents.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }

            NavigationLink {
                OmpSkillsPromptsView(
                    ompConfigStore: ompConfigStore,
                    onChanged: {
                        onOmpConfigChanged()
                        Task { @MainActor in
                            reloadData()
                        }
                    }
                )
            } label: {
                HStack {
                    Label("Skills & Prompt Templates", systemImage: "sparkles.rectangle.stack")
                    Spacer()
                    Text("\(ompSnapshot.skills.count + ompSnapshot.prompts.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }

            NavigationLink {
                WorkspaceAgentsDocView(
                    activeWorktreePath: activeWorktreePath,
                    isReadOnly: isReadOnly,
                    onChanged: onOmpConfigChanged
                )
            } label: {
                Label("Repository AGENTS.md / CLAUDE.md", systemImage: "doc.text")
                    .frame(minHeight: 44)
            }

            NavigationLink {
                OmpProfileTransferView(
                    ompConfigStore: ompConfigStore,
                    isReadOnly: isReadOnly,
                    onChanged: {
                        Task { @MainActor in
                            syncPreferencesFromImportedProfile()
                            onOmpConfigChanged()
                            reloadData()
                        }
                    }
                )
            } label: {
                Label("Profile Backup & Transfer (Mac ↔ iPad)", systemImage: "arrow.up.arrow.down.circle")
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Customization (Agents, Roles & Templates)")
        } footer: {
            Text("Stored in <ompConfigRoot>/agent/ without API keys and synchronized live with Oh My Pi.")
        }
    }

    // MARK: - Data & Actions

    private var weeklyLimitValidation: (valid: Bool, value: Double?) {
        Self.parseOptionalPositiveLimit(weeklyLimitText)
    }

    private var monthlyLimitValidation: (valid: Bool, value: Double?) {
        Self.parseOptionalPositiveLimit(monthlyLimitText)
    }

    private var hasPendingValidLimitChanges: Bool {
        let weeklyChanged = weeklyLimitValidation.valid
            && appearance.openRouterWeeklyLimitUSD != weeklyLimitValidation.value
        let monthlyChanged = monthlyLimitValidation.valid
            && appearance.openRouterMonthlyLimitUSD != monthlyLimitValidation.value
        return weeklyChanged || monthlyChanged
    }

    private var darkThemeOptions: [String] {
        var options = ["titanium", "dark"]
        let current = appearance.darkTheme.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private var lightThemeOptions: [String] {
        var options = ["light"]
        let current = appearance.lightTheme.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private static func themeDisplayName(_ themeID: String) -> String {
        switch themeID {
        case "titanium": return "Titanium"
        case "dark": return "Dark"
        case "light": return "Light"
        default: return themeID
        }
    }

    private func reloadData() {
        do {
            providers = try llmProviderStore.listProviders()
            webSearchConfigs = try webSearchStore.listProviders()
            preferredWebSearchProvider = try webSearchStore.preferredProvider()
            mcpServers = try mcpServerStore.listServers()
            ompSnapshot = try ompConfigStore.loadSnapshot()
            let loadedMode = ompSnapshot.approvalMode
            lastPersistedApprovalMode = loadedMode
            approvalMode = loadedMode
            hasLoadedApprovalMode = true
            var loadedAppearance = ompSnapshot.appearance
            if !preferencesStore.ompStatuslineEnabled {
                loadedAppearance.statuslinePreset = .hidden
            }
            if (try? ompConfigStore.loadRawConfigFiles()["config.yml"]) != nil {
                let showThinking = !loadedAppearance.hideThinkingBlock
                if preferencesStore.ompShowThinkingBlocks != showThinking {
                    preferencesStore.ompShowThinkingBlocks = showThinking
                }
                let maxCost = AppSettingsSnapshot.clampSessionCostUSD(max(0, loadedAppearance.sessionMaxCostUSD ?? 0), fallback: 0)
                let rawWarn = AppSettingsSnapshot.clampSessionCostUSD(max(0, loadedAppearance.sessionWarnCostUSD ?? 0), fallback: 0)
                let clampedWarn = maxCost > 0 ? min(rawWarn, maxCost) : rawWarn
                if preferencesStore.ompSessionMaxCostUSD != maxCost {
                    preferencesStore.ompSessionMaxCostUSD = maxCost
                }
                if preferencesStore.ompSessionWarnCostUSD != clampedWarn {
                    preferencesStore.ompSessionWarnCostUSD = clampedWarn
                }
            }
            appearance = loadedAppearance
            weeklyLimitText = loadedAppearance.openRouterWeeklyLimitUSD.map { Self.formatLimit($0) } ?? ""
            monthlyLimitText = loadedAppearance.openRouterMonthlyLimitUSD.map { Self.formatLimit($0) } ?? ""
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
        rtkEnabled = rtkFilter.isEnabled()
        rtkStats = rtkFilter.stats()
        reloadApprovals()
        auditEntryCount = networkAuditLog.count
    }

    private func syncPreferencesFromImportedProfile() {
        guard let importedAppearance = try? ompConfigStore.loadSnapshot().appearance else {
            return
        }
        preferencesStore.ompStatuslineEnabled = (importedAppearance.statuslinePreset != .hidden)
        preferencesStore.ompShowThinkingBlocks = !importedAppearance.hideThinkingBlock
        let maxCost = AppSettingsSnapshot.clampSessionCostUSD(max(0, importedAppearance.sessionMaxCostUSD ?? 0), fallback: 0)
        let rawWarn = AppSettingsSnapshot.clampSessionCostUSD(max(0, importedAppearance.sessionWarnCostUSD ?? 0), fallback: 0)
        preferencesStore.ompSessionMaxCostUSD = maxCost
        preferencesStore.ompSessionWarnCostUSD = maxCost > 0 ? min(rawWarn, maxCost) : rawWarn
    }

    private func saveApprovalMode(_ newMode: OmpApprovalMode) {
        errorBanner = nil
        do {
            try ompConfigStore.saveApprovalMode(newMode)
            lastPersistedApprovalMode = newMode
            permissionPolicy.setApprovalMode(newMode)
            permissionPolicy.setSessionApprovalModeOverride(nil)
            onOmpConfigChanged()
            statusBanner = "Default approval mode set to \(newMode.displayName) (\(newMode.launchCommandLine))."
        } catch {
            errorBanner = error.localizedDescription
            approvalMode = lastPersistedApprovalMode
        }
    }

    private func persistAppearanceAndNotify() {
        errorBanner = nil
        do {
            try ompConfigStore.saveAppearance(appearance)
            (onOmpAppearanceChanged ?? onOmpConfigChanged)()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func commitValidOpenRouterLimits() {
        let weeklyCheck = weeklyLimitValidation
        let monthlyCheck = monthlyLimitValidation
        var didChange = false

        if weeklyCheck.valid, appearance.openRouterWeeklyLimitUSD != weeklyCheck.value {
            appearance.openRouterWeeklyLimitUSD = weeklyCheck.value
            didChange = true
        }
        if monthlyCheck.valid, appearance.openRouterMonthlyLimitUSD != monthlyCheck.value {
            appearance.openRouterMonthlyLimitUSD = monthlyCheck.value
            didChange = true
        }

        if didChange {
            persistAppearanceAndNotify()
        }
    }

    private static func parseOptionalPositiveLimit(_ raw: String) -> (valid: Bool, value: Double?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (true, nil)
        }
        guard let value = Double(trimmed), value.isFinite, value > 0 else {
            return (false, nil)
        }
        return (true, value)
    }

    private static func formatLimit(_ value: Double) -> String {
        if value.rounded() == value {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }

    private func reloadApprovals() {
        guard !activeWorktreePath.isEmpty else {
            approvedHosts = []
            deniedHosts = []
            return
        }
        approvedHosts = permissionPolicy.approvedHosts(forWorktree: activeWorktreePath)
        deniedHosts = permissionPolicy.deniedHosts(forWorktree: activeWorktreePath)
    }

    private func resetAllWorktreeApprovals() {
        permissionPolicy.resetApprovals(forWorktree: nil)
        reloadApprovals()
        statusBanner = "Reset all worktree tool and host approvals."
    }

    private func saveWebSearchKey() {
        errorBanner = nil
        statusBanner = nil
        let trimmed = webSearchAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        let kind = selectedWebSearchProvider
        let rawEndpoint = kind.endpointURL.absoluteString
        let host = AppPreferencesStore.normalizedConsentHost(from: rawEndpoint)
            ?? kind.endpointURL.host?.lowercased()
            ?? kind.rawValue
        if !preferencesStore.hasCloudAIConsent(forHost: host) {
            pendingWebSearchConsentKind = kind
            pendingWebSearchConsentRequest = CloudAIConsentRequest(
                providerName: kind.displayName,
                host: host,
                featureDescription: "Third-Party Web Search",
                dataSummary: "Your search queries will be sent directly from your iPad to \(kind.displayName) when the AI agent performs web searches."
            )
            return
        }
        performSaveWebSearchKey(for: kind)
    }

    private func performSaveWebSearchKey(for kind: WebSearchProviderKind) {
        errorBanner = nil
        do {
            _ = try webSearchStore.saveAPIKey(webSearchAPIKey, for: kind)
            webSearchAPIKey = ""
            statusBanner = "Saved \(kind.displayName) API key in device-only Keychain."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func setPreferredWebSearchProvider(_ kind: WebSearchProviderKind) {
        errorBanner = nil
        do {
            try webSearchStore.setPreferredProvider(kind)
            statusBanner = "Default web search provider set to \(kind.displayName)."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteWebSearchProvider(_ kind: WebSearchProviderKind) {
        errorBanner = nil
        do {
            try webSearchStore.deleteProvider(kind)
            statusBanner = "Removed \(kind.displayName) API key."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }
}

/// Displays the bounded ring buffer of sanitized outbound network requests (`web_fetch` & `curl`).
public struct NetworkAuditLogView: View {
    private let networkAuditLog: NetworkAuditLog
    private let onChanged: @MainActor () -> Void

    @State private var entries: [NetworkAuditEntry] = []

    public init(
        networkAuditLog: NetworkAuditLog,
        onChanged: @escaping @MainActor () -> Void = {}
    ) {
        self.networkAuditLog = networkAuditLog
        self.onChanged = onChanged
    }

    public var body: some View {
        List {
            if entries.isEmpty {
                ContentUnavailableView(
                    "No Outbound Network Entries",
                    systemImage: "network.slash",
                    description: Text("Recent `web_fetch` and `curl` requests (up to \(networkAuditLog.maxEntries) entries) appear here with query strings and credentials stripped.")
                )
            } else {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            decisionBadge(for: entry.decision)
                            Text("\(entry.tool) · \(entry.method)")
                                .font(.caption.weight(.semibold).monospaced())
                            Spacer()
                            if let status = entry.httpStatus {
                                Text("HTTP \(status)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(entry.sanitizedURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .textSelection(.enabled)

                        HStack(spacing: 12) {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(max(0, entry.bytesReceived)), countStyle: .file))
                            Text("\(entry.durationMs) ms")
                            Spacer()
                            Text(entry.timestamp, style: .time)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                        if let errorSummary = entry.errorSummary, !errorSummary.isEmpty {
                            Text(errorSummary)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("Network Audit Log")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Clear", role: .destructive) {
                    networkAuditLog.clear()
                    entries = []
                    onChanged()
                }
                .disabled(entries.isEmpty)
            }
        }
        .task {
            entries = Array(networkAuditLog.entries().reversed())
        }
    }

    private func decisionBadge(for decision: NetworkAuditDecision) -> some View {
        let label: String
        let tint: Color
        switch decision {
        case .approved:
            label = "Approved"
            tint = .green
        case .denied:
            label = "Denied"
            tint = .orange
        case .blockedSSRF:
            label = "SSRF Blocked"
            tint = .red
        }
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}
