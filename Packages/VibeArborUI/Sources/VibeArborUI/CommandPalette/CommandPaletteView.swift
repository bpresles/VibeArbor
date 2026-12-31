import Foundation
import SwiftUI
import VibeArborContracts

/// Descriptor for a single actionable entry displayed in `CommandPaletteView`.
public struct CommandPaletteItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let category: String
    public let systemImage: String
    public let shortcutHint: String?

    public init(
        id: String,
        title: String,
        subtitle: String,
        category: String,
        systemImage: String,
        shortcutHint: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.systemImage = systemImage
        self.shortcutHint = shortcutHint
    }
}

/// Native SwiftUI `⌘K` command palette sheet with tokenized filtering, keyboard submission, and VoiceOver support.
public struct CommandPaletteView: View {
    private struct CategoryGroup: Identifiable {
        let category: String
        let items: [CommandPaletteItem]
        var id: String { category }
    }

    private let items: [CommandPaletteItem]
    private let onSelect: (CommandPaletteItem) -> Void
    private let onDismiss: () -> Void

    @State private var query: String = ""
    @FocusState private var isSearchFocused: Bool

    public init(
        items: [CommandPaletteItem],
        onSelect: @escaping (CommandPaletteItem) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.items = items
        self.onSelect = onSelect
        self.onDismiss = onDismiss
    }

    /// Filters `items` using case-insensitive whitespace-tokenized substring matching
    /// across `title`, `subtitle`, and `category`. Empty or whitespace-only queries return all items.
    public static func filter(items: [CommandPaletteItem], query: String) -> [CommandPaletteItem] {
        let tokens = query
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else {
            return items
        }

        return items.filter { item in
            let title = item.title.lowercased()
            let subtitle = item.subtitle.lowercased()
            let category = item.category.lowercased()

            return tokens.allSatisfy { token in
                title.contains(token) || subtitle.contains(token) || category.contains(token)
            }
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeader
                Divider()
                resultsBody
            }
            .navigationTitle("Command Palette")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        onDismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Dismiss command palette")
                    .accessibilityIdentifier(VibeArborAccessibilityID.CommandPalette.dismissButton)
                    .accessibilityHint("Closes the command palette without running a command")
                }
            }
            .onAppear {
                isSearchFocused = true
            }
            .task {
                // Re-assert focus after sheet transition settles on iPadOS.
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                isSearchFocused = true
            }
        }
    }

    // MARK: - Subviews

    private var searchHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Type a command or shortcut…", text: $query)
                .focused($isSearchFocused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .onSubmit {
                    if let topMatch = filteredItems.first {
                        onSelect(topMatch)
                    }
                }
                .accessibilityLabel("Command search")
                .accessibilityIdentifier(VibeArborAccessibilityID.CommandPalette.searchField)
                .accessibilityHint("Type to filter commands and press Return to run the top match")

            if !query.isEmpty {
                Button {
                    query = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search query")
                .accessibilityHint("Clears the current filter text")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Self.secondaryBackground)
    }

    @ViewBuilder
    private var resultsBody: some View {
        let groups = groupedFilteredItems
        if groups.isEmpty {
            ContentUnavailableView(
                "No Matching Commands",
                systemImage: "command",
                description: Text("Try a different keyword, category, or clear your search.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.items) { item in
                            commandRow(item)
                        }
                    } header: {
                        Text(group.category)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            #endif
        }
    }

    private func commandRow(_ item: CommandPaletteItem) -> some View {
        Button {
            onSelect(item)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: item.systemImage)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.tint)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)

                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(item.category)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 8)

                if let shortcutHint = item.shortcutHint, !shortcutHint.isEmpty {
                    Text(shortcutHint)
                        .font(.caption.monospaced().weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.secondary.opacity(0.14))
                        )
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel(for: item))
        .accessibilityHint("Runs \(item.title)")
    }

    // MARK: - Helpers

    private var filteredItems: [CommandPaletteItem] {
        Self.filter(items: items, query: query)
    }

    private var groupedFilteredItems: [CategoryGroup] {
        let filtered = filteredItems
        var order: [String] = []
        var buckets: [String: [CommandPaletteItem]] = [:]

        for item in filtered {
            if buckets[item.category] == nil {
                order.append(item.category)
                buckets[item.category] = [item]
            } else {
                buckets[item.category]?.append(item)
            }
        }

        return order.compactMap { category in
            guard let groupItems = buckets[category] else { return nil }
            return CategoryGroup(category: category, items: groupItems)
        }
    }

    private func rowAccessibilityLabel(for item: CommandPaletteItem) -> String {
        var parts: [String] = [item.title]
        if !item.subtitle.isEmpty {
            parts.append(item.subtitle)
        }
        parts.append("Category: \(item.category)")
        if let shortcutHint = item.shortcutHint, !shortcutHint.isEmpty {
            parts.append("Shortcut: \(shortcutHint)")
        }
        return parts.joined(separator: ", ")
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
