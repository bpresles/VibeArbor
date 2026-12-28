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
    @State private var defaultModel: String = LLMProviderConfig.defaultModel(for: .anthropic)
    @State private var isLANEndpoint: Bool = false
    @State private var allowPlaintextLAN: Bool = false
    @State private var apiKeyInput: String = ""
    @State private var loadedEditorInitialKey: String = ""
    @State private var apiKeyWasModified: Bool = false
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
                ForEach(providers) { provider in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(provider.displayName)
                                .font(.headline)
                            Spacer()
                            Text(provider.isLANEndpoint ? "LAN / Tailscale" : "Cloud BYOK")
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
                Text("LAN / Tailscale (Ollama, LM Studio)").tag(LLMProviderKind.customOpenAILAN)
            }
            .onChange(of: selectedKind) { _, newKind in
                guard editingProviderID == nil else { return }
                displayName = presetName(for: newKind)
                baseURL = LLMProviderConfig.defaultBaseURL(for: newKind)
                defaultModel = LLMProviderConfig.defaultModel(for: newKind)
                isLANEndpoint = (newKind == .customOpenAILAN)
                if !isLANEndpoint {
                    allowPlaintextLAN = false
                }
            }

            TextField("Display Name", text: $displayName)
                .textFieldStyle(.roundedBorder)

            TextField("Endpoint Base URL", text: $baseURL)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            TextField("Default Model", text: $defaultModel)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            if selectedKind == .customOpenAILAN || isLANEndpoint {
                Toggle("LAN / Tailscale Endpoint", isOn: $isLANEndpoint)
                Toggle("Allow Plaintext HTTP (LAN / Tailscale 100.64.0.0/10 / .local Only)", isOn: $allowPlaintextLAN)
                    .font(.caption)
            }

            SecureField(
                editingProviderID != nil && !apiKeyWasModified
                    ? "Unchanged (stored in Keychain — type to replace)"
                    : (isLANEndpoint ? "API Key (Optional for Ollama / LM Studio)" : "API Key (Stored ThisDeviceOnly)"),
                text: $apiKeyInput
            )
            .textFieldStyle(.roundedBorder)
            .onChange(of: apiKeyInput) { _, newValue in
                if editingProviderID != nil {
                    apiKeyWasModified = (newValue != loadedEditorInitialKey)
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
        defaultModel = provider.defaultModel
        isLANEndpoint = provider.isLANEndpoint
        allowPlaintextLAN = provider.allowPlaintextLAN
        let loaded = (try? providerStore.loadAPIKey(for: provider)) ?? ""
        loadedEditorInitialKey = loaded
        apiKeyInput = loaded
        apiKeyWasModified = false
    }

    private func resetEditor() {
        editingProviderID = nil
        selectedKind = .anthropic
        displayName = "Anthropic"
        baseURL = LLMProviderConfig.defaultBaseURL(for: .anthropic)
        defaultModel = LLMProviderConfig.defaultModel(for: .anthropic)
        isLANEndpoint = false
        allowPlaintextLAN = false
        loadedEditorInitialKey = ""
        apiKeyInput = ""
        apiKeyWasModified = false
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
            let keyToPersist: String? = (editingProviderID != nil && !apiKeyWasModified) ? nil : apiKeyInput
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
        let key: String?
        if editingProviderID != nil && !apiKeyWasModified {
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

    private func presetName(for kind: LLMProviderKind) -> String {
        switch kind {
        case .anthropic: return "Anthropic"
        case .openAI: return "OpenAI"
        case .googleGemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .mistral: return "Mistral"
        case .customOpenAILAN: return "LAN / Tailscale LLM"
        }
    }
}
