import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Bun cache management, local dev server & LAN exposure defaults, and PGlite / WASM shims maintenance.
public struct RuntimeNetworkSettingsSectionView: View {
    @Bindable private var preferencesStore: AppPreferencesStore
    private let runtimeMaintenanceService: RuntimeMaintenanceService
    private let devServerStatus: DevServerStatus?
    private let isReadOnly: Bool
    private let onStopDevServer: (@MainActor () async -> Void)?

    @State private var cacheSummary = RuntimeCacheSummary()
    @State private var isLoadingSummary = false
    @State private var isPurgingBun = false
    @State private var isPurgingPGlite = false
    @State private var isStoppingDevServer = false
    @State private var isShowingPurgeBunDialog = false
    @State private var isShowingResetPGliteDialog = false
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    private static let bundledShims: [(name: String, detail: String)] = [
        ("@electric-sql/pglite", "In-process PostgreSQL WASM runtime (routes `pg` driver via WASIHost)"),
        ("oxc", "Fast JS/TS parser, transformer & resolver compiled for iPadOS runtime"),
        ("Tailwind CSS v4 / v3", "Bundled CSS engine shim for local Vite & dev server previews"),
    ]

    public init(
        preferencesStore: AppPreferencesStore,
        runtimeMaintenanceService: RuntimeMaintenanceService = RuntimeMaintenanceService(),
        devServerStatus: DevServerStatus? = nil,
        isReadOnly: Bool = false,
        onStopDevServer: (@MainActor () async -> Void)? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.runtimeMaintenanceService = runtimeMaintenanceService
        self.devServerStatus = devServerStatus
        self.isReadOnly = isReadOnly
        self.onStopDevServer = onStopDevServer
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

            bunCacheSection
            devServerSection
            pgliteAndShimsSection
        }
        .navigationTitle("Runtime & Local Network")
        .task {
            await refreshSummary()
        }
        .confirmationDialog(
            "Purge Bun Install Cache?",
            isPresented: $isShowingPurgeBunDialog,
            titleVisibility: .visible
        ) {
            Button("Purge Cache", role: .destructive) {
                Task { await purgeBunCache() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes cached packages inside Bun's global install cache. Repositories, worktrees, and databases are untouched.")
        }
        .confirmationDialog(
            "Reset PGlite Local Storage?",
            isPresented: $isShowingResetPGliteDialog,
            titleVisibility: .visible
        ) {
            Button("Reset PGlite Storage", role: .destructive) {
                Task { await purgePGliteData() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes embedded PGlite database storage in VibeArborInternal.noindex/pglite. Local source files remain untouched.")
        }
    }

    // MARK: - Bun Global Cache

    private var bunCacheSection: some View {
        Section {
            LabeledContent("Cache Size") {
                Text(ByteCountFormatter.string(fromByteCount: cacheSummary.bunCacheBytes, countStyle: .file))
                    .font(.subheadline.monospacedDigit())
            }

            LabeledContent("Cached Files") {
                Text("\(cacheSummary.bunCacheFileCount)")
                    .font(.subheadline.monospacedDigit())
            }

            HStack(spacing: 12) {
                Button {
                    Task { await refreshSummary() }
                } label: {
                    if isLoadingSummary {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isLoadingSummary)

                Spacer()

                Button(role: .destructive) {
                    isShowingPurgeBunDialog = true
                } label: {
                    if isPurgingBun {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Purge Bun Install Cache", systemImage: "trash")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isReadOnly || isPurgingBun)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.purgeBunCacheButton)
            }
        } header: {
            Text("Bun Global Cache")
        }
    }

    // MARK: - Local Dev Server & LAN Exposure

    private var devServerSection: some View {
        Section {
            if let status = devServerStatus, status.running {
                LabeledContent("Status") {
                    Label("Running on port \(status.port)", systemImage: "circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }

                if let urlString = status.urlString {
                    LabeledContent("Loopback URL") {
                        Text(urlString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if status.allowLAN {
                    LabeledContent("LAN Binding") {
                        Text(status.lanURLString ?? "0.0.0.0:\(status.port)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.orange)
                    }
                }

                LabeledContent("HMR Clients") {
                    Text("\(status.hmrClientCount)")
                        .font(.subheadline.monospacedDigit())
                }

                if let lastError = status.lastError, !lastError.isEmpty {
                    Label(lastError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button(role: .destructive) {
                    Task { await stopDevServer() }
                } label: {
                    if isStoppingDevServer {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Stop Dev Server", systemImage: "stop.circle.fill")
                    }
                }
                .disabled(isReadOnly || onStopDevServer == nil || isStoppingDevServer)
            } else {
                LabeledContent("Status") {
                    Text("Stopped")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(
                "Expose Dev Server on Local Network (0.0.0.0) by Default",
                isOn: $preferencesStore.defaultDevServerAllowLAN
            )
        } header: {
            Text("Local Dev Server & LAN Exposure")
        } footer: {
            Text("When disabled, local dev servers bind strictly to 127.0.0.1 loopback unless explicitly enabled per browser pane.")
        }
    }

    // MARK: - PGlite & WASM Shims

    private var pgliteAndShimsSection: some View {
        Section {
            ForEach(Self.bundledShims, id: \.name) { shim in
                VStack(alignment: .leading, spacing: 2) {
                    Text(shim.name)
                        .font(.subheadline.weight(.semibold).monospaced())
                    Text(shim.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            if cacheSummary.prebundledShimsBytes > 0 {
                LabeledContent("Prebundled Shims Footprint") {
                    Text(ByteCountFormatter.string(fromByteCount: cacheSummary.prebundledShimsBytes, countStyle: .file))
                        .font(.subheadline.monospacedDigit())
                }
            }

            LabeledContent("PGlite Disk Usage") {
                Text(ByteCountFormatter.string(fromByteCount: cacheSummary.pgliteDataBytes, countStyle: .file))
                    .font(.subheadline.monospacedDigit())
            }

            LabeledContent("PGlite Directories") {
                Text("\(cacheSummary.pgliteDirectoryCount)")
                    .font(.subheadline.monospacedDigit())
            }

            Button(role: .destructive) {
                isShowingResetPGliteDialog = true
            } label: {
                if isPurgingPGlite {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Reset PGlite Local Storage", systemImage: "externaldrive.badge.xmark")
                }
            }
            .disabled(isReadOnly || isPurgingPGlite)
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.purgePGliteButton)
        } header: {
            Text("PGlite & WASM Shims")
        }
    }

    // MARK: - Actions

    private func refreshSummary() async {
        isLoadingSummary = true
        defer { isLoadingSummary = false }
        let service = runtimeMaintenanceService
        let summary = await Task.detached(priority: .utility) {
            service.computeCacheSummary()
        }.value
        cacheSummary = summary
    }

    private func purgeBunCache() async {
        isPurgingBun = true
        defer { isPurgingBun = false }
        errorBanner = nil

        do {
            let service = runtimeMaintenanceService
            let freed = try await Task.detached(priority: .userInitiated) {
                try service.purgeBunCache()
            }.value
            let formatted = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            statusBanner = "Purged Bun install cache (\(formatted) freed)."
            await refreshSummary()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func purgePGliteData() async {
        isPurgingPGlite = true
        defer { isPurgingPGlite = false }
        errorBanner = nil

        do {
            let service = runtimeMaintenanceService
            let freed = try await Task.detached(priority: .userInitiated) {
                try service.purgePGliteData()
            }.value
            let formatted = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            statusBanner = "Reset PGlite local storage (\(formatted) freed)."
            await refreshSummary()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func stopDevServer() async {
        guard let onStopDevServer else { return }
        isStoppingDevServer = true
        defer { isStoppingDevServer = false }
        await onStopDevServer()
        statusBanner = "Stopped active local dev server."
    }
}
