import ActivityKit
import SwiftUI
import VibeArborContracts
import WidgetKit

/// Lock Screen and Dynamic Island Live Activity displaying multi-agent orchestration progress.
struct VibeArborAgentLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VibeArborAgentActivityAttributes.self) { context in
            LockScreenBannerView(
                attributes: context.attributes,
                state: context.state
            )
            .activityBackgroundTint(Color.black.opacity(0.78))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let style = PhasePresentation(phase: context.state.phase)
            let needsPermission = context.state.pendingPermissionTitle != nil
                || context.state.phase == .waitingPermission

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(context.attributes.workspaceName, systemImage: style.symbolName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(context.attributes.branchName)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .lineLimit(1)
                    }
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 3) {
                        HStack(spacing: 4) {
                            Image(systemName: "cpu")
                                .font(.caption2)
                            Text("\(context.state.activeWorkerCount) active")
                                .font(.caption.weight(.semibold).monospacedDigit())
                        }
                        .foregroundStyle(style.tint)

                        if context.state.queuedWorkerCount > 0 {
                            Text("\(context.state.queuedWorkerCount) queued")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let permissionTitle = context.state.pendingPermissionTitle {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("Approval needed: \(permissionTitle)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                        }

                        Text(context.state.statusSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } compactLeading: {
                Image(systemName: needsPermission ? "exclamationmark.triangle.fill" : "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(needsPermission ? .orange : style.tint)
            } compactTrailing: {
                Text(needsPermission ? "!" : "\(context.state.activeWorkerCount)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(needsPermission ? .orange : style.tint)
            } minimal: {
                Image(systemName: style.symbolName)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(style.tint)
            }
            .keylineTint(needsPermission ? .orange : style.tint)
        }
    }
}

private struct LockScreenBannerView: View {
    let attributes: VibeArborAgentActivityAttributes
    let state: VibeArborAgentActivityAttributes.ContentState

    var body: some View {
        let presentation = PhasePresentation(phase: state.phase)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(presentation.label, systemImage: presentation.symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(presentation.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(presentation.tint.opacity(0.20), in: Capsule())

                Text(attributes.workspaceName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(attributes.branchName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.14), in: Capsule())
                    .lineLimit(1)

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    counterPill(
                        label: "\(state.activeWorkerCount) active",
                        tint: presentation.tint
                    )
                    if state.queuedWorkerCount > 0 {
                        counterPill(
                            label: "\(state.queuedWorkerCount) queued",
                            tint: .secondary
                        )
                    }
                }
            }

            if let permissionTitle = state.pendingPermissionTitle {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Permission Required: \(permissionTitle)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.20), in: RoundedRectangle(cornerRadius: 8))
            }

            if !state.statusSummary.isEmpty {
                Text(state.statusSummary)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)
            }
        }
        .padding(14)
    }

    private func counterPill(label: String, tint: Color) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.28), in: Capsule())
    }
}

private struct PhasePresentation {
    let symbolName: String
    let label: String
    let tint: Color

    init(phase: AgentActivityPhase) {
        switch phase {
        case .queued:
            self.symbolName = "clock.fill"
            self.label = "Queued"
            self.tint = .secondary
        case .running:
            self.symbolName = "sparkles"
            self.label = "Running"
            self.tint = .blue
        case .waitingPermission:
            self.symbolName = "exclamationmark.triangle.fill"
            self.label = "Approval"
            self.tint = .orange
        case .completed:
            self.symbolName = "checkmark.circle.fill"
            self.label = "Completed"
            self.tint = .green
        case .failed:
            self.symbolName = "xmark.octagon.fill"
            self.label = "Failed"
            self.tint = .red
        }
    }
}
