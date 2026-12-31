import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Compact horizontal banner displayed at the top of the IDE when operating in Read & Export Only mode.
public struct ReadOnlyBannerView: View {
    private let status: EntitlementStatus
    private let isExporting: Bool
    private let onExport: () -> Void
    private let onUpgrade: () -> Void

    public init(
        status: EntitlementStatus,
        isExporting: Bool = false,
        onExport: @escaping () -> Void,
        onUpgrade: @escaping () -> Void
    ) {
        self.status = status
        self.isExporting = isExporting
        self.onExport = onExport
        self.onUpgrade = onUpgrade
    }

    public init(
        entitlementGate: EntitlementGate,
        isExporting: Bool = false,
        onExport: @escaping () -> Void,
        onUpgrade: @escaping () -> Void
    ) {
        self.init(
            status: entitlementGate.status,
            isExporting: isExporting,
            onExport: onExport,
            onUpgrade: onUpgrade
        )
    }

    public var body: some View {
        if status.isReadOnly {
            HStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text(status.badgeText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text("Code editing, execution & Git writes are paused. Reading and exporting remain unlocked.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Button {
                    onExport()
                } label: {
                    if isExporting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Export ZIP", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isExporting)
                .accessibilityIdentifier(VibeArborAccessibilityID.ReadOnly.exportButton)

                Button("Unlock Pro") {
                    onUpgrade()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier(VibeArborAccessibilityID.ReadOnly.upgradeButton)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.10))
            .overlay(alignment: .bottom) {
                Divider()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(VibeArborAccessibilityID.ReadOnly.banner)
        }
    }
}
