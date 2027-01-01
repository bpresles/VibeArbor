import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Code editor typography, formatting, and BYOK/LAN AI inline autocomplete preferences section.
public struct CodeEditorSettingsSectionView: View {
    private enum ConsentFollowUp {
        case enableInlineSuggestions
        case testConnection
    }

    @Bindable private var preferencesStore: AppPreferencesStore
    private let llmProviderStore: LLMProviderStore
    private let inlineCompletionClient: BYOKInlineCompletionClient
    private let llmClient: UnifiedLLMClient
    private let modelCatalogService: ProviderModelCatalogService
    private let onCredentialsChanged: @Sendable () -> Void

    @State private var providers: [LLMProviderConfig] = []
    @State private var cachedCatalogs: [UUID: CachedProviderModelCatalog] = [:]
    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var isTestingConnection: Bool = false
    @State private var isAdvancedExpanded: Bool = false
    @State private var isDiscoveredModelsExpanded: Bool = false
    @State private var discoveredModelSearchText: String = ""
    @State private var pendingConsentRequest: CloudAIConsentRequest?
    @State private var pendingConsentAction: ConsentFollowUp?

    public init(
        preferencesStore: AppPreferencesStore,
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        inlineCompletionClient: BYOKInlineCompletionClient = BYOKInlineCompletionClient(),
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        onCredentialsChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.preferencesStore = preferencesStore
        self.llmProviderStore = llmProviderStore
        self.inlineCompletionClient = inlineCompletionClient
        self.llmClient = llmClient
        self.modelCatalogService = modelCatalogService
        self.onCredentialsChanged = onCredentialsChanged
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.statusBanner)
                }
            }

            if let errorBanner {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.errorBanner)
                }
            }

            typographySection
            livePreviewSection
            codeFormattingSection
            inlineAISection
            resetSection
        }
        .navigationTitle("Code Editor")
        .onAppear {
            loadProviders()
        }
        .onChange(of: preferencesStore.editorInlineAIProviderID) { _, _ in
            discoveredModelSearchText = ""
            cachedCatalogs = modelCatalogService.allCachedCatalogs()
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
                    case .enableInlineSuggestions:
                        preferencesStore.editorCopilotEnabled = true
                    case .testConnection:
                        Task {
                            await runConnectionTest()
                        }
                    case nil:
                        break
                    }
                },
                onCancel: {
                    if pendingConsentAction == .enableInlineSuggestions {
                        preferencesStore.editorCopilotEnabled = false
                    }
                    pendingConsentRequest = nil
                    pendingConsentAction = nil
                }
            )
            .presentationSizing(.form)
        }
    }

    // MARK: - Sections

    private var typographySection: some View {
        Section {
            Picker("Editor Font", selection: $preferencesStore.editorFont) {
                ForEach(EditorFontChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.editorFontPicker)

            Stepper(
                value: $preferencesStore.editorFontSize,
                in: AppSettingsSnapshot.fontSizeRange,
                step: 0.5
            ) {
                HStack {
                    Text("Editor Font Size")
                    Spacer()
                    Text("\(preferencesStore.editorFontSize, specifier: "%.1f") pt")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.editorFontSizeStepper)
        } header: {
            Text("Typography")
        } footer: {
            Text("Editor font family and size apply live across all open code editors (10.0–24.0 pt).")
        }
    }

    private var livePreviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("func greet(name: String) -> String {\n    return \"Hello, \\(name)!\"\n}")
                    .font(
                        EditorFontResolver.swiftUIFont(
                            for: preferencesStore.editorFont,
                            size: CGFloat(preferencesStore.editorFontSize)
                        )
                    )
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                if preferencesStore.editorFont == .hackNerdFont
                    && !EditorFontResolver.isFontAvailable(
                        .hackNerdFont,
                        size: CGFloat(preferencesStore.editorFontSize)
                    )
                {
                    Label(
                        "Hack Nerd Font Mono is unavailable on this device; falling back to system monospace.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Live Editor Preview")
        }
    }

    private var codeFormattingSection: some View {
        Section {
            Picker("Formatter", selection: $preferencesStore.editorFormatter) {
                ForEach(EditorFormatterPreference.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.formatterPicker)

            Toggle("Format on Save", isOn: $preferencesStore.editorFormatOnSave)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.formatOnSaveToggle)
        } header: {
            Text("Code Formatting")
        } footer: {
            Text("Auto chooses Biome when biome.json exists, Prettier when .prettierrc exists, or Biome native as fallback. Format on Save is off by default.")
        }
    }

    private var inlineAISection: some View {
        Section {
            Toggle("Enable Inline Suggestions", isOn: inlineSuggestionsToggleBinding)
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.enabledToggle)

            if providers.isEmpty {
                Text("No AI provider configured yet. Add a Cloud BYOK or local LAN provider to enable inline suggestions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                NavigationLink {
                    LLMProvidersView(
                        preferencesStore: preferencesStore,
                        providerStore: llmProviderStore,
                        llmClient: llmClient,
                        modelCatalogService: modelCatalogService,
                        onProvidersChanged: {
                            onCredentialsChanged()
                            Task { @MainActor in
                                loadProviders()
                            }
                        }
                    )
                } label: {
                    Label("Configure AI Providers", systemImage: "cpu")
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.signInButton)
            } else {
                Picker("AI Provider", selection: $preferencesStore.editorInlineAIProviderID) {
                    Text("Primary Provider (#1)").tag("")
                    ForEach(providers) { provider in
                        Text(provider.displayName).tag(provider.id.uuidString)
                    }
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.modelPicker)

                if let provider = resolvedProvider {
                    providerSummaryRow(for: provider)
                }

                Button {
                    handleTestConnectionTapped()
                } label: {
                    HStack(spacing: 8) {
                        if isTestingConnection {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                        }
                        Text("Test Connection")
                    }
                }
                .disabled(isTestingConnection)
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.testConnectionButton)
            }

            DisclosureGroup(isExpanded: $isAdvancedExpanded) {
                HStack(spacing: 8) {
                    TextField("Model Override (optional)", text: $preferencesStore.editorCopilotModel)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .font(.subheadline.monospaced())
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.customModelField)

                    if !preferencesStore.editorCopilotModel.isEmpty {
                        Button {
                            preferencesStore.editorCopilotModel = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Model Override")
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.clearModelOverrideButton)
                    }
                }

                if let provider = resolvedProvider {
                    discoveredModelsDisclosure(for: provider)
                }

                Stepper(
                    value: $preferencesStore.editorCopilotDebounceMs,
                    in: AppSettingsSnapshot.copilotDebounceRange,
                    step: 50
                ) {
                    HStack {
                        Text("Suggestion Delay")
                        Spacer()
                        Text("\(preferencesStore.editorCopilotDebounceMs) ms")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.debounceStepper)

                Toggle("Block Sensitive Files (.env, keys, secrets)", isOn: $preferencesStore.editorCopilotBlockSensitiveFiles)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.blockSensitiveFilesToggle)
            } label: {
                Text("Advanced")
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.advancedDisclosure)
            }
        } header: {
            Text("AI Inline Autocomplete (BYOK / LAN)")
        } footer: {
            Text("Uses your configured BYOK or LAN AI provider for inline ghost-text suggestions while local autocomplete remains active. Sensitive files (.env, private keys, credentials) are excluded automatically when protection is enabled.")
        }
    }

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                resetCodeEditorSettings()
            } label: {
                Label("Reset Code Editor Settings", systemImage: "arrow.counterclockwise")
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.resetCodeEditorButton)
        } footer: {
            Text("Restores editor font, formatting, and inline suggestion preferences to defaults without revoking cloud permissions or deleting AI providers.")
        }
    }

    // MARK: - Helpers

    private var inlineSuggestionsToggleBinding: Binding<Bool> {
        Binding(
            get: { preferencesStore.editorCopilotEnabled },
            set: { newValue in
                guard newValue else {
                    preferencesStore.editorCopilotEnabled = false
                    return
                }
                if let provider = resolvedProvider,
                   !provider.isLANEndpoint,
                   !preferencesStore.hasCloudAIConsent(forProvider: provider)
                {
                    pendingConsentAction = .enableInlineSuggestions
                    pendingConsentRequest = makeConsentRequest(
                        for: provider,
                        featureDescription: "AI Inline Autocomplete"
                    )
                } else {
                    preferencesStore.editorCopilotEnabled = true
                }
            }
        )
    }

    private var preferredProviderUUID: UUID? {
        UUID(uuidString: preferencesStore.editorInlineAIProviderID)
    }

    private var resolvedProvider: LLMProviderConfig? {
        if let preferredProviderUUID,
           let match = providers.first(where: { $0.id == preferredProviderUUID })
        {
            return match
        }
        return providers.first
    }

    private var discoveredModelsForSelectedProvider: [DiscoveredModelMetadata] {
        guard let provider = resolvedProvider,
              let models = cachedCatalogs[provider.id]?.models
        else {
            return []
        }
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }
    }

    private var filteredDiscoveredModels: [DiscoveredModelMetadata] {
        let query = discoveredModelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return discoveredModelsForSelectedProvider
        }
        return discoveredModelsForSelectedProvider.filter { model in
            model.id.localizedCaseInsensitiveContains(query)
                || model.name.localizedCaseInsensitiveContains(query)
        }
    }

    @ViewBuilder
    private func discoveredModelsDisclosure(for provider: LLMProviderConfig) -> some View {
        let discoveredModels = discoveredModelsForSelectedProvider
        DisclosureGroup(isExpanded: $isDiscoveredModelsExpanded) {
            if discoveredModels.isEmpty {
                Text("No cached models discovered for \(provider.displayName) yet. Refresh models under AI Providers or type a model ID above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let filteredModels = filteredDiscoveredModels
                let trimmedOverride = preferencesStore.editorCopilotModel
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                TextField("Filter catalog models…", text: $discoveredModelSearchText)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.discoveredModelsSearchField)

                if !trimmedOverride.isEmpty {
                    let trimmedDefault = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button {
                        preferencesStore.editorCopilotModel = ""
                    } label: {
                        Text("Use Provider Default (\(trimmedDefault.isEmpty ? "none" : trimmedDefault))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                if filteredModels.isEmpty {
                    Text("No discovered models match \"\(discoveredModelSearchText)\".")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(filteredModels.enumerated()), id: \.element.id) { index, model in
                                if index > 0 {
                                    Divider()
                                }
                                discoveredModelRow(model, selectedModelID: trimmedOverride)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                }
            }
        } label: {
            Text("Discovered Models (\(discoveredModels.count))")
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.discoveredModelsDisclosure)
        }
    }

    private func discoveredModelRow(
        _ model: DiscoveredModelMetadata,
        selectedModelID: String
    ) -> some View {
        Button {
            preferencesStore.editorCopilotModel = model.id
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)

                    if let subtitle = discoveredModelSubtitle(for: model) {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }

                Spacer()

                if selectedModelID == model.id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.vertical, 6)
            .frame(minHeight: 44, alignment: .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func discoveredModelSubtitle(for model: DiscoveredModelMetadata) -> String? {
        var parts: [String] = []
        let trimmedName = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty && trimmedName != model.id {
            parts.append(trimmedName)
        }
        if let contextWindow = model.contextWindow, contextWindow > 0 {
            parts.append("\(contextWindow / 1000)k ctx")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    @ViewBuilder
    private func providerSummaryRow(for provider: LLMProviderConfig) -> some View {
        let host = AppPreferencesStore.normalizedConsentHost(from: provider.baseURL) ?? provider.baseURL
        let endpointBadge = provider.isLANEndpoint ? "Local LAN" : "Cloud — \(host)"
        let hasConsent = preferencesStore.hasCloudAIConsent(forProvider: provider)
        let activeModel = resolvedModelLabel(for: provider)

        HStack(spacing: 10) {
            Image(systemName: provider.isLANEndpoint ? "network" : "cloud")
                .foregroundStyle(provider.isLANEndpoint ? .green : Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(endpointBadge)
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.statusBadge)

                if let activeModel {
                    Text("Model: \(activeModel)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text("No default model set")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Spacer()

            if !provider.isLANEndpoint {
                Text(hasConsent ? "Consented" : "Consent Required")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (hasConsent ? Color.green : Color.orange).opacity(0.15),
                        in: Capsule()
                    )
                    .foregroundStyle(hasConsent ? .green : .orange)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.planBadge)
            }
        }
        .padding(.vertical, 2)
    }

    private func resolvedModelLabel(for provider: LLMProviderConfig) -> String? {
        let override = preferencesStore.editorCopilotModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            return override
        }
        let fallback = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    private func loadProviders() {
        providers = (try? llmProviderStore.listProviders()) ?? []
        cachedCatalogs = modelCatalogService.allCachedCatalogs()
        if !preferencesStore.editorInlineAIProviderID.isEmpty,
           preferredProviderUUID.flatMap({ id in providers.first(where: { $0.id == id }) }) == nil
        {
            preferencesStore.editorInlineAIProviderID = ""
        }
    }

    private func handleTestConnectionTapped() {
        errorBanner = nil
        statusBanner = nil
        if let provider = resolvedProvider,
           !provider.isLANEndpoint,
           !preferencesStore.hasCloudAIConsent(forProvider: provider)
        {
            pendingConsentAction = .testConnection
            pendingConsentRequest = makeConsentRequest(
                for: provider,
                featureDescription: "AI Inline Autocomplete"
            )
            return
        }
        Task {
            await runConnectionTest()
        }
    }

    private func runConnectionTest() async {
        errorBanner = nil
        statusBanner = nil
        isTestingConnection = true
        defer { isTestingConnection = false }

        do {
            let summary = try await inlineCompletionClient.testConnection(
                preferredProviderID: preferredProviderUUID,
                modelOverride: preferencesStore.editorCopilotModel
            )
            statusBanner = summary
        } catch let error as InlineAICompletionError {
            if case let .cloudConsentRequired(providerName, host) = error {
                pendingConsentAction = .testConnection
                pendingConsentRequest = CloudAIConsentRequest(
                    providerName: providerName,
                    host: host,
                    featureDescription: "AI Inline Autocomplete",
                    dataSummary: "Code around your cursor (prefix and suffix context, file path, and language) will be sent to generate inline suggestions."
                )
            } else {
                errorBanner = error.localizedDescription
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func makeConsentRequest(
        for provider: LLMProviderConfig,
        featureDescription: String
    ) -> CloudAIConsentRequest {
        let host = AppPreferencesStore.normalizedConsentHost(from: provider.baseURL) ?? provider.baseURL
        return CloudAIConsentRequest(
            providerName: provider.displayName,
            host: host,
            featureDescription: featureDescription,
            dataSummary: "Code around your cursor (prefix and suffix context, file path, and language) will be sent to generate inline suggestions."
        )
    }

    private func resetCodeEditorSettings() {
        let defaults = AppSettingsSnapshot()
        preferencesStore.editorFont = defaults.editorFont
        preferencesStore.editorFontSize = defaults.editorFontSize
        preferencesStore.editorFormatter = defaults.editorFormatter
        preferencesStore.editorFormatOnSave = defaults.editorFormatOnSave
        preferencesStore.editorCopilotEnabled = defaults.editorCopilotEnabled
        preferencesStore.editorCopilotModel = defaults.editorCopilotModel
        preferencesStore.editorCopilotDebounceMs = defaults.editorCopilotDebounceMs
        preferencesStore.editorCopilotBlockSensitiveFiles = defaults.editorCopilotBlockSensitiveFiles
        preferencesStore.editorInlineAIProviderID = defaults.editorInlineAIProviderID
        errorBanner = nil
        statusBanner = "Code editor preferences restored to defaults."
    }
}
