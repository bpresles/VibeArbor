import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Hardware Memory Governor metrics, MetricKit Jetsam telemetry, anonymized diagnostics export, and open-source licenses.
public struct DiagnosticsSettingsSectionView: View {
    private let memoryGovernor: MemoryGovernor?
    private let telemetryStore: MetricKitTelemetryStore?
    private let rtkFilter: any RTKOutputFiltering
    private let networkAuditLog: NetworkAuditLog
    private let runtimeMaintenanceService: RuntimeMaintenanceService
    private let devServerStatus: DevServerStatus?
    private let isReadOnly: Bool
    private let onSuspendIdleServers: (@MainActor () async -> Void)?
    private let onOpenDiagnosticsSpike: (@MainActor () -> Void)?

    @State private var memorySnapshot: MemorySnapshot?
    @State private var activeHeavyWorkers: Int = 0
    @State private var maxHeavyWorkers: Int = 2
    @State private var queuedSessions: Int = 0
    @State private var suspendedDevServers: Int = 0
    @State private var totalJetsamExits: Int = 0
    @State private var latestTelemetry: TelemetryMemoryReport?

    @State private var diagnosticsPayload: DiagnosticsReportPayload?
    @State private var diagnosticsJSONFileURL: URL?
    @State private var isRefreshing = false
    @State private var isSuspendingIdle = false
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        memoryGovernor: MemoryGovernor? = nil,
        telemetryStore: MetricKitTelemetryStore? = nil,
        rtkFilter: any RTKOutputFiltering = FallbackRTKOutputFilter(),
        networkAuditLog: NetworkAuditLog = NetworkAuditLog(),
        runtimeMaintenanceService: RuntimeMaintenanceService = RuntimeMaintenanceService(),
        devServerStatus: DevServerStatus? = nil,
        isReadOnly: Bool = false,
        onSuspendIdleServers: (@MainActor () async -> Void)? = nil,
        onOpenDiagnosticsSpike: (@MainActor () -> Void)? = nil
    ) {
        self.memoryGovernor = memoryGovernor
        self.telemetryStore = telemetryStore
        self.rtkFilter = rtkFilter
        self.networkAuditLog = networkAuditLog
        self.runtimeMaintenanceService = runtimeMaintenanceService
        self.devServerStatus = devServerStatus
        self.isReadOnly = isReadOnly
        self.onSuspendIdleServers = onSuspendIdleServers
        self.onOpenDiagnosticsSpike = onOpenDiagnosticsSpike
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

            memoryGovernorSection
            telemetrySection
            exportDiagnosticsSection
            licensesSection

            #if DEBUG
            if let onOpenDiagnosticsSpike {
                Section {
                    Button {
                        onOpenDiagnosticsSpike()
                    } label: {
                        Label("Open Diagnostics Spike Dashboard", systemImage: "ladybug")
                    }
                } header: {
                    Text("Developer Spike (DEBUG)")
                }
            }
            #endif
        }
        .navigationTitle("Diagnostics & Memory")
        .task {
            await refreshDiagnostics()
        }
        .onDisappear {
            if let fileURL = diagnosticsJSONFileURL {
                try? FileManager.default.removeItem(at: fileURL)
                diagnosticsJSONFileURL = nil
            }
        }
    }

    // MARK: - Hardware & Memory Governor

    private var memoryGovernorSection: some View {
        Section {
            let snapshot = memorySnapshot ?? MemorySnapshot(
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                availableMemoryBytes: ProcessInfo.processInfo.physicalMemory
            )

            LabeledContent("Device Memory Tier") {
                Text(tierDisplayName(snapshot.tier))
                    .font(.subheadline.weight(.semibold))
            }
            LabeledContent("Total Physical RAM") {
                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: snapshot.physicalMemoryBytes), countStyle: .memory))
                    .font(.subheadline.monospacedDigit())
            }
            LabeledContent("Available Headroom") {
                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: snapshot.availableMemoryBytes), countStyle: .memory))
                    .font(.subheadline.monospacedDigit())
            }
            LabeledContent("Active Heavy Workers") {
                Text("\(activeHeavyWorkers) / \(maxHeavyWorkers)")
                    .font(.subheadline.monospacedDigit())
            }
            LabeledContent("Queued Worker Sessions") {
                Text("\(queuedSessions)")
                    .font(.subheadline.monospacedDigit())
            }
            LabeledContent("Active Dev Servers") {
                Text("\(activeDevServerCount)")
                    .font(.subheadline.monospacedDigit())
            }

            HStack(spacing: 12) {
                Button {
                    Task { await refreshDiagnostics() }
                } label: {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isRefreshing)

                Spacer()

                Button {
                    Task { await suspendIdleServers() }
                } label: {
                    if isSuspendingIdle {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Suspend Idle Dev Servers", systemImage: "moon.zzz")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isReadOnly || isSuspendingIdle || (onSuspendIdleServers == nil && memoryGovernor == nil))
            }
        } header: {
            Text("Hardware & Memory Governor")
        }
    }

    // MARK: - Jetsam & MetricKit Telemetry

    private var telemetrySection: some View {
        Section {
            LabeledContent("Total Jetsam Exits") {
                Text("\(totalJetsamExits)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(totalJetsamExits > 0 ? .orange : .primary)
            }

            if let latestTelemetry {
                LabeledContent("Latest Peak Memory") {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: latestTelemetry.peakMemoryUsageBytes), countStyle: .memory))
                        .font(.subheadline.monospacedDigit())
                }
                LabeledContent("Avg Suspended Memory") {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: latestTelemetry.averageSuspendedMemoryBytes), countStyle: .memory))
                        .font(.subheadline.monospacedDigit())
                }
            } else {
                Text("No MetricKit memory payloads received yet on this device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Jetsam & MetricKit Telemetry")
        }
    }

    // MARK: - Export Anonymized Diagnostics

    private var exportDiagnosticsSection: some View {
        Section {
            if let diagnosticsPayload {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Summary Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Tier: \(diagnosticsPayload.memoryTier) · Workers: \(diagnosticsPayload.activeHeavyWorkers)/\(diagnosticsPayload.maxHeavyWorkers) · Jetsam: \(diagnosticsPayload.totalJetsamExits) · Audit Hosts: \(diagnosticsPayload.recentNetworkAuditHosts.count)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            if let diagnosticsJSONFileURL {
                ShareLink(
                    item: diagnosticsJSONFileURL,
                    preview: SharePreview("VibeArbor Diagnostics", image: Image(systemName: "doc.text"))
                ) {
                    Label("Export Anonymized Diagnostics (JSON)", systemImage: "square.and.arrow.up")
                }
            } else {
                Button {
                    Task { await refreshDiagnostics() }
                } label: {
                    Label("Prepare Diagnostics JSON", systemImage: "doc.badge.gearshape")
                }
            }
        } header: {
            Text("Export Anonymized Diagnostics")
        } footer: {
            Text("Diagnostics JSON excludes API keys, Keychain secrets, tokens, userinfo, and local repository filesystem paths.")
        }
    }

    // MARK: - Open-Source Licenses

    private var licensesSection: some View {
        Section {
            NavigationLink {
                OpenSourceLicensesView()
            } label: {
                Label("Open-Source Licenses & Credits", systemImage: "doc.plaintext")
            }
        } header: {
            Text("Acknowledgements")
        }
    }

    // MARK: - Helpers

    private var activeDevServerCount: Int {
        devServerStatus?.running == true ? 1 : 0
    }

    private func tierDisplayName(_ tier: MemoryTier) -> String {
        switch tier {
        case .standard8GB:
            return "Standard (8 GB · Max 2 workers)"
        case .high12PlusGB:
            return "High (12+ GB · Max 5 workers)"
        case .max16PlusGB:
            return "Max (16+ GB · Max 6 workers)"
        }
    }

    private func refreshDiagnostics() async {
        isRefreshing = true
        defer { isRefreshing = false }
        errorBanner = nil

        if let memoryGovernor {
            memorySnapshot = await memoryGovernor.currentSnapshot()
            activeHeavyWorkers = await memoryGovernor.activeWorkerCount()
            maxHeavyWorkers = memoryGovernor.maxHeavyWorkers
            queuedSessions = await memoryGovernor.queuedWorkerCount()
            suspendedDevServers = await memoryGovernor.suspendedDevServerCount()
        } else {
            let physical = ProcessInfo.processInfo.physicalMemory
            let snap = MemorySnapshot(physicalMemoryBytes: physical, availableMemoryBytes: physical)
            memorySnapshot = snap
            activeHeavyWorkers = 0
            maxHeavyWorkers = snap.recommendedMaxHeavyWorkers
            queuedSessions = 0
            suspendedDevServers = 0
        }

        if let telemetryStore {
            totalJetsamExits = await telemetryStore.totalJetsamExits()
            latestTelemetry = await telemetryStore.latestReport()
        } else {
            totalJetsamExits = 0
            latestTelemetry = nil
        }

        let payload = await runtimeMaintenanceService.buildAnonymizedDiagnosticsReport(
            memoryGovernor: memoryGovernor,
            telemetryStore: telemetryStore,
            rtkFilter: rtkFilter,
            networkAuditLog: networkAuditLog,
            activeDevServerCount: activeDevServerCount
        )
        diagnosticsPayload = payload

        do {
            let data = try runtimeMaintenanceService.encodeDiagnosticsJSON(payload)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("vibearbor-diagnostics.json", isDirectory: false)
            try data.write(to: url, options: .atomic)
            diagnosticsJSONFileURL = url
        } catch {
            errorBanner = "Unable to prepare diagnostics JSON: \(error.localizedDescription)"
        }
    }

    private func suspendIdleServers() async {
        isSuspendingIdle = true
        defer { isSuspendingIdle = false }

        if let onSuspendIdleServers {
            await onSuspendIdleServers()
            statusBanner = "Requested idle dev-server suspension."
        } else if let memoryGovernor {
            let suspended = await memoryGovernor.suspendIdleDevServers(idleThresholdSeconds: 0)
            statusBanner = suspended.isEmpty
                ? "No idle dev servers to suspend."
                : "Suspended \(suspended.count) idle dev server(s)."
        }
        await refreshDiagnostics()
    }
}

/// Displays open-source component credits and the bundled Hack Nerd Font Mono license text.
public struct OpenSourceLicensesView: View {
    private static let credits: [(name: String, detail: String)] = [
        ("Oh My Pi", "Autonomous coding agent runtime & TUI"),
        ("SwiftTerm", "Native Metal/UIKit VT100/Xterm terminal emulator"),
        ("libgit2", "Pure-C Git repository, worktree & diff engine"),
        ("libssh2", "SSH2 transport for Git remotes & Keychain key auth"),
        ("OpenSSL", "TLS & cryptographic primitives"),
        ("oxc", "High-speed JS/TS parser & transformer"),
        ("Tailwind CSS", "Utility-first CSS compiler shim"),
        ("brush", "Rust POSIX-compatible shell runtime"),
        ("ripgrep", "Fast recursive regex search engine"),
        ("fd", "Fast worktree file finder"),
        ("GRDB", "SQLite toolkit for local workspace persistence"),
        ("PGlite", "WebAssembly PostgreSQL runtime via WASIHost"),
    ]

    @State private var hackLicenseText: String = ""

    public init() {}

    public var body: some View {
        List {
            Section {
                ForEach(Self.credits, id: \.name) { credit in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(credit.name)
                            .font(.subheadline.weight(.semibold))
                        Text(credit.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Bundled & Integrated Open-Source Components")
            }

            Section {
                Text(hackLicenseText)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
            } header: {
                Text("Hack Nerd Font Mono (LICENSE-HackNerdFont.txt)")
            }
        }
        .navigationTitle("Open-Source Licenses")
        .task {
            hackLicenseText = loadHackLicenseText()
        }
    }

    private func loadHackLicenseText() -> String {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "LICENSE-HackNerdFont", withExtension: "txt"),
            Bundle.main.url(forResource: "LICENSE-HackNerdFont", withExtension: "txt", subdirectory: "Fonts"),
            Bundle.main.url(forResource: "LICENSE-HackNerdFont", withExtension: "txt", subdirectory: "Resources/Fonts"),
        ]
        for url in candidates.compactMap({ $0 }) {
            if let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty {
                return content
            }
        }
        return "LICENSE-HackNerdFont.txt was not found in Bundle.main."
    }
}
