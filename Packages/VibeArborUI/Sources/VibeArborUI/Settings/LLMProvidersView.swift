import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Settings manager for Cloud BYOK (Anthropic, OpenAI, Gemini, OpenRouter, Mistral)
/// and LAN/Tailscale OpenAI-compatible endpoints (Ollama, LM Studio).
public struct LLMProvidersView: View {
    private struct ProviderQuickPreset: Identifiable, Sendable {
        enum Group: String, Sendable {
            case localSelfHosted = "Local / Self-Hosted"
            case cloudOpenAICompatible = "Cloud OpenAI-Compatible / Coding Plans"
        }

        let id: String
        let menuTitle: String
        let group: Group
        let kind: LLMProviderKind
        let displayName: String
        let baseURL: String
        let isLANEndpoint: Bool
        let allowPlaintextLAN: Bool
    }

    private struct ProviderCatalogBrowserItem: Identifiable, Sendable {
        let id: UUID
        let provider: LLMProviderConfig
        let models: [DiscoveredModelMetadata]
    }

    private static let quickPresets: [ProviderQuickPreset] = [
        ProviderQuickPreset(
            id: "ollama-lan",
            menuTitle: "Ollama (Local LAN)",
            group: .localSelfHosted,
            kind: .customOpenAILAN,
            displayName: "Ollama (Local LAN)",
            baseURL: "http://mac-studio.local:11434/v1",
            isLANEndpoint: true,
            allowPlaintextLAN: true
        ),
        ProviderQuickPreset(
            id: "lm-studio-lan",
            menuTitle: "LM Studio (Local LAN)",
            group: .localSelfHosted,
            kind: .customOpenAILAN,
            displayName: "LM Studio (Local LAN)",
            baseURL: "http://mac-studio.local:1234/v1",
            isLANEndpoint: true,
            allowPlaintextLAN: true
        ),
        ProviderQuickPreset(
            id: "tailscale-https",
            menuTitle: "Tailscale HTTPS (tailscale serve)",
            group: .localSelfHosted,
            kind: .customOpenAILAN,
            displayName: "Tailscale HTTPS",
            baseURL: "https://mac-studio.tailnet.ts.net/v1",
            isLANEndpoint: true,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "dashscope",
            menuTitle: "Alibaba DashScope",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "Alibaba DashScope",
            baseURL: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "deepseek",
            menuTitle: "DeepSeek",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "zai-glm",
            menuTitle: "Z.ai (GLM)",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "Z.ai (GLM)",
            baseURL: "https://api.z.ai/api/paas/v4",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "minimax",
            menuTitle: "MiniMax",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "MiniMax",
            baseURL: "https://api.minimax.io/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "groq",
            menuTitle: "Groq",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "Groq",
            baseURL: "https://api.groq.com/openai/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "nanogpt",
            menuTitle: "NanoGPT",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "NanoGPT",
            baseURL: "https://nano-gpt.com/api/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
        ProviderQuickPreset(
            id: "synthetic",
            menuTitle: "Synthetic",
            group: .cloudOpenAICompatible,
            kind: .customOpenAILAN,
            displayName: "Synthetic",
            baseURL: "https://api.synthetic.new/openai/v1",
            isLANEndpoint: false,
            allowPlaintextLAN: false
        ),
    ]

    private enum ConsentFollowUp {
        case saveEditor
        case testEditor
        case testSaved(LLMProviderConfig)
        case refreshSaved(LLMProviderConfig)
    }

    private let preferencesStore: AppPreferencesStore
    private let providerStore: LLMProviderStore
    private let llmClient: UnifiedLLMClient
    private let modelCatalogService: ProviderModelCatalogService
    private let onProvidersChanged: @Sendable () -> Void

    @State private var providers: [LLMProviderConfig] = []
    @State private var catalogCountsByProviderID: [UUID: Int] = [:]
    @State private var browsingCatalog: ProviderCatalogBrowserItem?
    @State private var refreshingCatalogProviderID: UUID?

    @State private var editingProviderID: UUID?
    @State private var selectedKind: LLMProviderKind = .anthropic
    @State private var suppressNextKindChange: Bool = false
    @State private var displayName: String = "Anthropic"
    @State private var baseURL: String = LLMProviderConfig.defaultBaseURL(for: .anthropic)
    @State private var isEditingBaseURL: Bool = false
    @State private var defaultModel: String = ""
    @State private var isAdvancedExpanded: Bool = false
    @State private var isLANEndpoint: Bool = false
    @State private var allowPlaintextLAN: Bool = false
    @State private var apiKeyInput: String = ""
    @State private var editingHasStoredKey: Bool = false
    @State private var clearStoredKey: Bool = false
    @State private var requireBiometrics: Bool = false

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isTestingConnection: Bool = false
    @State private var pendingConsentRequest: CloudAIConsentRequest?
    @State private var pendingConsentAction: ConsentFollowUp?

    @MainActor
    public init(
        preferencesStore: AppPreferencesStore = AppPreferencesStore(),
        providerStore: LLMProviderStore = LLMProviderStore(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        onProvidersChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.preferencesStore = preferencesStore
        self.providerStore = providerStore
        self.llmClient = llmClient
        self.modelCatalogService = modelCatalogService
        self.onProvidersChanged = onProvidersChanged
    }

    public var body: some View {
        Form {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.statusBanner)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.errorBanner)
                }
            }

            configuredProvidersSection
            providerEditorSection
        }
        .navigationTitle("AI Providers (BYOK / LAN)")
        .task {
            reloadProviders()
        }
        .sheet(item: $browsingCatalog) { item in
            ProviderModelsBrowserSheet(
                providerName: item.provider.displayName,
                models: item.models
            )
        }
        .sheet(item: $pendingConsentRequest, onDismiss: {
            pendingConsentAction = nil
        }) { request in
            CloudAIDataConsentSheet(
                request: request,
                onAllow: {
                    preferencesStore.grantCloudAIConsent(forHost: request.host)
                    let action = pendingConsentAction
                    pendingConsentRequest = nil
                    pendingConsentAction = nil
                    switch action {
                    case .saveEditor:
                        performSaveProvider()
                    case .testEditor:
                        Task { await performTestEditorConnection() }
                    case let .testSaved(provider):
                        Task { await performTestSavedProvider(provider) }
                    case let .refreshSaved(provider):
                        Task { await performRefreshCatalog(for: provider) }
                    case nil:
                        break
                    }
                },
                onCancel: {
                    pendingConsentRequest = nil
                    pendingConsentAction = nil
                }
            )
            .presentationSizing(.form)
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
                    VStack(alignment: .leading, spacing: 6) {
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
                            catalogCountBadge(for: provider.id)
                            Text(providerBadgeText(for: provider))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        Text("\(providerModelSummary(for: provider)) · \(provider.baseURL)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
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
                            .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.providerTestButton(name: provider.displayName))

                            Button("Models") {
                                openModelsBrowser(for: provider)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.providerModelsButton(name: provider.displayName))

                            Button {
                                Task { await refreshCatalog(for: provider) }
                            } label: {
                                if refreshingCatalogProviderID == provider.id {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(.bordered)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .disabled(refreshingCatalogProviderID != nil || isTestingConnection)
                            .accessibilityLabel("Refresh models for \(provider.displayName)")
                            .help("Refresh model catalog")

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
                            .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.providerDeleteButton(name: provider.displayName))
                        }
                        .padding(.top, 2)
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.providerRow(name: provider.displayName))
                }
            }
        } header: {
            Text("Configured Providers (Device-Only Keychain)")
        }
    }

    private var providerEditorSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Menu {
                        Section(ProviderQuickPreset.Group.localSelfHosted.rawValue) {
                            ForEach(Self.quickPresets.filter { $0.group == .localSelfHosted }) { preset in
                                Button(preset.menuTitle) {
                                    applyQuickPreset(preset)
                                }
                            }
                        }
                        Section(ProviderQuickPreset.Group.cloudOpenAICompatible.rawValue) {
                            ForEach(Self.quickPresets.filter { $0.group == .cloudOpenAICompatible }) { preset in
                                Button(preset.menuTitle) {
                                    applyQuickPreset(preset)
                                }
                            }
                        }
                    } label: {
                        Label("Quick Presets", systemImage: "sparkles.rectangle.stack")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()
                }

                Text("Endpoints using the Anthropic Messages dialect should pick Anthropic and tap the URL edit button.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            Picker("Provider Type", selection: $selectedKind) {
                Text("Anthropic").tag(LLMProviderKind.anthropic)
                Text("OpenAI").tag(LLMProviderKind.openAI)
                Text("Google Gemini").tag(LLMProviderKind.googleGemini)
                Text("OpenRouter").tag(LLMProviderKind.openRouter)
                Text("Mistral").tag(LLMProviderKind.mistral)
                Text("Local LAN (Ollama, LM Studio, ...) / OpenAI compatible API").tag(LLMProviderKind.customOpenAILAN)
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.providerTypePicker)
            .onChange(of: selectedKind) { _, newKind in
                if suppressNextKindChange {
                    suppressNextKindChange = false
                    return
                }
                guard editingProviderID == nil else { return }
                displayName = presetName(for: newKind)
                baseURL = LLMProviderConfig.defaultBaseURL(for: newKind)
                isEditingBaseURL = false
                defaultModel = ""
                isLANEndpoint = (newKind == .customOpenAILAN)
                if !isLANEndpoint {
                    allowPlaintextLAN = false
                }
            }

            TextField("Display Name", text: $displayName)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.displayNameField)

            endpointBaseURLField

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
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Allow Plaintext HTTP (Local LAN / .local Only)", isOn: $allowPlaintextLAN)
                            .font(.caption)
                        Text("For Tailscale VPN, enable HTTPS via 'tailscale serve' and use https://<host>.ts.net (iOS ATS blocks plaintext HTTP on 100.64.0.0/10).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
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
            .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.apiKeyField)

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
                .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.biometricsToggle)

            DisclosureGroup(isExpanded: $isAdvancedExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Auto — choose in Oh My Pi (/model)", text: $defaultModel)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.defaultModelField)
                    Text("Leave blank to auto-discover models authorized for your API key and switch anytime in Oh My Pi via /model.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } label: {
                Text("Advanced (Optional Default Model)")
                    .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.advancedDisclosure)
            }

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
                .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.saveButton)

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
                .accessibilityIdentifier(VibeArborAccessibilityID.LLMProviders.testConnectionButton)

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
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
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
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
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
            let loaded = try providerStore.listProviders()
            providers = loaded
            let cached = modelCatalogService.allCachedCatalogs()
            var counts: [UUID: Int] = [:]
            counts.reserveCapacity(loaded.count)
            for provider in loaded {
                if let entry = cached[provider.id] {
                    counts[provider.id] = entry.models.count
                }
            }
            catalogCountsByProviderID = counts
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
        isAdvancedExpanded = false
        isLANEndpoint = provider.isLANEndpoint
        allowPlaintextLAN = provider.allowPlaintextLAN
        apiKeyInput = ""
        editingHasStoredKey = providerStore.hasStoredAPIKey(for: provider)
        clearStoredKey = false
        requireBiometrics = false
    }

    private func resetEditor() {
        editingProviderID = nil
        if selectedKind != .anthropic {
            suppressNextKindChange = true
            selectedKind = .anthropic
        }
        displayName = "Anthropic"
        baseURL = LLMProviderConfig.defaultBaseURL(for: .anthropic)
        isEditingBaseURL = false
        defaultModel = ""
        isAdvancedExpanded = false
        isLANEndpoint = false
        allowPlaintextLAN = false
        apiKeyInput = ""
        editingHasStoredKey = false
        clearStoredKey = false
        requireBiometrics = false
    }

    private func applyQuickPreset(_ preset: ProviderQuickPreset) {
        let wasEditing = editingProviderID != nil
        editingProviderID = nil
        editingHasStoredKey = false
        clearStoredKey = false
        apiKeyInput = ""
        requireBiometrics = false
        isAdvancedExpanded = false

        if selectedKind != preset.kind {
            suppressNextKindChange = true
            selectedKind = preset.kind
        }
        displayName = preset.displayName
        baseURL = preset.baseURL
        isEditingBaseURL = false
        defaultModel = ""
        isLANEndpoint = preset.isLANEndpoint
        allowPlaintextLAN = preset.allowPlaintextLAN
        errorMessage = nil
        if wasEditing {
            statusMessage = "Switched to new provider preset '\(preset.displayName)'."
        }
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
        let config = buildEditorConfig()
        if requestCloudConsentIfNeeded(for: config, followUp: .saveEditor) {
            return
        }
        performSaveProvider()
    }

    private func performSaveProvider() {
        do {
            let wasEditing = editingProviderID != nil
            let shouldClearStoredKey = clearStoredKey
            // Preserve existing Keychain secret & biometric protection when editing without key changes.
            let keyToPersist: String?
            if wasEditing {
                if shouldClearStoredKey {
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
            // Keep plaintext key strictly in a local variable for background model discovery (never in @State).
            var inMemoryKey: String?
            var shouldAutoRefresh = false
            if let keyToPersist {
                let trimmed = keyToPersist.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    inMemoryKey = trimmed
                    shouldAutoRefresh = true
                } else {
                    shouldAutoRefresh = saved.isLANEndpoint
                }
            } else if !shouldClearStoredKey, providerStore.hasStoredAPIKey(for: saved) {
                if let nonInteractiveKey = (try? providerStore.loadAPIKeyNonInteractive(for: saved)) ?? nil {
                    inMemoryKey = nonInteractiveKey
                    shouldAutoRefresh = true
                }
            } else {
                shouldAutoRefresh = saved.isLANEndpoint
            }

            statusMessage = "Saved provider '\(saved.displayName)'."
            resetEditor()
            reloadProviders()
            onProvidersChanged()

            if shouldAutoRefresh {
                let catalogService = modelCatalogService
                Task {
                    if let catalog = try? await catalogService.refreshModels(for: saved, apiKey: inMemoryKey) {
                        await MainActor.run {
                            catalogCountsByProviderID[saved.id] = catalog.models.count
                            onProvidersChanged()
                        }
                    }
                }
            }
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
            try? modelCatalogService.deleteCatalog(for: provider.id)
            catalogCountsByProviderID.removeValue(forKey: provider.id)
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

    private func openModelsBrowser(for provider: LLMProviderConfig) {
        let models = modelCatalogService.cachedCatalog(for: provider.id)?.models ?? []
        browsingCatalog = ProviderCatalogBrowserItem(
            id: provider.id,
            provider: provider,
            models: models
        )
    }

    private func refreshCatalog(for provider: LLMProviderConfig) async {
        errorMessage = nil
        statusMessage = nil
        if requestCloudConsentIfNeeded(for: provider, followUp: .refreshSaved(provider)) {
            return
        }
        await performRefreshCatalog(for: provider)
    }

    private func performRefreshCatalog(for provider: LLMProviderConfig) async {
        refreshingCatalogProviderID = provider.id
        defer { refreshingCatalogProviderID = nil }
        errorMessage = nil
        statusMessage = nil

        do {
            let apiKey: String? = providerStore.hasStoredAPIKey(for: provider)
                ? try providerStore.loadAPIKey(for: provider)
                : nil
            let catalog = try await modelCatalogService.refreshModels(for: provider, apiKey: apiKey)
            catalogCountsByProviderID[provider.id] = catalog.models.count
            statusMessage = "Cached \(catalog.models.count) models for '\(provider.displayName)'."
            onProvidersChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func testSavedProvider(_ provider: LLMProviderConfig) async {
        errorMessage = nil
        statusMessage = nil
        if requestCloudConsentIfNeeded(for: provider, followUp: .testSaved(provider)) {
            return
        }
        await performTestSavedProvider(provider)
    }

    private func performTestSavedProvider(_ provider: LLMProviderConfig) async {
        let key: String? = providerStore.hasStoredAPIKey(for: provider)
            ? (try? providerStore.loadAPIKey(for: provider))
            : nil
        await runConnectionTest(config: provider, apiKey: key, persistCatalog: true)
    }

    private func testEditorConnection() async {
        errorMessage = nil
        statusMessage = nil
        let config = buildEditorConfig()
        if requestCloudConsentIfNeeded(for: config, followUp: .testEditor) {
            return
        }
        await performTestEditorConnection()
    }

    private func performTestEditorConnection() async {
        let config = buildEditorConfig()
        let trimmedInput = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String?
        if editingProviderID != nil && trimmedInput.isEmpty && !clearStoredKey {
            key = providerStore.hasStoredAPIKey(for: config)
                ? (try? providerStore.loadAPIKey(for: config))
                : nil
        } else {
            key = apiKeyInput
        }
        await runConnectionTest(config: config, apiKey: key, persistCatalog: editingProviderID != nil)
    }

    private func requestCloudConsentIfNeeded(
        for config: LLMProviderConfig,
        followUp: ConsentFollowUp
    ) -> Bool {
        guard !config.isLANEndpoint else {
            return false
        }
        do {
            _ = try LLMProviderStore.validateEndpointURL(
                config.baseURL,
                isLANEndpoint: config.isLANEndpoint,
                allowPlaintextLAN: config.allowPlaintextLAN
            )
        } catch {
            errorMessage = error.localizedDescription
            return true
        }
        guard let host = AppPreferencesStore.normalizedConsentHost(from: config.baseURL),
              !preferencesStore.hasCloudAIConsent(forHost: host)
        else {
            return false
        }
        let providerLabel = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? host
            : config.displayName
        pendingConsentAction = followUp
        pendingConsentRequest = CloudAIConsentRequest(
            providerName: providerLabel,
            host: host,
            featureDescription: "Third-Party Cloud AI Provider",
            dataSummary: "Your prompts, code snippets, and relevant workspace file context will be sent directly to \(providerLabel) when you use AI features."
        )
        return true
    }

    private func runConnectionTest(
        config: LLMProviderConfig,
        apiKey: String?,
        persistCatalog: Bool
    ) async {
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
            let trimmedDefaultModel = config.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if persistCatalog && trimmedDefaultModel.isEmpty {
                let catalog = try await modelCatalogService.refreshModels(for: config, apiKey: apiKey)
                catalogCountsByProviderID[config.id] = catalog.models.count
                onProvidersChanged()
                statusMessage = "Connection OK (\(config.displayName)): \(catalog.models.count) models available"
            } else {
                let response = try await llmClient.testConnection(
                    provider: config,
                    apiKey: apiKey,
                    catalogService: modelCatalogService
                )
                if persistCatalog {
                    if let catalog = try? await modelCatalogService.refreshModels(for: config, apiKey: apiKey) {
                        catalogCountsByProviderID[config.id] = catalog.models.count
                        onProvidersChanged()
                    }
                }
                statusMessage = "Connection OK (\(config.displayName)): \(response.prefix(80))"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func catalogCountBadge(for providerID: UUID) -> some View {
        if let count = catalogCountsByProviderID[providerID] {
            Text("\(count) models")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.14), in: Capsule())
                .foregroundStyle(.secondary)
        } else {
            Text("No models cached")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.14), in: Capsule())
                .foregroundStyle(.orange)
        }
    }

    private func providerModelSummary(for provider: LLMProviderConfig) -> String {
        let trimmed = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Auto (/model)" : trimmed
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

/// Searchable modal browser for cached provider models and capabilities.
public struct ProviderModelsBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let providerName: String
    private let models: [DiscoveredModelMetadata]

    @State private var searchText = ""

    public init(
        providerName: String,
        models: [DiscoveredModelMetadata]
    ) {
        self.providerName = providerName
        self.models = models
    }

    private var filteredModels: [DiscoveredModelMetadata] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return models }
        return models.filter {
            $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query)
        }
    }

    public var body: some View {
        NavigationStack {
            Group {
                if models.isEmpty {
                    ContentUnavailableView(
                        "No Models Cached",
                        systemImage: "cpu",
                        description: Text("Tap the Refresh button on \(providerName) to fetch models authorized for your API key.")
                    )
                } else if filteredModels.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(filteredModels) { model in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(model.name)
                                .font(.headline)

                            Text(model.id)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)

                            if model.contextWindow != nil || model.supportsReasoning == true || model.supportsVision == true {
                                HStack(spacing: 6) {
                                    if let contextWindow = model.contextWindow {
                                        badge(
                                            Self.formatContextWindow(contextWindow),
                                            tint: .blue
                                        )
                                    }
                                    if model.supportsReasoning == true {
                                        badge("Reasoning", tint: .purple)
                                    }
                                    if model.supportsVision == true {
                                        badge("Vision", tint: .teal)
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .navigationTitle("\(providerName) Models")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $searchText, prompt: "Search models")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    private static func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            if tokens % 1_000_000 == 0 {
                return "\(tokens / 1_000_000)M"
            }
            return String(format: "%.1fM", Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            if tokens % 1_000 == 0 {
                return "\(tokens / 1_000)K"
            }
            return "\(Int((Double(tokens) / 1_000.0).rounded()))K"
        }
        return "\(tokens)"
    }
}
