import Darwin
import Foundation
import SwiftUI
import UIKit
import VibeArborContracts
import VibeArborCore

/// Lightweight native `UITextView`-backed code editor pane with line-number gutter,
/// live syntax highlighting, worktree file browser, multi-tab management, completions,
/// global workspace search, and TypeScript/JS/JSON diagnostics.
public struct CodeEditorPaneView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let worktreePath: String
    private let initialFilePath: String?
    private let isReadOnly: Bool
    private let fontSize: CGFloat
    private let diagnosticsService: TypeScriptDiagnosticsService
    private let onSaveFile: (@MainActor (_ filePath: String, _ content: String) async throws -> Void)?

    @State private var tabs: [EditorTabModel] = []
    @State private var activeTabID: UUID?
    @State private var buffers: [UUID: String] = [:]
    @State private var bufferVersions: [UUID: Int] = [:]
    @State private var diagnostics: [EditorDiagnostic] = []
    @State private var completions: [EditorCompletionItem] = []
    @State private var activePrefix: String = ""

    @State private var showFileBrowser: Bool = false
    @State private var showDiagnosticsPanel: Bool = true
    @State private var showGlobalSearchSheet: Bool = false
    @State private var workspaceFiles: [String] = []

    @State private var searchQuery: String = ""
    @State private var searchResults: [WorkspaceSearchMatch] = []
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    @State private var jumpRequest: EditorJumpRequest?
    @State private var completionInsertRequest: EditorCompletionInsertRequest?
    @State private var diagnosticsTask: Task<Void, Never>?

    public init(
        worktreePath: String,
        initialFilePath: String? = nil,
        isReadOnly: Bool = false,
        fontSize: CGFloat = 13.5,
        diagnosticsService: TypeScriptDiagnosticsService = TypeScriptDiagnosticsService(),
        onSaveFile: (@MainActor (_ filePath: String, _ content: String) async throws -> Void)? = nil
    ) {
        self.worktreePath = worktreePath
        self.initialFilePath = initialFilePath
        self.isReadOnly = isReadOnly
        self.fontSize = fontSize
        self.diagnosticsService = diagnosticsService
        self.onSaveFile = onSaveFile
    }

    public var body: some View {
        VStack(spacing: 0) {
            editorToolbar
            Divider()

            if !tabs.isEmpty {
                editorTabBar
                Divider()
            }

            if let errorMessage {
                bannerRow(text: errorMessage, tint: .red, icon: "exclamationmark.triangle.fill") {
                    self.errorMessage = nil
                }
                Divider()
            } else if let statusMessage {
                bannerRow(text: statusMessage, tint: .green, icon: "checkmark.circle.fill") {
                    self.statusMessage = nil
                }
                Divider()
            }

            HStack(spacing: 0) {
                if showFileBrowser {
                    fileBrowserSidebar
                        .frame(width: 220)
                    Divider()
                }

                editorBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !isReadOnly && !completions.isEmpty && activeTab != nil {
                Divider()
                completionStrip
            }

            if showDiagnosticsPanel && !diagnostics.isEmpty {
                Divider()
                diagnosticsPanel
            }
        }
        .background(Color(.systemBackground))
        .onAppear {
            refreshWorkspaceFiles()
            if tabs.isEmpty, let initialFilePath {
                openFile(atPath: initialFilePath)
            }
        }
        .onDisappear {
            diagnosticsTask?.cancel()
        }
        .sheet(isPresented: $showGlobalSearchSheet) {
            globalSearchSheet
        }
    }

    // MARK: - Active Tab Accessors

    private var activeTab: EditorTabModel? {
        guard let activeTabID else { return tabs.first }
        return tabs.first(where: { $0.id == activeTabID }) ?? tabs.first
    }

    private var activeContentBinding: Binding<String> {
        Binding(
            get: {
                guard let tab = activeTab else { return "" }
                return buffers[tab.id] ?? ""
            },
            set: { newValue in
                guard !isReadOnly, let tab = activeTab else { return }
                buffers[tab.id] = newValue
                let nextVersion = (bufferVersions[tab.id] ?? 0) + 1
                bufferVersions[tab.id] = nextVersion
                markTabDirty(tab.id, isDirty: true)
                scheduleDiagnostics(
                    for: tab.id,
                    filePath: tab.filePath,
                    content: newValue,
                    version: nextVersion
                )
            }
        )
    }

    // MARK: - Toolbar & Tab Bar

    private var editorToolbar: some View {
        HStack(spacing: 8) {
            Button {
                if !showFileBrowser {
                    refreshWorkspaceFiles()
                }
                showFileBrowser.toggle()
            } label: {
                Label("Files", systemImage: showFileBrowser ? "sidebar.left" : "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Toggle Worktree File Browser")
            .accessibilityLabel(showFileBrowser ? "Hide Worktree Files" : "Show Worktree Files")

            if let tab = activeTab {
                Text(relativeDisplayPath(for: tab.filePath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("No file open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isReadOnly {
                Label("Read Only", systemImage: "lock.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.orange.opacity(0.15))
                    )
                    .foregroundStyle(.orange)
            }

            Button {
                showGlobalSearchSheet = true
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Workspace Search")

            Button {
                showDiagnosticsPanel.toggle()
            } label: {
                let errors = diagnostics.filter { $0.severity == .error }.count
                let warnings = diagnostics.filter { $0.severity == .warning }.count
                HStack(spacing: 4) {
                    Image(systemName: errors > 0 ? "xmark.octagon.fill" : "checkmark.seal")
                        .foregroundStyle(errors > 0 ? .red : .secondary)
                    Text("\(errors + warnings)")
                        .font(.caption.monospacedDigit())
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Toggle Diagnostics Panel")
            .accessibilityLabel(
                "Diagnostics: \(diagnostics.filter { $0.severity == .error }.count) errors, \(diagnostics.filter { $0.severity == .warning }.count) warnings"
            )
            .accessibilityHint("Toggles the diagnostics panel")

            Button {
                Task { await saveActiveTab() }
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isReadOnly || activeTab?.isDirty != true)
            .accessibilityLabel("Save File")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private var editorTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(tabs) { tab in
                    let isSelected = tab.id == activeTab?.id
                    HStack(spacing: 6) {
                        Button {
                            selectTab(tab)
                        } label: {
                            HStack(spacing: 5) {
                                if tab.isDirty {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 6, height: 6)
                                }
                                Text(tab.displayName)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)

                        Button {
                            closeTab(tab.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close \(tab.displayName)")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(.tertiarySystemBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .background(Color(.secondarySystemBackground))
    }

    // MARK: - File Browser

    private var fileBrowserSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Files")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    refreshWorkspaceFiles()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh Worktree Files")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground))

            Divider()

            if workspaceFiles.isEmpty {
                Text("No readable files")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(workspaceFiles, id: \.self) { filePath in
                    Button {
                        openFile(atPath: filePath)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(relativeDisplayPath(for: filePath))
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(
                        filePath == activeTab?.filePath
                            ? Color.accentColor.opacity(0.12)
                            : Color.clear
                    )
                }
                .listStyle(.plain)
            }
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Editor Canvas

    @ViewBuilder
    private var editorBody: some View {
        if let tab = activeTab {
            NativeCodeTextViewRepresentable(
                text: activeContentBinding,
                activeTabID: tab.id,
                filePath: tab.filePath,
                isReadOnly: isReadOnly,
                fontSize: fontSize,
                colorScheme: colorScheme,
                jumpRequest: $jumpRequest,
                completionInsertRequest: $completionInsertRequest,
                onCursorContextChanged: { line, prefix in
                    updateCursorLine(tab.id, line: line)
                    activePrefix = prefix
                    if isReadOnly || prefix.isEmpty {
                        completions = []
                    } else {
                        let content = buffers[tab.id] ?? ""
                        completions = diagnosticsService.completions(
                            for: prefix,
                            in: content,
                            filePath: tab.filePath
                        )
                    }
                }
            )
            .id(tab.id)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Select a file from the worktree or run Global Search")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Browse Worktree Files") {
                    refreshWorkspaceFiles()
                    showFileBrowser = true
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Completions & Diagnostics

    private var completionStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(completions.prefix(16)) { item in
                    Button {
                        completionInsertRequest = EditorCompletionInsertRequest(
                            prefixLength: activePrefix.utf16.count,
                            insertText: item.insertText
                        )
                        completions = []
                    } label: {
                        HStack(spacing: 4) {
                            Text(item.kind == "keyword" ? "K" : "S")
                                .font(.caption2.weight(.bold).monospaced())
                                .foregroundStyle(item.kind == "keyword" ? .pink : .teal)
                            Text(item.label)
                                .font(.caption.monospaced())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(.tertiarySystemBackground))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .background(Color(.secondarySystemBackground))
    }

    private var diagnosticsPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Diagnostics (\(diagnostics.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Hide") {
                    showDiagnosticsPanel = false
                }
                .font(.caption)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(.secondarySystemBackground))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(diagnostics) { item in
                        Button {
                            jumpRequest = EditorJumpRequest(line: item.line, column: item.column)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.severity.symbolName)
                                    .font(.caption)
                                    .foregroundStyle(item.severity.tintColor)
                                Text("L\(item.line):\(item.column)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(item.message)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                Text(item.source)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 130)
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Global Search Sheet

    private var globalSearchSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Search across workspace...", text: $searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit {
                            runGlobalSearch()
                        }
                    Button("Search") {
                        runGlobalSearch()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(searchQuery.isEmpty)
                }
                .padding()

                Divider()

                if searchResults.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(searchQuery.isEmpty ? "Enter text to search workspace files" : "No matches found")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(searchResults) { match in
                        Button {
                            openFile(atPath: match.filePath, jumpToLine: match.line)
                            showGlobalSearchSheet = false
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(relativeDisplayPath(for: match.filePath))
                                        .font(.caption.weight(.semibold).monospaced())
                                    Spacer()
                                    Text("Line \(match.line)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text(match.preview)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Workspace Search")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        showGlobalSearchSheet = false
                    }
                }
            }
        }
    }

    private func bannerRow(
        text: String,
        tint: Color,
        icon: String,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.1))
    }

    // MARK: - File Operations & Diagnostics

    private func refreshWorkspaceFiles() {
        workspaceFiles = WorktreeFileScanner.listFiles(inside: worktreePath)
    }

    private func openFile(atPath rawPath: String, jumpToLine: Int? = nil) {
        guard let safePath = WorktreeFileScanner.resolveSafePath(rawPath, insideRoot: worktreePath) else {
            errorMessage = "Blocked opening file outside worktree sandbox: \(rawPath)"
            return
        }

        if let existing = tabs.first(where: { $0.filePath == safePath }) {
            selectTab(existing)
            if let jumpToLine {
                jumpRequest = EditorJumpRequest(line: jumpToLine, column: 1)
            }
            return
        }

        guard let content = try? String(contentsOfFile: safePath, encoding: .utf8) else {
            errorMessage = "Unable to read UTF-8 file: \(relativeDisplayPath(for: safePath))"
            return
        }

        let displayName = URL(fileURLWithPath: safePath).lastPathComponent
        let newTab = EditorTabModel(
            filePath: safePath,
            displayName: displayName,
            isDirty: false,
            cursorLine: jumpToLine ?? 1
        )
        tabs.append(newTab)
        buffers[newTab.id] = content
        bufferVersions[newTab.id] = 0
        activeTabID = newTab.id
        errorMessage = nil
        completions = []
        runDiagnosticsNow(filePath: safePath, content: content)
        if let jumpToLine {
            jumpRequest = EditorJumpRequest(line: jumpToLine, column: 1)
        }
    }

    private func selectTab(_ tab: EditorTabModel) {
        activeTabID = tab.id
        completions = []
        let content = buffers[tab.id] ?? ""
        runDiagnosticsNow(filePath: tab.filePath, content: content)
    }

    private func closeTab(_ tabID: UUID) {
        tabs.removeAll { $0.id == tabID }
        buffers.removeValue(forKey: tabID)
        bufferVersions.removeValue(forKey: tabID)
        if activeTabID == tabID {
            activeTabID = tabs.first?.id
            if let next = activeTab {
                runDiagnosticsNow(filePath: next.filePath, content: buffers[next.id] ?? "")
            } else {
                diagnosticsTask?.cancel()
                diagnostics = []
                completions = []
            }
        }
    }

    private func markTabDirty(_ tabID: UUID, isDirty: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let existing = tabs[idx]
        guard existing.isDirty != isDirty else { return }
        tabs[idx] = EditorTabModel(
            id: existing.id,
            filePath: existing.filePath,
            displayName: existing.displayName,
            isDirty: isDirty,
            cursorLine: existing.cursorLine
        )
    }

    private func updateCursorLine(_ tabID: UUID, line: Int) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let existing = tabs[idx]
        guard existing.cursorLine != line else { return }
        tabs[idx] = EditorTabModel(
            id: existing.id,
            filePath: existing.filePath,
            displayName: existing.displayName,
            isDirty: existing.isDirty,
            cursorLine: line
        )
    }

    private func saveActiveTab() async {
        guard !isReadOnly, let tab = activeTab else { return }
        guard let safePath = WorktreeFileScanner.resolveSafePath(tab.filePath, insideRoot: worktreePath) else {
            errorMessage = "Blocked saving outside worktree sandbox."
            return
        }
        let content = buffers[tab.id] ?? ""
        do {
            if let onSaveFile {
                try await onSaveFile(safePath, content)
            } else {
                try content.write(toFile: safePath, atomically: true, encoding: .utf8)
            }
            markTabDirty(tab.id, isDirty: false)
            errorMessage = nil
            statusMessage = "Saved \(tab.displayName)"
            runDiagnosticsNow(filePath: safePath, content: content)
        } catch {
            errorMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    private func scheduleDiagnostics(
        for tabID: UUID,
        filePath: String,
        content: String,
        version: Int
    ) {
        diagnosticsTask?.cancel()
        let service = diagnosticsService
        diagnosticsTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }

            let analysisTask = Task.detached(priority: .utility) {
                service.analyze(filePath: filePath, content: content)
            }
            let results = await withTaskCancellationHandler {
                await analysisTask.value
            } onCancel: {
                analysisTask.cancel()
            }

            guard !Task.isCancelled,
                  activeTab?.id == tabID,
                  (bufferVersions[tabID] ?? 0) == version
            else {
                return
            }
            diagnostics = results
        }
    }

    private func runDiagnosticsNow(filePath: String, content: String) {
        diagnosticsTask?.cancel()
        diagnostics = diagnosticsService.analyze(filePath: filePath, content: content)
    }

    private func runGlobalSearch() {
        searchResults = diagnosticsService.searchWorkspace(
            rootPath: worktreePath,
            query: searchQuery,
            maxResults: 100
        )
    }

    private func relativeDisplayPath(for filePath: String) -> String {
        let rootPrefix = worktreePath.hasSuffix("/") ? worktreePath : worktreePath + "/"
        if filePath.hasPrefix(rootPrefix) {
            return String(filePath.dropFirst(rootPrefix.count))
        }
        if let canonicalRoot = WorktreeFileScanner.canonicalPath(for: worktreePath) {
            let canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            if filePath.hasPrefix(canonicalPrefix) {
                return String(filePath.dropFirst(canonicalPrefix.count))
            }
        }
        return URL(fileURLWithPath: filePath).lastPathComponent
    }
}

// MARK: - Helpers & Requests

private struct EditorJumpRequest: Equatable {
    let id = UUID()
    let line: Int
    let column: Int
}

private struct EditorCompletionInsertRequest: Equatable {
    let id = UUID()
    let prefixLength: Int
    let insertText: String
}

private extension EditorDiagnosticSeverity {
    var symbolName: String {
        switch self {
        case .error: "xmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .info: .blue
        }
    }
}

// MARK: - Sandbox-Safe Worktree File Scanner

private enum WorktreeFileScanner {
    static func canonicalPath(for path: String) -> String? {
        guard let cString = realpath(path, nil) else { return nil }
        defer { free(cString) }
        return String(cString: cString)
    }

    static func resolveSafePath(_ rawPath: String, insideRoot rootPath: String) -> String? {
        guard let canonicalRoot = canonicalPath(for: rootPath),
              let canonicalTarget = canonicalPath(for: rawPath)
        else {
            return nil
        }
        if canonicalTarget == canonicalRoot {
            return canonicalTarget
        }
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        return canonicalTarget.hasPrefix(prefix) ? canonicalTarget : nil
    }

    static func listFiles(inside rootPath: String, limit: Int = 500) -> [String] {
        guard let canonicalRoot = canonicalPath(for: rootPath) else { return [] }
        let fileManager = FileManager.default
        var results: [String] = []
        var queue: [String] = [canonicalRoot]
        var visitedDirs = Set<String>([canonicalRoot])

        while !queue.isEmpty && results.count < limit {
            let dir = queue.removeFirst()
            guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries.sorted() {
                if results.count >= limit { break }
                if entry == "node_modules" || entry == ".bun" { continue }
                if entry == "objects" && URL(fileURLWithPath: dir).lastPathComponent == ".git" {
                    continue
                }
                if entry == ".git" { continue }

                let childPath = (dir as NSString).appendingPathComponent(entry)
                var linkStat = stat()
                guard lstat(childPath, &linkStat) == 0 else { continue }
                let fileType = linkStat.st_mode & S_IFMT

                if fileType == S_IFLNK {
                    guard let resolved = resolveSafePath(childPath, insideRoot: canonicalRoot) else {
                        continue
                    }
                    var targetStat = stat()
                    guard stat(resolved, &targetStat) == 0 else { continue }
                    let targetType = targetStat.st_mode & S_IFMT
                    if targetType == S_IFDIR {
                        if visitedDirs.insert(resolved).inserted {
                            queue.append(resolved)
                        }
                    } else if targetType == S_IFREG {
                        results.append(resolved)
                    }
                } else if fileType == S_IFDIR {
                    if visitedDirs.insert(childPath).inserted {
                        queue.append(childPath)
                    }
                } else if fileType == S_IFREG {
                    results.append(childPath)
                }
            }
        }

        return results
    }
}

// MARK: - Native UITextView + Synchronized Line Number Gutter

private struct NativeCodeTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    let activeTabID: UUID?
    let filePath: String
    let isReadOnly: Bool
    let fontSize: CGFloat
    let colorScheme: ColorScheme
    @Binding var jumpRequest: EditorJumpRequest?
    @Binding var completionInsertRequest: EditorCompletionInsertRequest?
    let onCursorContextChanged: @MainActor (Int, String) -> Void

    init(
        text: Binding<String>,
        activeTabID: UUID? = nil,
        filePath: String,
        isReadOnly: Bool,
        fontSize: CGFloat = 13.5,
        colorScheme: ColorScheme = .light,
        jumpRequest: Binding<EditorJumpRequest?>,
        completionInsertRequest: Binding<EditorCompletionInsertRequest?>,
        onCursorContextChanged: @escaping @MainActor (Int, String) -> Void
    ) {
        self._text = text
        self.activeTabID = activeTabID
        self.filePath = filePath
        self.isReadOnly = isReadOnly
        self.fontSize = fontSize
        self.colorScheme = colorScheme
        self._jumpRequest = jumpRequest
        self._completionInsertRequest = completionInsertRequest
        self.onCursorContextChanged = onCursorContextChanged
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> CodeEditorContainerView {
        let container = CodeEditorContainerView()
        let textView = container.textView
        textView.isEditable = !isReadOnly
        textView.isSelectable = true
        container.updateEditorFont(size: fontSize)
        container.applyTheme(colorScheme: colorScheme)
        context.coordinator.isSyncingFromSwiftUI = true
        context.coordinator.lastColorScheme = colorScheme
        context.coordinator.lastFontSize = fontSize
        textView.text = text
        context.coordinator.lastSyncedText = text
        context.coordinator.lastUTF8ByteCount = text.utf8.count
        context.coordinator.lastHighlightedRange = nil
        context.coordinator.lastTabID = activeTabID
        context.coordinator.applySyntaxHighlighting(in: container, forceFull: true)
        container.gutterView.invalidateLineCache()
        container.gutterView.setNeedsDisplay()
        context.coordinator.isSyncingFromSwiftUI = false
        textView.delegate = context.coordinator
        return container
    }

    func updateUIView(_ container: CodeEditorContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.isSyncingFromSwiftUI = true
        defer { context.coordinator.isSyncingFromSwiftUI = false }

        let textView = container.textView
        if textView.isEditable == isReadOnly {
            textView.isEditable = !isReadOnly
        }

        let fontChanged = abs(context.coordinator.lastFontSize - fontSize) > 0.01
        if fontChanged {
            context.coordinator.lastFontSize = fontSize
            context.coordinator.lastHighlightedRange = nil
            container.updateEditorFont(size: fontSize)
        }

        let themeChanged = context.coordinator.lastColorScheme != colorScheme
        if themeChanged {
            context.coordinator.lastColorScheme = colorScheme
            context.coordinator.lastHighlightedRange = nil
            container.applyTheme(colorScheme: colorScheme)
        }

        let needsTextSync = text != context.coordinator.lastSyncedText
            || context.coordinator.lastTabID != activeTabID
        if needsTextSync && !context.coordinator.isApplyingInternalEdit {
            let previousSelection = textView.selectedRange
            if textView.text != text {
                textView.text = text
                let maxLoc = (text as NSString).length
                let safeLoc = min(previousSelection.location, maxLoc)
                textView.selectedRange = NSRange(location: safeLoc, length: 0)
            }
            context.coordinator.lastSyncedText = text
            context.coordinator.lastUTF8ByteCount = text.utf8.count
            context.coordinator.lastHighlightedRange = nil
            context.coordinator.lastTabID = activeTabID
            context.coordinator.applySyntaxHighlighting(in: container, forceFull: true)
            container.gutterView.invalidateLineCache()
            container.gutterView.setNeedsDisplay()
        } else if (themeChanged || fontChanged) && textView.markedTextRange == nil {
            context.coordinator.applySyntaxHighlighting(in: container, forceFull: fontChanged)
            if fontChanged {
                container.gutterView.invalidateLineCache()
            }
            container.gutterView.setNeedsDisplay()
        }

        if let request = jumpRequest, context.coordinator.lastHandledJumpID != request.id {
            context.coordinator.lastHandledJumpID = request.id
            context.coordinator.jump(toLine: request.line, column: request.column, in: container)
            Task { @MainActor in
                jumpRequest = nil
            }
        }

        if let insertRequest = completionInsertRequest,
           context.coordinator.lastHandledInsertID != insertRequest.id
        {
            context.coordinator.lastHandledInsertID = insertRequest.id
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.insertCompletion(insertRequest, in: container)
                completionInsertRequest = nil
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: NativeCodeTextViewRepresentable
        var isApplyingInternalEdit = false
        var isSyncingFromSwiftUI = false
        var lastSyncedText: String = ""
        var lastUTF8ByteCount: Int = 0
        var lastHighlightedRange: NSRange?
        var lastTabID: UUID?
        var lastColorScheme: ColorScheme?
        var lastFontSize: CGFloat = 13.5
        var lastHandledJumpID: UUID?
        var lastHandledInsertID: UUID?

        init(parent: NativeCodeTextViewRepresentable) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !parent.isReadOnly, !isSyncingFromSwiftUI, !isApplyingInternalEdit else { return }
            isApplyingInternalEdit = true
            let updatedText = textView.text ?? ""
            lastSyncedText = updatedText
            lastUTF8ByteCount = updatedText.utf8.count
            lastHighlightedRange = nil
            parent.text = updatedText
            if let container = textView.superview as? CodeEditorContainerView {
                // Skip re-attributing textStorage while an IME/dictation marked-text session is active.
                if textView.markedTextRange == nil {
                    applySyntaxHighlighting(in: container, forceFull: false)
                }
                container.gutterView.invalidateLineCache()
                container.gutterView.setNeedsDisplay()
            }
            isApplyingInternalEdit = false
            emitCursorContext(for: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isSyncingFromSwiftUI, !isApplyingInternalEdit else { return }
            emitCursorContext(for: textView)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let container = scrollView.superview as? CodeEditorContainerView else { return }
            container.gutterView.setNeedsDisplay()
            guard lastUTF8ByteCount > SyntaxHighlighter.maxFullHighlightByteCount else { return }
            if let visibleRange = visibleCharacterRange(in: container.textView),
               visibleRange.length > 0,
               let lastHighlightedRange,
               isRange(visibleRange, containedIn: lastHighlightedRange)
            {
                return
            }
            applySyntaxHighlighting(in: container, forceFull: false)
        }

        func applySyntaxHighlighting(in container: CodeEditorContainerView, forceFull: Bool) {
            let textView = container.textView
            let selected = textView.selectedRange
            let visibleRange: NSRange? = forceFull ? nil : visibleCharacterRange(in: textView)
            let uiStyle: UIUserInterfaceStyle = parent.colorScheme == .dark ? .dark : .light
            lastHighlightedRange = SyntaxHighlighter.applyHighlighting(
                to: textView.textStorage,
                filePath: parent.filePath,
                baseFont: container.editorFont,
                visibleRange: visibleRange,
                userInterfaceStyle: uiStyle
            )
            let total = (textView.text as NSString?)?.length ?? 0
            let clampedLoc = min(selected.location, total)
            let clampedLen = min(selected.length, max(0, total - clampedLoc))
            textView.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
        }

        private func isRange(_ inner: NSRange, containedIn outer: NSRange) -> Bool {
            inner.location != NSNotFound
                && outer.location != NSNotFound
                && inner.location >= outer.location
                && NSMaxRange(inner) <= NSMaxRange(outer)
        }

        func jump(toLine line: Int, column: Int, in container: CodeEditorContainerView) {
            let textView = container.textView
            let nsText = (textView.text ?? "") as NSString
            var currentLine = 1
            var offset = 0
            while currentLine < max(1, line) && offset < nsText.length {
                let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
                offset = NSMaxRange(lineRange)
                currentLine += 1
            }
            let targetLineRange = offset < nsText.length
                ? nsText.lineRange(for: NSRange(location: offset, length: 0))
                : NSRange(location: nsText.length, length: 0)
            let colOffset = max(0, column - 1)
            let finalOffset = min(nsText.length, min(NSMaxRange(targetLineRange), offset + colOffset))
            let range = NSRange(location: finalOffset, length: 0)
            textView.selectedRange = range
            textView.scrollRangeToVisible(range)
            container.gutterView.setNeedsDisplay()
        }

        func insertCompletion(
            _ request: EditorCompletionInsertRequest,
            in container: CodeEditorContainerView
        ) {
            guard !parent.isReadOnly else { return }
            let textView = container.textView
            let currentText = (textView.text ?? "") as NSString
            let caret = min(max(0, textView.selectedRange.location), currentText.length)
            let replaceStart = max(0, caret - max(0, request.prefixLength))

            isApplyingInternalEdit = true
            if let startPos = textView.position(from: textView.beginningOfDocument, offset: replaceStart),
               let endPos = textView.position(from: textView.beginningOfDocument, offset: caret),
               let textRange = textView.textRange(from: startPos, to: endPos)
            {
                textView.replace(textRange, withText: request.insertText)
            } else {
                let replaceRange = NSRange(location: replaceStart, length: caret - replaceStart)
                let updated = currentText.replacingCharacters(in: replaceRange, with: request.insertText)
                textView.text = updated
            }

            let updatedText = textView.text ?? ""
            let maxCaret = (updatedText as NSString).length
            let newCaret = min(replaceStart + (request.insertText as NSString).length, maxCaret)
            textView.selectedRange = NSRange(location: newCaret, length: 0)
            lastSyncedText = updatedText
            lastUTF8ByteCount = updatedText.utf8.count
            lastHighlightedRange = nil
            parent.text = updatedText
            isApplyingInternalEdit = false

            if textView.markedTextRange == nil {
                applySyntaxHighlighting(in: container, forceFull: false)
            }
            container.gutterView.invalidateLineCache()
            container.gutterView.setNeedsDisplay()
            emitCursorContext(for: textView)
        }

        private func emitCursorContext(for textView: UITextView) {
            let nsText = (textView.text ?? "") as NSString
            let caret = min(textView.selectedRange.location, nsText.length)
            let prefixSubstring = nsText.substring(to: caret)
            let line = prefixSubstring.reduce(into: 1) { count, char in
                if char == "\n" { count += 1 }
            }

            var wordPrefix = ""
            for scalar in prefixSubstring.unicodeScalars.reversed() {
                if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$" {
                    wordPrefix.unicodeScalars.insert(scalar, at: wordPrefix.unicodeScalars.startIndex)
                } else {
                    break
                }
            }
            parent.onCursorContextChanged(line, wordPrefix)
        }

        private func visibleCharacterRange(in textView: UITextView) -> NSRange? {
            let layoutManager = textView.layoutManager
            let visibleRect = CGRect(
                origin: textView.contentOffset,
                size: textView.bounds.size
            )
            let glyphRange = layoutManager.glyphRange(
                forBoundingRect: visibleRect,
                in: textView.textContainer
            )
            return layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        }
    }
}

private final class CodeEditorContainerView: UIView {
    static let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private static let gutterWidth: CGFloat = 46

    var editorFont: UIFont = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    let gutterView: LineNumberGutterView
    let textView: UITextView

    override init(frame: CGRect) {
        self.textView = UITextView(frame: .zero)
        self.gutterView = LineNumberGutterView(textView: textView)
        super.init(frame: frame)

        backgroundColor = .systemBackground

        textView.font = editorFont
        textView.textColor = .label
        textView.backgroundColor = .systemBackground
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.spellCheckingType = .no
        textView.keyboardDismissMode = .interactive
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 6, bottom: 20, right: 10)
        textView.translatesAutoresizingMaskIntoConstraints = false

        gutterView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(gutterView)
        addSubview(textView)

        NSLayoutConstraint.activate([
            gutterView.leadingAnchor.constraint(equalTo: leadingAnchor),
            gutterView.topAnchor.constraint(equalTo: topAnchor),
            gutterView.bottomAnchor.constraint(equalTo: bottomAnchor),
            gutterView.widthAnchor.constraint(equalToConstant: Self.gutterWidth),

            textView.leadingAnchor.constraint(equalTo: gutterView.trailingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateEditorFont(size: CGFloat) {
        let updatedFont = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        editorFont = updatedFont
        textView.font = updatedFont
        var attributes = textView.typingAttributes
        attributes[.font] = updatedFont
        textView.typingAttributes = attributes
    }

    func applyTheme(colorScheme: ColorScheme) {
        let isDark = colorScheme == .dark
        let uiStyle: UIUserInterfaceStyle = isDark ? .dark : .light
        let editorBG = isDark ? UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0) : UIColor.white
        let editorFG = isDark ? UIColor(red: 0.91, green: 0.93, blue: 0.96, alpha: 1.0) : UIColor(red: 0.10, green: 0.12, blue: 0.14, alpha: 1.0)
        let caret = isDark ? UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1.0) : UIColor.systemBlue

        overrideUserInterfaceStyle = uiStyle
        backgroundColor = editorBG
        textView.overrideUserInterfaceStyle = uiStyle
        textView.backgroundColor = editorBG
        textView.textColor = editorFG
        textView.tintColor = caret
        textView.typingAttributes = [
            .font: editorFont,
            .foregroundColor: editorFG,
        ]
        gutterView.applyTheme(isDark: isDark)
    }
}

private final class LineNumberGutterView: UIView {
    private weak var textView: UITextView?
    private var gutterBackgroundColor: UIColor = UIColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1.0)
    private var gutterSeparatorColor: UIColor = .separator
    private var gutterTextColor: UIColor = UIColor(red: 0.486, green: 0.529, blue: 0.596, alpha: 1.0)

    private var cachedLineStarts: [Int] = [0]
    private var cachedTextLength: Int = -1
    private var cachedTextHash: Int = 0

    init(textView: UITextView) {
        self.textView = textView
        super.init(frame: .zero)
        backgroundColor = gutterBackgroundColor
        contentMode = .redraw
    }

    func invalidateLineCache() {
        cachedTextLength = -1
        cachedTextHash = 0
        cachedLineStarts = [0]
    }

    func applyTheme(isDark: Bool) {
        overrideUserInterfaceStyle = isDark ? .dark : .light
        gutterBackgroundColor = isDark
            ? UIColor(red: 0.067, green: 0.082, blue: 0.110, alpha: 1.0)
            : UIColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1.0)
        gutterSeparatorColor = isDark
            ? UIColor(red: 0.141, green: 0.169, blue: 0.212, alpha: 1.0)
            : UIColor.separator
        gutterTextColor = isDark
            ? UIColor(red: 0.451, green: 0.502, blue: 0.580, alpha: 1.0)
            : UIColor(red: 0.486, green: 0.529, blue: 0.596, alpha: 1.0)
        backgroundColor = gutterBackgroundColor
        setNeedsDisplay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let textView
        else { return }

        gutterBackgroundColor.setFill()
        context.fill(rect)

        gutterSeparatorColor.setFill()
        context.fill(CGRect(x: bounds.width - 0.5, y: 0, width: 0.5, height: bounds.height))

        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        let rawText = textView.text ?? ""
        let nsText = rawText as NSString
        let offsetY = textView.textContainerInset.top - textView.contentOffset.y

        let attributes: [NSAttributedString.Key: Any] = [
            .font: CodeEditorContainerView.gutterFont,
            .foregroundColor: gutterTextColor,
        ]

        if nsText.length == 0 {
            drawLineNumber(1, atY: offsetY + 1, attributes: attributes)
            return
        }

        updateLineCacheIfNeeded(text: rawText, nsText: nsText)

        let visibleRect = CGRect(origin: textView.contentOffset, size: textView.bounds.size)
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)
        guard visibleCharRange.location != NSNotFound else {
            return
        }

        let firstVisibleOffset = min(visibleCharRange.location, max(0, nsText.length - 1))
        var lineIdx = lineIndex(forUTF16Offset: firstVisibleOffset)
        let maxVisibleChar = NSMaxRange(visibleCharRange)

        while lineIdx < cachedLineStarts.count {
            let lineStart = cachedLineStarts[lineIdx]
            if lineStart > maxVisibleChar {
                break
            }
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineStart)
            var lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            lineRect.origin.y += offsetY

            if lineRect.maxY >= 0 && lineRect.minY <= bounds.height {
                drawLineNumber(lineIdx + 1, atY: lineRect.origin.y + 1, attributes: attributes)
            }

            lineIdx += 1
        }
    }

    private func updateLineCacheIfNeeded(text: String, nsText: NSString) {
        let length = nsText.length
        let hash = text.hashValue
        if cachedTextLength == length && cachedTextHash == hash {
            return
        }

        var starts: [Int] = []
        starts.reserveCapacity(max(16, length / 32))
        var offset = 0
        while offset < length {
            starts.append(offset)
            let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let nextOffset = NSMaxRange(lineRange)
            if nextOffset <= offset {
                break
            }
            offset = nextOffset
        }
        if starts.isEmpty {
            starts.append(0)
        }

        cachedLineStarts = starts
        cachedTextLength = length
        cachedTextHash = hash
    }

    /// Binary-searches `cachedLineStarts` for the 0-based line index containing `utf16Offset`.
    private func lineIndex(forUTF16Offset utf16Offset: Int) -> Int {
        guard !cachedLineStarts.isEmpty else { return 0 }
        var low = 0
        var high = cachedLineStarts.count - 1
        var result = 0
        while low <= high {
            let mid = low + (high - low) / 2
            if cachedLineStarts[mid] <= utf16Offset {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }

    private func drawLineNumber(_ number: Int, atY y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
        let label = "\(number)" as NSString
        let size = label.size(withAttributes: attributes)
        let drawPoint = CGPoint(x: bounds.width - size.width - 8, y: y)
        label.draw(at: drawPoint, withAttributes: attributes)
    }
}
