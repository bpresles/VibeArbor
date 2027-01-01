import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Collapsible, vertically resizable Document Symbol Outline panel mounted beneath
/// `WorktreeFileTreeSidebarView` in `CodeEditorPaneView`.
public struct SymbolOutlinePanelView: View {
    @Environment(\.colorScheme) private var colorScheme

    private let symbols: [DocumentSymbolItem]
    private let hasOpenFile: Bool
    private let activeSymbolID: String?
    @Binding private var isExpanded: Bool
    @Binding private var panelHeight: CGFloat
    @Binding private var filterQuery: String
    private let minHeight: CGFloat
    private let maxHeight: CGFloat
    private let onSelectSymbol: (DocumentSymbolItem) -> Void
    private let onResizeEnded: (() -> Void)?

    @State private var dragStartHeight: CGFloat?
    @GestureState private var isDraggingResize: Bool = false

    public init(
        symbols: [DocumentSymbolItem],
        hasOpenFile: Bool,
        activeSymbolID: String?,
        isExpanded: Binding<Bool>,
        panelHeight: Binding<CGFloat>,
        filterQuery: Binding<String>,
        minHeight: CGFloat = 120,
        maxHeight: CGFloat = 400,
        onSelectSymbol: @escaping (DocumentSymbolItem) -> Void,
        onResizeEnded: (() -> Void)? = nil
    ) {
        self.symbols = symbols
        self.hasOpenFile = hasOpenFile
        self.activeSymbolID = activeSymbolID
        self._isExpanded = isExpanded
        self._panelHeight = panelHeight
        self._filterQuery = filterQuery
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.onSelectSymbol = onSelectSymbol
        self.onResizeEnded = onResizeEnded
    }

    private var effectiveMaxHeight: CGFloat {
        max(minHeight, maxHeight)
    }

    private var clampedPanelHeight: CGFloat {
        min(effectiveMaxHeight, max(minHeight, panelHeight))
    }

    private var symbolCount: Int {
        Self.countSymbols(in: symbols)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if isExpanded {
                resizeHandle
                headerButton
                Divider()
                expandedContent
            } else {
                headerButton
            }
        }
        .frame(height: isExpanded ? clampedPanelHeight : nil)
        .background(Color(.systemBackground))
        .onChange(of: isExpanded) { _, _ in
            dragStartHeight = nil
        }
        .onChange(of: isDraggingResize) { wasDragging, isDragging in
            if wasDragging && !isDragging {
                dragStartHeight = nil
                onResizeEnded?()
            }
        }
    }

    // MARK: - Resize Handle & Header

    private var resizeHandle: some View {
        ZStack {
            Color(.secondarySystemBackground)
            Capsule()
                .fill(Color.secondary.opacity(dragStartHeight == nil ? 0.35 : 0.65))
                .frame(width: 28, height: 3)
        }
        .frame(height: 16)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDraggingResize) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    let baseHeight = dragStartHeight ?? clampedPanelHeight
                    if dragStartHeight == nil {
                        dragStartHeight = baseHeight
                    }
                    let proposed = baseHeight - value.translation.height
                    panelHeight = min(effectiveMaxHeight, max(minHeight, proposed))
                }
                .onEnded { _ in
                    dragStartHeight = nil
                    onResizeEnded?()
                }
        )
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
        .accessibilityLabel("Resize Symbol Outline")
    }

    private var headerButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)

                Text("OUTLINE")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if symbolCount > 0 {
                    Text("\(symbolCount)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.symbolOutlineToggle)
        .accessibilityLabel(isExpanded ? "Collapse Symbol Outline" : "Expand Symbol Outline")
    }

    // MARK: - Expanded Content

    private var expandedContent: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            symbolListContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.symbolOutlineContainer)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Search symbols...", text: $filterQuery)
                .font(.caption)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.symbolOutlineSearchField)

            if !filterQuery.isEmpty {
                Button {
                    filterQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Symbol Search")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, filterQuery.isEmpty ? 8 : 0)
        .frame(minHeight: 32)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(.tertiarySystemBackground))
        )
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var symbolListContent: some View {
        if !hasOpenFile {
            emptyStateView(icon: "doc.text", message: "No open file")
        } else if symbols.isEmpty {
            emptyStateView(icon: "list.bullet.indent", message: "No symbols found")
        } else {
            let rows = DocumentSymbolOutlineExtractor.flatten(symbols, query: filterQuery)
            if rows.isEmpty {
                emptyStateView(icon: "magnifyingglass", message: "No matching symbols")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            symbolRowView(row)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func emptyStateView(icon: String, message: String) -> some View {
        VStack(spacing: 6) {
            Spacer(minLength: 8)
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func symbolRowView(_ row: FlattenedSymbolRow) -> some View {
        let isActive = row.symbol.id == activeSymbolID
        let keywordColor = keywordColor(for: row.symbol.kind)
        let indent = CGFloat(row.depth) * 12

        return Button {
            onSelectSymbol(row.symbol)
        } label: {
            HStack(spacing: 6) {
                Text(row.symbol.keywordLabel)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(keywordColor)
                    .lineLimit(1)
                    .fixedSize()

                Text(row.symbol.name)
                    .font(.caption.monospaced().weight(isActive ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text("\(row.symbol.line)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, 8 + indent)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(accessibleKindName(for: row.symbol.kind)) \(row.symbol.name), line \(row.symbol.line)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier(
            VibeArborAccessibilityID.Editor.symbolOutlineRow(
                name: row.symbol.name,
                line: row.symbol.line
            )
        )
    }

    private static func countSymbols(in items: [DocumentSymbolItem]) -> Int {
        var count = 0
        for item in items {
            count += 1 + countSymbols(in: item.children)
        }
        return count
    }

    private func accessibleKindName(for kind: DocumentSymbolKind) -> String {
        switch kind {
        case .typeAlias: "type alias"
        case .interface: "interface"
        case .protocol: "protocol"
        case .trait: "trait"
        case .class: "class"
        case .struct: "struct"
        case .enum: "enum"
        case .actor: "actor"
        case .extension: "extension"
        case .module: "module"
        case .function: "function"
        case .method: "method"
        case .constructor: "constructor"
        case .property: "property"
        case .constant: "constant"
        case .variable: "variable"
        case .heading: "heading"
        case .selector: "selector"
        case .key: "key"
        }
    }

    private func keywordColor(for kind: DocumentSymbolKind) -> Color {
        let isDark = colorScheme == .dark
        switch kind {
        case .typeAlias, .interface, .protocol, .trait:
            return isDark
                ? Color(red: 0.30, green: 0.85, blue: 0.88)
                : Color(red: 0.00, green: 0.45, blue: 0.44)
        case .class, .struct, .actor, .extension, .module:
            return isDark
                ? Color(red: 0.44, green: 0.72, blue: 1.00)
                : Color(red: 0.07, green: 0.36, blue: 0.74)
        case .enum:
            return isDark
                ? Color(red: 1.00, green: 0.74, blue: 0.35)
                : Color(red: 0.72, green: 0.33, blue: 0.00)
        case .function, .method, .constructor:
            return isDark
                ? Color(red: 0.98, green: 0.50, blue: 0.74)
                : Color(red: 0.68, green: 0.08, blue: 0.38)
        case .constant, .property:
            return isDark
                ? Color(red: 0.52, green: 0.87, blue: 0.56)
                : Color(red: 0.14, green: 0.48, blue: 0.18)
        case .variable:
            return isDark
                ? Color(red: 0.60, green: 0.78, blue: 1.00)
                : Color(red: 0.04, green: 0.42, blue: 0.68)
        case .heading:
            return isDark
                ? Color(red: 0.47, green: 0.72, blue: 1.00)
                : Color(red: 0.08, green: 0.40, blue: 0.75)
        case .selector, .key:
            return isDark
                ? Color(red: 0.78, green: 0.57, blue: 0.94)
                : Color(red: 0.42, green: 0.11, blue: 0.60)
        }
    }
}
