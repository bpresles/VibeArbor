import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Settings manager for Cloud BYOK (Anthropic, OpenAI, Gemini, OpenRouter, Mistral)
/// and LAN/Tailscale OpenAI-compatible endpoints (Ollama, LM Studio).
public struct LLMProvidersView: View {
    private let providerStore: LLMProviderStore
    private let llmClient: UnifiedLLMClient
    private let onProvidersChanged: @Sendable () -> Void

    @State private var providers: [LLMProviderConfig] = []
    @State private var editingProviderID: UUID?
    @State private var selectedKind: LLMProviderKind = .anthropic
    @State private var displayName: String = "Anthropic"
    @State private var baseURL: String = LLMProviderConfig.defaultBaseURL(for: .anthropic)
    @State private var isEditingBaseURL: Bool = false
    @State private var defaultModel: String = LLMProviderConfig.defaultModel(for: .anthropic)
    @State private var isLANEndpoint: Bool = false
    @State private var allowPlaintextLAN: Bool = false
    @State private var apiKeyInput: String = ""
    @State private var editingHasStoredKey: Bool = false
    @State private var clearStoredKey: Bool = false
    @State private var requireBiometrics: Bool = false

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isTestingConnection: Bool = false

    public init(
        providerStore: LLMProviderStore = LLMProviderStore(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        onProvidersChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.providerStore = providerStore
        self.llmClient = llmClient
        self.onProvidersChanged = onProvidersChanged
    }

    public var body: some View {
        Form {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            configuredProvidersSection
            providerEditorSection
        }
        .navigationTitle("AI Providers (BYOK / LAN)")
        .task {
            reloadProviders()
        }
    }

    private var configuredProvidersSection: some View {
        Section {
            if providers.isEmpty {
                Text("No AI providers configured yet. Add a Cloud BYOK API key or a LAN/Tailscale Ollama/LM Studio endpoint below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(provider.displayName)
                                .font(.headline)
                            if index == 0 {
                                Text("#1 Primary")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.16), in: Capsule())
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            Text(providerBadgeText(for: provider))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        Text("\(provider.defaultModel) · \(provider.baseURL)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button("Edit") {
                                loadIntoEditor(provider)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Test") {
                                Task { await testSavedProvider(provider) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isTestingConnection)

                            Button {
                                moveProvider(at: index, offset: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.bordered)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .disabled(index == 0)
                            .accessibilityLabel("Move \(provider.displayName) up")

                            Button {
                                moveProvider(at: index, offset: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.bordered)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .disabled(index >= providers.count - 1)
                            .accessibilityLabel("Move \(provider.displayName) down")

                            Spacer()

                            Button(role: .destructive) {
                                deleteProvider(provider)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text("Configured Providers (Device-Only Keychain)")
        }
    }

    private var providerEditorSection: some View {
        Section {
            Picker("Provider Type", selection: $selectedKind) {
                Text("Anthropic").tag(LLMProviderKind.anthropic)
                Text("OpenAI").tag(LLMProviderKind.openAI)
                Text("Google Gemini").tag(LLMProviderKind.googleGemini)
                Text("OpenRouter").tag(LLMProviderKind.openRouter)
                Text("Mistral").tag(LLMProviderKind.mistral)
                Text("Local LAN (Ollama, LM Studio, ...) / OpenAI compatible API").tag(LLMProviderKind.customOpenAILAN)
            }
            .onChange(of: selectedKind) { _, newKind in
                guard editingProviderID == nil else { return }
                displayName = presetName(for: newKind)
                baseURL = LLMProviderConfig.defaultBaseURL(for: newKind)
                isEditingBaseURL = false
                defaultModel = LLMProviderConfig.defaultModel(for: newKind)
                isLANEndpoint = (newKind == .customOpenAILAN)
                if !isLANEndpoint {
                    allowPlaintextLAN = false
                }
            }

            TextField("Display Name", text: $displayName)
                .textFieldStyle(.roundedBorder)

            endpointBaseURLField

            TextField("Default Model", text: $defaultModel)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            if selectedKind == .customOpenAILAN || isLANEndpoint {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Local LAN / Tailscale VPN Endpoint", isOn: $isLANEndpoint)
                    Text("Makes the API key optional and allows plaintext HTTP for local/VPN addresses only. Uncheck for cloud OpenAI-compatible APIs (e.g. Alibaba DashScope, DeepSeek, Groq).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .onChange(of: isLANEndpoint) { _, enabled in
                    if !enabled {
                        allowPlaintextLAN = false
                    }
                }
                if isLANEndpoint {
                    Toggle("Allow Plaintext HTTP (Local LAN / Tailscale 100.64.0.0/10 / .local Only)", isOn: $allowPlaintextLAN)
                        .font(.caption)
                }
            }

            SecureField(
                editingProviderID != nil && editingHasStoredKey && !clearStoredKey
                    ? "Stored in Keychain — type to replace"
                    : (isLANEndpoint ? "API Key (Optional for Ollama / LM Studio)" : "API Key (Stored ThisDeviceOnly)"),
                text: $apiKeyInput
            )
            .textFieldStyle(.roundedBorder)
            .disabled(clearStoredKey)

            if editingProviderID != nil && editingHasStoredKey {
                Toggle("Remove Stored API Key on Save", isOn: $clearStoredKey)
                    .font(.caption)
                    .tint(.red)
                    .onChange(of: clearStoredKey) { _, shouldClear in
                        if shouldClear {
                            apiKeyInput = ""
                        }
                    }
            }

            Toggle("Gate API Key with Face ID / Biometrics", isOn: $requireBiometrics)

            HStack(spacing: 12) {
                Button {
                    saveProvider()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.shield.fill")
                        Text(editingProviderID == nil ? "Save Provider" : "Update Provider")
                    }
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task { await testEditorConnection() }
                } label: {
                    if isTestingConnection {
                        ProgressView()
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.horizontal.circle")
                            Text("Test Connection")
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isTestingConnection)

                if editingProviderID != nil {
                    Button("New") {
                        resetEditor()
                    }
                    .buttonStyle(.bordered)
                }
            }
        } header: {
            Text(editingProviderID == nil ? "Add Provider" : "Edit Provider")
        } footer: {
            Text("API keys are stored strictly in the device-only Keychain (kSecAttrSynchronizable = false) and never synced to iCloud. On-device local LLM weights are not used.")
        }
    }

    @ViewBuilder
    private var endpointBaseURLField: some View {
        if selectedKind == .customOpenAILAN {
            TextField("Endpoint Base URL", text: $baseURL)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
        } else {
            let officialURL = LLMProviderConfig.defaultBaseURL(for: selectedKind)
            let isModified = baseURL.trimmingCharacters(in: .whitespacesAndNewlines) != officialURL

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Endpoint Base URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if isEditingBaseURL {
                        TextField("Endpoint Base URL", text: $baseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    } else {
                        Text(baseURL)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isModified {
                    Button {
                        baseURL = officialURL
                        isEditingBaseURL = false
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Reset Endpoint URL to Default")
                    .help("Reset to official endpoint URL")
                }

                Button {
                    isEditingBaseURL.toggle()
                } label: {
                    Image(systemName: isEditingBaseURL ? "checkmark" : "pencil")
                }
                .buttonStyle(.bordered)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityLabel(isEditingBaseURL ? "Lock Endpoint URL" : "Edit Endpoint URL")
                .help(isEditingBaseURL ? "Done editing endpoint URL" : "Edit endpoint URL")
            }
        }
    }

    // MARK: - Actions

    private func reloadProviders() {
        do {
            providers = try providerStore.listProviders()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadIntoEditor(_ provider: LLMProviderConfig) {
        editingProviderID = provider.id
        selectedKind = provider.kind
        displayName = provider.displayName
        baseURL = provider.baseURL
        isEditingBaseURL = false
        defaultModel = provider.defaultModel
        isLANEndpoint = provider.isLANEndpoint
        allowPlaintextLAN = provider.allowPlaintextLAN
        apiKeyInput = ""
        editingHasStoredKey = providerStore.hasStoredAPIKey(for: provider)
        clearStoredKey = false
        requireBiometrics = false
    }

    private func resetEditor() {
        editingProviderID = nil
        selectedKind = .anthropic
        displayName = "Anthropic"
        baseURL = LLMProviderConfig.defaultBaseURL(for: .anthropic)
        isEditingBaseURL = false
        defaultModel = LLMProviderConfig.defaultModel(for: .anthropic)
        isLANEndpoint = false
        allowPlaintextLAN = false
        apiKeyInput = ""
        editingHasStoredKey = false
        clearStoredKey = false
        requireBiometrics = false
    }

    private func buildEditorConfig() -> LLMProviderConfig {
        let id = editingProviderID ?? UUID()
        return LLMProviderConfig(
            id: id,
            kind: selectedKind,
            displayName: displayName,
            baseURL: baseURL,
            defaultModel: defaultModel,
            isLANEndpoint: isLANEndpoint,
            keychainTag: "\(LLMProviderStore.keyTagPrefix)\(id.uuidString)",
            allowPlaintextLAN: allowPlaintextLAN
        )
    }

    private func saveProvider() {
        errorMessage = nil
        statusMessage = nil
        do {
            // Preserve existing Keychain secret & biometric protection when editing without key changes.
            let keyToPersist: String?
            if editingProviderID != nil {
                if clearStoredKey {
                    keyToPersist = ""
                } else {
                    let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    keyToPersist = trimmed.isEmpty ? nil : apiKeyInput
                }
            } else {
                keyToPersist = apiKeyInput
            }
            let saved = try providerStore.saveProvider(
                buildEditorConfig(),
                apiKey: keyToPersist,
                requireBiometrics: requireBiometrics
            )
            statusMessage = "Saved provider '\(saved.displayName)'."
            resetEditor()
            reloadProviders()
            onProvidersChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func moveProvider(at index: Int, offset: Int) {
        let destination = index + offset
        guard providers.indices.contains(index), providers.indices.contains(destination) else {
            return
        }
        errorMessage = nil
        var reordered = providers
        reordered.swapAt(index, destination)
        do {
            providers = try providerStore.reorderProviders(orderedIDs: reordered.map(\.id))
            onProvidersChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteProvider(_ provider: LLMProviderConfig) {
        errorMessage = nil
        do {
            try providerStore.deleteProvider(id: provider.id)
            if editingProviderID == provider.id {
                resetEditor()
            }
            statusMessage = "Deleted '\(provider.displayName)'."
            reloadProviders()
            onProvidersChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func testSavedProvider(_ provider: LLMProviderConfig) async {
        let key = try? providerStore.loadAPIKey(for: provider)
        await runConnectionTest(config: provider, apiKey: key)
    }

    private func testEditorConnection() async {
        let config = buildEditorConfig()
        let trimmedInput = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String?
        if editingProviderID != nil && trimmedInput.isEmpty && !clearStoredKey {
            key = try? providerStore.loadAPIKey(for: config)
        } else {
            key = apiKeyInput
        }
        await runConnectionTest(config: config, apiKey: key)
    }

    private func runConnectionTest(config: LLMProviderConfig, apiKey: String?) async {
        isTestingConnection = true
        defer { isTestingConnection = false }
        errorMessage = nil
        statusMessage = nil

        do {
            _ = try LLMProviderStore.validateEndpointURL(
                config.baseURL,
                isLANEndpoint: config.isLANEndpoint,
                allowPlaintextLAN: config.allowPlaintextLAN
            )
            let response = try await llmClient.testConnection(provider: config, apiKey: apiKey)
            statusMessage = "Connection OK (\(config.displayName)): \(response.prefix(80))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func providerBadgeText(for provider: LLMProviderConfig) -> String {
        if provider.isLANEndpoint {
            return "Local LAN / Tailscale"
        }
        if provider.kind == .customOpenAILAN {
            return "OpenAI-Compatible"
        }
        return "Cloud BYOK"
    }

    private func presetName(for kind: LLMProviderKind) -> String {
        switch kind {
        case .anthropic: return "Anthropic"
        case .openAI: return "OpenAI"
        case .googleGemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .mistral: return "Mistral"
        case .customOpenAILAN: return "OpenAI-Compatible / Local LAN"
        }
    }
}
