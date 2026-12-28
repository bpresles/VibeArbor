import Foundation
import SwiftUI
import VibeArborContracts

/// Decoupled multi-agent orchestration, Memory Governor, MetricKit telemetry, and multitasking dashboard.
public struct OrchestrationMonitorView: View {
    private let snapshot: OrchestrationSnapshot
    private let totalJetsamExits: Int
    private let latestReport: TelemetryMemoryReport?
    @Binding private var keepAwake: Bool
    private let activeActivity: AgentActivitySnapshot?
    private let isReadOnly: Bool
    public let showInlineReadOnlyNotice: Bool

    private let onSuspendIdleServers: @MainActor () -> Void
    private let onOpenExternalPreview: @MainActor () -> Void
    private let onRequestNotifications: @MainActor () -> Void
    private let onSendMessage: @MainActor (_ sessionID: UUID, _ message: String, _ mode: OrchestrationSendMode) -> Void
    private let onCloseSession: @MainActor (_ sessionID: UUID) -> Void

    @State private var steeringTargetSession: OrchestratedSessionSummary?
    @State private var followUpText: String = ""
    @State private var sendMode: OrchestrationSendMode = .steer

    public init(
        snapshot: OrchestrationSnapshot,
        totalJetsamExits: Int = 0,
        latestReport: TelemetryMemoryReport? = nil,
        keepAwake: Binding<Bool>,
        activeActivity: AgentActivitySnapshot? = nil,
        isReadOnly: Bool = false,
        showInlineReadOnlyNotice: Bool = true,
        onSuspendIdleServers: @escaping @MainActor () -> Void = {},
        onOpenExternalPreview: @escaping @MainActor () -> Void = {},
        onRequestNotifications: @escaping @MainActor () -> Void = {},
        onSendMessage: @escaping @MainActor (_ sessionID: UUID, _ message: String, _ mode: OrchestrationSendMode) -> Void = { _, _, _ in },
        onCloseSession: @escaping @MainActor (_ sessionID: UUID) -> Void = { _ in }
    ) {
        self.snapshot = snapshot
        self.totalJetsamExits = totalJetsamExits
        self.latestReport = latestReport
        self._keepAwake = keepAwake
        self.activeActivity = activeActivity
        self.isReadOnly = isReadOnly
        self.showInlineReadOnlyNotice = showInlineReadOnlyNotice
        self.onSuspendIdleServers = onSuspendIdleServers
        self.onOpenExternalPreview = onOpenExternalPreview
        self.onRequestNotifications = onRequestNotifications
        self.onSendMessage = onSendMessage
        self.onCloseSession = onCloseSession
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Label("Orchestration Monitor", systemImage: "cpu.fill")
                        .font(.title3.weight(.semibold))
                    Spacer(minLength: 0)
                }

                if isReadOnly && showInlineReadOnlyNotice {
                    readOnlyNoticeBanner
                }

                memoryGovernorCard
                multitaskingAndPowerCard
                sessionsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .background(Self.primaryBackground)
        .navigationTitle("Orchestration Monitor")
        .sheet(item: $steeringTargetSession) { session in
            followUpSheet(for: session)
        }
    }

    // MARK: - Read-Only Lock Notice

    private var readOnlyNoticeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Read & Export Only")
                    .font(.subheadline.weight(.semibold))
                Text("Agent steering, worker termination, and server suspension are disabled until Pro is active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }

    // MARK: - Hardware & Memory Governor Card

    private var memoryGovernorCard: some View {
        let clampedTotal = max(1, snapshot.maxHeavyWorkers)
        let clampedActive = min(max(0, snapshot.activeHeavyWorkers), clampedTotal)
        let tierStyle = MemoryTierPresentation(tier: snapshot.memoryTier)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Hardware & Memory Governor", systemImage: "memorychip")
                    .font(.headline)

                Spacer()

                Text(tierStyle.label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tierStyle.tint)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(tierStyle.tint.opacity(0.15), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Heavy Workers")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(snapshot.activeHeavyWorkers) / \(snapshot.maxHeavyWorkers)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }

                ProgressView(value: Double(clampedActive), total: Double(clampedTotal))
                    .tint(clampedActive >= clampedTotal ? .orange : .accentColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Heavy Workers gauge: \(snapshot.activeHeavyWorkers) of \(snapshot.maxHeavyWorkers) active, \(tierStyle.label)"
            )

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                ],
                spacing: 10
            ) {
                metricTile(
                    title: "Queued",
                    value: "\(snapshot.queuedCount)",
                    systemImage: "tray.full"
                )
                metricTile(
                    title: "Suspended Servers",
                    value: "\(snapshot.suspendedDevServerCount)",
                    systemImage: "pause.circle"
                )
                metricTile(
                    title: "Jetsam Exits",
                    value: "\(totalJetsamExits)",
                    systemImage: "exclamationmark.octagon",
                    valueColor: totalJetsamExits > 0 ? .orange : .primary
                )
            }

            HStack(spacing: 12) {
                if let latestReport {
                    let peakMB = Double(latestReport.peakMemoryUsageBytes) / 1_048_576.0
                    Label(
                        String(format: "Peak Memory: %.1f MB (%@)", peakMB, latestReport.source),
                        systemImage: "waveform.path.ecg"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                } else {
                    Label("Peak Memory: Awaiting MetricKit report", systemImage: "waveform.path.ecg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    onSuspendIdleServers()
                } label: {
                    Label("Suspend Idle Servers", systemImage: "moon.zzz.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isReadOnly)
            }
        }
        .padding(14)
        .background(Self.secondaryBackground, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Multitasking & Power Card

    private var multitaskingAndPowerCard: some View {
        let activityPresentation = activeActivity.map { ActivityPhasePresentation(phase: $0.phase) }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Multitasking & Power", systemImage: "rectangle.split.2x1")
                    .font(.headline)

                Spacer()

                if let activityPresentation {
                    Label(activityPresentation.label, systemImage: activityPresentation.symbolName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(activityPresentation.tint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(activityPresentation.tint.opacity(0.15), in: Capsule())
                } else {
                    Label("Live Activity Idle", systemImage: "moon")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
            }

            Toggle("Keep iPad Awake During Agent Runs", isOn: $keepAwake)
                .font(.subheadline)
                .disabled(isReadOnly)

            if let summary = activeActivity?.statusSummary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                Button {
                    onOpenExternalPreview()
                } label: {
                    Label("Open External Preview Window", systemImage: "rectangle.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    onRequestNotifications()
                } label: {
                    Label("Request Notification Permission", systemImage: "bell.badge")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .background(Self.secondaryBackground, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Child Worktree Agent Sessions List

    private var sessionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Child Worktree Agent Sessions", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline)

                Spacer()

                Text("\(snapshot.sessions.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }

            if snapshot.sessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No active or queued child agent sessions.")
                        .font(.subheadline.weight(.medium))
                    Text("Spawn a worker from a workspace or task to monitor progress here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Self.secondaryBackground, in: RoundedRectangle(cornerRadius: 14))
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(snapshot.sessions) { session in
                        sessionCard(session)
                    }
                }
            }
        }
    }

    private func sessionCard(_ session: OrchestratedSessionSummary) -> some View {
        let statusStyle = SessionStatusPresentation(status: session.status)

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Label(statusStyle.label, systemImage: statusStyle.symbolName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusStyle.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusStyle.tint.opacity(0.15), in: Capsule())

                    Text(session.workspaceName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Text(session.branch)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                        .lineLimit(1)

                    if let queuePosition = session.queuePosition {
                        Text("Queue #\(queuePosition)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    Text("\(session.kind.rawValue.uppercased()) · \(session.agentPresetID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                if !session.tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(session.tags, id: \.self) { tag in
                                Text(tag)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Self.primaryBackground, in: Capsule())
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(session.prompt)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    if !session.lastOutputSummary.isEmpty {
                        Text(session.lastOutputSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(sessionAccessibilityLabel(for: session, statusLabel: statusStyle.label))

            HStack(spacing: 8) {
                Spacer(minLength: 0)

                Button {
                    sendMode = session.status == .queued ? .queue : .steer
                    followUpText = ""
                    steeringTargetSession = session
                } label: {
                    Label("Steer / Queue Follow-Up", systemImage: "paperplane")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isReadOnly)
                .accessibilityLabel("Steer or queue follow-up for \(session.workspaceName)")

                Button(role: .destructive) {
                    onCloseSession(session.id)
                } label: {
                    Label("Close", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isReadOnly)
                .accessibilityLabel("Close \(session.workspaceName) session")
            }
        }
        .padding(12)
        .background(Self.secondaryBackground, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func sessionAccessibilityLabel(
        for session: OrchestratedSessionSummary,
        statusLabel: String
    ) -> String {
        var parts = [
            "\(statusLabel) session",
            "Workspace \(session.workspaceName)",
            "Branch \(session.branch)",
            "\(session.kind.rawValue) \(session.agentPresetID)",
        ]
        if let queuePosition = session.queuePosition {
            parts.append("Queue position \(queuePosition)")
        }
        if !session.tags.isEmpty {
            parts.append("Tags: \(session.tags.joined(separator: ", "))")
        }
        parts.append("Prompt: \(session.prompt)")
        if !session.lastOutputSummary.isEmpty {
            parts.append("Latest output: \(session.lastOutputSummary)")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Follow-Up Sheet

    private func followUpSheet(for session: OrchestratedSessionSummary) -> some View {
        NavigationStack {
            Form {
                Section("Target Session") {
                    LabeledContent("Workspace", value: session.workspaceName)
                    LabeledContent("Branch", value: session.branch)
                }

                Section("Delivery Mode") {
                    Picker("Mode", selection: $sendMode) {
                        Text("Steer Immediately").tag(OrchestrationSendMode.steer)
                        Text("Queue Follow-Up").tag(OrchestrationSendMode.queue)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Message") {
                    TextEditor(text: $followUpText)
                        .frame(minHeight: 110)
                }
            }
            .navigationTitle("Follow-Up Prompt")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        steeringTargetSession = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let trimmed = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, !isReadOnly else { return }
                        onSendMessage(session.id, trimmed, sendMode)
                        followUpText = ""
                        steeringTargetSession = nil
                    }
                    .disabled(
                        isReadOnly || followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - Helpers

    private func metricTile(
        title: String,
        value: String,
        systemImage: String,
        valueColor: Color = .primary
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: systemImage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(valueColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Self.primaryBackground, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }

    private static var primaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.clear
        #endif
    }

    private static var secondaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.gray.opacity(0.12)
        #endif
    }
}

// MARK: - Presentation Helpers

private struct MemoryTierPresentation {
    let label: String
    let tint: Color

    init(tier: MemoryTier) {
        switch tier {
        case .standard8GB:
            self.label = "8 GB Tier"
            self.tint = .orange
        case .high12PlusGB:
            self.label = "12+ GB Tier"
            self.tint = .blue
        case .max16PlusGB:
            self.label = "16+ GB Tier"
            self.tint = .green
        }
    }
}

private struct ActivityPhasePresentation {
    let label: String
    let symbolName: String
    let tint: Color

    init(phase: AgentActivityPhase) {
        switch phase {
        case .queued:
            self.label = "Queued"
            self.symbolName = "clock.fill"
            self.tint = .secondary
        case .running:
            self.label = "Running"
            self.symbolName = "sparkles"
            self.tint = .blue
        case .waitingPermission:
            self.label = "Approval Needed"
            self.symbolName = "exclamationmark.triangle.fill"
            self.tint = .orange
        case .completed:
            self.label = "Completed"
            self.symbolName = "checkmark.circle.fill"
            self.tint = .green
        case .failed:
            self.label = "Failed"
            self.symbolName = "xmark.octagon.fill"
            self.tint = .red
        }
    }
}

private struct SessionStatusPresentation {
    let label: String
    let symbolName: String
    let tint: Color

    init(status: OrchestratedAgentStatus) {
        switch status {
        case .queued:
            self.label = "Queued"
            self.symbolName = "clock.fill"
            self.tint = .secondary
        case .running:
            self.label = "Running"
            self.symbolName = "sparkles"
            self.tint = .blue
        case .waitingPermission:
            self.label = "Waiting Approval"
            self.symbolName = "exclamationmark.triangle.fill"
            self.tint = .orange
        case .idle:
            self.label = "Idle"
            self.symbolName = "pause.circle.fill"
            self.tint = .teal
        case .completed:
            self.label = "Completed"
            self.symbolName = "checkmark.circle.fill"
            self.tint = .green
        case .blocked:
            self.label = "Blocked"
            self.symbolName = "hand.raised.fill"
            self.tint = .purple
        case .failed:
            self.label = "Failed"
            self.symbolName = "xmark.octagon.fill"
            self.tint = .red
        case .cancelled:
            self.label = "Cancelled"
            self.symbolName = "slash.circle"
            self.tint = .gray
        }
    }
}

#Preview {
    @Previewable @State var keepAwake = true
    let workspaceID = UUID()
    let snapshot = OrchestrationSnapshot(
        memoryTier: .high12PlusGB,
        maxHeavyWorkers: 5,
        activeHeavyWorkers: 2,
        queuedCount: 1,
        suspendedDevServerCount: 1,
        sessions: [
            OrchestratedSessionSummary(
                workspaceID: workspaceID,
                workspaceName: "VibeArbor",
                branch: "feat/m4-multitasking",
                agentPresetID: "omp-default",
                kind: .chat,
                status: .running,
                tags: ["swift6", "ui"],
                prompt: "Implement Live Activity and multi-window scene sync.",
                lastOutputSummary: "Updated MultiSceneSyncCoordinator and widgets."
            ),
            OrchestratedSessionSummary(
                workspaceID: workspaceID,
                workspaceName: "VibeArbor",
                branch: "fix/sqlite-wal",
                agentPresetID: "claude-code",
                kind: .terminal,
                status: .queued,
                tags: ["sqlite"],
                prompt: "Run storage tests and verify WAL checkpoint.",
                queuePosition: 1
            ),
        ]
    )

    NavigationStack {
        OrchestrationMonitorView(
            snapshot: snapshot,
            totalJetsamExits: 0,
            latestReport: TelemetryMemoryReport(
                cumulativeMemoryResourceLimitExitCount: 0,
                peakMemoryUsageBytes: 842 * 1_048_576,
                averageSuspendedMemoryBytes: 120 * 1_048_576,
                source: "MetricKit"
            ),
            keepAwake: $keepAwake,
            activeActivity: AgentActivitySnapshot(
                runID: UUID(),
                workspaceName: "VibeArbor",
                branchName: "feat/m4-multitasking",
                phase: .running,
                activeWorkerCount: 2,
                queuedWorkerCount: 1,
                statusSummary: "2 workers running · 1 queued"
            )
        )
    }
}
