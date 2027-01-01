import SwiftUI
import VibeArborContracts

/// Collapsible unified diff file card shared by `ChangesPaneView` and `GitHistoryPaneView`.
struct DiffFileCard: View {
    let entry: GitDiffEntry
    let isCollapsed: Bool
    let onToggleCollapse: () -> Void
    let onRequestDiscard: (() -> Void)?
    let isDiscardDisabled: Bool
    let showDiscardButton: Bool

    init(
        entry: GitDiffEntry,
        isCollapsed: Bool,
        onToggleCollapse: @escaping () -> Void,
        onRequestDiscard: (() -> Void)? = nil,
        isDiscardDisabled: Bool = false,
        showDiscardButton: Bool = true
    ) {
        self.entry = entry
        self.isCollapsed = isCollapsed
        self.onToggleCollapse = onToggleCollapse
        self.onRequestDiscard = onRequestDiscard
        self.isDiscardDisabled = isDiscardDisabled
        self.showDiscardButton = showDiscardButton
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onToggleCollapse) {
                    HStack(spacing: 8) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Image(systemName: "doc.plaintext")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let oldPath = entry.oldPath, oldPath != entry.path {
                            Text("\(oldPath) -> \(entry.path)")
                                .font(.caption.weight(.semibold).monospaced())
                                .lineLimit(1)
                        } else {
                            Text(entry.path)
                                .font(.caption.weight(.semibold).monospaced())
                                .lineLimit(1)
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            Text("+\(entry.additions)")
                                .foregroundStyle(.green)
                            Text("-\(entry.deletions)")
                                .foregroundStyle(.red)
                        }
                        .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed ? "Expand \(entry.path)" : "Collapse \(entry.path)")
                .accessibilityHint("Toggles unified diff visibility")

                if showDiscardButton, let onRequestDiscard {
                    Button(action: onRequestDiscard) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDiscardDisabled)
                    .help("Discard Changes")
                    .accessibilityLabel("Discard changes in \(entry.path)")
                    .accessibilityIdentifier(VibeArborAccessibilityID.Changes.discardButton(path: entry.path))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            if !isCollapsed {
                Divider()

                ScrollView(.horizontal, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let lines = entry.patch.split(separator: "\n", omittingEmptySubsequences: false)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                            let line = String(rawLine)
                            let style = DiffLineStyle.classify(line)
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 12, weight: style.isBold ? .semibold : .regular, design: .monospaced))
                                .foregroundStyle(style.foregroundColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(style.backgroundColor)
                        }
                    }
                    .frame(minWidth: 420, alignment: .leading)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(.separator), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Changes.diffCard(path: entry.path))
    }
}

/// Visual styling for unified diff lines inside `DiffFileCard`.
struct DiffLineStyle {
    let foregroundColor: Color
    let backgroundColor: Color
    let isBold: Bool

    static func classify(_ line: String) -> DiffLineStyle {
        if line.hasPrefix("@@") {
            return DiffLineStyle(
                foregroundColor: .cyan,
                backgroundColor: Color.blue.opacity(0.11),
                isBold: true
            )
        }
        if line.hasPrefix("+++")
            || line.hasPrefix("---")
            || line.hasPrefix("diff ")
            || line.hasPrefix("index ")
            || line.hasPrefix("new file mode ")
            || line.hasPrefix("deleted file mode ")
        {
            return DiffLineStyle(
                foregroundColor: .secondary,
                backgroundColor: Color(.tertiarySystemBackground).opacity(0.5),
                isBold: true
            )
        }
        if line.hasPrefix("+") {
            return DiffLineStyle(
                foregroundColor: .green,
                backgroundColor: Color.green.opacity(0.13),
                isBold: false
            )
        }
        if line.hasPrefix("-") {
            return DiffLineStyle(
                foregroundColor: .red,
                backgroundColor: Color.red.opacity(0.13),
                isBold: false
            )
        }
        return DiffLineStyle(
            foregroundColor: .primary,
            backgroundColor: .clear,
            isBold: false
        )
    }
}
