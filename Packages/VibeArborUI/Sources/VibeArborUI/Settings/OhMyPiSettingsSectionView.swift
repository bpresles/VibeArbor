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
    private let rtkFilter: any RTKOutputFiltering
    private let permissionPolicy: ACPPermissionPolicy
    private let networkAuditLog: NetworkAuditLog
    private let activeWorktreePath: String
    private let onCredentialsChanged: @Sendable () -> Void
    private let onMCPServersChanged: @Sendable () -> Void
    private let onRTKChanged: @Sendable () -> Void

    @State private var providers: [LLMProviderConfig] = []
    @State private var webSearchConfigs: [WebSearchProviderConfig] = []
    @State private var preferredWebSearchProvider: WebSearchProviderKind?
    @State private var selectedWebSearchProvider: WebSearchProviderKind = .brave
    @State private var webSearchAPIKey = ""

    @State private var rtkEnabled = true
    @State private var rtkStats: RTKStatsSnapshot?
    @State private var mcpServers: [MCPServerRecord] = []

    @State private var approvedHosts: [String] = []
    @State private var deniedHosts: [String] = []
    @State private var auditEntryCount: Int = 0
    @State private var isShowingResetAllApprovalsAlert = false

    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        preferencesStore: AppPreferencesStore,
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        webSearchStore: WebSearchConfigStore = WebSearchConfigStore(),
        mcpServerStore: MCPServerStore = MCPServerStore(),
        rtkFilter: any RTKOutputFiltering = FallbackRTKOutputFilter(),
        permissionPolicy: ACPPermissionPolicy = ACPPermissionPolicy(),
        networkAuditLog: NetworkAuditLog = NetworkAuditLog(),
        activeWorktreePath: String = "",
        onCredentialsChanged: @escaping @Sendable () -> Void = {},
        onMCPServersChanged: @escaping @Sendable () -> Void = {},
        onRTKChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.preferencesStore = preferencesStore
        self.llmProviderStore = llmProviderStore
        self.llmClient = llmClient
        self.modelCatalogService = modelCatalogService
        self.webSearchStore = webSearchStore
        self.mcpServerStore = mcpServerStore
        self.rtkFilter = rtkFilter
        self.permissionPolicy = permissionPolicy
        self.networkAuditLog = networkAuditLog
        self.activeWorktreePath = activeWorktreePath
        self.onCredentialsChanged = onCredentialsChanged
        self.onMCPServersChanged = onMCPServersChanged
        self.onRTKChanged = onRTKChanged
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
            webSearchSection
            rtkSection
            tuiAndStatuslineSection
            mcpServersSection
            permissionsAndAuditSection
            agentsAndRolesSection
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
    }

    // MARK: - AI Providers

    private var aiProvidersSection: some View {
        Section {
            NavigationLink {
                LLMProvidersView(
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
            Toggle("Enable Oh My Pi Statusline", isOn: $preferencesStore.ompStatuslineEnabled)
            Toggle("Show Thinking Blocks", isOn: $preferencesStore.ompShowThinkingBlocks)

            Stepper(
                value: Binding(
                    get: { preferencesStore.ompSessionWarnCostUSD },
                    set: { newValue in
                        preferencesStore.ompSessionWarnCostUSD = min(newValue, preferencesStore.ompSessionMaxCostUSD)
                    }
                ),
                in: 0.0...max(0.0, preferencesStore.ompSessionMaxCostUSD),
                step: 1.0
            ) {
                HStack {
                    Text("Session Warn Cost")
                    Spacer()
                    Text(preferencesStore.ompSessionWarnCostUSD, format: .currency(code: "USD"))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Stepper(
                value: $preferencesStore.ompSessionMaxCostUSD,
                in: AppSettingsSnapshot.sessionCostRange,
                step: 1.0
            ) {
                HStack {
                    Text("Session Max Cost")
                    Spacer()
                    Text(preferencesStore.ompSessionMaxCostUSD, format: .currency(code: "USD"))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("TUI, Statusline & Cost Guardrails")
        } footer: {
            Text("Warn cost is automatically kept less than or equal to Max cost ($0–$1,000). Statusline, thinking block, and cost-limit preferences are saved now and will be applied dynamically to the TUI runtime with M11 profiles & roles.")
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
        } header: {
            Text("MCP Servers (HTTP Streamable & SSE)")
        }
    }

    // MARK: - Permissions & Outbound Network Audit

    private var permissionsAndAuditSection: some View {
        Section {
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
            }
        } header: {
            Text("Permissions & Outbound Network Audit")
        }
    }

    // MARK: - Agents & Roles (M11)

    private var agentsAndRolesSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Agents & Roles (Coming in M11)")
                        .font(.subheadline.weight(.semibold))
                    Text("Custom `agents/*.md` definitions, specialized agent roles, and `contextWindow` auto-discovery will appear here in M11.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "person.3.sequence")
                    .foregroundStyle(.purple)
            }
            .padding(.vertical, 2)
        } header: {
            Text("Agents & Roles")
        }
    }

    // MARK: - Data & Actions

    private func reloadData() {
        do {
            providers = try llmProviderStore.listProviders()
            webSearchConfigs = try webSearchStore.listProviders()
            preferredWebSearchProvider = try webSearchStore.preferredProvider()
            mcpServers = try mcpServerStore.listServers()
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
        rtkEnabled = rtkFilter.isEnabled()
        rtkStats = rtkFilter.stats()
        reloadApprovals()
        auditEntryCount = networkAuditLog.count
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
        do {
            _ = try webSearchStore.saveAPIKey(webSearchAPIKey, for: selectedWebSearchProvider)
            webSearchAPIKey = ""
            statusBanner = "Saved \(selectedWebSearchProvider.displayName) API key in device-only Keychain."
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
