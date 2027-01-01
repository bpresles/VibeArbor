import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Paradev-style collapsible file explorer for a worktree, supporting inline search,
/// directory-scoped file/folder creation, context-menu rename/delete, Git status badges,
/// and native iPadOS drag-and-drop move operations.
public struct WorktreeFileTreeSidebarView: View {
    private let worktreePath: String
    private let nodes: [WorktreeFileTreeNode]
    private let activeFilePath: String?
    private let isReadOnly: Bool
    @Binding private var expandedPaths: Set<String>
    @Binding private var selectedDirectoryPath: String?
    private let onRefresh: () -> Void
    private let onSelectFile: (String) -> Void
    private let onCreateFile: (_ name: String, _ directoryPath: String?) -> Void
    private let onCreateFolder: (_ name: String, _ directoryPath: String?) -> Void
    private let onRenameItem: (_ path: String, _ newName: String) -> Void
    private let onMoveItem: (_ sourcePath: String, _ destinationDirectoryPath: String) -> Void
    private let onDeleteItem: (_ path: String) -> Void
    private let onWorkspaceSearch: (() -> Void)?

    @State private var filterQuery: String = ""
    @State private var targetedDropDirectoryPath: String?

    @State private var isShowingNewFileAlert: Bool = false
    @State private var isShowingNewFolderAlert: Bool = false
    @State private var newItemName: String = ""
    @State private var pendingCreateTargetDir: String?

    @State private var isShowingRenameAlert: Bool = false
    @State private var renameTargetNode: WorktreeFileTreeNode?
    @State private var renameDraftName: String = ""

    @State private var isShowingDeleteAlert: Bool = false
    @State private var deleteTargetNode: WorktreeFileTreeNode?

    public init(
        worktreePath: String,
        nodes: [WorktreeFileTreeNode],
        activeFilePath: String?,
        isReadOnly: Bool,
        expandedPaths: Binding<Set<String>>,
        selectedDirectoryPath: Binding<String?>,
        onRefresh: @escaping () -> Void,
        onSelectFile: @escaping (String) -> Void,
        onCreateFile: @escaping (_ name: String, _ directoryPath: String?) -> Void,
        onCreateFolder: @escaping (_ name: String, _ directoryPath: String?) -> Void,
        onRenameItem: @escaping (_ path: String, _ newName: String) -> Void,
        onMoveItem: @escaping (_ sourcePath: String, _ destinationDirectoryPath: String) -> Void,
        onDeleteItem: @escaping (_ path: String) -> Void,
        onWorkspaceSearch: (() -> Void)? = nil
    ) {
        self.worktreePath = worktreePath
        self.nodes = nodes
        self.activeFilePath = activeFilePath
        self.isReadOnly = isReadOnly
        self._expandedPaths = expandedPaths
        self._selectedDirectoryPath = selectedDirectoryPath
        self.onRefresh = onRefresh
        self.onSelectFile = onSelectFile
        self.onCreateFile = onCreateFile
        self.onCreateFolder = onCreateFolder
        self.onRenameItem = onRenameItem
        self.onMoveItem = onMoveItem
        self.onDeleteItem = onDeleteItem
        self.onWorkspaceSearch = onWorkspaceSearch
    }

    private var flattenedRows: [FlattenedFileTreeRow] {
        WorktreeFileTreeEngine.flatten(
            nodes: nodes,
            expandedPaths: expandedPaths,
            searchQuery: filterQuery
        )
    }

    private var rootDisplayName: String {
        let name = URL(fileURLWithPath: worktreePath).lastPathComponent
        return name.isEmpty ? "Worktree" : name
    }

    private var isRootDropTargeted: Bool {
        guard !isReadOnly, let targetedDropDirectoryPath else { return false }
        return canonicalEqual(targetedDropDirectoryPath, worktreePath)
    }

    private var isFiltering: Bool {
        !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            treeContent
        }
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.fileTreeContainer)
        .alert("New File", isPresented: $isShowingNewFileAlert) {
            TextField("filename.swift or folder/file.ts", text: $newItemName)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Create") {
                let draft = newItemName
                let targetDir = pendingCreateTargetDir
                newItemName = ""
                pendingCreateTargetDir = nil
                onCreateFile(draft, targetDir)
            }
            .disabled(newItemName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {
                newItemName = ""
                pendingCreateTargetDir = nil
            }
        } message: {
            Text("In: \(targetDirectoryLabel(for: pendingCreateTargetDir))")
        }
        .alert("New Folder", isPresented: $isShowingNewFolderAlert) {
            TextField("folder-name", text: $newItemName)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Create") {
                let draft = newItemName
                let targetDir = pendingCreateTargetDir
                newItemName = ""
                pendingCreateTargetDir = nil
                onCreateFolder(draft, targetDir)
            }
            .disabled(newItemName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {
                newItemName = ""
                pendingCreateTargetDir = nil
            }
        } message: {
            Text("In: \(targetDirectoryLabel(for: pendingCreateTargetDir))")
        }
        .alert("Rename Item", isPresented: $isShowingRenameAlert) {
            TextField("New name", text: $renameDraftName)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Rename") {
                if let target = renameTargetNode {
                    onRenameItem(target.path, renameDraftName)
                }
                renameTargetNode = nil
                renameDraftName = ""
            }
            .disabled(renameDraftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {
                renameTargetNode = nil
                renameDraftName = ""
            }
        } message: {
            if let target = renameTargetNode {
                Text("Rename '\(URL(fileURLWithPath: target.path).lastPathComponent)'")
            }
        }
        .alert("Delete Item?", isPresented: $isShowingDeleteAlert) {
            Button("Delete", role: .destructive) {
                if let target = deleteTargetNode {
                    onDeleteItem(target.path)
                }
                deleteTargetNode = nil
            }
            Button("Cancel", role: .cancel) {
                deleteTargetNode = nil
            }
        } message: {
            if let target = deleteTargetNode {
                Text(
                    target.isDirectory
                        ? "Delete folder '\(target.relativePath)' and all of its contents?"
                        : "Delete file '\(target.relativePath)'?"
                )
            }
        }
    }

    // MARK: - Header & Root Bar

    private var headerBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search files…", text: $filterQuery)
                    .font(.caption)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier(VibeArborAccessibilityID.Editor.fileTreeSearchField)
                if !filterQuery.isEmpty {
                    Button {
                        filterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear File Search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(.tertiarySystemBackground))
            )

            HStack(spacing: 2) {
                Text("FILES")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let onWorkspaceSearch {
                    headerIconButton(
                        systemName: "magnifyingglass",
                        accessibilityLabel: "Search Across Workspace",
                        helpText: "Search Across Workspace (⇧⌘F)",
                        disabled: false
                    ) {
                        onWorkspaceSearch()
                    }
                }

                headerIconButton(
                    systemName: "doc.badge.plus",
                    accessibilityLabel: "New File",
                    helpText: "New File",
                    disabled: isReadOnly
                ) {
                    presentNewFileAlert(inDirectory: selectedDirectoryPath)
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.newFileButton)

                headerIconButton(
                    systemName: "folder.badge.plus",
                    accessibilityLabel: "New Folder",
                    helpText: "New Folder",
                    disabled: isReadOnly
                ) {
                    presentNewFolderAlert(inDirectory: selectedDirectoryPath)
                }

                headerIconButton(
                    systemName: "arrow.clockwise",
                    accessibilityLabel: "Refresh Worktree Files",
                    helpText: "Refresh",
                    disabled: false
                ) {
                    onRefresh()
                }

                headerIconButton(
                    systemName: "rectangle.compress.vertical",
                    accessibilityLabel: "Collapse All Folders",
                    helpText: "Collapse All",
                    disabled: expandedPaths.isEmpty
                ) {
                    expandedPaths.removeAll()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func headerIconButton(
        systemName: String,
        accessibilityLabel: String,
        helpText: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.caption.weight(.medium))
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
                #if os(iOS)
                .hoverEffect(.automatic)
                #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.primary)
        .disabled(disabled)
        .accessibilityLabel(accessibilityLabel)
        .help(helpText)
    }

    private var rootTargetBar: some View {
        let isSelectedRoot = selectedDirectoryPath == nil
        let bar = HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .font(.caption2)
                .foregroundStyle(isSelectedRoot ? Color.accentColor : Color.secondary)
            Text(rootDisplayName)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isSelectedRoot ? Color.primary : Color.secondary)
            Spacer(minLength: 4)
            if selectedDirectoryPath != nil {
                Text("Root")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(
                    isRootDropTargeted
                        ? Color.accentColor.opacity(0.18)
                        : (isSelectedRoot ? Color.accentColor.opacity(0.08) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(isRootDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedDirectoryPath = nil
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.fileTreeRootBar)

        return Group {
            if isReadOnly {
                bar
            } else {
                bar.dropDestination(for: String.self) { items, _ in
                    handleDrop(items: items, ontoDirectory: worktreePath)
                } isTargeted: { targeted in
                    updateDropTarget(isTargeted: targeted, directoryPath: worktreePath)
                }
            }
        }
    }

    // MARK: - Tree Content

    @ViewBuilder
    private var treeContent: some View {
        if flattenedRows.isEmpty {
            VStack(spacing: 0) {
                if !isFiltering {
                    rootTargetBar
                    Divider()
                }
                VStack(spacing: 8) {
                    Spacer(minLength: 20)
                    Image(systemName: !isFiltering ? "folder" : "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(!isFiltering ? "No readable files" : "No matching files")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    selectedDirectoryPath = nil
                }
                .modifier(
                    OptionalRootDropModifier(
                        enabled: !isReadOnly,
                        rootPath: worktreePath,
                        onHandleDrop: { items, dest in handleDrop(items: items, ontoDirectory: dest) },
                        onTargetedChanged: { targeted in updateDropTarget(isTargeted: targeted, directoryPath: worktreePath) }
                    )
                )
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if !isFiltering {
                        rootTargetBar
                        Divider()
                            .padding(.bottom, 2)
                    }

                    ForEach(flattenedRows) { row in
                        treeRowView(for: row)
                    }

                    Color.clear
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedDirectoryPath = nil
                        }
                        .modifier(
                            OptionalRootDropModifier(
                                enabled: !isReadOnly,
                                rootPath: worktreePath,
                                onHandleDrop: { items, dest in handleDrop(items: items, ontoDirectory: dest) },
                                onTargetedChanged: { targeted in updateDropTarget(isTargeted: targeted, directoryPath: worktreePath) }
                            )
                        )
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func treeRowView(for row: FlattenedFileTreeRow) -> some View {
        let node = row.node
        let isActiveFile = !node.isDirectory && activeFilePath == node.path
        let isSelectedDir = node.isDirectory && selectedDirectoryPath == node.path
        let dropTargetDir = node.isDirectory
            ? node.path
            : URL(fileURLWithPath: node.path).deletingLastPathComponent().path
        let isDirectlyTargetedDir = !isReadOnly
            && node.isDirectory
            && targetedDropDirectoryPath == node.path

        let baseRow = Button {
            handleRowTap(node)
        } label: {
            HStack(spacing: 0) {
                indentGuides(for: row)

                if node.isDirectory {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .padding(.trailing, 4)

                    Image(systemName: row.isExpanded ? "folder.fill" : "folder")
                        .font(.caption)
                        .foregroundStyle(
                            node.gitBadge != nil
                                ? Color.orange
                                : (isSelectedDir ? Color.accentColor : Color.secondary)
                        )
                        .frame(width: 16)
                        .padding(.trailing, 6)
                } else {
                    Spacer()
                        .frame(width: 18)
                    let icon = fileIcon(for: node.displayName)
                    Image(systemName: icon.symbol)
                        .font(.caption)
                        .foregroundStyle(icon.color)
                        .frame(width: 16)
                        .padding(.trailing, 6)
                }

                Text(node.displayName)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(rowTextColor(for: node, isActiveFile: isActiveFile, isSelectedDir: isSelectedDir))

                Spacer(minLength: 6)

                if let badge = node.gitBadge {
                    Text(badge.rawValue)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(badgeColor(for: badge))
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(rowBackgroundColor(
                        isActiveFile: isActiveFile,
                        isSelectedDir: isSelectedDir,
                        isDirectlyTargetedDir: isDirectlyTargetedDir
                    ))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isDirectlyTargetedDir ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .opacity(node.isHiddenOrIgnored ? 0.62 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.fileTreeRow(relativePath: node.relativePath))
        .contextMenu {
            rowContextMenu(for: node)
        }

        if isReadOnly {
            baseRow
        } else {
            baseRow
                .draggable(node.path) {
                    dragPreview(for: node)
                }
                .dropDestination(for: String.self) { items, _ in
                    handleDrop(items: items, ontoDirectory: dropTargetDir)
                } isTargeted: { targeted in
                    updateDropTarget(isTargeted: targeted, directoryPath: dropTargetDir)
                }
        }
    }

    private func indentGuides(for row: FlattenedFileTreeRow) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<row.depth, id: \.self) { level in
                let continues = level < row.ancestorContinuations.count && row.ancestorContinuations[level]
                ZStack(alignment: .leading) {
                    Color.clear
                    if continues || level == row.depth - 1 {
                        Rectangle()
                            .fill(Color.secondary.opacity(continues ? 0.22 : 0.14))
                            .frame(width: 1)
                            .padding(.leading, 6)
                    }
                }
                .frame(width: 12)
            }
        }
    }

    private func dragPreview(for node: WorktreeFileTreeNode) -> some View {
        HStack(spacing: 6) {
            Image(systemName: node.isDirectory ? "folder.fill" : fileIcon(for: node.displayName).symbol)
                .font(.caption)
                .foregroundStyle(node.isDirectory ? Color.accentColor : fileIcon(for: node.displayName).color)
            Text(node.displayName)
                .font(.caption.weight(.medium).monospaced())
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.secondarySystemBackground))
        )
    }

    @ViewBuilder
    private func rowContextMenu(for node: WorktreeFileTreeNode) -> some View {
        if node.isDirectory {
            Button {
                presentNewFileAlert(inDirectory: node.path)
            } label: {
                Label("New File Here…", systemImage: "doc.badge.plus")
            }
            .disabled(isReadOnly)

            Button {
                presentNewFolderAlert(inDirectory: node.path)
            } label: {
                Label("New Folder Here…", systemImage: "folder.badge.plus")
            }
            .disabled(isReadOnly)

            Divider()
        } else {
            Button {
                onSelectFile(node.path)
            } label: {
                Label("Open", systemImage: "doc.text")
            }

            Divider()
        }

        Button {
            renameTargetNode = node
            renameDraftName = URL(fileURLWithPath: node.path).lastPathComponent
            isShowingRenameAlert = true
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        .disabled(isReadOnly)

        Button(role: .destructive) {
            deleteTargetNode = node
            isShowingDeleteAlert = true
        } label: {
            Label("Delete…", systemImage: "trash")
        }
        .disabled(isReadOnly)
    }

    // MARK: - Interactions & Helpers

    private func handleRowTap(_ node: WorktreeFileTreeNode) {
        if node.isDirectory {
            selectedDirectoryPath = node.path
            if expandedPaths.contains(node.path) {
                expandedPaths.remove(node.path)
            } else {
                expandedPaths.insert(node.path)
            }
        } else {
            onSelectFile(node.path)
        }
    }

    private func presentNewFileAlert(inDirectory dirPath: String?) {
        pendingCreateTargetDir = dirPath
        newItemName = ""
        isShowingNewFileAlert = true
    }

    private func presentNewFolderAlert(inDirectory dirPath: String?) {
        pendingCreateTargetDir = dirPath
        newItemName = ""
        isShowingNewFolderAlert = true
    }

    private func handleDrop(items: [String], ontoDirectory destinationDir: String) -> Bool {
        targetedDropDirectoryPath = nil
        guard !isReadOnly else { return false }
        let paths = items.filter { !$0.isEmpty }
        guard !paths.isEmpty else { return false }
        for sourcePath in paths {
            onMoveItem(sourcePath, destinationDir)
        }
        return true
    }

    private func updateDropTarget(isTargeted: Bool, directoryPath: String) {
        if isTargeted {
            targetedDropDirectoryPath = directoryPath
        } else if targetedDropDirectoryPath == directoryPath {
            targetedDropDirectoryPath = nil
        }
    }

    private func targetDirectoryLabel(for dirPath: String?) -> String {
        guard let dirPath, !dirPath.isEmpty else {
            return "/ (worktree root)"
        }
        if canonicalEqual(dirPath, worktreePath) {
            return "/ (worktree root)"
        }
        let canonicalDir = WorktreeFileTreeEngine.canonicalPath(for: dirPath) ?? dirPath
        let canonicalRoot = WorktreeFileTreeEngine.canonicalPath(for: worktreePath) ?? worktreePath
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        if canonicalDir.hasPrefix(prefix) {
            return String(canonicalDir.dropFirst(prefix.count))
        }
        return URL(fileURLWithPath: dirPath).lastPathComponent
    }

    private func canonicalEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = WorktreeFileTreeEngine.canonicalPath(for: lhs) ?? lhs
        let b = WorktreeFileTreeEngine.canonicalPath(for: rhs) ?? rhs
        return a == b
    }

    private func rowTextColor(
        for node: WorktreeFileTreeNode,
        isActiveFile: Bool,
        isSelectedDir: Bool
    ) -> Color {
        if isActiveFile || isSelectedDir {
            return .primary
        }
        if let badge = node.gitBadge {
            return badgeColor(for: badge)
        }
        return .primary
    }

    private func rowBackgroundColor(
        isActiveFile: Bool,
        isSelectedDir: Bool,
        isDirectlyTargetedDir: Bool
    ) -> Color {
        if isDirectlyTargetedDir {
            return Color.accentColor.opacity(0.22)
        }
        if isActiveFile {
            return Color.accentColor.opacity(0.16)
        }
        if isSelectedDir {
            return Color.accentColor.opacity(0.09)
        }
        return Color.clear
    }

    private func badgeColor(for badge: WorktreeGitBadge) -> Color {
        switch badge {
        case .modified, .containsChanges:
            return .orange
        case .added, .untracked:
            return .green
        case .deleted:
            return .red
        }
    }

    private func fileIcon(for fileName: String) -> (symbol: String, color: Color) {
        let lower = fileName.lowercased()
        if lower.hasPrefix(".git") {
            return ("arrow.triangle.branch", .secondary)
        }
        switch EditorMediaClassifier.classify(path: lower) {
        case .image:
            return ("photo", .teal)
        case .svg:
            return ("photo.artframe", .orange)
        case .video:
            return ("film", .purple)
        case .audio:
            return ("waveform", .pink)
        case .pdf:
            return ("doc.richtext.fill", .red)
        case .text, .binary:
            break
        }
        let ext = URL(fileURLWithPath: lower).pathExtension
        switch ext {
        case "swift":
            return ("swift", .orange)
        case "ts", "tsx":
            return ("doc.text.fill", .blue)
        case "js", "jsx", "mjs", "cjs":
            return ("doc.text.fill", .yellow)
        case "json", "yml", "yaml", "toml":
            return ("curlybraces", .purple)
        case "md", "mdx", "txt":
            return ("doc.richtext", .teal)
        case "css", "scss", "sass":
            return ("paintbrush", .pink)
        case "html", "htm":
            return ("chevron.left.forwardslash.chevron.right", .orange)
        case "sh", "zsh", "bash":
            return ("terminal", .green)
        case "zip", "tar", "gz":
            return ("doc.zipper", .secondary)
        case "sqlite", "db":
            return ("cylinder", .secondary)
        case "wasm", "bin":
            return ("shippingbox", .secondary)
        default:
            return ("doc.text", .secondary)
        }
    }
}

private struct OptionalRootDropModifier: ViewModifier {
    let enabled: Bool
    let rootPath: String
    let onHandleDrop: ([String], String) -> Bool
    let onTargetedChanged: (Bool) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.dropDestination(for: String.self) { items, _ in
                onHandleDrop(items, rootPath)
            } isTargeted: { targeted in
                onTargetedChanged(targeted)
            }
        } else {
            content
        }
    }
}
