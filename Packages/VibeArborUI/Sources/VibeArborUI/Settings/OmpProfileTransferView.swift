import Foundation
import SwiftUI
import UniformTypeIdentifiers
import VibeArborContracts
import VibeArborCore

/// Secret-free `.omp-profile.zip` export (Mac <-> iPad AirDrop / Files) and validated import.
public struct OmpProfileTransferView: View {
    private struct ImportPreviewState: Identifiable {
        let id = UUID()
        let tempArchiveURL: URL
        let preview: OmpProfileArchivePreview
    }

    private let ompConfigStore: OmpConfigurationStore
    private let archiveService: OmpProfileArchiveService
    private let isReadOnly: Bool
    private let onChanged: @Sendable () -> Void

    @State private var exportedArchiveURL: URL?
    @State private var exportPreview: OmpProfileArchivePreview?
    @State private var isShowingImporter = false
    @State private var pendingImport: ImportPreviewState?
    @State private var unconfirmedImportTempURL: URL?
    @State private var isWorking = false

    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        ompConfigStore: OmpConfigurationStore,
        archiveService: OmpProfileArchiveService = OmpProfileArchiveService(),
        isReadOnly: Bool = false,
        onChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.ompConfigStore = ompConfigStore
        self.archiveService = archiveService
        self.isReadOnly = isReadOnly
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

            exportSection
            importSection
        }
        .navigationTitle("Profile Backup & Transfer")
        .fileImporter(
            isPresented: $isShowingImporter,
            allowedContentTypes: [.zip],
            allowsMultipleSelection: false
        ) { result in
            handleFileImporterResult(result)
        }
        .sheet(
            item: $pendingImport,
            onDismiss: {
                if let url = unconfirmedImportTempURL {
                    try? FileManager.default.removeItem(at: url)
                    unconfirmedImportTempURL = nil
                }
            }
        ) { pending in
            ImportPreviewConfirmationSheet(
                preview: pending.preview,
                onConfirm: {
                    confirmImport(pending)
                },
                onCancel: {
                    if let url = unconfirmedImportTempURL {
                        try? FileManager.default.removeItem(at: url)
                        unconfirmedImportTempURL = nil
                    }
                    pendingImport = nil
                }
            )
        }
        .onDisappear {
            cleanupTemporaryFiles()
        }
    }

    // MARK: - Export (Always Enabled, Including Read & Export Only)

    private var exportSection: some View {
        Section {
            Button {
                generateExportArchive()
            } label: {
                Label(
                    isWorking ? "Preparing Archive…" : "Generate Secret-Free .omp-profile.zip",
                    systemImage: "archivebox.fill"
                )
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isWorking)

            if let exportedArchiveURL, let exportPreview {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Zero Secrets Exported", systemImage: "checkmark.shield.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)

                    archiveSummaryRows(exportPreview)

                    ShareLink(item: exportedArchiveURL) {
                        Label("Share via AirDrop / Files / Mac", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Export Profile (Always Available)")
        } footer: {
            Text("Exports config.yml, models.yml, vibearbor-profile.json, agents/*.md, skills/, and prompts/ into a portable ZIP. API keys, tokens, and auth headers are scrubbed automatically.")
        }
    }

    // MARK: - Import (Disabled in Read & Export Only)

    private var importSection: some View {
        Section {
            if isReadOnly {
                Label(
                    "Read & Export Only mode — unlock VibeArbor Pro to import and overwrite your active Oh My Pi profile.",
                    systemImage: "lock.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            Button {
                isShowingImporter = true
            } label: {
                Label("Choose .omp-profile.zip to Import…", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(isReadOnly || isWorking)
        } header: {
            Text("Import Profile (Mac -> iPad)")
        } footer: {
            Text("Inspects archive entries, verifies path safety and ZIP limits, scrubs any accidental secrets, and asks for confirmation before replacing the active profile.")
        }
    }

    // MARK: - Actions

    private func generateExportArchive() {
        errorBanner = nil
        cleanupExportedArchive()
        isWorking = true
        let store = ompConfigStore
        let service = archiveService
        Task {
            defer { isWorking = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try service.exportProfileArchive(from: store)
                }.value
                exportedArchiveURL = result.url
                exportPreview = result.preview
                statusBanner = "Generated secret-free archive (\(result.preview.filePaths.count) files)."
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func handleFileImporterResult(_ result: Result<[URL], Error>) {
        guard !isReadOnly else { return }
        errorBanner = nil
        switch result {
        case let .failure(error):
            errorBanner = error.localizedDescription
        case let .success(urls):
            guard let sourceURL = urls.first else { return }
            let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("omp-import-\(UUID().uuidString).omp-profile.zip", isDirectory: false)
            do {
                try FileManager.default.copyItem(at: sourceURL, to: tempURL)
            } catch {
                if didStartAccess {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
                try? FileManager.default.removeItem(at: tempURL)
                errorBanner = error.localizedDescription
                return
            }
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }

            isWorking = true
            let service = archiveService
            Task {
                defer { isWorking = false }
                do {
                    let preview = try await Task.detached(priority: .userInitiated) {
                        try service.previewProfileArchive(archiveURL: tempURL)
                    }.value
                    if let previous = unconfirmedImportTempURL {
                        try? FileManager.default.removeItem(at: previous)
                    }
                    unconfirmedImportTempURL = tempURL
                    pendingImport = ImportPreviewState(tempArchiveURL: tempURL, preview: preview)
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func confirmImport(_ pending: ImportPreviewState) {
        guard !isReadOnly else { return }
        errorBanner = nil
        let archiveURL = pending.tempArchiveURL
        unconfirmedImportTempURL = nil
        pendingImport = nil
        isWorking = true
        let store = ompConfigStore
        let service = archiveService
        let notifyChanged = onChanged
        Task {
            defer {
                try? FileManager.default.removeItem(at: archiveURL)
                isWorking = false
            }
            do {
                let applied = try await Task.detached(priority: .userInitiated) {
                    try service.importProfileArchive(archiveURL: archiveURL, into: store)
                }.value
                statusBanner = "Imported \(applied.filePaths.count) configuration files (\(applied.agentCount) agents, \(applied.skillCount) skills, \(applied.promptCount) prompts)."
                notifyChanged()
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func cleanupExportedArchive() {
        if let exportedArchiveURL {
            try? FileManager.default.removeItem(at: exportedArchiveURL)
        }
        exportedArchiveURL = nil
        exportPreview = nil
    }

    private func cleanupTemporaryFiles() {
        cleanupExportedArchive()
        if let url = unconfirmedImportTempURL {
            try? FileManager.default.removeItem(at: url)
            unconfirmedImportTempURL = nil
        }
        pendingImport = nil
    }

    @ViewBuilder
    private func archiveSummaryRows(_ preview: OmpProfileArchivePreview) -> some View {
        LabeledContent("Files") {
            Text("\(preview.filePaths.count)")
                .font(.subheadline.monospacedDigit())
        }
        LabeledContent("Agents / Skills / Prompts") {
            Text("\(preview.agentCount) / \(preview.skillCount) / \(preview.promptCount)")
                .font(.subheadline.monospacedDigit())
        }
        LabeledContent("Scrubbed Secrets") {
            Text("\(preview.scrubbedSecretsCount)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(preview.scrubbedSecretsCount > 0 ? .orange : .green)
        }
        LabeledContent("Uncompressed Size") {
            Text(ByteCountFormatter.string(fromByteCount: Int64(max(0, preview.totalUncompressedBytes)), countStyle: .file))
                .font(.subheadline.monospacedDigit())
        }
    }

    // MARK: - Confirmation Sheet

    private struct ImportPreviewConfirmationSheet: View {
        let preview: OmpProfileArchivePreview
        let onConfirm: () -> Void
        let onCancel: () -> Void

        var body: some View {
            NavigationStack {
                Form {
                    Section("Archive Summary") {
                        LabeledContent("Files") {
                            Text("\(preview.filePaths.count)")
                                .font(.subheadline.monospacedDigit())
                        }
                        LabeledContent("Custom Agents") {
                            Text("\(preview.agentCount)")
                                .font(.subheadline.monospacedDigit())
                        }
                        LabeledContent("Skills") {
                            Text("\(preview.skillCount)")
                                .font(.subheadline.monospacedDigit())
                        }
                        LabeledContent("Prompt Templates") {
                            Text("\(preview.promptCount)")
                                .font(.subheadline.monospacedDigit())
                        }
                        LabeledContent("config.yml / models.yml") {
                            Text("\(preview.hasConfigYml ? "Yes" : "No") / \(preview.hasModelsYml ? "Yes" : "No")")
                                .font(.subheadline)
                        }
                        LabeledContent("Secrets Scrubbed") {
                            Text("\(preview.scrubbedSecretsCount)")
                                .font(.subheadline.monospacedDigit())
                        }
                    }

                    if !preview.warnings.isEmpty {
                        Section("Warnings") {
                            ForEach(preview.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }

                    if !preview.filePaths.isEmpty {
                        Section("Included Entries") {
                            ForEach(preview.filePaths, id: \.self) { path in
                                Text(path)
                                    .font(.caption.monospaced())
                            }
                        }
                    }

                    Section {
                        Button(role: .destructive, action: onConfirm) {
                            Label("Import & Replace Active Profile", systemImage: "square.and.arrow.down.fill")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    } footer: {
                        Text("Your stored Keychain API keys, Git credentials, and SSH keys are never overwritten by profile import.")
                    }
                }
                .navigationTitle("Confirm Profile Import")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
            }
        }
    }
}
