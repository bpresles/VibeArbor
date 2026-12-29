import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Edits repository-level `AGENTS.md` and `CLAUDE.md` instruction files in the active worktree.
public struct WorkspaceAgentsDocView: View {
    private let activeWorktreePath: String
    private let docStore: WorkspaceAgentsDocStore
    private let isReadOnly: Bool
    private let onChanged: @Sendable () -> Void

    @State private var selectedKind: WorkspaceAgentsDocKind = .agentsMD
    @State private var content: String = ""
    @State private var fileExistsOnDisk = false
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        activeWorktreePath: String,
        docStore: WorkspaceAgentsDocStore = WorkspaceAgentsDocStore(),
        isReadOnly: Bool = false,
        onChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.activeWorktreePath = activeWorktreePath
        self.docStore = docStore
        self.isReadOnly = isReadOnly
        self.onChanged = onChanged
    }

    private var trimmedWorktreePath: String {
        activeWorktreePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var body: some View {
        Group {
            if trimmedWorktreePath.isEmpty {
                ContentUnavailableView(
                    "No Worktree Selected",
                    systemImage: "folder.badge.questionmark",
                    description: Text("No repository or worktree selected. Please select one in the Repositories & Worktrees section on the side panel.")
                )
            } else {
                editorForm
            }
        }
        .navigationTitle("AGENTS.md / CLAUDE.md")
        .task(id: trimmedWorktreePath) {
            loadCurrentDocument()
        }
        .onChange(of: selectedKind) { _, _ in
            statusBanner = nil
            loadCurrentDocument()
        }
    }

    private var editorForm: some View {
        Form {
            if isReadOnly {
                Section {
                    Label(
                        "Read & Export Only mode — unlock VibeArbor Pro to edit repository instruction files.",
                        systemImage: "lock.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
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

            Section {
                Picker("Document", selection: $selectedKind) {
                    ForEach(WorkspaceAgentsDocKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("Worktree") {
                    Text(URL(fileURLWithPath: trimmedWorktreePath).lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Status") {
                    Text(fileExistsOnDisk ? "Present on disk" : "Not created yet")
                        .font(.caption)
                        .foregroundStyle(fileExistsOnDisk ? .green : .secondary)
                }
            }

            Section {
                Menu {
                    ForEach(WorkspaceAgentsDocStore.templates) { template in
                        Button {
                            content = template.content
                            statusBanner = "Inserted '\(template.name)' template. Tap Save to write \(selectedKind.rawValue)."
                        } label: {
                            VStack(alignment: .leading) {
                                Text(template.name)
                                Text(template.summary)
                            }
                        }
                    }
                } label: {
                    Label("Insert Ready-to-Use Template", systemImage: "doc.text.fill")
                        .frame(minHeight: 44)
                }
                .disabled(isReadOnly)

                TextEditor(text: $content)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 280)
                    .disabled(isReadOnly)

                Button {
                    saveCurrentDocument()
                } label: {
                    Label("Save \(selectedKind.rawValue)", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isReadOnly)

                if fileExistsOnDisk {
                    Button(role: .destructive) {
                        deleteCurrentDocument()
                    } label: {
                        Label("Delete \(selectedKind.rawValue)", systemImage: "trash")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .disabled(isReadOnly)
                }
            } header: {
                Text("\(selectedKind.rawValue) Markdown")
            } footer: {
                Text("Saved at the active worktree root and rehydrated immediately into the oh-my-pi VFS.")
            }
        }
    }

    private func loadCurrentDocument() {
        guard !trimmedWorktreePath.isEmpty else { return }
        errorBanner = nil
        do {
            let loaded = try docStore.loadDocument(kind: selectedKind, worktreeRoot: trimmedWorktreePath)
            fileExistsOnDisk = loaded != nil
            content = loaded ?? ""
        } catch {
            fileExistsOnDisk = false
            content = ""
            errorBanner = error.localizedDescription
        }
    }

    private func saveCurrentDocument() {
        guard !isReadOnly, !trimmedWorktreePath.isEmpty else { return }
        errorBanner = nil
        do {
            try docStore.saveDocument(kind: selectedKind, content: content, worktreeRoot: trimmedWorktreePath)
            fileExistsOnDisk = true
            statusBanner = "Saved \(selectedKind.rawValue) and scheduled VFS rehydration."
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteCurrentDocument() {
        guard !isReadOnly, !trimmedWorktreePath.isEmpty else { return }
        errorBanner = nil
        do {
            try docStore.deleteDocument(kind: selectedKind, worktreeRoot: trimmedWorktreePath)
            fileExistsOnDisk = false
            content = ""
            statusBanner = "Deleted \(selectedKind.rawValue)."
            onChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }
}
