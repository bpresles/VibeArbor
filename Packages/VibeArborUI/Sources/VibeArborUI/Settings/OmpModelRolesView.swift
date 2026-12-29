import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Manages `oh-my-pi` model roles (`modelRoles`), `/model` visibility (`enabledModels`),
/// provider priority (`modelProviderOrder`), and per-model overrides (`models.yml` + `compaction.modelThresholds`).
public struct OmpModelRolesView: View {
    private struct CatalogModelOption: Identifiable, Hashable {
        let id: String // "providerKind/modelID"
        let providerName: String
        let providerKind: String
        let modelID: String
        let displayName: String
        let contextWindow: Int?
    }

    private struct RoleEditorDraft: Identifiable {
        let id = UUID()
        let isBuiltIn: Bool
        var roleName: String
        var modelSpec: String
        var thinkingLevel: OmpThinkingLevel?
    }

    private struct OverrideEditorDraft: Identifiable {
        let id = UUID()
        let originalID: String?
        var providerKey: String
        var modelID: String
        var contextWindowText: String
        var maxTokensText: String
        var reasoningSelection: OptionalBoolSelection
        var inputCostText: String
        var outputCostText: String
        var cacheReadCostText: String
        var cacheWriteCostText: String
        var compactionThresholdText: String
    }

    private enum OptionalBoolSelection: String, CaseIterable, Identifiable {
        case inherit
        case enabled
        case disabled

        var id: String { rawValue }

        var title: String {
            switch self {
            case .inherit: return "Default"
            case .enabled: return "Enabled"
            case .disabled: return "Disabled"
            }
        }

        var boolValue: Bool? {
            switch self {
            case .inherit: return nil
            case .enabled: return true
            case .disabled: return false
            }
        }

        static func from(_ value: Bool?) -> OptionalBoolSelection {
            switch value {
            case .none: return .inherit
            case .some(true): return .enabled
            case .some(false): return .disabled
            }
        }
    }

    private let ompConfigStore: OmpConfigurationStore
    private let llmProviderStore: LLMProviderStore
    private let modelCatalogService: ProviderModelCatalogService
    private let onChanged: @Sendable () -> Void

    @State private var modelRoles: [OmpModelRoleAssignment] = []
    @State private var enabledModels: [String] = []
    @State private var modelProviderOrder: [String] = []
    @State private var modelOverrides: [OmpModelOverride] = []

    @State private var providers: [LLMProviderConfig] = []
    @State private var catalogOptions: [CatalogModelOption] = []

    @State private var newEnabledModelPattern = ""
    @State private var roleEditorDraft: RoleEditorDraft?
    @State private var overrideEditorDraft: OverrideEditorDraft?
    @State private var roleSearchText = ""

    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        ompConfigStore: OmpConfigurationStore,
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        modelCatalogService: ProviderModelCatalogService = ProviderModelCatalogService(),
        onChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.ompConfigStore = ompConfigStore
        self.llmProviderStore = llmProviderStore
        self.modelCatalogService = modelCatalogService
        self.onChanged = onChanged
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

            builtInRolesSection
            customRolesSection
            enabledModelsSection
            providerOrderSection
            modelOverridesSection
        }
        .navigationTitle("Model Roles & Overrides")
        .task {
            reloadData()
        }
        .sheet(item: $roleEditorDraft) { draft in
            roleEditorSheet(initialDraft: draft)
        }
        .sheet(item: $overrideEditorDraft) { draft in
            overrideEditorSheet(initialDraft: draft)
        }
    }

    // MARK: - Built-in Roles

    private var builtInRolesSection: some View {
        Section {
            ForEach(OmpBuiltInModelRole.allCases) { builtIn in
                let assignment = modelRoles.first(where: { $0.role == builtIn.rawValue })
                Button {
                    roleSearchText = ""
                    roleEditorDraft = RoleEditorDraft(
                        isBuiltIn: true,
                        roleName: builtIn.rawValue,
                        modelSpec: assignment?.modelSpec ?? "",
                        thinkingLevel: assignment?.thinkingLevel
                    )
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(builtIn.displayName)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("@\(builtIn.rawValue)")
                                    .font(.caption2.monospaced())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                            Text(builtIn.shortDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            if let assignment, !assignment.modelSpec.isEmpty {
                                Text(assignment.modelSpec)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let level = assignment.thinkingLevel {
                                    Text("Thinking: \(level.displayName)")
                                        .font(.caption2)
                                        .foregroundStyle(.purple)
                                }
                            } else {
                                Text("Default")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Built-In Model Roles")
        } footer: {
            Text("Assign specialized provider/model pairs and optional thinking levels for @default, @plan, @slow, @smol, @task, and more.")
        }
    }

    // MARK: - Custom Roles

    private var customRoles: [OmpModelRoleAssignment] {
        let builtInNames = Set(OmpBuiltInModelRole.allCases.map(\.rawValue))
        return modelRoles
            .filter { !builtInNames.contains($0.role) }
            .sorted { $0.role < $1.role }
    }

    private var customRolesSection: some View {
        Section {
            if customRoles.isEmpty {
                Text("No custom roles configured (e.g. architect, dev, review).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(customRoles) { assignment in
                    HStack(spacing: 10) {
                        Button {
                            roleSearchText = ""
                            roleEditorDraft = RoleEditorDraft(
                                isBuiltIn: false,
                                roleName: assignment.role,
                                modelSpec: assignment.modelSpec,
                                thinkingLevel: assignment.thinkingLevel
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("@\(assignment.role)")
                                    .font(.headline.monospaced())
                                    .foregroundStyle(.primary)
                                Text(assignment.formattedValue)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            removeRole(named: assignment.role)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }

            Button {
                roleSearchText = ""
                roleEditorDraft = RoleEditorDraft(
                    isBuiltIn: false,
                    roleName: "",
                    modelSpec: "",
                    thinkingLevel: nil
                )
            } label: {
                Label("Add Custom Role", systemImage: "plus.circle.fill")
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Custom Model Roles")
        }
    }

    // MARK: - Enabled Models

    private var enabledModelsSection: some View {
        Section {
            if enabledModels.isEmpty {
                Text("Empty — all authorized models from configured providers are enabled in /model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(enabledModels, id: \.self) { spec in
                    HStack {
                        Text(spec)
                            .font(.subheadline.monospaced())
                        Spacer()
                        Button(role: .destructive) {
                            removeEnabledModel(spec)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }

            if !catalogOptions.isEmpty {
                DisclosureGroup("Toggle Discovered Catalog Models (\(catalogOptions.count))") {
                    ForEach(catalogOptions) { option in
                        let isEnabled = enabledModels.contains(option.id)
                        Button {
                            toggleEnabledModel(option.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.id)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.primary)
                                    Text(option.providerName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: isEnabled ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Add model spec or glob (e.g. anthropic/claude-*)", text: $newEnabledModelPattern)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif

                Button("Add") {
                    let trimmed = newEnabledModelPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    if !enabledModels.contains(trimmed) {
                        enabledModels.append(trimmed)
                        persistRolesAndFilters(banner: "Updated enabled models filter.")
                    }
                    newEnabledModelPattern = ""
                }
                .buttonStyle(.bordered)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(newEnabledModelPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !enabledModels.isEmpty {
                Button("Clear Filter (Enable All Models)", role: .destructive) {
                    enabledModels.removeAll()
                    persistRolesAndFilters(banner: "Cleared enabledModels filter — all authorized models are enabled.")
                }
                .frame(minHeight: 44)
            }
        } header: {
            Text("Visible Models in /model (enabledModels)")
        } footer: {
            Text("When empty, all authorized models discovered for your providers appear in /model.")
        }
    }

    // MARK: - Provider Order

    private var providerOrderSection: some View {
        Section {
            if modelProviderOrder.isEmpty {
                Text("No custom provider priority set. Using provider configuration order.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(modelProviderOrder.enumerated()), id: \.element) { index, key in
                    HStack(spacing: 8) {
                        Text("#\(index + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayName(forProviderOrderKey: key))
                                .font(.subheadline.weight(.medium))
                            Text(key)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            moveProviderOrder(from: index, offset: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(index == 0)

                        Button {
                            moveProviderOrder(from: index, offset: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(index == modelProviderOrder.count - 1)
                    }
                }
                .onMove { source, destination in
                    modelProviderOrder.move(fromOffsets: source, toOffset: destination)
                    persistRolesAndFilters(banner: "Updated model provider priority order.")
                }
            }

            if !providers.isEmpty {
                Button {
                    syncProviderOrderFromConfiguredProviders()
                } label: {
                    Label(
                        modelProviderOrder.isEmpty
                            ? "Initialize from Configured Providers (\(providers.count))"
                            : "Sync Missing Configured Providers",
                        systemImage: "arrow.up.arrow.down"
                    )
                    .frame(minHeight: 44)
                }
            }
        } header: {
            Text("Model Provider Priority (modelProviderOrder)")
        }
    }

    // MARK: - Model Metadata Overrides (models.yml)

    private var modelOverridesSection: some View {
        Section {
            if modelOverrides.isEmpty {
                ContentUnavailableView(
                    "No Model Overrides",
                    systemImage: "slider.horizontal.3",
                    description: Text("Override contextWindow, maxTokens, reasoning, token costs, or compaction thresholds in models.yml.")
                )
            } else {
                ForEach(modelOverrides) { item in
                    HStack(spacing: 10) {
                        Button {
                            overrideEditorDraft = makeOverrideDraft(from: item)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.id)
                                    .font(.headline.monospaced())
                                    .foregroundStyle(.primary)
                                HStack(spacing: 8) {
                                    if let cw = item.contextWindow {
                                        badge("\(formatTokens(cw)) ctx", tint: .blue)
                                    }
                                    if let mt = item.maxTokens {
                                        badge("\(formatTokens(mt)) max", tint: .indigo)
                                    }
                                    if let threshold = item.compactionThreshold {
                                        badge("compact \(threshold)", tint: .purple)
                                    }
                                    if let reasoning = item.reasoning {
                                        badge(reasoning ? "reasoning" : "no-reasoning", tint: .teal)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            deleteOverride(id: item.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }

            Button {
                let firstProvider = providers.first?.kind.rawValue ?? "anthropic"
                let firstModel = catalogOptions.first?.modelID ?? providers.first?.defaultModel ?? ""
                overrideEditorDraft = OverrideEditorDraft(
                    originalID: nil,
                    providerKey: firstProvider,
                    modelID: firstModel,
                    contextWindowText: "",
                    maxTokensText: "",
                    reasoningSelection: .inherit,
                    inputCostText: "",
                    outputCostText: "",
                    cacheReadCostText: "",
                    cacheWriteCostText: "",
                    compactionThresholdText: ""
                )
            } label: {
                Label("Add Model Override", systemImage: "plus.circle.fill")
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Model Metadata Overrides (models.yml)")
        } footer: {
            Text("Overrides complement dynamic catalog discovery and persist in models.yml + compaction.modelThresholds.")
        }
    }

    // MARK: - Sheets

    @ViewBuilder
    private func roleEditorSheet(initialDraft: RoleEditorDraft) -> some View {
        RoleAssignmentEditorSheet(
            draft: initialDraft,
            catalogOptions: catalogOptions,
            searchText: $roleSearchText,
            onSave: { updated in
                saveRoleAssignment(updated)
                roleEditorDraft = nil
            },
            onClear: { roleName in
                removeRole(named: roleName)
                roleEditorDraft = nil
            },
            onCancel: {
                roleEditorDraft = nil
            }
        )
    }

    @ViewBuilder
    private func overrideEditorSheet(initialDraft: OverrideEditorDraft) -> some View {
        ModelOverrideEditorSheet(
            draft: initialDraft,
            providers: providers,
            catalogOptions: catalogOptions,
            onSave: { override in
                saveOverride(override, replacingID: initialDraft.originalID)
                overrideEditorDraft = nil
            },
            onCancel: {
                overrideEditorDraft = nil
            }
        )
    }

    // MARK: - Persistence & Helpers

    private func reloadData() {
        do {
            let snapshot = try ompConfigStore.loadSnapshot()
            modelRoles = snapshot.modelRoles
            enabledModels = snapshot.enabledModels
            modelProviderOrder = Self.deduplicatedPreservingOrder(snapshot.modelProviderOrder)
            modelOverrides = snapshot.modelOverrides
            providers = (try? llmProviderStore.listProviders()) ?? []
            catalogOptions = buildCatalogOptions(providers: providers, catalogs: modelCatalogService.allCachedCatalogs())
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func buildCatalogOptions(
        providers: [LLMProviderConfig],
        catalogs: [UUID: CachedProviderModelCatalog]
    ) -> [CatalogModelOption] {
        var seen = Set<String>()
        var options: [CatalogModelOption] = []

        for provider in providers {
            let cached = catalogs[provider.id]?.models ?? []
            if cached.isEmpty {
                let defaultID = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                if !defaultID.isEmpty {
                    let spec = "\(provider.kind.rawValue)/\(defaultID)"
                    if seen.insert(spec).inserted {
                        options.append(
                            CatalogModelOption(
                                id: spec,
                                providerName: provider.displayName,
                                providerKind: provider.kind.rawValue,
                                modelID: defaultID,
                                displayName: defaultID,
                                contextWindow: nil
                            )
                        )
                    }
                }
            } else {
                for model in cached {
                    let spec = "\(provider.kind.rawValue)/\(model.id)"
                    if seen.insert(spec).inserted {
                        options.append(
                            CatalogModelOption(
                                id: spec,
                                providerName: provider.displayName,
                                providerKind: provider.kind.rawValue,
                                modelID: model.id,
                                displayName: model.name,
                                contextWindow: model.contextWindow
                            )
                        )
                    }
                }
            }
        }
        return options
    }

    private func saveRoleAssignment(_ draft: RoleEditorDraft) {
        let cleanRole = draft.roleName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSpec = draft.modelSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRole.isEmpty else { return }

        modelRoles.removeAll { $0.role == cleanRole }
        if !cleanSpec.isEmpty {
            modelRoles.append(
                OmpModelRoleAssignment(
                    role: cleanRole,
                    modelSpec: cleanSpec,
                    thinkingLevel: draft.thinkingLevel
                )
            )
        }
        persistRolesAndFilters(banner: "Saved role '@\(cleanRole)'.")
    }

    private func removeRole(named role: String) {
        modelRoles.removeAll { $0.role == role }
        persistRolesAndFilters(banner: "Cleared role '@\(role)'.")
    }

    private func toggleEnabledModel(_ spec: String) {
        if let idx = enabledModels.firstIndex(of: spec) {
            enabledModels.remove(at: idx)
        } else {
            enabledModels.append(spec)
        }
        persistRolesAndFilters(banner: "Updated enabled models filter.")
    }

    private func removeEnabledModel(_ spec: String) {
        enabledModels.removeAll { $0 == spec }
        persistRolesAndFilters(banner: "Removed '\(spec)' from enabledModels.")
    }

    private func moveProviderOrder(from index: Int, offset: Int) {
        let target = index + offset
        guard modelProviderOrder.indices.contains(index),
              modelProviderOrder.indices.contains(target)
        else { return }
        modelProviderOrder.swapAt(index, target)
        persistRolesAndFilters(banner: "Updated provider priority order.")
    }

    private func syncProviderOrderFromConfiguredProviders() {
        var updated = Self.deduplicatedPreservingOrder(modelProviderOrder)
        for provider in providers {
            let key = provider.kind.rawValue
            if !updated.contains(where: { $0.caseInsensitiveCompare(key) == .orderedSame || $0 == provider.id.uuidString }) {
                updated.append(key)
            }
        }
        modelProviderOrder = Self.deduplicatedPreservingOrder(updated)
        persistRolesAndFilters(banner: "Synchronized provider order.")
    }

    private func persistRolesAndFilters(banner: String) {
        errorBanner = nil
        let dedupedOrder = Self.deduplicatedPreservingOrder(modelProviderOrder)
        modelProviderOrder = dedupedOrder
        do {
            try ompConfigStore.saveModelRolesAndFilters(
                modelRoles: modelRoles,
                enabledModels: enabledModels,
                modelProviderOrder: dedupedOrder
            )
            statusBanner = banner
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private static func deduplicatedPreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private func saveOverride(_ override: OmpModelOverride, replacingID: String?) {
        errorBanner = nil
        var updated = modelOverrides
        if let replacingID {
            updated.removeAll { $0.id == replacingID }
        }
        updated.removeAll { $0.id == override.id }
        updated.append(override)
        do {
            try ompConfigStore.saveModelOverrides(updated)
            statusBanner = "Saved model override for \(override.id)."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteOverride(id: String) {
        errorBanner = nil
        let updated = modelOverrides.filter { $0.id != id }
        do {
            try ompConfigStore.saveModelOverrides(updated)
            statusBanner = "Removed model override for \(id)."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func makeOverrideDraft(from item: OmpModelOverride) -> OverrideEditorDraft {
        OverrideEditorDraft(
            originalID: item.id,
            providerKey: item.providerKey,
            modelID: item.modelID,
            contextWindowText: item.contextWindow.map(String.init) ?? "",
            maxTokensText: item.maxTokens.map(String.init) ?? "",
            reasoningSelection: OptionalBoolSelection.from(item.reasoning),
            inputCostText: item.inputCostPerMillion.map { String($0) } ?? "",
            outputCostText: item.outputCostPerMillion.map { String($0) } ?? "",
            cacheReadCostText: item.cacheReadCostPerMillion.map { String($0) } ?? "",
            cacheWriteCostText: item.cacheWriteCostPerMillion.map { String($0) } ?? "",
            compactionThresholdText: item.compactionThreshold ?? ""
        )
    }

    private func displayName(forProviderOrderKey key: String) -> String {
        if let match = providers.first(where: {
            $0.kind.rawValue.caseInsensitiveCompare(key) == .orderedSame || $0.id.uuidString == key
        }) {
            return match.displayName
        }
        return key
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return "\(count / 1_000_000)M"
        }
        if count >= 1_000 {
            return "\(count / 1_000)K"
        }
        return "\(count)"
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    // MARK: - Subviews (Editor Sheets)

    private struct RoleAssignmentEditorSheet: View {
        @State private var draft: RoleEditorDraft
        let catalogOptions: [CatalogModelOption]
        @Binding var searchText: String
        let onSave: (RoleEditorDraft) -> Void
        let onClear: (String) -> Void
        let onCancel: () -> Void

        init(
            draft: RoleEditorDraft,
            catalogOptions: [CatalogModelOption],
            searchText: Binding<String>,
            onSave: @escaping (RoleEditorDraft) -> Void,
            onClear: @escaping (String) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self._draft = State(initialValue: draft)
            self.catalogOptions = catalogOptions
            self._searchText = searchText
            self.onSave = onSave
            self.onClear = onClear
            self.onCancel = onCancel
        }

        private var filteredCatalog: [CatalogModelOption] {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return catalogOptions }
            return catalogOptions.filter {
                $0.id.lowercased().contains(trimmed)
                    || $0.displayName.lowercased().contains(trimmed)
                    || $0.providerName.lowercased().contains(trimmed)
            }
        }

        private var trimmedRole: String {
            draft.roleName.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var trimmedModelSpec: String {
            draft.modelSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var isRoleValid: Bool {
            !trimmedRole.isEmpty && !trimmedRole.contains(" ") && !trimmedRole.contains("/")
        }

        private var canSaveRole: Bool {
            guard isRoleValid else { return false }
            if !draft.isBuiltIn && trimmedModelSpec.isEmpty {
                return false
            }
            return true
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section("Role") {
                        if draft.isBuiltIn {
                            LabeledContent("Role") {
                                Text("@\(draft.roleName)")
                                    .font(.headline.monospaced())
                            }
                        } else {
                            TextField("Custom role name (e.g. architect, dev, review)", text: $draft.roleName)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                            if !trimmedRole.isEmpty && !isRoleValid {
                                Text("Role name cannot contain spaces or slashes.")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }

                    Section("Model Spec & Thinking Level") {
                        TextField("provider/model or @role (e.g. anthropic/claude-sonnet-4-5)", text: $draft.modelSpec)
                            .font(.subheadline.monospaced())
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        if !draft.isBuiltIn && trimmedModelSpec.isEmpty {
                            Text("Custom roles require a provider/model spec or @role alias.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        Picker("Thinking Level", selection: $draft.thinkingLevel) {
                            Text("Default (Auto/Model)").tag(OmpThinkingLevel?.none)
                            ForEach(OmpThinkingLevel.allCases) { level in
                                Text(level.displayName).tag(OmpThinkingLevel?.some(level))
                            }
                        }
                    }

                    Section("Discovered Models (\(filteredCatalog.count))") {
                        TextField("Filter catalog models…", text: $searchText)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        if filteredCatalog.isEmpty {
                            Text("No cached catalog models match. Refresh models under AI Providers or type provider/model above.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(filteredCatalog) { option in
                                Button {
                                    draft.modelSpec = option.id
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(option.id)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.primary)
                                            Text(option.providerName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if draft.modelSpec == option.id {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if draft.isBuiltIn || !draft.modelSpec.isEmpty {
                        Section {
                            Button("Clear Role Assignment", role: .destructive) {
                                onClear(trimmedRole)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                .navigationTitle(draft.isBuiltIn ? "Edit @\(draft.roleName)" : "Role Assignment")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            onSave(draft)
                        }
                        .disabled(!canSaveRole)
                    }
                }
            }
        }
    }

    private struct ModelOverrideEditorSheet: View {
        @State private var draft: OverrideEditorDraft
        let providers: [LLMProviderConfig]
        let catalogOptions: [CatalogModelOption]
        let onSave: (OmpModelOverride) -> Void
        let onCancel: () -> Void

        init(
            draft: OverrideEditorDraft,
            providers: [LLMProviderConfig],
            catalogOptions: [CatalogModelOption],
            onSave: @escaping (OmpModelOverride) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self._draft = State(initialValue: draft)
            self.providers = providers
            self.catalogOptions = catalogOptions
            self.onSave = onSave
            self.onCancel = onCancel
        }

        private var trimmedProviderKey: String {
            draft.providerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var trimmedModelID: String {
            draft.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var trimmedThreshold: String {
            draft.compactionThresholdText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var isProviderKeyValid: Bool {
            !trimmedProviderKey.isEmpty
                && !trimmedProviderKey.contains("/")
                && !trimmedProviderKey.contains("..")
        }

        private var contextWindowValidation: (valid: Bool, value: Int?) {
            Self.parseOptionalPositiveInt(draft.contextWindowText)
        }

        private var maxTokensValidation: (valid: Bool, value: Int?) {
            Self.parseOptionalPositiveInt(draft.maxTokensText)
        }

        private var inputCostValidation: (valid: Bool, value: Double?) {
            Self.parseOptionalNonNegativeDouble(draft.inputCostText)
        }

        private var outputCostValidation: (valid: Bool, value: Double?) {
            Self.parseOptionalNonNegativeDouble(draft.outputCostText)
        }

        private var cacheReadCostValidation: (valid: Bool, value: Double?) {
            Self.parseOptionalNonNegativeDouble(draft.cacheReadCostText)
        }

        private var cacheWriteCostValidation: (valid: Bool, value: Double?) {
            Self.parseOptionalNonNegativeDouble(draft.cacheWriteCostText)
        }

        private var isThresholdValid: Bool {
            trimmedThreshold.isEmpty || OmpModelOverride.isValidCompactionThreshold(trimmedThreshold)
        }

        private var canSave: Bool {
            isProviderKeyValid
                && !trimmedModelID.isEmpty
                && contextWindowValidation.valid
                && maxTokensValidation.valid
                && isThresholdValid
                && inputCostValidation.valid
                && outputCostValidation.valid
                && cacheReadCostValidation.valid
                && cacheWriteCostValidation.valid
        }

        private static func parseOptionalPositiveInt(_ raw: String) -> (valid: Bool, value: Int?) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return (true, nil) }
            guard let parsed = Int(trimmed), parsed > 0 else {
                return (false, nil)
            }
            return (true, parsed)
        }

        private static func parseOptionalNonNegativeDouble(_ raw: String) -> (valid: Bool, value: Double?) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return (true, nil) }
            guard let parsed = Double(trimmed), parsed.isFinite, parsed >= 0 else {
                return (false, nil)
            }
            return (true, parsed)
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section("Target Model") {
                        TextField("Provider Key (e.g. anthropic, openRouter, *)", text: $draft.providerKey)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        if !trimmedProviderKey.isEmpty && !isProviderKeyValid {
                            Text("Provider key cannot contain '/' or '..'.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        if !providers.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    presetChip("*") { draft.providerKey = "*" }
                                    ForEach(providers) { provider in
                                        presetChip(provider.kind.rawValue) {
                                            draft.providerKey = provider.kind.rawValue
                                        }
                                    }
                                }
                            }
                        }

                        TextField("Model ID or pattern (e.g. claude-sonnet-4-5, claude-*)", text: $draft.modelID)
                            .font(.subheadline.monospaced())
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        let matchingModels = catalogOptions.filter {
                            draft.providerKey == "*" || $0.providerKind.caseInsensitiveCompare(trimmedProviderKey) == .orderedSame
                        }
                        if !matchingModels.isEmpty {
                            Menu {
                                ForEach(matchingModels) { option in
                                    Button(option.modelID) {
                                        draft.modelID = option.modelID
                                    }
                                }
                            } label: {
                                Label("Pick Discovered Model", systemImage: "cpu")
                                    .frame(minHeight: 44)
                            }
                        }
                    }

                    Section("Context & Tokens") {
                        TextField("Context Window (e.g. 200000 or 1048576)", text: $draft.contextWindowText)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif

                        if !contextWindowValidation.valid {
                            Text("Context window must be a positive integer greater than 0.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        HStack(spacing: 8) {
                            presetChip("128K") { draft.contextWindowText = "131072" }
                            presetChip("200K") { draft.contextWindowText = "200000" }
                            presetChip("1M") { draft.contextWindowText = "1048576" }
                        }

                        TextField("Max Output Tokens (optional)", text: $draft.maxTokensText)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif

                        if !maxTokensValidation.valid {
                            Text("Max output tokens must be a positive integer greater than 0.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        Picker("Reasoning Support", selection: $draft.reasoningSelection) {
                            ForEach(OptionalBoolSelection.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                    }

                    Section("Compaction Threshold") {
                        TextField("e.g. 80%, 400000, or f500000", text: $draft.compactionThresholdText)
                            .font(.subheadline.monospaced())
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        HStack(spacing: 8) {
                            presetChip("80%") { draft.compactionThresholdText = "80%" }
                            presetChip("400K") { draft.compactionThresholdText = "400000" }
                            presetChip("f500k") { draft.compactionThresholdText = "f500000" }
                        }

                        if !isThresholdValid {
                            Text("Invalid threshold. Use percentage (e.g. 80%), positive integer (400000), or fixed trigger (f500000).")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    Section("Token Cost Overrides (USD / 1M tokens)") {
                        TextField("Input USD / 1M", text: $draft.inputCostText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                        if !inputCostValidation.valid {
                            Text("Input cost must be a valid non-negative number.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Output USD / 1M", text: $draft.outputCostText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                        if !outputCostValidation.valid {
                            Text("Output cost must be a valid non-negative number.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Cache Read USD / 1M (optional)", text: $draft.cacheReadCostText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                        if !cacheReadCostValidation.valid {
                            Text("Cache read cost must be a valid non-negative number.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Cache Write USD / 1M (optional)", text: $draft.cacheWriteCostText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                        if !cacheWriteCostValidation.valid {
                            Text("Cache write cost must be a valid non-negative number.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle(draft.originalID == nil ? "New Model Override" : "Edit Model Override")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let override = OmpModelOverride(
                                providerKey: trimmedProviderKey,
                                modelID: trimmedModelID,
                                contextWindow: contextWindowValidation.value,
                                maxTokens: maxTokensValidation.value,
                                reasoning: draft.reasoningSelection.boolValue,
                                inputCostPerMillion: inputCostValidation.value,
                                outputCostPerMillion: outputCostValidation.value,
                                cacheReadCostPerMillion: cacheReadCostValidation.value,
                                cacheWriteCostPerMillion: cacheWriteCostValidation.value,
                                compactionThreshold: trimmedThreshold.isEmpty ? nil : trimmedThreshold
                            )
                            onSave(override)
                        }
                        .disabled(!canSave)
                    }
                }
            }
        }

        private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
            Button(title, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minWidth: 44, minHeight: 44)
        }
    }
}
