import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Native iPadOS Settings view managing Keychain-backed SSH keys, GitHub (Device Flow + PAT), and GitLab accounts.
public struct SettingsView: View {
    private enum SettingsDestination: Hashable {
        case llmProviders
    }

    @Environment(\.openURL) private var openURL

    private let sshKeyManager: SSHKeyManager
    private let forgeAccountStore: ForgeAccountStore
    private let llmProviderStore: LLMProviderStore
    private let webSearchStore: WebSearchConfigStore
    private let githubClient: GitHubForgeClient
    private let gitlabClient: GitLabForgeClient
    private let llmClient: UnifiedLLMClient
    private let onCredentialsChanged: @Sendable () -> Void

    @State private var navigationPath: [SettingsDestination] = []
    @State private var sshKeys: [SSHKeyMetadata] = []
    @State private var accounts: [ForgeAccount] = []
    @State private var llmProvidersCount: Int = 0
    @State private var webSearchConfigs: [WebSearchProviderConfig] = []
    @State private var preferredWebSearchProvider: WebSearchProviderKind?
    @State private var selectedWebSearchProvider: WebSearchProviderKind = .brave
    @State private var webSearchAPIKey = ""
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    // SSH Key creation form
    @State private var newKeyLabel = ""
    @State private var newKeyAlgorithm: SSHKeyAlgorithm = .ed25519
    @State private var newKeyRequireBiometrics = true
    @State private var copiedKeyID: UUID?

    // GitHub Device Flow & PAT
    @State private var githubClientID = ""
    @State private var activeDeviceCode: GitHubDeviceCodeResponse?
    @State private var isPollingDeviceFlow = false
    @State private var devicePollingTask: Task<Void, Never>?
    @State private var githubPAT = ""
    @State private var isSavingGitHubPAT = false

    // GitLab PAT
    @State private var gitlabHostURL = GitLabForgeClient.defaultHostURL
    @State private var gitlabAllowLANHTTP = false
    @State private var gitlabPAT = ""
    @State private var isSavingGitLabPAT = false

    public init(
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        forgeAccountStore: ForgeAccountStore = ForgeAccountStore(),
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        webSearchStore: WebSearchConfigStore = WebSearchConfigStore(),
        githubClient: GitHubForgeClient = GitHubForgeClient(),
        gitlabClient: GitLabForgeClient = GitLabForgeClient(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        onCredentialsChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.sshKeyManager = sshKeyManager
        self.forgeAccountStore = forgeAccountStore
        self.llmProviderStore = llmProviderStore
        self.webSearchStore = webSearchStore
        self.githubClient = githubClient
        self.gitlabClient = gitlabClient
        self.llmClient = llmClient
        self.onCredentialsChanged = onCredentialsChanged
    }

    public var body: some View {
        NavigationStack(path: $navigationPath) {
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
                sshKeysSection
                githubSection
                gitlabSection
            }
            .navigationTitle("Settings")
            .navigationDestination(for: SettingsDestination.self) { destination in
                switch destination {
                case .llmProviders:
                    LLMProvidersView(
                        providerStore: llmProviderStore,
                        llmClient: llmClient,
                        onProvidersChanged: {
                            onCredentialsChanged()
                            Task { @MainActor in
                                reloadData()
                            }
                        }
                    )
                }
            }
            .task {
                reloadData()
            }
            .onDisappear {
                devicePollingTask?.cancel()
                devicePollingTask = nil
            }
        }
    }

    // MARK: - AI Providers

    private var aiProvidersSection: some View {
        Section {
            NavigationLink(value: SettingsDestination.llmProviders) {
                HStack {
                    Label("AI Providers (BYOK / LAN)", systemImage: "cpu")
                    Spacer()
                    Text("\(llmProvidersCount)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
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
                Text("Optional BYOK keys (Brave, Tavily, or Exa) are stored strictly in device-only Keychain and never enter JavaScript memory. You can also connect a remote HTTP/SSE MCP search server.")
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

                SecureField("\(selectedWebSearchProvider.displayName) API Key (\(selectedWebSearchProvider.apiKeyPlaceholder))", text: $webSearchAPIKey)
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

    // MARK: - SSH Keys

    private var sshKeysSection: some View {
        Section {
            if sshKeys.isEmpty {
                Text("No SSH keys generated yet. Private keys are stored strictly in the device-only Keychain (never synced to iCloud and never written to disk).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(sshKeys) { key in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(key.label)
                                .font(.headline)
                            Spacer()
                            Text(key.algorithm == .ed25519 ? "Ed25519" : "ECDSA P-256")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                            if key.requireBiometrics {
                                Image(systemName: "faceid")
                                    .foregroundStyle(.secondary)
                                    .help("Biometric access control enabled")
                            }
                        }

                        Text(key.fingerprintSHA256)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)

                        HStack {
                            Button {
                                copyToClipboard(key.publicKeyOpenSSH)
                                copiedKeyID = key.id
                                statusBanner = "Copied public key for '\(key.label)'."
                            } label: {
                                Label(
                                    copiedKeyID == key.id ? "Copied" : "Copy Public Key",
                                    systemImage: copiedKeyID == key.id ? "checkmark" : "doc.on.doc"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()

                            Button(role: .destructive) {
                                deleteSSHKey(key)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Generate New Keypair")
                    .font(.subheadline.weight(.semibold))

                TextField("Key Label (e.g. iPad Pro M4)", text: $newKeyLabel)
                    .textFieldStyle(.roundedBorder)

                Picker("Algorithm", selection: $newKeyAlgorithm) {
                    Text("Ed25519 (Recommended)").tag(SSHKeyAlgorithm.ed25519)
                    Text("ECDSA P-256").tag(SSHKeyAlgorithm.ecdsaP256)
                }
                .pickerStyle(.segmented)

                Toggle("Gate Private Key with Face ID / Biometrics", isOn: $newKeyRequireBiometrics)

                Button {
                    generateSSHKey()
                } label: {
                    Label("Generate SSH Key", systemImage: "key.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(newKeyLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.vertical, 4)
        } header: {
            Text("SSH Keys (Keychain ThisDeviceOnly)")
        }
    }

    // MARK: - GitHub

    private var githubAccounts: [ForgeAccount] {
        accounts.filter { $0.kind == .github }
    }

    private var githubSection: some View {
        Section {
            ForEach(githubAccounts) { account in
                AccountRow(account: account) {
                    deleteAccount(account)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("GitHub OAuth Device Flow")
                    .font(.subheadline.weight(.semibold))

                TextField("GitHub OAuth App Client ID", text: $githubClientID)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()

                if let device = activeDeviceCode {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Enter this 8-character code in GitHub:")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack {
                            Text(device.userCode)
                                .font(.title2.monospaced().bold())
                                .textSelection(.enabled)
                            Spacer()
                            Button("Copy Code") {
                                copyToClipboard(device.userCode)
                            }
                            .buttonStyle(.bordered)
                        }

                        HStack(spacing: 10) {
                            Button {
                                if let url = URL(string: device.verificationURI) {
                                    openURL(url)
                                }
                            } label: {
                                Label("Open GitHub in Safari", systemImage: "safari")
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Cancel", role: .cancel) {
                                devicePollingTask?.cancel()
                                devicePollingTask = nil
                                isPollingDeviceFlow = false
                                activeDeviceCode = nil
                            }
                            .buttonStyle(.bordered)
                        }

                        if isPollingDeviceFlow {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Waiting for GitHub authorization…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                } else {
                    Button {
                        startGitHubDeviceFlow()
                    } label: {
                        Label("Start GitHub Device Flow", systemImage: "person.badge.key")
                    }
                    .buttonStyle(.bordered)
                    .disabled(githubClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 10) {
                Text("Personal Access Token (Fallback)")
                    .font(.subheadline.weight(.semibold))

                SecureField("ghp_... or github_pat_...", text: $githubPAT)
                    .textFieldStyle(.roundedBorder)

                Button {
                    Task { await saveGitHubPAT() }
                } label: {
                    if isSavingGitHubPAT {
                        ProgressView()
                    } else {
                        Label("Verify & Save GitHub PAT", systemImage: "checkmark.shield")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(githubPAT.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingGitHubPAT)
            }
            .padding(.vertical, 4)
        } header: {
            Text("GitHub Accounts")
        }
    }

    // MARK: - GitLab

    private var gitlabAccounts: [ForgeAccount] {
        accounts.filter { $0.kind == .gitlab }
    }

    private var gitlabSection: some View {
        Section {
            ForEach(gitlabAccounts) { account in
                AccountRow(account: account) {
                    deleteAccount(account)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Connect GitLab / Self-Hosted Instance")
                    .font(.subheadline.weight(.semibold))

                TextField("Host URL (e.g. https://gitlab.com)", text: $gitlabHostURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()

                Toggle("Allow Plaintext HTTP (Local/LAN IP Only)", isOn: $gitlabAllowLANHTTP)
                    .font(.caption)

                SecureField("glpat-...", text: $gitlabPAT)
                    .textFieldStyle(.roundedBorder)

                Button {
                    Task { await saveGitLabPAT() }
                } label: {
                    if isSavingGitLabPAT {
                        ProgressView()
                    } else {
                        Label("Verify & Save GitLab PAT", systemImage: "checkmark.shield")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(gitlabPAT.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingGitLabPAT)
            }
            .padding(.vertical, 4)
        } header: {
            Text("GitLab Accounts")
        }
    }

    // MARK: - Actions

    private func reloadData() {
        do {
            sshKeys = try sshKeyManager.listKeys()
            accounts = try forgeAccountStore.listAccounts()
            llmProvidersCount = try llmProviderStore.listProviders().count
            webSearchConfigs = try webSearchStore.listProviders()
            preferredWebSearchProvider = try webSearchStore.preferredProvider()
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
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

    private func generateSSHKey() {
        errorBanner = nil
        do {
            let created = try sshKeyManager.generateKey(
                label: newKeyLabel,
                algorithm: newKeyAlgorithm,
                requireBiometrics: newKeyRequireBiometrics
            )
            newKeyLabel = ""
            statusBanner = "Generated \(created.algorithm.rawValue) key '\(created.label)'."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteSSHKey(_ key: SSHKeyMetadata) {
        errorBanner = nil
        do {
            try sshKeyManager.deleteKey(id: key.id)
            statusBanner = "Deleted SSH key '\(key.label)'."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func startGitHubDeviceFlow() {
        let clientID = githubClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { return }

        errorBanner = nil
        statusBanner = nil
        devicePollingTask?.cancel()

        devicePollingTask = Task {
            do {
                let device = try await githubClient.startDeviceFlow(clientID: clientID)
                activeDeviceCode = device
                isPollingDeviceFlow = true

                let token = try await githubClient.pollDeviceFlowToken(
                    clientID: clientID,
                    deviceCode: device.deviceCode,
                    intervalSeconds: device.interval
                )
                let username = try await githubClient.fetchUser(token: token)
                _ = try forgeAccountStore.saveAccount(
                    kind: .github,
                    hostURL: "https://github.com",
                    username: username,
                    authMethod: .oauthDeviceFlow,
                    token: token
                )
                activeDeviceCode = nil
                isPollingDeviceFlow = false
                statusBanner = "Connected GitHub account @\(username) via Device Flow."
                reloadData()
                onCredentialsChanged()
            } catch is CancellationError {
                isPollingDeviceFlow = false
                activeDeviceCode = nil
            } catch {
                isPollingDeviceFlow = false
                activeDeviceCode = nil
                errorBanner = error.localizedDescription
            }
        }
    }

    private func saveGitHubPAT() async {
        let token = githubPAT.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }

        isSavingGitHubPAT = true
        defer { isSavingGitHubPAT = false }
        errorBanner = nil

        do {
            let username = try await githubClient.validatePAT(token)
            _ = try forgeAccountStore.saveAccount(
                kind: .github,
                hostURL: "https://github.com",
                username: username,
                authMethod: .personalAccessToken,
                token: token
            )
            githubPAT = ""
            statusBanner = "Connected GitHub account @\(username)."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func saveGitLabPAT() async {
        let token = gitlabPAT.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }

        isSavingGitLabPAT = true
        defer { isSavingGitLabPAT = false }
        errorBanner = nil

        do {
            let normalizedURL = try GitLabForgeClient.normalizeAndValidateHostURL(
                gitlabHostURL,
                allowInsecureLocalLAN: gitlabAllowLANHTTP
            )
            let username = try await gitlabClient.fetchUser(
                hostURL: normalizedURL.absoluteString,
                token: token,
                allowInsecureLocalLAN: gitlabAllowLANHTTP
            )
            _ = try forgeAccountStore.saveAccount(
                kind: .gitlab,
                hostURL: normalizedURL.absoluteString,
                username: username,
                authMethod: .personalAccessToken,
                token: token
            )
            gitlabPAT = ""
            statusBanner = "Connected GitLab account @\(username) (\(normalizedURL.host ?? normalizedURL.absoluteString))."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteAccount(_ account: ForgeAccount) {
        errorBanner = nil
        do {
            try forgeAccountStore.deleteAccount(id: account.id)
            statusBanner = "Removed @\(account.username)."
            reloadData()
            onCredentialsChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func copyToClipboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
    }
}

private struct AccountRow: View {
    let account: ForgeAccount
    let onDelete: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(account.username)")
                    .font(.headline)
                Text("\(account.hostURL) · \(account.authMethod == .oauthDeviceFlow ? "OAuth Device" : "PAT")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
    }
}
