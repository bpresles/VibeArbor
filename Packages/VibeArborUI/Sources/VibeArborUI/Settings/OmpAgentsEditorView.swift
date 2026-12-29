import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Guided editor for custom `oh-my-pi` subagents (`agents/*.md`) and task budgets (`task.agentSoftRequestBudget` / `task.disabledAgents`).
public struct OmpAgentsEditorView: View {
    private enum SpawnsKind: String, CaseIterable, Identifiable {
        case none
        case all
        case allowlist

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return "None"
            case .all: return "All (*)"
            case .allowlist: return "Allowlist"
            }
        }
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

    private struct AgentEditorDraft: Identifiable {
        let id = UUID()
        let isNew: Bool
        var slug: String
        var name: String
        var description: String
        var models: [String]
        var thinkingLevel: OmpThinkingLevel?
        var useDefaultToolset: Bool
        var selectedTools: Set<String>
        var spawnsKind: SpawnsKind
        var spawnsAllowlistText: String
        var memorySelection: OptionalBoolSelection
        var hasSoftBudget: Bool
        var softRequestBudget: Int
        var isDisabled: Bool
        var systemPrompt: String
    }

    private static let availableTools: [String] = [
        "read", "write", "edit", "grep", "find",
        "bash", "git", "varbor", "web_fetch", "web_search", "task",
    ]

    private static let roleAliases: [String] = [
        "@plan", "@slow", "@default", "@smol", "@task", "@tiny",
    ]

    private let ompConfigStore: OmpConfigurationStore
    private let llmProviderStore: LLMProviderStore
    private let modelCatalogService: ProviderModelCatalogService
    private let onChanged: @Sendable () -> Void

    @State private var agents: [OmpCustomAgentSpec] = []
    @State private var catalogModelSpecs: [String] = []
    @State private var editorDraft: AgentEditorDraft?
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

            cloneBuiltInSection
            customAgentsSection
        }
        .navigationTitle("Custom Agents")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editorDraft = AgentEditorDraft(
                        isNew: true,
                        slug: "",
                        name: "",
                        description: "",
                        models: ["@default"],
                        thinkingLevel: nil,
                        useDefaultToolset: true,
                        selectedTools: Set(Self.availableTools),
                        spawnsKind: .none,
                        spawnsAllowlistText: "",
                        memorySelection: .inherit,
                        hasSoftBudget: false,
                        softRequestBudget: 12,
                        isDisabled: false,
                        systemPrompt: ""
                    )
                } label: {
                    Label("New Agent", systemImage: "plus")
                }
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .task {
            reloadData()
        }
        .sheet(item: $editorDraft) { draft in
            AgentEditorSheet(
                draft: draft,
                catalogModelSpecs: catalogModelSpecs,
                availableTools: Self.availableTools,
                roleAliases: Self.roleAliases,
                onSave: { spec in
                    saveAgent(spec)
                    editorDraft = nil
                },
                onDelete: draft.isNew ? nil : { slug in
                    deleteAgent(slug: slug)
                    editorDraft = nil
                },
                onCancel: {
                    editorDraft = nil
                }
            )
        }
    }

    // MARK: - Clone Built-in Templates

    private var cloneBuiltInSection: some View {
        Section {
            ForEach(OmpConfigurationStore.builtInAgentTemplates) { template in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(template.name)
                            .font(.subheadline.weight(.semibold).monospaced())
                        Text(template.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        cloneBuiltInTemplate(template)
                    } label: {
                        Label("Clone", systemImage: "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
        } header: {
            Text("Clone Built-In Example (1-Tap)")
        } footer: {
            Text("Clones one of the 4 curated agent templates into agents/*.md for immediate editing.")
        }
    }

    // MARK: - Custom Agents List

    private var customAgentsSection: some View {
        Section {
            if agents.isEmpty {
                ContentUnavailableView(
                    "No Custom Agents",
                    systemImage: "person.3.sequence",
                    description: Text("Clone a built-in example above or tap + to create a specialized agent under agents/*.md.")
                )
            } else {
                ForEach(agents) { agent in
                    HStack(spacing: 10) {
                        Button {
                            editorDraft = makeDraft(from: agent)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text(agent.name)
                                        .font(.headline.monospaced())
                                        .foregroundStyle(.primary)
                                    if agent.isDisabled {
                                        badge("Disabled", tint: .red)
                                    }
                                    if let budget = agent.softRequestBudget {
                                        badge("Budget \(budget)", tint: .orange)
                                    }
                                }

                                if !agent.description.isEmpty {
                                    Text(agent.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }

                                if !agent.models.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(agent.models, id: \.self) { model in
                                                badge(model, tint: .purple)
                                            }
                                            if let level = agent.thinkingLevel {
                                                badge(level.rawValue, tint: .blue)
                                            }
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            deleteAgent(slug: agent.slug)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }
        } header: {
            Text("Custom Agents (\(agents.count))")
        }
    }

    // MARK: - Actions

    private func reloadData() {
        do {
            agents = try ompConfigStore.loadSnapshot().agents
            let providers = (try? llmProviderStore.listProviders()) ?? []
            let catalogs = modelCatalogService.allCachedCatalogs()
            var specs: [String] = []
            for provider in providers {
                let cached = catalogs[provider.id]?.models ?? []
                if cached.isEmpty {
                    let def = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !def.isEmpty {
                        specs.append("\(provider.kind.rawValue)/\(def)")
                    }
                } else {
                    for model in cached {
                        specs.append("\(provider.kind.rawValue)/\(model.id)")
                    }
                }
            }
            catalogModelSpecs = Array(Set(specs)).sorted()
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func cloneBuiltInTemplate(_ template: OmpCustomAgentSpec) {
        errorBanner = nil
        let existingSlugs = Set(agents.map(\.slug))
        var targetSlug = template.slug
        var suffix = 2
        while existingSlugs.contains(targetSlug) {
            targetSlug = "\(template.slug)-\(suffix)"
            suffix += 1
        }

        var copy = template
        copy.slug = targetSlug
        copy.name = targetSlug
        do {
            try ompConfigStore.saveAgent(copy)
            statusBanner = "Cloned '\(template.name)' as agents/\(targetSlug).md."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func saveAgent(_ spec: OmpCustomAgentSpec) {
        errorBanner = nil
        do {
            try ompConfigStore.saveAgent(spec)
            statusBanner = "Saved agent '\(spec.name)' (agents/\(spec.slug).md)."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteAgent(slug: String) {
        errorBanner = nil
        do {
            try ompConfigStore.deleteAgent(slug: slug)
            statusBanner = "Deleted agent '\(slug)'."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func makeDraft(from agent: OmpCustomAgentSpec) -> AgentEditorDraft {
        let spawnsKind: SpawnsKind
        let allowlistText: String
        switch agent.spawnsMode {
        case .none:
            spawnsKind = .none
            allowlistText = ""
        case .all:
            spawnsKind = .all
            allowlistText = ""
        case let .allowlist(items):
            spawnsKind = .allowlist
            allowlistText = items.joined(separator: ", ")
        }

        var seenModels = Set<String>()
        let uniqueModels = agent.models
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenModels.insert($0).inserted }

        return AgentEditorDraft(
            isNew: false,
            slug: agent.slug,
            name: agent.name,
            description: agent.description,
            models: uniqueModels,
            thinkingLevel: agent.thinkingLevel,
            useDefaultToolset: agent.tools == nil,
            selectedTools: Set(agent.tools ?? Self.availableTools),
            spawnsKind: spawnsKind,
            spawnsAllowlistText: allowlistText,
            memorySelection: OptionalBoolSelection.from(agent.memoryEnabled),
            hasSoftBudget: agent.softRequestBudget != nil,
            softRequestBudget: agent.softRequestBudget ?? 12,
            isDisabled: agent.isDisabled,
            systemPrompt: agent.systemPrompt
        )
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    // MARK: - Guided Agent Editor Sheet

    private struct AgentEditorSheet: View {
        @State private var draft: AgentEditorDraft
        @State private var customModelEntry = ""

        let catalogModelSpecs: [String]
        let availableTools: [String]
        let roleAliases: [String]
        let onSave: (OmpCustomAgentSpec) -> Void
        let onDelete: ((String) -> Void)?
        let onCancel: () -> Void

        init(
            draft: AgentEditorDraft,
            catalogModelSpecs: [String],
            availableTools: [String],
            roleAliases: [String],
            onSave: @escaping (OmpCustomAgentSpec) -> Void,
            onDelete: ((String) -> Void)?,
            onCancel: @escaping () -> Void
        ) {
            self._draft = State(initialValue: draft)
            self.catalogModelSpecs = catalogModelSpecs
            self.availableTools = availableTools
            self.roleAliases = roleAliases
            self.onSave = onSave
            self.onDelete = onDelete
            self.onCancel = onCancel
        }

        private var trimmedName: String {
            draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var trimmedDescription: String {
            draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var effectiveSlug: String {
            let source = draft.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                return source.lowercased()
            }
            return trimmedName
                .lowercased()
                .replacingOccurrences(of: " ", with: "-")
        }

        private var nameValidationError: String? {
            if trimmedName.isEmpty {
                return "Agent name is required."
            }
            if OmpConfigurationStore.reservedAgentNames.contains(trimmedName.lowercased()) {
                return "'\(trimmedName)' is a reserved oh-my-pi agent name and cannot be used."
            }
            do {
                _ = try OmpConfigurationStore.validateAgentSlug(effectiveSlug)
            } catch {
                return error.localizedDescription
            }
            return nil
        }

        private var isFormValid: Bool {
            nameValidationError == nil && !trimmedDescription.isEmpty
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section("Identity") {
                        TextField("Agent Name (e.g. rust-reviewer)", text: $draft.name)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif

                        if draft.isNew {
                            TextField("File Slug (optional, defaults from name)", text: $draft.slug)
                                .font(.caption.monospaced())
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        } else {
                            LabeledContent("File") {
                                Text("agents/\(draft.slug).md")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let error = nameValidationError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Short Description (required)", text: $draft.description, axis: .vertical)
                            .lineLimit(2...4)

                        if trimmedDescription.isEmpty {
                            Text("Description is required so the orchestrator knows when to delegate to this agent.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                    Section("Fallback Model Chain & Thinking") {
                        if draft.models.isEmpty {
                            Text("Uses default session model.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(draft.models, id: \.self) { model in
                                let index = draft.models.firstIndex(of: model) ?? 0
                                HStack {
                                    Text("#\(index + 1)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text(model)
                                        .font(.subheadline.monospaced())
                                    Spacer()
                                    Button(role: .destructive) {
                                        draft.models.removeAll { $0 == model }
                                    } label: {
                                        Image(systemName: "minus.circle.fill")
                                    }
                                    .buttonStyle(.borderless)
                                    .frame(minWidth: 44, minHeight: 44)
                                }
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(roleAliases, id: \.self) { alias in
                                    Button("+ \(alias)") {
                                        if !draft.models.contains(alias) {
                                            draft.models.append(alias)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .frame(minWidth: 44, minHeight: 44)
                                }
                            }
                        }

                        if !catalogModelSpecs.isEmpty {
                            Menu {
                                ForEach(catalogModelSpecs, id: \.self) { spec in
                                    Button(spec) {
                                        if !draft.models.contains(spec) {
                                            draft.models.append(spec)
                                        }
                                    }
                                }
                            } label: {
                                Label("Add from Discovered Catalog", systemImage: "cpu")
                                    .frame(minHeight: 44)
                            }
                        }

                        HStack {
                            TextField("Custom model or @role", text: $customModelEntry)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                            Button("Add") {
                                let clean = customModelEntry.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !clean.isEmpty else { return }
                                if !draft.models.contains(clean) {
                                    draft.models.append(clean)
                                }
                                customModelEntry = ""
                            }
                            .buttonStyle(.bordered)
                            .frame(minWidth: 44, minHeight: 44)
                            .disabled(customModelEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        Picker("Thinking Level", selection: $draft.thinkingLevel) {
                            Text("Default").tag(OmpThinkingLevel?.none)
                            ForEach(OmpThinkingLevel.allCases) { level in
                                Text(level.displayName).tag(OmpThinkingLevel?.some(level))
                            }
                        }
                    }

                    Section("Tools") {
                        Toggle("Use Default Toolset", isOn: $draft.useDefaultToolset)
                        if !draft.useDefaultToolset {
                            ForEach(availableTools, id: \.self) { tool in
                                Toggle(
                                    tool,
                                    isOn: Binding(
                                        get: { draft.selectedTools.contains(tool) },
                                        set: { isOn in
                                            if isOn {
                                                draft.selectedTools.insert(tool)
                                            } else {
                                                draft.selectedTools.remove(tool)
                                            }
                                        }
                                    )
                                )
                            }
                        }
                    }

                    Section("Delegation, Memory & Budget") {
                        Picker("Spawns Policy", selection: $draft.spawnsKind) {
                            ForEach(SpawnsKind.allCases) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                        if draft.spawnsKind == .allowlist {
                            TextField("Allowed agent slugs (comma-separated)", text: $draft.spawnsAllowlistText)
                                .font(.subheadline.monospaced())
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        }

                        Picker("Agent Memory", selection: $draft.memorySelection) {
                            ForEach(OptionalBoolSelection.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }

                        Toggle("Limit Soft Request Budget", isOn: $draft.hasSoftBudget)
                        if draft.hasSoftBudget {
                            Stepper(
                                value: $draft.softRequestBudget,
                                in: 0...500,
                                step: 1
                            ) {
                                LabeledContent("Soft Request Budget") {
                                    Text("\(draft.softRequestBudget)")
                                        .font(.subheadline.monospacedDigit())
                                }
                            }
                        }

                        Toggle("Disable Agent (task.disabledAgents)", isOn: $draft.isDisabled)
                    }

                    Section("System Prompt (Markdown)") {
                        TextEditor(text: $draft.systemPrompt)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 200)
                    }

                    if let onDelete {
                        Section {
                            Button("Delete Agent", role: .destructive) {
                                onDelete(draft.slug)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                .navigationTitle(draft.isNew ? "New Custom Agent" : "Edit \(draft.name)")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let spawnsMode: OmpAgentSpawnsMode = switch draft.spawnsKind {
                            case .none:
                                .none
                            case .all:
                                .all
                            case .allowlist:
                                .allowlist(
                                    draft.spawnsAllowlistText
                                        .split(separator: ",")
                                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        .filter { !$0.isEmpty }
                                )
                            }
                            let tools: [String]? = draft.useDefaultToolset
                                ? nil
                                : availableTools.filter { draft.selectedTools.contains($0) }

                            let spec = OmpCustomAgentSpec(
                                slug: effectiveSlug,
                                name: trimmedName,
                                description: trimmedDescription,
                                models: draft.models,
                                thinkingLevel: draft.thinkingLevel,
                                tools: tools,
                                spawnsMode: spawnsMode,
                                memoryEnabled: draft.memorySelection.boolValue,
                                softRequestBudget: draft.hasSoftBudget ? max(0, draft.softRequestBudget) : nil,
                                isDisabled: draft.isDisabled,
                                systemPrompt: draft.systemPrompt
                            )
                            onSave(spec)
                        }
                        .disabled(!isFormValid)
                    }
                }
            }
        }
    }
}
