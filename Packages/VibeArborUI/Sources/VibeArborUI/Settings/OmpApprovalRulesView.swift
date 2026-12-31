import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Manages fine-grained `OmpApprovalRule` policies evaluated by `ACPPermissionPolicy`.
public struct OmpApprovalRulesView: View {
    private struct QuickPreset: Identifiable {
        let id: String
        let title: String
        let scope: OmpApprovalRuleScope
        let pattern: String
        let action: OmpApprovalRuleAction
        let note: String
    }

    private static let quickPresets: [QuickPreset] = [
        QuickPreset(
            id: "deny-git-push-force",
            title: "Deny git push --force",
            scope: .commandPrefix,
            pattern: "git push --force",
            action: .deny,
            note: "Block force pushes unless manually executed"
        ),
        QuickPreset(
            id: "ask-bun-add",
            title: "Ask bun add",
            scope: .commandPrefix,
            pattern: "bun add",
            action: .ask,
            note: "Confirm before installing new dependencies"
        ),
        QuickPreset(
            id: "allow-docs-swift",
            title: "Allow docs.swift.org",
            scope: .domain,
            pattern: "docs.swift.org",
            action: .allow,
            note: "Trusted Apple Swift documentation"
        ),
    ]

    private let ompConfigStore: OmpConfigurationStore
    private let onChanged: @Sendable () -> Void

    @State private var rules: [OmpApprovalRule] = []
    @State private var scopeInput: OmpApprovalRuleScope = .commandPrefix
    @State private var patternInput = ""
    @State private var actionInput: OmpApprovalRuleAction = .ask
    @State private var noteInput = ""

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
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Inviolable Security Boundaries")
                            .font(.subheadline.weight(.semibold))
                        Text("Sandbox confinement, VibeArborInternal.noindex/db/, symlinks escaping the worktree, and sensitive files (.env, .pem, .key) can never be bypassed by any Allow rule. Custom Deny and Ask rules always take precedence even in Yolo mode; Custom Allow rules can auto-approve tools in Always ask / Write modes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.blue)
                }
                .padding(.vertical, 2)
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

            quickPresetsSection
            configuredRulesSection
            addCustomRuleSection
        }
        .navigationTitle("Approval Rules")
        .task {
            reloadRules()
        }
    }

    private var quickPresetsSection: some View {
        Section {
            ForEach(Self.quickPresets) { preset in
                Button {
                    addRule(
                        OmpApprovalRule(
                            scope: preset.scope,
                            pattern: preset.pattern,
                            action: preset.action,
                            enabled: true,
                            note: preset.note
                        )
                    )
                } label: {
                    HStack(spacing: 10) {
                        actionBadge(preset.action)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("\(preset.scope.displayName): \(preset.pattern)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Quick-Add Presets")
        }
    }

    private var configuredRulesSection: some View {
        Section {
            if rules.isEmpty {
                ContentUnavailableView(
                    "No Custom Approval Rules",
                    systemImage: "checklist",
                    description: Text("Add quick presets above or define a custom Allow, Ask, or Deny rule below.")
                )
            } else {
                ForEach(rules) { rule in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            scopeBadge(rule.scope)
                            actionBadge(rule.action)
                            Spacer()
                            Toggle(
                                "Enabled",
                                isOn: Binding(
                                    get: { rule.enabled },
                                    set: { newValue in
                                        toggleRule(id: rule.id, enabled: newValue)
                                    }
                                )
                            )
                            .labelsHidden()
                            Button(role: .destructive) {
                                deleteRule(id: rule.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }

                        Text(rule.pattern)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(rule.enabled ? .primary : .secondary)

                        if !rule.note.isEmpty {
                            Text(rule.note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Configured Rules (\(rules.count))")
        }
    }

    private var addCustomRuleSection: some View {
        Section {
            Picker("Scope", selection: $scopeInput) {
                ForEach(OmpApprovalRuleScope.allCases) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }

            TextField(patternPlaceholder, text: $patternInput)
                .font(.subheadline.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

            Picker("Action", selection: $actionInput) {
                ForEach(OmpApprovalRuleAction.allCases) { action in
                    Text(action.displayName).tag(action)
                }
            }
            .pickerStyle(.segmented)

            TextField("Note (optional)", text: $noteInput)

            Button {
                let trimmedPattern = patternInput.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedPattern.isEmpty else { return }
                addRule(
                    OmpApprovalRule(
                        scope: scopeInput,
                        pattern: trimmedPattern,
                        action: actionInput,
                        enabled: true,
                        note: noteInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
                patternInput = ""
                noteInput = ""
            } label: {
                Label("Add Approval Rule", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(patternInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Add Custom Rule")
        } footer: {
            Text("Precedence: Deny > Inviolable Sensitive-File Guard > Ask > Allow.")
        }
    }

    private var patternPlaceholder: String {
        switch scopeInput {
        case .tool:
            return "Tool kind (e.g. gitCommand, bunCommand, webFetch)"
        case .commandPrefix:
            return "Command prefix (e.g. git push, bun test)"
        case .domain:
            return "Domain host (e.g. docs.swift.org)"
        }
    }

    private func reloadRules() {
        errorBanner = nil
        do {
            rules = try ompConfigStore.loadApprovalRules()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func addRule(_ rule: OmpApprovalRule) {
        let normalizedPattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPattern.isEmpty else { return }

        var updated = rules
        if let existingIdx = updated.firstIndex(where: {
            $0.scope == rule.scope
                && $0.action == rule.action
                && $0.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(normalizedPattern) == .orderedSame
        }) {
            if updated[existingIdx].enabled {
                errorBanner = nil
                statusBanner = "Rule '\(normalizedPattern)' (\(rule.action.displayName)) is already configured."
                return
            }
            updated[existingIdx].enabled = true
            persistRules(updated, message: "Re-enabled existing \(rule.action.displayName) rule for '\(normalizedPattern)'.")
            return
        }

        var normalizedRule = rule
        normalizedRule.pattern = normalizedPattern
        updated.append(normalizedRule)
        persistRules(updated, message: "Added \(rule.action.displayName) rule for '\(normalizedPattern)'.")
    }

    private func toggleRule(id: UUID, enabled: Bool) {
        var updated = rules
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[idx].enabled = enabled
        persistRules(updated, message: enabled ? "Enabled approval rule." : "Disabled approval rule.")
    }

    private func deleteRule(id: UUID) {
        let updated = rules.filter { $0.id != id }
        persistRules(updated, message: "Deleted approval rule.")
    }

    private func persistRules(_ updated: [OmpApprovalRule], message: String) {
        errorBanner = nil
        do {
            try ompConfigStore.saveApprovalRules(updated)
            rules = updated
            statusBanner = message
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func scopeBadge(_ scope: OmpApprovalRuleScope) -> some View {
        Text(scope.displayName)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.14), in: Capsule())
            .foregroundStyle(.secondary)
    }

    private func actionBadge(_ action: OmpApprovalRuleAction) -> some View {
        let tint: Color = switch action {
        case .allow: .green
        case .ask: .orange
        case .deny: .red
        }
        return Text(action.displayName)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}
