import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Shared 1-tap empty-state launcher rendered inside both an empty central workspace
/// and an empty right sidebar so users can open any allowed pane directly.
public struct EmptyPaneLauncherView: View {
    private let allowedKinds: [PaneKind]
    private let isSidebar: Bool
    private let isDropTargeted: Bool
    private let onSelectKind: (PaneKind) -> Void

    public init(
        allowedKinds: [PaneKind],
        isSidebar: Bool,
        isDropTargeted: Bool,
        onSelectKind: @escaping (PaneKind) -> Void
    ) {
        self.allowedKinds = allowedKinds
        self.isSidebar = isSidebar
        self.isDropTargeted = isDropTargeted
        self.onSelectKind = onSelectKind
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 10)]
    }

    public var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    headerView

                    LazyVGrid(columns: gridColumns, spacing: 10) {
                        ForEach(allowedKinds, id: \.self) { kind in
                            launcherCard(for: kind)
                        }
                    }
                    .frame(maxWidth: 540)
                }
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.accentColor, lineWidth: 2)
                    .padding(8)
            }
        }
        .background(isDropTargeted ? Color.accentColor.opacity(0.06) : Color.clear)
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.SplitPane.emptyLauncher(inSidebar: isSidebar))
    }

    private var headerView: some View {
        VStack(spacing: 8) {
            Image(systemName: isSidebar ? "sidebar.right" : "rectangle.split.2x1")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(isSidebar ? "Open in Sidebar" : "Open a Pane")
                .font(.title3.weight(.semibold))

            Text(isSidebar ? "Choose a view for the right sidebar" : "Choose a view to get started")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func launcherCard(for kind: PaneKind) -> some View {
        Button {
            onSelectKind(kind)
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 34, height: 34)
                    .overlay {
                        Image(systemName: kind.symbolName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(kind.launcherSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color(.separator).opacity(0.6), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
        .accessibilityIdentifier(
            VibeArborAccessibilityID.SplitPane.emptyLauncherOption(
                kind: kind.rawValue,
                inSidebar: isSidebar
            )
        )
        .accessibilityLabel(kind.displayName)
        .accessibilityHint(kind.launcherSubtitle)
    }
}

extension PaneKind {
    var displayName: String {
        switch self {
        case .terminal: "Terminal"
        case .omp: "Oh My Pi"
        case .editor: "Code Editor"
        case .changes: "Changes"
        case .gitHistory: "Git History"
        case .browser: "Browser"
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .omp: "sparkles"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .changes: "arrow.triangle.branch"
        case .gitHistory: "clock.arrow.circlepath"
        case .browser: "globe"
        }
    }

    var launcherSubtitle: String {
        switch self {
        case .omp: "AI coding assistant"
        case .terminal: "Shell, Bun & Git CLI"
        case .editor: "Browse & edit files"
        case .changes: "Stage, diff & commit"
        case .gitHistory: "Commits & branches"
        case .browser: "Preview & DevTools"
        }
    }
}
