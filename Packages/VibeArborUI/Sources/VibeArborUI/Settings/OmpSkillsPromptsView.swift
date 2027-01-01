import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Manages `oh-my-pi` reusable skills (`skills/<slug>/SKILL.md`) and slash-command prompt templates (`prompts/<slug>.md`).
public struct OmpSkillsPromptsView: View {
    private enum ActiveTab: String, CaseIterable, Identifiable {
        case skills = "Skills"
        case prompts = "Prompt Templates"

        var id: String { rawValue }
    }

    private struct SkillDraft: Identifiable {
        let id = UUID()
        let isNew: Bool
        var slug: String
        var name: String
        var description: String
        var enabled: Bool
        var body: String
    }

    private struct PromptDraft: Identifiable {
        let id = UUID()
        let isNew: Bool
        var slug: String
        var description: String
        var body: String
    }

    private let ompConfigStore: OmpConfigurationStore
    private let onChanged: @Sendable () -> Void

    @State private var activeTab: ActiveTab = .skills
    @State private var skills: [OmpSkillDocument] = []
    @State private var prompts: [OmpPromptTemplateDocument] = []

    @State private var skillDraft: SkillDraft?
    @State private var promptDraft: PromptDraft?

    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        ompConfigStore: OmpConfigurationStore,
        onChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.ompConfigStore = ompConfigStore
        self.onChanged = onChanged
    }

    public var body: some View {
        Form {
            Section {
                Picker("Category", selection: $activeTab) {
                    ForEach(ActiveTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
            }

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

            switch activeTab {
            case .skills:
                starterSkillsSection
                savedSkillsSection
            case .prompts:
                starterPromptsSection
                savedPromptsSection
            }
        }
        .navigationTitle("Skills & Prompt Templates")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    switch activeTab {
                    case .skills:
                        skillDraft = SkillDraft(
                            isNew: true,
                            slug: "",
                            name: "",
                            description: "",
                            enabled: true,
                            body: ""
                        )
                    case .prompts:
                        promptDraft = PromptDraft(
                            isNew: true,
                            slug: "",
                            description: "",
                            body: ""
                        )
                    }
                } label: {
                    Label(activeTab == .skills ? "New Skill" : "New Prompt", systemImage: "plus")
                }
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .task {
            reloadData()
        }
        .sheet(item: $skillDraft) { draft in
            SkillEditorSheet(
                draft: draft,
                onSave: { doc in
                    saveSkill(doc)
                    skillDraft = nil
                },
                onDelete: draft.isNew ? nil : { slug in
                    deleteSkill(slug: slug)
                    skillDraft = nil
                },
                onCancel: {
                    skillDraft = nil
                }
            )
        }
        .sheet(item: $promptDraft) { draft in
            PromptEditorSheet(
                draft: draft,
                onSave: { doc in
                    savePrompt(doc)
                    promptDraft = nil
                },
                onDelete: draft.isNew ? nil : { slug in
                    deletePrompt(slug: slug)
                    promptDraft = nil
                },
                onCancel: {
                    promptDraft = nil
                }
            )
        }
    }

    // MARK: - Skills

    private var starterSkillsSection: some View {
        Section {
            ForEach(OmpConfigurationStore.starterSkillTemplates) { starter in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(starter.name)
                            .font(.subheadline.weight(.semibold))
                        Text(starter.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        addStarterSkill(starter)
                    } label: {
                        Label("Install", systemImage: "plus.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
        } header: {
            Text("Starter Skill Templates")
        }
    }

    private var savedSkillsSection: some View {
        Section {
            if skills.isEmpty {
                ContentUnavailableView(
                    "No Skills Configured",
                    systemImage: "lightbulb",
                    description: Text("Install a starter template above or tap + to add a reusable skill under skills/<slug>/SKILL.md.")
                )
            } else {
                ForEach(skills) { skill in
                    HStack(spacing: 10) {
                        Button {
                            skillDraft = SkillDraft(
                                isNew: false,
                                slug: skill.slug,
                                name: skill.name,
                                description: skill.description,
                                enabled: skill.enabled,
                                body: skill.body
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(skill.name)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if !skill.enabled {
                                        Text("Disabled")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text("skills/\(skill.slug)/SKILL.md")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Text(skill.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            deleteSkill(slug: skill.slug)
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
            Text("Saved Skills (\(skills.count))")
        }
    }

    // MARK: - Prompt Templates

    private var starterPromptsSection: some View {
        Section {
            ForEach(OmpConfigurationStore.starterPromptTemplates) { starter in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("/\(starter.slug)")
                            .font(.subheadline.weight(.semibold).monospaced())
                        Text(starter.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        addStarterPrompt(starter)
                    } label: {
                        Label("Install", systemImage: "plus.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
        } header: {
            Text("Starter Prompt Templates")
        }
    }

    private var savedPromptsSection: some View {
        Section {
            if prompts.isEmpty {
                ContentUnavailableView(
                    "No Prompt Templates",
                    systemImage: "text.bubble",
                    description: Text("Install a starter template or tap + to add a /slash command under prompts/<slug>.md.")
                )
            } else {
                ForEach(prompts) { prompt in
                    HStack(spacing: 10) {
                        Button {
                            promptDraft = PromptDraft(
                                isNew: false,
                                slug: prompt.slug,
                                description: prompt.description,
                                body: prompt.body
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("/\(prompt.slug)")
                                    .font(.headline.monospaced())
                                    .foregroundStyle(.primary)
                                Text("prompts/\(prompt.slug).md")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                if !prompt.description.isEmpty {
                                    Text(prompt.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            deletePrompt(slug: prompt.slug)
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
            Text("Saved Prompt Templates (\(prompts.count))")
        }
    }

    // MARK: - Actions

    private func reloadData() {
        do {
            let snapshot = try ompConfigStore.loadSnapshot()
            skills = snapshot.skills
            prompts = snapshot.prompts
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func addStarterSkill(_ starter: OmpSkillDocument) {
        let existing = Set(skills.map(\.slug))
        var slug = starter.slug
        var suffix = 2
        while existing.contains(slug) {
            slug = "\(starter.slug)-\(suffix)"
            suffix += 1
        }
        var copy = starter
        copy.slug = slug
        saveSkill(copy)
    }

    private func saveSkill(_ doc: OmpSkillDocument) {
        errorBanner = nil
        do {
            try ompConfigStore.saveSkill(doc)
            statusBanner = "Saved skill 'skills/\(doc.slug)/SKILL.md'."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteSkill(slug: String) {
        errorBanner = nil
        do {
            try ompConfigStore.deleteSkill(slug: slug)
            statusBanner = "Deleted skill '\(slug)'."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func addStarterPrompt(_ starter: OmpPromptTemplateDocument) {
        let existing = Set(prompts.map(\.slug))
        var slug = starter.slug
        var suffix = 2
        while existing.contains(slug) {
            slug = "\(starter.slug)-\(suffix)"
            suffix += 1
        }
        var copy = starter
        copy.slug = slug
        savePrompt(copy)
    }

    private func savePrompt(_ doc: OmpPromptTemplateDocument) {
        errorBanner = nil
        do {
            try ompConfigStore.savePrompt(doc)
            statusBanner = "Saved prompt template '/\(doc.slug)'."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deletePrompt(slug: String) {
        errorBanner = nil
        do {
            try ompConfigStore.deletePrompt(slug: slug)
            statusBanner = "Deleted prompt template '/\(slug)'."
            reloadData()
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    // MARK: - Sheets

    private struct SkillEditorSheet: View {
        @State private var draft: SkillDraft
        let onSave: (OmpSkillDocument) -> Void
        let onDelete: ((String) -> Void)?
        let onCancel: () -> Void

        init(
            draft: SkillDraft,
            onSave: @escaping (OmpSkillDocument) -> Void,
            onDelete: ((String) -> Void)?,
            onCancel: @escaping () -> Void
        ) {
            self._draft = State(initialValue: draft)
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
            let explicit = draft.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            if !explicit.isEmpty {
                return explicit.lowercased()
            }
            return trimmedName
                .lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }

        private var nameError: String? {
            if trimmedName.isEmpty {
                return "Skill name is required."
            }
            if trimmedName.contains("/") || trimmedName.contains("\\") {
                return "Skill name cannot contain '/' or '\\'."
            }
            do {
                _ = try OmpConfigurationStore.validateSlug(effectiveSlug)
            } catch {
                return error.localizedDescription
            }
            return nil
        }

        private var canSave: Bool {
            nameError == nil && !trimmedDescription.isEmpty
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section("Metadata") {
                        TextField("Skill Name (e.g. Web UI & Accessibility)", text: $draft.name)
                        if draft.isNew {
                            TextField("Slug (optional, defaults from name)", text: $draft.slug)
                                .font(.caption.monospaced())
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        } else {
                            LabeledContent("Path") {
                                Text("skills/\(draft.slug)/SKILL.md")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let nameError {
                            Text(nameError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Description (required by oh-my-pi discovery)", text: $draft.description, axis: .vertical)
                            .lineLimit(2...4)

                        if trimmedDescription.isEmpty {
                            Text("Description is required by oh-my-pi skill discovery (scanSkillsFromDir).")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        Toggle("Skill Enabled", isOn: $draft.enabled)
                    }

                    Section("Skill Instructions (Markdown)") {
                        TextEditor(text: $draft.body)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 220)
                    }

                    if let onDelete {
                        Section {
                            Button("Delete Skill", role: .destructive) {
                                onDelete(draft.slug)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                .navigationTitle(draft.isNew ? "New Skill" : "Edit Skill")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            onSave(
                                OmpSkillDocument(
                                    slug: effectiveSlug,
                                    name: trimmedName,
                                    description: trimmedDescription,
                                    enabled: draft.enabled,
                                    body: draft.body
                                )
                            )
                        }
                        .disabled(!canSave)
                    }
                }
            }
        }
    }

    private struct PromptEditorSheet: View {
        @State private var draft: PromptDraft
        let onSave: (OmpPromptTemplateDocument) -> Void
        let onDelete: ((String) -> Void)?
        let onCancel: () -> Void

        init(
            draft: PromptDraft,
            onSave: @escaping (OmpPromptTemplateDocument) -> Void,
            onDelete: ((String) -> Void)?,
            onCancel: @escaping () -> Void
        ) {
            self._draft = State(initialValue: draft)
            self.onSave = onSave
            self.onDelete = onDelete
            self.onCancel = onCancel
        }

        private var effectiveSlug: String {
            draft.slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        private var slugError: String? {
            do {
                _ = try OmpConfigurationStore.validateSlug(effectiveSlug)
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section("Slash Command") {
                        if draft.isNew {
                            TextField("Command slug (e.g. review-pr)", text: $draft.slug)
                                .font(.subheadline.monospaced())
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        } else {
                            LabeledContent("File") {
                                Text("prompts/\(draft.slug).md")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack {
                            Text("Invocation Preview")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(effectiveSlug.isEmpty ? "/command" : "/\(effectiveSlug)")
                                .font(.subheadline.weight(.semibold).monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }

                        if let slugError, !draft.slug.isEmpty {
                            Text(slugError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        TextField("Description (optional)", text: $draft.description, axis: .vertical)
                            .lineLimit(2...3)
                    }

                    Section {
                        TextEditor(text: $draft.body)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 220)
                    } header: {
                        Text("Prompt Body (Markdown)")
                    } footer: {
                        Text("Use $ARGUMENTS for the full argument string or $1, $2 for positional arguments passed after /\(effectiveSlug.isEmpty ? "slug" : effectiveSlug).")
                    }

                    if let onDelete {
                        Section {
                            Button("Delete Prompt Template", role: .destructive) {
                                onDelete(draft.slug)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                .navigationTitle(draft.isNew ? "New Prompt Template" : "/\(draft.slug)")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            onSave(
                                OmpPromptTemplateDocument(
                                    slug: effectiveSlug,
                                    description: draft.description.trimmingCharacters(in: .whitespacesAndNewlines),
                                    body: draft.body
                                )
                            )
                        }
                        .disabled(slugError != nil)
                    }
                }
            }
        }
    }
}
