import Darwin
import Foundation
import SwiftUI
import UIKit
import VibeArborContracts
import VibeArborCore

/// Notifications posted by the Command Palette to invoke actions on the currently focused `CodeEditorPaneView`.
public enum VibeArborEditorNotifications {
    public static let formatDocument = Notification.Name("VibeArborEditorFormatDocument")
    public static let organizeImports = Notification.Name("VibeArborEditorOrganizeImports")
}

/// UTF-16 cursor selection range persisted across `CodeEditorPaneView` reparenting or workspace switches.
public struct EditorSavedTextSelection: Sendable, Equatable {
    public var location: Int
    public var length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

/// Snapshot of a `CodeEditorPaneView`'s open tabs, buffers, and UI state preserved across workspace switches.
public struct EditorPaneSavedState: Sendable {
    public var worktreePath: String
    public var tabs: [EditorTabModel]
    public var activeTabID: UUID?
    public var buffers: [UUID: String]
    public var bufferVersions: [UUID: Int]
    public var scrollOffsetsByTabID: [UUID: CGFloat]
    public var cursorSelectionsByTabID: [UUID: EditorSavedTextSelection]
    public var showFileBrowser: Bool
    public var showDiagnosticsPanel: Bool
    public var markdownViewModeRawValue: String
    public var expandedDirectoryPaths: Set<String>
    public var selectedDirectoryPath: String?
    public var showFindBar: Bool
    public var showReplaceRow: Bool
    public var findQuery: String
    public var replaceQuery: String
    public var findCaseSensitive: Bool
    public var showSymbolOutline: Bool
    public var symbolOutlineHeight: CGFloat
    public var symbolFilterQuery: String

    public init(
        worktreePath: String,
        tabs: [EditorTabModel],
        activeTabID: UUID?,
        buffers: [UUID: String],
        bufferVersions: [UUID: Int],
        scrollOffsetsByTabID: [UUID: CGFloat] = [:],
        cursorSelectionsByTabID: [UUID: EditorSavedTextSelection] = [:],
        showFileBrowser: Bool,
        showDiagnosticsPanel: Bool,
        markdownViewModeRawValue: String,
        expandedDirectoryPaths: Set<String>,
        selectedDirectoryPath: String?,
        showFindBar: Bool,
        showReplaceRow: Bool,
        findQuery: String,
        replaceQuery: String,
        findCaseSensitive: Bool,
        showSymbolOutline: Bool = false,
        symbolOutlineHeight: CGFloat = 220,
        symbolFilterQuery: String = ""
    ) {
        self.worktreePath = worktreePath
        self.tabs = tabs
        self.activeTabID = activeTabID
        self.buffers = buffers
        self.bufferVersions = bufferVersions
        self.scrollOffsetsByTabID = scrollOffsetsByTabID
        self.cursorSelectionsByTabID = cursorSelectionsByTabID
        self.showFileBrowser = showFileBrowser
        self.showDiagnosticsPanel = showDiagnosticsPanel
        self.markdownViewModeRawValue = markdownViewModeRawValue
        self.expandedDirectoryPaths = expandedDirectoryPaths
        self.selectedDirectoryPath = selectedDirectoryPath
        self.showFindBar = showFindBar
        self.showReplaceRow = showReplaceRow
        self.findQuery = findQuery
        self.replaceQuery = replaceQuery
        self.findCaseSensitive = findCaseSensitive
        self.showSymbolOutline = showSymbolOutline
        self.symbolOutlineHeight = symbolOutlineHeight
        self.symbolFilterQuery = symbolFilterQuery
    }
}

/// Retains `CodeEditorPaneView` tabs, unsaved buffers, and UI flags per pane across workspace switches.
@MainActor
public final class EditorPaneStateStore {
    private var states: [UUID: EditorPaneSavedState] = [:]
    private var activeRegisteredIDs: Set<UUID> = []
    private var prunedIDs: Set<UUID> = []

    public init() {}

    public func state(for paneID: UUID) -> EditorPaneSavedState? {
        states[paneID]
    }

    public func register(_ paneID: UUID) {
        prunedIDs.remove(paneID)
        activeRegisteredIDs.insert(paneID)
    }

    public func save(_ state: EditorPaneSavedState, for paneID: UUID) {
        prunedIDs.remove(paneID)
        states[paneID] = state
    }

    public func saveIfNotPruned(_ state: EditorPaneSavedState, for paneID: UUID) {
        guard !prunedIDs.contains(paneID) else { return }
        states[paneID] = state
    }

    public func updateScrollOffset(_ offsetY: CGFloat, forTabID tabID: UUID, paneID: UUID) {
        guard !prunedIDs.contains(paneID) else { return }
        states[paneID]?.scrollOffsetsByTabID[tabID] = offsetY
    }

    public func updateCursorSelection(_ selection: EditorSavedTextSelection, forTabID tabID: UUID, paneID: UUID) {
        guard !prunedIDs.contains(paneID) else { return }
        states[paneID]?.cursorSelectionsByTabID[tabID] = selection
    }

    public func prune(keeping activeIDs: Set<UUID>) {
        let removed = Set(states.keys).union(activeRegisteredIDs).subtracting(activeIDs)
        prunedIDs.formUnion(removed)
        activeRegisteredIDs.formIntersection(activeIDs)
        states = states.filter { activeIDs.contains($0.key) }
    }

    public func removeAll() {
        prunedIDs.formUnion(states.keys)
        prunedIDs.formUnion(activeRegisteredIDs)
        activeRegisteredIDs.removeAll()
        states.removeAll()
    }
}

/// Lightweight native `UITextView`-backed code editor pane with line-number gutter,
/// live syntax highlighting, worktree file browser, multi-tab management, completions,
/// global workspace search, and TypeScript/JS/JSON/Biome/ESLint diagnostics.
public struct CodeEditorPaneView: View {
    private static let statusBannerAutoDismissDelay: Duration = .seconds(10)

    private enum DualPaneViewMode: String, CaseIterable {
        case code
        case split
        case preview
    }

    private struct MediaFileStamp: Equatable {
        var modificationDate: Date?
        var fileSize: Int64
        var revision: Int
    }

    private enum FindBarField: Hashable {
        case find
        case replace
    }

    private struct PersistedUIFlagsKey: Equatable {
        let showFileBrowser: Bool
        let showDiagnosticsPanel: Bool
        let markdownViewModeRawValue: String
        let expandedDirectoryPaths: Set<String>
        let selectedDirectoryPath: String?
        let showFindBar: Bool
        let showReplaceRow: Bool
        let findQuery: String
        let replaceQuery: String
        let findCaseSensitive: Bool
        let showSymbolOutline: Bool
        let symbolFilterQuery: String
    }

    @Environment(\.colorScheme) private var colorScheme
    private let paneID: UUID?
    private let stateStore: EditorPaneStateStore?
    private let worktreePath: String
    private let initialFilePath: String?
    private let isReadOnly: Bool
    private let editorFont: EditorFontChoice
    private let fontSize: CGFloat
    private let isFocused: Bool
    private let externalRefreshToken: Int
    private let diagnosticsService: TypeScriptDiagnosticsService
    private let unifiedDiagnosticsService: UnifiedDiagnosticsService
    private let formattingService: EditorFormattingService
    private let formatterPreference: EditorFormatterPreference
    private let formatOnSave: Bool
    private let copilotEnabled: Bool
    private let copilotModel: String
    private let copilotDebounceMs: Int
    private let copilotBlockSensitiveFiles: Bool
    private let inlineAIProviderID: String
    private let llmProviderStore: LLMProviderStore
    private let inlineCompletionClient: BYOKInlineCompletionClient?
    private let copilotAuthRevision: Int
    private let cloudConsentChecker: (@Sendable (_ provider: LLMProviderConfig) -> Bool)?
    private let onRequestCloudConsent: (@MainActor (_ providerName: String, _ host: String) -> Void)?
    private let onOpenCodeEditorSettings: (@MainActor () -> Void)?
    private let gitStatusProvider: (@Sendable () -> [String: WorktreeGitBadge])?
    private let onWorkspaceFilesMutated: (@MainActor (_ paths: [String]) async -> Void)?
    private let onSaveFile: (@MainActor (_ filePath: String, _ content: String) async throws -> Void)?
    private let onRequestFocus: (@MainActor () -> Void)?

    @State private var tabs: [EditorTabModel] = []
    @State private var activeTabID: UUID?
    @State private var buffers: [UUID: String] = [:]
    @State private var bufferVersions: [UUID: Int] = [:]
    @State private var diagnostics: [EditorDiagnostic] = []
    @State private var completions: [EditorCompletionItem] = []
    @State private var completionReplaceLengthUTF16: Int = 0
    @State private var selectedCompletionIndex: Int = 0
    @State private var completionCaretRect: CGRect = .zero
    @State private var editorCanvasSize: CGSize = .zero
    @State private var currentCursorUTF16Offset: Int = 0

    @State private var showFileBrowser: Bool = false
    @State private var showSymbolOutline: Bool = false
    @State private var symbolOutlineHeight: CGFloat = 220
    @State private var symbolFilterQuery: String = ""
    @State private var documentSymbols: [DocumentSymbolItem] = []
    @State private var showDiagnosticsPanel: Bool = true
    @State private var showGlobalSearchSheet: Bool = false
    @State private var dualPaneViewMode: DualPaneViewMode = .code
    @State private var mediaFileStamps: [UUID: MediaFileStamp] = [:]
    @State private var fileTreeNodes: [WorktreeFileTreeNode] = []
    @State private var expandedDirectoryPaths: Set<String> = []
    @State private var selectedDirectoryPath: String?

    @State private var searchQuery: String = ""
    @State private var searchResults: [WorkspaceSearchMatch] = []
    @State private var showFindBar: Bool = false
    @State private var showReplaceRow: Bool = false
    @State private var findQuery: String = ""
    @State private var replaceQuery: String = ""
    @State private var findCaseSensitive: Bool = false
    @State private var findMatches: [EditorTextRange] = []
    @State private var activeFindMatchIndex: Int?
    @FocusState private var focusedFindField: FindBarField?

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isSaving: Bool = false

    @State private var jumpRequest: EditorJumpRequest?
    @State private var completionInsertRequest: EditorCompletionInsertRequest?
    @State private var findSelectionRequest: EditorRangeSelectionRequest?
    @State private var findReplaceRequest: EditorRangeReplaceRequest?
    @State private var diagnosticsTask: Task<Void, Never>?
    @State private var tier2DiagnosticsTask: Task<Void, Never>?
    @State private var outlineTask: Task<Void, Never>?
    @State private var outlineGeneration: Int = 0
    @State private var completionTask: Task<Void, Never>?
    @State private var statusDismissTask: Task<Void, Never>?
    @State private var statusBannerVersion: Int = 0
    @State private var completionVersion: Int = 0
    @State private var copilotSuggestion: CopilotGhostSuggestion?
    @State private var copilotStatus: CopilotStatusState = .disabled
    @State private var showCopilotPopover: Bool = false
    @State private var copilotTask: Task<Void, Never>?
    @State private var copilotRequestVersion: Int = 0
    @State private var resolvedInlineProvider: LLMProviderConfig?
    @State private var hasSelectionOrMarkedText: Bool = false
    @State private var viewportTracker = EditorViewportTracker()

    public init(
        paneID: UUID? = nil,
        stateStore: EditorPaneStateStore? = nil,
        worktreePath: String,
        initialFilePath: String? = nil,
        isReadOnly: Bool = false,
        editorFont: EditorFontChoice = .sfMono,
        fontSize: CGFloat = 13.5,
        isFocused: Bool = true,
        externalRefreshToken: Int = 0,
        diagnosticsService: TypeScriptDiagnosticsService = TypeScriptDiagnosticsService(),
        biomeEngine: any BiomeEngineProviding = NoOpBiomeEngine(),
        moduleCompiler: (any JSModuleCompiling)? = nil,
        formatterPreference: EditorFormatterPreference = .auto,
        formatOnSave: Bool = false,
        copilotEnabled: Bool = false,
        copilotModel: String = "",
        copilotDebounceMs: Int = 350,
        copilotBlockSensitiveFiles: Bool = true,
        inlineAIProviderID: String = "",
        llmProviderStore: LLMProviderStore = LLMProviderStore(),
        inlineCompletionClient: BYOKInlineCompletionClient? = nil,
        copilotAuthRevision: Int = 0,
        cloudConsentChecker: (@Sendable (_ provider: LLMProviderConfig) -> Bool)? = nil,
        onRequestCloudConsent: (@MainActor (_ providerName: String, _ host: String) -> Void)? = nil,
        onOpenCodeEditorSettings: (@MainActor () -> Void)? = nil,
        gitStatusProvider: (@Sendable () -> [String: WorktreeGitBadge])? = nil,
        onWorkspaceFilesMutated: (@MainActor (_ paths: [String]) async -> Void)? = nil,
        onSaveFile: (@MainActor (_ filePath: String, _ content: String) async throws -> Void)? = nil,
        onRequestFocus: (@MainActor () -> Void)? = nil
    ) {
        self.paneID = paneID
        self.stateStore = stateStore
        self.worktreePath = worktreePath
        self.initialFilePath = initialFilePath
        self.isReadOnly = isReadOnly
        self.editorFont = editorFont
        self.fontSize = fontSize
        self.isFocused = isFocused
        self.externalRefreshToken = externalRefreshToken
        self.diagnosticsService = diagnosticsService
        self.unifiedDiagnosticsService = UnifiedDiagnosticsService(
            typeScriptService: diagnosticsService,
            biomeEngine: biomeEngine,
            moduleCompiler: moduleCompiler
        )
        self.formattingService = EditorFormattingService(
            biomeEngine: biomeEngine,
            moduleCompiler: moduleCompiler
        )
        self.formatterPreference = formatterPreference
        self.formatOnSave = formatOnSave
        self.copilotEnabled = copilotEnabled
        self.copilotModel = copilotModel
        self.copilotDebounceMs = copilotDebounceMs
        self.copilotBlockSensitiveFiles = copilotBlockSensitiveFiles
        self.inlineAIProviderID = inlineAIProviderID
        self.llmProviderStore = llmProviderStore
        self.inlineCompletionClient = inlineCompletionClient
        self.copilotAuthRevision = copilotAuthRevision
        self.cloudConsentChecker = cloudConsentChecker
        self.onRequestCloudConsent = onRequestCloudConsent
        self.onOpenCodeEditorSettings = onOpenCodeEditorSettings
        self.gitStatusProvider = gitStatusProvider
        self.onWorkspaceFilesMutated = onWorkspaceFilesMutated
        self.onSaveFile = onSaveFile
        self.onRequestFocus = onRequestFocus

        if let paneID,
           let saved = stateStore?.state(for: paneID),
           saved.worktreePath == worktreePath
        {
            self._tabs = State(initialValue: saved.tabs)
            self._activeTabID = State(initialValue: saved.activeTabID)
            self._buffers = State(initialValue: saved.buffers)
            self._bufferVersions = State(initialValue: saved.bufferVersions)
            self._showFileBrowser = State(initialValue: saved.showFileBrowser)
            self._showDiagnosticsPanel = State(initialValue: saved.showDiagnosticsPanel)
            self._dualPaneViewMode = State(
                initialValue: DualPaneViewMode(rawValue: saved.markdownViewModeRawValue) ?? .code
            )
            self._expandedDirectoryPaths = State(initialValue: saved.expandedDirectoryPaths)
            self._selectedDirectoryPath = State(initialValue: saved.selectedDirectoryPath)
            self._showFindBar = State(initialValue: saved.showFindBar)
            self._showReplaceRow = State(initialValue: saved.showReplaceRow)
            self._findQuery = State(initialValue: saved.findQuery)
            self._replaceQuery = State(initialValue: saved.replaceQuery)
            self._findCaseSensitive = State(initialValue: saved.findCaseSensitive)
            self._showSymbolOutline = State(initialValue: saved.showSymbolOutline)
            self._symbolOutlineHeight = State(initialValue: saved.symbolOutlineHeight)
            self._symbolFilterQuery = State(initialValue: saved.symbolFilterQuery)
            self._viewportTracker = State(
                initialValue: EditorViewportTracker(
                    scrollOffsetsByTabID: saved.scrollOffsetsByTabID,
                    cursorSelectionsByTabID: saved.cursorSelectionsByTabID
                )
            )
        }
    }

    private var persistedUIFlagsKey: PersistedUIFlagsKey {
        PersistedUIFlagsKey(
            showFileBrowser: showFileBrowser,
            showDiagnosticsPanel: showDiagnosticsPanel,
            markdownViewModeRawValue: dualPaneViewMode.rawValue,
            expandedDirectoryPaths: expandedDirectoryPaths,
            selectedDirectoryPath: selectedDirectoryPath,
            showFindBar: showFindBar,
            showReplaceRow: showReplaceRow,
            findQuery: findQuery,
            replaceQuery: replaceQuery,
            findCaseSensitive: findCaseSensitive,
            showSymbolOutline: showSymbolOutline,
            symbolFilterQuery: symbolFilterQuery
        )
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
                    dismissStatusMessage()
                }
                Divider()
            }

            HStack(spacing: 0) {
                if showFileBrowser {
                    GeometryReader { sidebarGeo in
                        let maxOutlineHeight = max(120, sidebarGeo.size.height * 0.65)
                        VStack(spacing: 0) {
                            WorktreeFileTreeSidebarView(
                                worktreePath: worktreePath,
                                nodes: fileTreeNodes,
                                activeFilePath: activeTab?.filePath,
                                isReadOnly: isReadOnly,
                                expandedPaths: $expandedDirectoryPaths,
                                selectedDirectoryPath: $selectedDirectoryPath,
                                onRefresh: {
                                    syncWithDiskAndWorkspace()
                                },
                                onSelectFile: { path in
                                    openFile(atPath: path)
                                },
                                onCreateFile: { name, directoryPath in
                                    handleCreateFile(named: name, inDirectory: directoryPath)
                                },
                                onCreateFolder: { name, directoryPath in
                                    handleCreateFolder(named: name, inDirectory: directoryPath)
                                },
                                onRenameItem: { path, newName in
                                    handleRenameItem(atPath: path, toNewName: newName)
                                },
                                onMoveItem: { sourcePath, destinationDir in
                                    handleMoveItem(fromPath: sourcePath, toDirectory: destinationDir)
                                },
                                onDeleteItem: { path in
                                    handleDeleteItem(atPath: path)
                                },
                                onWorkspaceSearch: {
                                    showGlobalSearchSheet = true
                                }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                            Divider()

                            SymbolOutlinePanelView(
                                symbols: activeTab?.isMediaOnly == true ? [] : documentSymbols,
                                hasOpenFile: activeTab?.supportsTextEditing == true,
                                activeSymbolID: activeSymbolID,
                                isExpanded: $showSymbolOutline,
                                panelHeight: $symbolOutlineHeight,
                                filterQuery: $symbolFilterQuery,
                                minHeight: 120,
                                maxHeight: maxOutlineHeight,
                                onSelectSymbol: { symbol in
                                    jumpToOutlineSymbol(symbol)
                                },
                                onResizeEnded: {
                                    persistState()
                                }
                            )
                        }
                    }
                    .frame(width: 240)
                    Divider()
                }

                VStack(spacing: 0) {
                    if showFindBar && activeTab?.supportsTextEditing == true {
                        findReplaceBar
                        Divider()
                    }
                    editorBody
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if showDiagnosticsPanel && !diagnostics.isEmpty && activeTab?.supportsTextEditing == true {
                Divider()
                diagnosticsPanel
            }
        }
        .background(Color(.systemBackground))
        .background {
            if isFocused {
                editorKeyboardShortcutsView
            }
        }
        .onAppear {
            if let paneID {
                stateStore?.register(paneID)
                if let saved = stateStore?.state(for: paneID),
                   saved.worktreePath == worktreePath
                {
                    for (tabID, offsetY) in saved.scrollOffsetsByTabID where viewportTracker.scrollOffsetsByTabID[tabID] == nil {
                        viewportTracker.scrollOffsetsByTabID[tabID] = offsetY
                    }
                    for (tabID, selection) in saved.cursorSelectionsByTabID where viewportTracker.cursorSelectionsByTabID[tabID] == nil {
                        viewportTracker.cursorSelectionsByTabID[tabID] = selection
                    }
                }
            }
            let didSyncActiveTab = syncWithDiskAndWorkspace()
            refreshInlineAIState()
            if tabs.isEmpty, let initialFilePath {
                openFile(atPath: initialFilePath)
            } else if let active = activeTab {
                if active.supportsTextEditing {
                    if !didSyncActiveTab {
                        runDiagnosticsNow(filePath: active.filePath, content: buffers[active.id] ?? "")
                        runOutlineExtractionNow()
                        if showFindBar && !findQuery.isEmpty {
                            recomputeFindMatches(selectNearest: false)
                        }
                    }
                    let hasSavedViewport = viewportTracker.cursorSelectionsByTabID[active.id] != nil
                        || viewportTracker.scrollOffsetsByTabID[active.id] != nil
                    if !hasSavedViewport && active.cursorLine > 1 && jumpRequest == nil && currentCursorUTF16Offset == 0 {
                        jumpRequest = EditorJumpRequest(line: active.cursorLine, column: 1)
                    }
                } else {
                    ensureMediaFileStamp(for: active)
                    diagnosticsTask?.cancel()
                    tier2DiagnosticsTask?.cancel()
                    diagnostics = []
                    outlineTask?.cancel()
                    outlineGeneration &+= 1
                    documentSymbols = []
                }
            }
        }
        .onChange(of: worktreePath) { oldPath, newPath in
            guard oldPath != newPath else { return }
            tabs = []
            activeTabID = nil
            buffers = [:]
            bufferVersions = [:]
            mediaFileStamps = [:]
            viewportTracker.scrollOffsetsByTabID.removeAll()
            viewportTracker.cursorSelectionsByTabID.removeAll()
            outlineTask?.cancel()
            outlineGeneration &+= 1
            documentSymbols = []
            selectedDirectoryPath = nil
            expandedDirectoryPaths.removeAll()
            closeFindBar()
            dismissCompletions()
            dismissCopilotSuggestion()
            refreshWorkspaceFiles()
            persistState()
        }
        .onChange(of: isReadOnly) { _, newValue in
            if newValue {
                dismissCompletions()
                dismissCopilotSuggestion()
                showReplaceRow = false
            }
        }
        .onChange(of: copilotEnabled) { _, newValue in
            refreshInlineAIState()
            if !newValue {
                dismissCopilotSuggestion()
                copilotStatus = .disabled
            }
        }
        .onChange(of: copilotBlockSensitiveFiles) { _, newValue in
            if newValue && isActiveTabSensitiveBlocked {
                dismissCopilotSuggestion()
            }
        }
        .onChange(of: inlineAIProviderID) { _, _ in
            dismissCopilotSuggestion()
            refreshInlineAIState()
        }
        .onChange(of: copilotModel) { _, _ in
            dismissCopilotSuggestion()
        }
        .onChange(of: copilotAuthRevision) { _, _ in
            refreshInlineAIState()
        }
        .onChange(of: externalRefreshToken) { _, _ in
            syncWithDiskAndWorkspace()
        }
        .onChange(of: isFocused) { _, newValue in
            if !newValue {
                focusedFindField = nil
                dismissCompletions()
                dismissCopilotSuggestion()
            } else {
                refreshInlineAIState()
                syncWithDiskAndWorkspace()
            }
        }
        .onChange(of: showGlobalSearchSheet) { _, isPresented in
            if isPresented {
                focusedFindField = nil
                dismissCompletions()
                dismissCopilotSuggestion()
            }
        }
        .onChange(of: findQuery) { _, _ in
            recomputeFindMatches(selectNearest: true)
        }
        .onChange(of: findCaseSensitive) { _, _ in
            recomputeFindMatches(selectNearest: true)
        }
        .onChange(of: activeTabID) { _, _ in
            dismissCopilotSuggestion()
            refreshInlineAIState()
            if let active = activeTab, active.supportsTextEditing {
                if showFindBar {
                    recomputeFindMatches(selectNearest: true)
                }
                runOutlineExtractionNow()
            } else {
                closeFindBar()
                dismissCompletions()
                diagnosticsTask?.cancel()
                tier2DiagnosticsTask?.cancel()
                diagnostics = []
                outlineTask?.cancel()
                outlineGeneration &+= 1
                documentSymbols = []
                if let active = activeTab {
                    ensureMediaFileStamp(for: active)
                }
            }
            persistState()
        }
        .onChange(of: dualPaneViewMode) { _, newMode in
            if newMode == .preview {
                dismissCompletions()
                dismissCopilotSuggestion()
            }
        }
        .onChange(of: persistedUIFlagsKey) { _, _ in
            persistState()
        }
        .onDisappear {
            persistStateIfNotPruned()
            diagnosticsTask?.cancel()
            tier2DiagnosticsTask?.cancel()
            outlineTask?.cancel()
            completionTask?.cancel()
            dismissCopilotSuggestion()
            statusDismissTask?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: VibeArborEditorNotifications.formatDocument)) { _ in
            guard isFocused && !isReadOnly && activeTab?.supportsTextEditing == true else { return }
            formatActiveDocument()
        }
        .onReceive(NotificationCenter.default.publisher(for: VibeArborEditorNotifications.organizeImports)) { _ in
            guard isFocused && !isReadOnly && activeTab?.supportsTextEditing == true else { return }
            organizeActiveDocumentImports()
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
                persistState()
                if showFindBar {
                    recomputeFindMatches(selectNearest: false)
                }
                scheduleDiagnostics(
                    for: tab.id,
                    filePath: tab.filePath,
                    content: newValue,
                    version: nextVersion
                )
                scheduleOutlineExtraction(
                    for: tab.id,
                    filePath: tab.filePath,
                    content: newValue
                )
            }
        )
    }

    // MARK: - Toolbar & Tab Bar

    private var editorToolbar: some View {
        let errorCount = diagnostics.filter { $0.severity == .error }.count
        let warningCount = diagnostics.filter { $0.severity == .warning }.count
        let totalDiagnosticsCount = errorCount + warningCount
        let diagnosticsIcon: String = {
            if errorCount > 0 { return "xmark.octagon.fill" }
            if warningCount > 0 { return "exclamationmark.triangle.fill" }
            return "checkmark.seal"
        }()
        let diagnosticsTint: Color = {
            if errorCount > 0 { return .red }
            if warningCount > 0 { return .orange }
            return .secondary
        }()
        let supportsTextEditing = activeTab?.supportsTextEditing == true
        let canSave = !isReadOnly && !isSaving && supportsTextEditing && activeTab?.isDirty == true

        return HStack(spacing: 6) {
            PaneIconButton(
                systemImage: showFileBrowser ? "sidebar.left" : "folder",
                variant: showFileBrowser ? .active : .standard,
                accessibilityLabel: showFileBrowser ? "Hide Worktree Files" : "Show Worktree Files",
                accessibilityIdentifier: VibeArborAccessibilityID.Editor.fileTreeToggle,
                help: "Toggle Worktree File Browser"
            ) {
                if !showFileBrowser {
                    refreshWorkspaceFiles()
                }
                showFileBrowser.toggle()
            }

            if let tab = activeTab {
                Text(relativeDisplayPath(for: tab.filePath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No file open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }

            if isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 28, height: 28)
                    .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .fixedSize()
                    .accessibilityLabel("Read & Export Only")
                    .help("Read & Export Only")
            }

            if let tab = activeTab, MarkdownDocumentParser.isMarkdownFile(path: tab.filePath) {
                HStack(spacing: 4) {
                    PaneIconButton(
                        systemImage: "chevron.left.forwardslash.chevron.right",
                        variant: dualPaneViewMode == .code ? .active : .standard,
                        size: 32,
                        accessibilityLabel: "Markdown Code View",
                        help: "Markdown Code View"
                    ) {
                        dualPaneViewMode = .code
                    }

                    PaneIconButton(
                        systemImage: "rectangle.split.2x1",
                        variant: dualPaneViewMode == .split ? .active : .standard,
                        size: 32,
                        accessibilityLabel: "Markdown Split View",
                        help: "Markdown Split View"
                    ) {
                        dualPaneViewMode = .split
                    }

                    PaneIconButton(
                        systemImage: "eye",
                        variant: dualPaneViewMode == .preview ? .active : .standard,
                        size: 32,
                        accessibilityLabel: "Markdown Preview",
                        help: "Markdown Preview"
                    ) {
                        dismissCompletions()
                        dualPaneViewMode = .preview
                    }
                }
            } else if let tab = activeTab, EditorMediaClassifier.isEditableDualMode(tab.fileKind) {
                Picker("SVG View Mode", selection: $dualPaneViewMode) {
                    Text("Code").tag(DualPaneViewMode.code)
                    Text("Split").tag(DualPaneViewMode.split)
                    Text("Preview").tag(DualPaneViewMode.preview)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.svgViewModePicker)
                .help("SVG View Mode")
            }

            PaneIconButton(
                systemImage: "magnifyingglass",
                variant: showFindBar ? .active : .standard,
                isDisabled: !supportsTextEditing,
                accessibilityLabel: "Find in File",
                accessibilityIdentifier: VibeArborAccessibilityID.Editor.findToggleButton,
                help: "Find & Replace in File (⌘F)"
            ) {
                toggleFindBar(showReplace: false)
            }

            PaneIconButton(
                systemImage: "wand.and.stars",
                variant: .standard,
                isDisabled: isReadOnly || !supportsTextEditing,
                accessibilityLabel: "Format Document",
                accessibilityIdentifier: VibeArborAccessibilityID.Editor.formatButton,
                help: "Format Document (⇧⌥F)"
            ) {
                formatActiveDocument()
            }

            PaneIconButton(
                systemImage: "arrow.up.arrow.down",
                variant: .standard,
                isDisabled: isReadOnly || !supportsTextEditing,
                accessibilityLabel: "Organize Imports",
                help: "Organize Imports (Biome)"
            ) {
                organizeActiveDocumentImports()
            }

            PaneIconBadgeButton(
                systemImage: diagnosticsIcon,
                iconTint: diagnosticsTint,
                badgeText: "\(totalDiagnosticsCount)",
                badgeTextColor: errorCount > 0 ? .red : (warningCount > 0 ? .orange : .secondary),
                variant: showDiagnosticsPanel && !diagnostics.isEmpty && supportsTextEditing ? .active : .standard,
                isDisabled: !supportsTextEditing,
                accessibilityLabel: "Diagnostics: \(errorCount) errors, \(warningCount) warnings",
                accessibilityIdentifier: VibeArborAccessibilityID.Editor.diagnosticsBadge,
                help: "Toggle Diagnostics Panel"
            ) {
                showDiagnosticsPanel.toggle()
            }

            if copilotEnabled {
                copilotStatusToolbarButton
            }

            PaneIconButton(
                systemImage: "square.and.arrow.down",
                variant: canSave ? .prominent : .standard,
                isBusy: isSaving,
                isDisabled: !canSave,
                accessibilityLabel: "Save File",
                accessibilityIdentifier: VibeArborAccessibilityID.Editor.saveButton,
                help: "Save File (⌘S)"
            ) {
                triggerSaveActiveTab()
            }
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
                        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.tab(name: tab.displayName))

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

    // MARK: - Editor Canvas

    @ViewBuilder
    private var editorBody: some View {
        if let tab = activeTab {
            if tab.isMediaOnly {
                EditorMediaHostView(
                    filePath: tab.filePath,
                    fileKind: tab.fileKind,
                    fileRevision: mediaFileStamps[tab.id]?.revision ?? 0
                )
            } else if tab.fileKind == .svg {
                switch dualPaneViewMode {
                case .code:
                    codeEditorCanvas(for: tab)
                case .preview:
                    EditorSVGPreviewView(
                        svgContent: buffers[tab.id] ?? "",
                        filePath: tab.filePath
                    )
                case .split:
                    GeometryReader { geo in
                        let layout = geo.size.width >= 640
                            ? AnyLayout(HStackLayout(spacing: 0))
                            : AnyLayout(VStackLayout(spacing: 0))
                        layout {
                            codeEditorCanvas(for: tab)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            Divider()
                            EditorSVGPreviewView(
                                svgContent: buffers[tab.id] ?? "",
                                filePath: tab.filePath
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            } else if MarkdownDocumentParser.isMarkdownFile(path: tab.filePath) {
                switch dualPaneViewMode {
                case .code:
                    codeEditorCanvas(for: tab)
                case .preview:
                    MarkdownPreviewView(
                        markdown: buffers[tab.id] ?? "",
                        filePath: tab.filePath,
                        workspaceRoot: worktreePath
                    )
                case .split:
                    GeometryReader { geo in
                        let layout = geo.size.width >= 640
                            ? AnyLayout(HStackLayout(spacing: 0))
                            : AnyLayout(VStackLayout(spacing: 0))
                        layout {
                            codeEditorCanvas(for: tab)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            Divider()
                            MarkdownPreviewView(
                                markdown: buffers[tab.id] ?? "",
                                filePath: tab.filePath,
                                workspaceRoot: worktreePath
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            } else {
                codeEditorCanvas(for: tab)
            }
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

    private var findReplaceBar: some View {
        let canReplace = !isReadOnly && !findQuery.isEmpty && !findMatches.isEmpty
        let matchCountLabel: String = {
            if findQuery.isEmpty { return "" }
            if findMatches.isEmpty { return "0/0" }
            let displayIndex = (activeFindMatchIndex ?? 0) + 1
            return "\(displayIndex)/\(findMatches.count)"
        }()

        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    showReplaceRow.toggle()
                    if showReplaceRow {
                        focusedFindField = .replace
                    }
                } label: {
                    Image(systemName: showReplaceRow ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isReadOnly ? Color.secondary.opacity(0.4) : Color.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isReadOnly)
                .accessibilityLabel(showReplaceRow ? "Hide Replace" : "Show Replace")
                .help(showReplaceRow ? "Hide Replace" : "Show Replace (⌥⌘F)")

                HStack(spacing: 4) {
                    TextField("Find in file…", text: $findQuery)
                        .font(.caption.monospaced())
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .focused($focusedFindField, equals: .find)
                        .frame(minWidth: 60)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.findField)
                        .onSubmit {
                            stepFindMatch(direction: .next)
                        }
                    if !findQuery.isEmpty {
                        Button {
                            findQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Find Query")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(.tertiarySystemBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5)
                )

                Button {
                    findCaseSensitive.toggle()
                } label: {
                    Text("Aa")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(findCaseSensitive ? Color.accentColor : Color.secondary)
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(findCaseSensitive ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Match Case")
                .help("Match Case")

                if !matchCountLabel.isEmpty {
                    Text(matchCountLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(findMatches.isEmpty ? Color.red : Color.secondary)
                        .frame(minWidth: 36, alignment: .trailing)
                }

                PaneIconButton(
                    systemImage: "chevron.up",
                    size: 30,
                    isDisabled: findMatches.isEmpty,
                    accessibilityLabel: "Previous Match",
                    help: "Previous Match (⇧⌘G)"
                ) {
                    stepFindMatch(direction: .previous)
                }

                PaneIconButton(
                    systemImage: "chevron.down",
                    size: 30,
                    isDisabled: findMatches.isEmpty,
                    accessibilityLabel: "Next Match",
                    help: "Next Match (⌘G)"
                ) {
                    stepFindMatch(direction: .next)
                }

                PaneIconButton(
                    systemImage: "xmark",
                    size: 30,
                    accessibilityLabel: "Close Find",
                    help: "Close Find (Esc)"
                ) {
                    closeFindBar()
                }
            }

            if showReplaceRow && !isReadOnly {
                HStack(spacing: 6) {
                    Spacer()
                        .frame(width: 28)

                    HStack(spacing: 4) {
                        TextField("Replace with…", text: $replaceQuery)
                            .font(.caption.monospaced())
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .focused($focusedFindField, equals: .replace)
                            .frame(minWidth: 60)
                            .accessibilityIdentifier(VibeArborAccessibilityID.Editor.replaceField)
                            .onSubmit {
                                replaceCurrentMatch(direction: .next)
                            }
                        if !replaceQuery.isEmpty {
                            Button {
                                replaceQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear Replace Query")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(.tertiarySystemBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5)
                    )

                    replaceActionPill(
                        leadingIcon: "chevron.up",
                        title: "Replace",
                        trailingIcon: nil,
                        isDisabled: !canReplace,
                        accessibilityLabel: "Replace and Previous",
                        help: "Replace & Previous"
                    ) {
                        replaceCurrentMatch(direction: .previous)
                    }

                    replaceActionPill(
                        leadingIcon: nil,
                        title: "Replace",
                        trailingIcon: "chevron.down",
                        isDisabled: !canReplace,
                        accessibilityLabel: "Replace and Next",
                        help: "Replace & Next"
                    ) {
                        replaceCurrentMatch(direction: .next)
                    }

                    replaceActionPill(
                        leadingIcon: nil,
                        title: "Replace All",
                        trailingIcon: nil,
                        isDisabled: !canReplace,
                        accessibilityLabel: "Replace All",
                        help: "Replace All"
                    ) {
                        replaceAllMatches()
                    }
                    .accessibilityIdentifier(VibeArborAccessibilityID.Editor.replaceAllButton)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func replaceActionPill(
        leadingIcon: String?,
        title: String,
        trailingIcon: String?,
        isDisabled: Bool,
        accessibilityLabel: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let leadingIcon {
                    Image(systemName: leadingIcon)
                        .font(.caption2.weight(.semibold))
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if let trailingIcon {
                    Image(systemName: trailingIcon)
                        .font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(isDisabled ? Color.secondary.opacity(0.5) : Color.primary)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
            )
            .fixedSize()
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }

    private var editorKeyboardShortcutsView: some View {
        let hasTextTab = activeTab?.supportsTextEditing == true
        return ZStack {
            Button("Save File") {
                triggerSaveActiveTab()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!isFocused || isReadOnly || !hasTextTab || showGlobalSearchSheet)

            Button("Find in File") {
                openFindBar(showReplace: false, prefillQuery: nil)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!isFocused || !hasTextTab || showGlobalSearchSheet)

            Button("Find & Replace") {
                openFindBar(showReplace: true, prefillQuery: nil)
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(!isFocused || isReadOnly || !hasTextTab || showGlobalSearchSheet)

            Button("Format Document") {
                formatActiveDocument()
            }
            .keyboardShortcut("f", modifiers: [.shift, .option])
            .disabled(!isFocused || isReadOnly || !hasTextTab || showGlobalSearchSheet)

            Button("Search Across Workspace") {
                showGlobalSearchSheet = true
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(!isFocused || showGlobalSearchSheet)

            Button("Find Next") {
                stepFindMatch(direction: .next)
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(!isFocused || !hasTextTab || !showFindBar || findMatches.isEmpty || showGlobalSearchSheet)

            Button("Find Previous") {
                stepFindMatch(direction: .previous)
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!isFocused || !hasTextTab || !showFindBar || findMatches.isEmpty || showGlobalSearchSheet)

            Button("Close Find") {
                closeFindBar()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!isFocused || !hasTextTab || !showFindBar || showGlobalSearchSheet)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func codeEditorCanvas(for tab: EditorTabModel) -> some View {
        let isPopupVisible = !isReadOnly && !completions.isEmpty
        let isCopilotGhostVisible = !isReadOnly && completions.isEmpty && copilotSuggestion?.tabID == tab.id
        let activeGhostText = isCopilotGhostVisible ? copilotSuggestion?.remainingText : nil
        let isPaneFocused = isFocused && !showGlobalSearchSheet
        let activeHighlight: EditorTextRange? = showFindBar
            ? activeFindMatchIndex.flatMap { findMatches.indices.contains($0) ? findMatches[$0] : nil }
            : nil
        return NativeCodeTextViewRepresentable(
            text: activeContentBinding,
            activeTabID: tab.id,
            filePath: tab.filePath,
            isReadOnly: isReadOnly,
            editorFont: editorFont,
            fontSize: fontSize,
            colorScheme: colorScheme,
            isPaneFocused: isPaneFocused,
            isCompletionPopupVisible: isPopupVisible,
            isCopilotEnabled: copilotEnabled,
            isCopilotGhostVisible: isCopilotGhostVisible,
            copilotGhostText: activeGhostText,
            isFindBarVisible: showFindBar,
            findHighlights: showFindBar ? findMatches : [],
            activeFindHighlight: activeHighlight,
            jumpRequest: $jumpRequest,
            completionInsertRequest: $completionInsertRequest,
            findSelectionRequest: $findSelectionRequest,
            findReplaceRequest: $findReplaceRequest,
            savedScrollOffsetY: viewportTracker.scrollOffsetsByTabID[tab.id],
            savedCursorSelection: viewportTracker.cursorSelectionsByTabID[tab.id],
            onScrollOffsetChanged: { tabID, offsetY in
                viewportTracker.scrollOffsetsByTabID[tabID] = offsetY
                if let paneID {
                    stateStore?.updateScrollOffset(offsetY, forTabID: tabID, paneID: paneID)
                }
            },
            onCursorSelectionChanged: { tabID, selection in
                viewportTracker.cursorSelectionsByTabID[tabID] = selection
                if let paneID {
                    stateStore?.updateCursorSelection(selection, forTabID: tabID, paneID: paneID)
                }
            },
            onViewportRestored: { utf16Offset in
                currentCursorUTF16Offset = utf16Offset
            },
            onCursorContextChanged: { context in
                updateCursorLine(tab.id, line: context.line)
                currentCursorUTF16Offset = context.cursorUTF16Offset
                completionCaretRect = context.caretRect
                if isReadOnly || !context.isTypingEdit {
                    dismissCompletions()
                } else {
                    refreshCompletions(
                        for: tab,
                        cursorUTF16Offset: context.cursorUTF16Offset,
                        explicitTrigger: false
                    )
                }
                handleCopilotCursorContext(context, for: tab)
            },
            onCompletionKeyAction: { action in
                handleCompletionKeyAction(action, for: tab)
            },
            onCopilotKeyAction: { action in
                handleCopilotKeyAction(action, for: tab)
            },
            onSaveRequested: {
                guard isFocused && !showGlobalSearchSheet else { return }
                triggerSaveActiveTab()
            },
            onFindRequested: { showReplace, prefillQuery in
                guard isFocused && !showGlobalSearchSheet else { return }
                openFindBar(showReplace: showReplace, prefillQuery: prefillQuery)
            },
            onWorkspaceSearchRequested: {
                guard isFocused && !showGlobalSearchSheet else { return }
                showGlobalSearchSheet = true
            },
            onFindStepRequested: { direction in
                guard isFocused && !showGlobalSearchSheet else { return }
                stepFindMatch(direction: direction)
            },
            onFormatRequested: {
                guard isFocused && !isReadOnly && !showGlobalSearchSheet else { return }
                formatActiveDocument()
            },
            onEditorFocus: {
                refreshInlineAIState()
                onRequestFocus?()
            },
            onEditorBlur: {
                dismissCompletions()
                dismissCopilotSuggestion()
            }
        )
        .id(tab.id)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            editorCanvasSize = newSize
        }
        .overlay(alignment: .topLeading) {
            if isPopupVisible {
                floatingCompletionPopover
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isCopilotGhostVisible && !showGlobalSearchSheet {
                copilotFloatingActionPill(for: tab)
                    .padding(12)
            }
        }
    }

    // MARK: - Floating Caret-Anchored Completions & Diagnostics

    private var floatingCompletionPopover: some View {
        let maxWidth: CGFloat = 320
        let minWidth: CGFloat = 210
        let availableWidth = max(minWidth, editorCanvasSize.width - 16)
        let popoverWidth = min(maxWidth, availableWidth)
        let rowHeight: CGFloat = 30
        let popoverHeight = min(220, CGFloat(completions.count) * rowHeight + 12)

        let caretX = completionCaretRect.isEmpty ? 54 : completionCaretRect.minX
        let caretTop = completionCaretRect.isEmpty ? 16 : completionCaretRect.minY
        let caretBottom = completionCaretRect.isEmpty ? 36 : completionCaretRect.maxY

        let originX = min(
            max(8, caretX),
            max(8, editorCanvasSize.width - popoverWidth - 8)
        )
        let spaceBelow = editorCanvasSize.height - caretBottom - 8
        let spaceAbove = caretTop - 8
        let originY: CGFloat = if spaceBelow >= popoverHeight || spaceBelow >= spaceAbove {
            min(max(8, caretBottom + 4), max(8, editorCanvasSize.height - popoverHeight - 8))
        } else {
            max(8, caretTop - popoverHeight - 4)
        }

        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(completions.enumerated()), id: \.element.id) { index, item in
                        let isSelected = index == selectedCompletionIndex
                        let badge = completionBadge(forKind: item.kind)
                        Button {
                            acceptCompletion(item)
                        } label: {
                            HStack(spacing: 8) {
                                Text(badge.letter)
                                    .font(.caption2.weight(.bold).monospaced())
                                    .foregroundStyle(badge.color)
                                    .frame(width: 18, height: 18)
                                    .background(badge.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                                Text(item.label)
                                    .font(.caption.monospaced().weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer(minLength: 8)

                                if !item.detail.isEmpty {
                                    Text(item.detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(height: rowHeight - 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: selectedCompletionIndex) { _, newIndex in
                guard completions.indices.contains(newIndex) else { return }
                withAnimation(.easeOut(duration: 0.08)) {
                    proxy.scrollTo(completions[newIndex].id, anchor: .center)
                }
            }
        }
        .frame(width: popoverWidth, height: popoverHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.65), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 12, x: 0, y: 6)
        .offset(x: originX, y: originY)
    }

    private func completionBadge(forKind kind: String) -> (letter: String, color: Color) {
        switch kind.lowercased() {
        case "keyword":
            ("K", .pink)
        case "function", "method":
            ("F", .purple)
        case "property", "attribute":
            ("P", .orange)
        case "snippet":
            ("S", .blue)
        case "type", "interface", "class":
            ("T", .teal)
        case "import":
            ("I", .indigo)
        default:
            ("V", .green)
        }
    }

    private func refreshCompletions(
        for tab: EditorTabModel,
        cursorUTF16Offset: Int,
        explicitTrigger: Bool
    ) {
        guard !isReadOnly else {
            dismissCompletions()
            return
        }
        completionTask?.cancel()
        completionVersion &+= 1
        let requestVersion = completionVersion
        let targetTabID = tab.id
        let filePath = tab.filePath
        let content = buffers[tab.id] ?? ""
        let workspaceRoot = worktreePath
        let service = diagnosticsService

        completionTask = Task {
            let work = Task.detached(priority: .userInitiated) {
                service.completionResult(
                    in: content,
                    cursorUTF16Offset: cursorUTF16Offset,
                    filePath: filePath,
                    workspaceRoot: workspaceRoot,
                    explicitTrigger: explicitTrigger
                )
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard !Task.isCancelled,
                  !isReadOnly,
                  activeTab?.id == targetTabID,
                  completionVersion == requestVersion,
                  currentCursorUTF16Offset == cursorUTF16Offset
            else {
                return
            }
            completionReplaceLengthUTF16 = result.replaceLengthUTF16
            completions = result.items
            selectedCompletionIndex = 0
        }
    }

    private func handleCompletionKeyAction(_ action: CompletionKeyAction, for tab: EditorTabModel) {
        switch action {
        case .triggerExplicit:
            refreshCompletions(
                for: tab,
                cursorUTF16Offset: currentCursorUTF16Offset,
                explicitTrigger: true
            )
        case .moveDown:
            guard !completions.isEmpty else { return }
            selectedCompletionIndex = (selectedCompletionIndex + 1) % completions.count
        case .moveUp:
            guard !completions.isEmpty else { return }
            selectedCompletionIndex = (selectedCompletionIndex - 1 + completions.count) % completions.count
        case .accept:
            guard completions.indices.contains(selectedCompletionIndex) else { return }
            acceptCompletion(completions[selectedCompletionIndex])
        case .dismiss:
            dismissCompletions()
        }
    }

    private func acceptCompletion(_ item: EditorCompletionItem) {
        dismissCopilotSuggestion()
        completionInsertRequest = EditorCompletionInsertRequest(
            prefixLength: completionReplaceLengthUTF16,
            insertText: item.insertText
        )
        dismissCompletions()
    }

    private func dismissCompletions() {
        completionTask?.cancel()
        completionTask = nil
        completionVersion &+= 1
        completions = []
        completionReplaceLengthUTF16 = 0
        selectedCompletionIndex = 0
    }

    // MARK: - AI Inline Suggestions

    private var isActiveTabSensitiveBlocked: Bool {
        guard copilotBlockSensitiveFiles, let tab = activeTab else { return false }
        return CopilotSensitiveFileGuard.isSensitiveFile(path: tab.filePath)
    }

    private var effectiveCopilotStatus: CopilotStatusState {
        if !copilotEnabled {
            return .disabled
        }
        guard let provider = resolvedInlineProvider else {
            return .notConfigured
        }
        if isActiveTabSensitiveBlocked {
            return .blockedSensitiveFile
        }
        if !provider.isLANEndpoint, let cloudConsentChecker, !cloudConsentChecker(provider) {
            let host = AppPreferencesBacking.normalizedConsentHost(from: provider.baseURL) ?? provider.baseURL
            return .consentRequired(providerName: provider.displayName, host: host)
        }
        return copilotStatus
    }

    private var copilotStatusToolbarButton: some View {
        let status = effectiveCopilotStatus
        let config: (icon: String, variant: PaneIconButtonStyleVariant, isBusy: Bool, label: String, help: String) = {
            switch status {
            case .disabled:
                return ("sparkles", .standard, false, "AI Inline Disabled", "AI Inline Disabled")
            case .notConfigured:
                return ("person.crop.circle.badge.exclamationmark", .standard, false, "No AI Provider Configured", "Configure AI Provider in Settings")
            case let .consentRequired(providerName, host):
                return ("hand.raised.fill", .warning, false, "AI Data Consent Required", "Allow sending code context to \(providerName) (\(host))")
            case .blockedSensitiveFile:
                return ("shield.slash", .warning, false, "AI Inline Blocked: Sensitive File", "Sensitive file protected from AI Inline")
            case .fetching:
                return ("sparkles", .active, true, "Fetching AI Suggestion", "Fetching AI inline suggestion…")
            case .error:
                return ("exclamationmark.triangle", .destructive, false, "AI Inline Error", "AI inline request error")
            case .idle:
                let isActive = copilotSuggestion != nil
                return ("sparkles", isActive ? .active : .standard, false, isActive ? "AI Inline Suggestion Active" : "AI Inline Ready", "AI Inline Status")
            }
        }()

        return PaneIconButton(
            systemImage: config.icon,
            variant: config.variant,
            isBusy: config.isBusy,
            accessibilityLabel: config.label,
            accessibilityIdentifier: VibeArborAccessibilityID.Editor.copilotStatusButton,
            help: config.help
        ) {
            refreshInlineAIState()
            if case let .consentRequired(providerName, host) = effectiveCopilotStatus,
               let onRequestCloudConsent
            {
                onRequestCloudConsent(providerName, host)
            } else {
                showCopilotPopover = true
            }
        }
        .popover(isPresented: $showCopilotPopover) {
            copilotStatusPopover
        }
    }

    private var copilotStatusPopover: some View {
        let status = effectiveCopilotStatus
        let canTrigger = activeTab.map { isCopilotEligible(for: $0) } ?? false

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text("AI Inline")
                    .font(.headline)
            }

            Text(copilotPopoverDescription(for: status))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            if case let .consentRequired(providerName, host) = status,
               let onRequestCloudConsent
            {
                Button {
                    showCopilotPopover = false
                    onRequestCloudConsent(providerName, host)
                } label: {
                    Label("Review & Allow…", systemImage: "hand.raised.shield")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Button {
                    showCopilotPopover = false
                    triggerCopilotCompletionNow()
                } label: {
                    Label("Suggest Now", systemImage: "wand.and.sparkles")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canTrigger)
            }

            if let onOpenCodeEditorSettings {
                Button {
                    showCopilotPopover = false
                    onOpenCodeEditorSettings()
                } label: {
                    Label("Code Editor Settings…", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    private func copilotPopoverDescription(for status: CopilotStatusState) -> String {
        switch status {
        case .disabled:
            return "Inline AI suggestions are disabled."
        case .notConfigured:
            return "Configure an AI provider in Code Editor Settings to enable inline suggestions."
        case let .consentRequired(providerName, host):
            return "Permission is required before sending code context to \(providerName) (\(host))."
        case .blockedSensitiveFile:
            return "Blocked on sensitive files (.env, keys, credentials) while protection is enabled."
        case .fetching:
            return "Requesting inline suggestion…"
        case let .error(detail):
            return detail
        case .idle:
            if let suggestion = copilotSuggestion {
                return "Suggestion active (\(suggestion.engineUsed)). Press Tab to accept, ⌥→ for word, or Esc to dismiss."
            }
            return "Ready. Start typing or press ⌥\\ to request an inline suggestion."
        }
    }

    private func copilotFloatingActionPill(for tab: EditorTabModel) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)

            Button {
                handleCopilotKeyAction(.acceptAll, for: tab)
            } label: {
                Label("Accept", systemImage: "checkmark")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .accessibilityIdentifier(VibeArborAccessibilityID.Editor.copilotAcceptButton)

            Button {
                handleCopilotKeyAction(.acceptWord, for: tab)
            } label: {
                Text("Word")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityIdentifier(VibeArborAccessibilityID.Editor.copilotAcceptWordButton)

            Button {
                handleCopilotKeyAction(.dismiss, for: tab)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .padding(6)
                    .background(Color(.tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss Suggestion")
            .accessibilityIdentifier(VibeArborAccessibilityID.Editor.copilotDismissButton)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color(.separator).opacity(0.65), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 10, x: 0, y: 4)
    }

    private func refreshInlineAIState() {
        let providers = (try? llmProviderStore.listProviders()) ?? []
        let preferredID = UUID(uuidString: inlineAIProviderID)
        let resolved: LLMProviderConfig? = if let preferredID,
            let match = providers.first(where: { $0.id == preferredID })
        {
            match
        } else {
            providers.first
        }

        let previousID = resolvedInlineProvider?.id
        resolvedInlineProvider = resolved
        if previousID != resolved?.id {
            dismissCopilotSuggestion()
        }

        guard copilotEnabled else {
            copilotStatus = .disabled
            return
        }
        guard let resolved else {
            copilotStatus = .notConfigured
            return
        }
        if !resolved.isLANEndpoint, let cloudConsentChecker, !cloudConsentChecker(resolved) {
            let host = AppPreferencesBacking.normalizedConsentHost(from: resolved.baseURL) ?? resolved.baseURL
            copilotStatus = .consentRequired(providerName: resolved.displayName, host: host)
            return
        }
        switch copilotStatus {
        case .disabled, .notConfigured, .consentRequired, .error:
            copilotStatus = .idle
        case .idle, .fetching, .blockedSensitiveFile:
            break
        }
    }

    private func isCopilotEligible(for tab: EditorTabModel) -> Bool {
        guard copilotEnabled,
              let provider = resolvedInlineProvider,
              inlineCompletionClient != nil,
              !isReadOnly,
              isFocused,
              !showGlobalSearchSheet,
              tab.supportsTextEditing,
              dualPaneViewMode != .preview,
              !(copilotBlockSensitiveFiles && CopilotSensitiveFileGuard.isSensitiveFile(path: tab.filePath))
        else {
            return false
        }
        if !provider.isLANEndpoint, let cloudConsentChecker, !cloudConsentChecker(provider) {
            return false
        }
        return true
    }

    private func handleCopilotCursorContext(_ context: EditorCursorContext, for tab: EditorTabModel) {
        hasSelectionOrMarkedText = context.hasSelectionOrMarkedText
        if context.hasSelectionOrMarkedText || !isCopilotEligible(for: tab) {
            dismissCopilotSuggestion()
            return
        }

        if context.isTypingEdit {
            if let suggestion = copilotSuggestion,
               suggestion.tabID == tab.id,
               let delta = context.insertedDelta,
               delta.location == suggestion.anchorUTF16Offset,
               let nextRemaining = CopilotFIMPromptBuilder.advanceGhostText(
                   remaining: suggestion.remainingText,
                   insertedText: delta.text
               )
            {
                copilotTask?.cancel()
                copilotTask = nil
                if nextRemaining.isEmpty {
                    copilotSuggestion = nil
                } else {
                    copilotSuggestion = CopilotGhostSuggestion(
                        id: suggestion.id,
                        tabID: suggestion.tabID,
                        anchorUTF16Offset: context.cursorUTF16Offset,
                        fullText: suggestion.fullText,
                        remainingText: nextRemaining,
                        engineUsed: suggestion.engineUsed
                    )
                }
                return
            }

            dismissCopilotSuggestion()
            scheduleCopilotCompletion(
                for: tab,
                cursorUTF16Offset: context.cursorUTF16Offset,
                debounceMs: copilotDebounceMs
            )
        } else {
            if let suggestion = copilotSuggestion,
               suggestion.tabID == tab.id,
               suggestion.anchorUTF16Offset == context.cursorUTF16Offset
            {
                return
            }
            dismissCopilotSuggestion()
        }
    }

    private func triggerCopilotCompletionNow() {
        guard let tab = activeTab else { return }
        refreshInlineAIState()
        if case let .consentRequired(providerName, host) = effectiveCopilotStatus {
            onRequestCloudConsent?(providerName, host)
            return
        }
        guard !hasSelectionOrMarkedText, isCopilotEligible(for: tab) else { return }
        dismissCopilotSuggestion()
        scheduleCopilotCompletion(
            for: tab,
            cursorUTF16Offset: currentCursorUTF16Offset,
            debounceMs: 0
        )
    }

    private func scheduleCopilotCompletion(
        for tab: EditorTabModel,
        cursorUTF16Offset: Int,
        debounceMs: Int
    ) {
        guard isCopilotEligible(for: tab), let client = inlineCompletionClient else {
            return
        }

        copilotTask?.cancel()
        copilotRequestVersion &+= 1
        let requestVersion = copilotRequestVersion
        let targetTabID = tab.id
        let filePath = tab.filePath
        let content = buffers[tab.id] ?? ""
        let modelSetting = copilotModel
        let preferredProviderID = UUID(uuidString: inlineAIProviderID)
        let anchorOffset = cursorUTF16Offset

        if debounceMs <= 0 {
            copilotStatus = .fetching
        }

        copilotTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
                guard !Task.isCancelled else { return }
            }

            guard !Task.isCancelled,
                  copilotRequestVersion == requestVersion,
                  let currentTab = activeTab,
                  currentTab.id == targetTabID,
                  currentCursorUTF16Offset == anchorOffset,
                  isCopilotEligible(for: currentTab)
            else {
                return
            }

            copilotStatus = .fetching

            let request = CopilotFIMPromptBuilder.buildRequest(
                content: content,
                cursorUTF16Offset: anchorOffset,
                filePath: filePath,
                modelSetting: modelSetting
            )

            do {
                let result = try await client.fetchInlineCompletion(
                    request,
                    preferredProviderID: preferredProviderID,
                    modelOverride: modelSetting
                )
                guard !Task.isCancelled,
                      copilotRequestVersion == requestVersion,
                      let currentTab = activeTab,
                      currentTab.id == targetTabID,
                      currentCursorUTF16Offset == anchorOffset,
                      isCopilotEligible(for: currentTab)
                else {
                    return
                }

                copilotStatus = .idle
                if let result, !result.text.isEmpty {
                    copilotSuggestion = CopilotGhostSuggestion(
                        tabID: targetTabID,
                        anchorUTF16Offset: anchorOffset,
                        fullText: result.text,
                        remainingText: result.text,
                        engineUsed: result.engineUsed
                    )
                } else {
                    copilotSuggestion = nil
                }
            } catch is CancellationError {
                if copilotRequestVersion == requestVersion {
                    copilotStatus = .idle
                }
            } catch let inlineError as InlineAICompletionError {
                guard !Task.isCancelled, copilotRequestVersion == requestVersion else { return }
                switch inlineError {
                case let .cloudConsentRequired(name, host):
                    copilotStatus = .consentRequired(providerName: name, host: host)
                case .noProviderConfigured:
                    copilotStatus = .notConfigured
                default:
                    copilotStatus = .error(inlineError.localizedDescription)
                }
            } catch {
                guard !Task.isCancelled, copilotRequestVersion == requestVersion else { return }
                copilotStatus = .error(error.localizedDescription)
            }
        }
    }

    private func handleCopilotKeyAction(_ action: CopilotKeyAction, for tab: EditorTabModel) {
        switch action {
        case .triggerExplicit:
            triggerCopilotCompletionNow()
        case .dismiss:
            dismissCopilotSuggestion()
        case .acceptAll:
            guard completionInsertRequest == nil,
                  let suggestion = copilotSuggestion,
                  suggestion.tabID == tab.id,
                  !suggestion.remainingText.isEmpty
            else {
                return
            }
            let textToInsert = suggestion.remainingText
            dismissCopilotSuggestion()
            completionInsertRequest = EditorCompletionInsertRequest(
                prefixLength: 0,
                insertText: textToInsert
            )
        case .acceptWord:
            guard completionInsertRequest == nil,
                  let suggestion = copilotSuggestion,
                  suggestion.tabID == tab.id,
                  !suggestion.remainingText.isEmpty
            else {
                return
            }
            let chunk = CopilotFIMPromptBuilder.nextWordChunk(in: suggestion.remainingText)
            guard !chunk.isEmpty else { return }
            let nextRemaining = String(suggestion.remainingText.dropFirst(chunk.count))
            let nextAnchor = suggestion.anchorUTF16Offset + chunk.utf16.count
            copilotTask?.cancel()
            copilotTask = nil
            if nextRemaining.isEmpty {
                copilotSuggestion = nil
            } else {
                copilotSuggestion = CopilotGhostSuggestion(
                    id: suggestion.id,
                    tabID: suggestion.tabID,
                    anchorUTF16Offset: nextAnchor,
                    fullText: suggestion.fullText,
                    remainingText: nextRemaining,
                    engineUsed: suggestion.engineUsed
                )
            }
            completionInsertRequest = EditorCompletionInsertRequest(
                prefixLength: 0,
                insertText: chunk
            )
        }
    }

    private func dismissCopilotSuggestion() {
        copilotTask?.cancel()
        copilotTask = nil
        copilotRequestVersion &+= 1
        copilotSuggestion = nil
        if case .fetching = copilotStatus {
            copilotStatus = .idle
        }
    }

    private var diagnosticsPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Diagnostics (\(diagnostics.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                PaneIconButton(
                    systemImage: "xmark",
                    size: 32,
                    accessibilityLabel: "Hide Diagnostics",
                    help: "Hide Diagnostics"
                ) {
                    showDiagnosticsPanel = false
                }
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.diagnosticsPanel)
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

    @discardableResult
    private func syncWithDiskAndWorkspace() -> Bool {
        refreshWorkspaceFiles()
        return syncOpenTabsWithDisk()
    }

    @discardableResult
    private func syncOpenTabsWithDisk() -> Bool {
        guard !isSaving else { return false }

        let previousActiveTabID = activeTab?.id
        var deletedTabIDs: [UUID] = []
        var didReloadActiveTabBuffer = false
        var didMutateTabsOrBuffers = false

        for tab in tabs {
            if tab.isDirty {
                continue
            }
            if let safePath = WorktreeFileTreeEngine.resolveSafePath(tab.filePath, insideRoot: worktreePath),
               FileManager.default.fileExists(atPath: safePath)
            {
                if tab.isMediaOnly {
                    let diskStamp = Self.readMediaFileStamp(atPath: safePath)
                    if let existingStamp = mediaFileStamps[tab.id] {
                        if let diskStamp,
                           diskStamp.modificationDate != existingStamp.modificationDate
                           || diskStamp.fileSize != existingStamp.fileSize
                        {
                            mediaFileStamps[tab.id] = MediaFileStamp(
                                modificationDate: diskStamp.modificationDate,
                                fileSize: diskStamp.fileSize,
                                revision: existingStamp.revision + 1
                            )
                            didMutateTabsOrBuffers = true
                        }
                    } else if let diskStamp {
                        mediaFileStamps[tab.id] = diskStamp
                    }
                } else if let diskContent = try? String(contentsOfFile: safePath, encoding: .utf8) {
                    if diskContent != (buffers[tab.id] ?? "") {
                        buffers[tab.id] = diskContent
                        bufferVersions[tab.id] = (bufferVersions[tab.id] ?? 0) + 1
                        didMutateTabsOrBuffers = true
                        if tab.id == previousActiveTabID {
                            didReloadActiveTabBuffer = true
                        }
                    }
                } else if let idx = tabs.firstIndex(where: { $0.id == tab.id }) {
                    tabs[idx] = EditorTabModel(
                        id: tab.id,
                        filePath: safePath,
                        displayName: tab.displayName,
                        isDirty: false,
                        cursorLine: 1,
                        fileKind: .binary
                    )
                    buffers.removeValue(forKey: tab.id)
                    bufferVersions.removeValue(forKey: tab.id)
                    if let diskStamp = Self.readMediaFileStamp(atPath: safePath) {
                        mediaFileStamps[tab.id] = diskStamp
                    }
                    didMutateTabsOrBuffers = true
                    if tab.id == previousActiveTabID {
                        didReloadActiveTabBuffer = true
                    }
                }
            } else {
                deletedTabIDs.append(tab.id)
            }
        }

        var didDeleteActiveTab = false
        if !deletedTabIDs.isEmpty {
            let deletedSet = Set(deletedTabIDs)
            tabs.removeAll { deletedSet.contains($0.id) }
            for id in deletedSet {
                buffers.removeValue(forKey: id)
                bufferVersions.removeValue(forKey: id)
                mediaFileStamps.removeValue(forKey: id)
                viewportTracker.scrollOffsetsByTabID.removeValue(forKey: id)
                viewportTracker.cursorSelectionsByTabID.removeValue(forKey: id)
            }
            if let previousActiveTabID, deletedSet.contains(previousActiveTabID) {
                activeTabID = tabs.first?.id
                didDeleteActiveTab = true
            }
            didMutateTabsOrBuffers = true
        }

        guard didMutateTabsOrBuffers else { return false }

        let didMutateActiveTab: Bool
        if let active = activeTab {
            didMutateActiveTab = didReloadActiveTabBuffer || didDeleteActiveTab
            if didMutateActiveTab {
                dismissCompletions()
                dismissCopilotSuggestion()
                if active.supportsTextEditing {
                    runDiagnosticsNow(filePath: active.filePath, content: buffers[active.id] ?? "")
                    if didReloadActiveTabBuffer && !didDeleteActiveTab {
                        runOutlineExtractionNow()
                    }
                    if showFindBar && !findQuery.isEmpty {
                        recomputeFindMatches(selectNearest: false)
                    }
                } else {
                    diagnosticsTask?.cancel()
                    tier2DiagnosticsTask?.cancel()
                    diagnostics = []
                    outlineTask?.cancel()
                    outlineGeneration &+= 1
                    documentSymbols = []
                    closeFindBar()
                    ensureMediaFileStamp(for: active)
                }
            }
        } else {
            didMutateActiveTab = false
            diagnosticsTask?.cancel()
            tier2DiagnosticsTask?.cancel()
            diagnostics = []
            outlineTask?.cancel()
            outlineGeneration &+= 1
            documentSymbols = []
            closeFindBar()
            dismissCompletions()
            dismissCopilotSuggestion()
        }
        persistStateIfNotPruned()
        return didMutateActiveTab
    }

    private func refreshWorkspaceFiles() {
        let badges = gitStatusProvider?() ?? [:]
        fileTreeNodes = WorktreeFileTreeEngine.buildTree(
            inside: worktreePath,
            gitStatusByRelativePath: badges
        )
        if let selected = selectedDirectoryPath,
           WorktreeFileTreeEngine.resolveSafePath(selected, insideRoot: worktreePath) == nil
        {
            selectedDirectoryPath = nil
        }
    }

    private func handleCreateFile(named rawName: String, inDirectory directoryPath: String?) {
        guard !isReadOnly else { return }
        do {
            let newPath = try WorktreeFileTreeEngine.createFile(
                named: rawName,
                inDirectory: directoryPath,
                worktreeRoot: worktreePath
            )
            refreshWorkspaceFiles()
            expandedDirectoryPaths.formUnion(
                WorktreeFileTreeEngine.ancestorDirectoryPaths(
                    for: newPath,
                    insideRoot: worktreePath,
                    nodes: fileTreeNodes
                )
            )
            openFile(atPath: newPath)
            errorMessage = nil
            showStatusMessage("Created \(URL(fileURLWithPath: newPath).lastPathComponent)")
            notifyFilesMutated([newPath])
        } catch {
            showErrorMessage(error.localizedDescription)
        }
    }

    private func handleCreateFolder(named rawName: String, inDirectory directoryPath: String?) {
        guard !isReadOnly else { return }
        do {
            let newPath = try WorktreeFileTreeEngine.createFolder(
                named: rawName,
                inDirectory: directoryPath,
                worktreeRoot: worktreePath
            )
            refreshWorkspaceFiles()
            expandedDirectoryPaths.formUnion(
                WorktreeFileTreeEngine.ancestorDirectoryPaths(
                    for: newPath,
                    insideRoot: worktreePath,
                    nodes: fileTreeNodes
                )
            )
            expandedDirectoryPaths.insert(newPath)
            selectedDirectoryPath = newPath
            errorMessage = nil
            showStatusMessage("Created folder \(URL(fileURLWithPath: newPath).lastPathComponent)")
            notifyFilesMutated([newPath])
        } catch {
            showErrorMessage(error.localizedDescription)
        }
    }

    private func handleRenameItem(atPath rawPath: String, toNewName rawNewName: String) {
        guard !isReadOnly else { return }
        do {
            let newPath = try WorktreeFileTreeEngine.renameItem(
                atPath: rawPath,
                toNewName: rawNewName,
                worktreeRoot: worktreePath
            )
            guard newPath != rawPath else { return }
            remapOpenTabsAndSelection(movedFrom: rawPath, to: newPath)
            refreshWorkspaceFiles()
            expandedDirectoryPaths.formUnion(
                WorktreeFileTreeEngine.ancestorDirectoryPaths(
                    for: newPath,
                    insideRoot: worktreePath,
                    nodes: fileTreeNodes
                )
            )
            errorMessage = nil
            showStatusMessage("Renamed to \(URL(fileURLWithPath: newPath).lastPathComponent)")
            notifyFilesMutated([rawPath, newPath])
        } catch {
            showErrorMessage(error.localizedDescription)
        }
    }

    private func handleMoveItem(fromPath rawSource: String, toDirectory rawDestinationDir: String) {
        guard !isReadOnly else { return }
        do {
            let newPath = try WorktreeFileTreeEngine.moveItem(
                fromPath: rawSource,
                toDirectory: rawDestinationDir,
                worktreeRoot: worktreePath
            )
            guard newPath != rawSource else { return }
            remapOpenTabsAndSelection(movedFrom: rawSource, to: newPath)
            refreshWorkspaceFiles()
            expandedDirectoryPaths.formUnion(
                WorktreeFileTreeEngine.ancestorDirectoryPaths(
                    for: newPath,
                    insideRoot: worktreePath,
                    nodes: fileTreeNodes
                )
            )
            if let safeDest = WorktreeFileTreeEngine.resolveSafePath(rawDestinationDir, insideRoot: worktreePath) {
                expandedDirectoryPaths.insert(safeDest)
            }
            errorMessage = nil
            showStatusMessage("Moved \(URL(fileURLWithPath: newPath).lastPathComponent)")
            notifyFilesMutated([rawSource, newPath])
        } catch {
            showErrorMessage(error.localizedDescription)
        }
    }

    private func handleDeleteItem(atPath rawPath: String) {
        guard !isReadOnly else { return }
        do {
            try WorktreeFileTreeEngine.deleteItem(atPath: rawPath, worktreeRoot: worktreePath)
            let affectedTabIDs = tabs
                .filter { WorktreeFileTreeEngine.remapOpenTabPath($0.filePath, movedFrom: rawPath, to: rawPath) != nil }
                .map(\.id)
            for tabID in affectedTabIDs {
                closeTab(tabID)
            }
            if let selected = selectedDirectoryPath,
               WorktreeFileTreeEngine.remapOpenTabPath(selected, movedFrom: rawPath, to: rawPath) != nil
            {
                selectedDirectoryPath = nil
            }
            expandedDirectoryPaths = expandedDirectoryPaths.filter {
                WorktreeFileTreeEngine.remapOpenTabPath($0, movedFrom: rawPath, to: rawPath) == nil
            }
            refreshWorkspaceFiles()
            errorMessage = nil
            showStatusMessage("Deleted \(URL(fileURLWithPath: rawPath).lastPathComponent)")
            notifyFilesMutated([rawPath])
        } catch {
            showErrorMessage(error.localizedDescription)
        }
    }

    private func remapOpenTabsAndSelection(movedFrom oldPath: String, to newPath: String) {
        tabs = tabs.map { tab in
            guard let remapped = WorktreeFileTreeEngine.remapOpenTabPath(
                tab.filePath,
                movedFrom: oldPath,
                to: newPath
            ) else {
                return tab
            }

            let reclassified = EditorMediaClassifier.classify(path: remapped)
            var resolvedKind = reclassified
            var resolvedDirty = tab.isDirty

            if reclassified == .text || reclassified == .svg {
                if tab.isMediaOnly {
                    if let content = try? String(contentsOfFile: remapped, encoding: .utf8) {
                        buffers[tab.id] = content
                        bufferVersions[tab.id] = 0
                        mediaFileStamps.removeValue(forKey: tab.id)
                        resolvedDirty = false
                    } else {
                        resolvedKind = .binary
                        resolvedDirty = false
                        buffers.removeValue(forKey: tab.id)
                        bufferVersions.removeValue(forKey: tab.id)
                        mediaFileStamps[tab.id] = Self.readMediaFileStamp(
                            atPath: remapped,
                            revision: (mediaFileStamps[tab.id]?.revision ?? 0) + 1
                        ) ?? MediaFileStamp(modificationDate: nil, fileSize: 0, revision: 0)
                    }
                }
            } else {
                buffers.removeValue(forKey: tab.id)
                bufferVersions.removeValue(forKey: tab.id)
                viewportTracker.scrollOffsetsByTabID.removeValue(forKey: tab.id)
                viewportTracker.cursorSelectionsByTabID.removeValue(forKey: tab.id)
                resolvedDirty = false
                let nextRev = (mediaFileStamps[tab.id]?.revision ?? 0) + 1
                mediaFileStamps[tab.id] = Self.readMediaFileStamp(atPath: remapped, revision: nextRev)
                    ?? MediaFileStamp(modificationDate: nil, fileSize: 0, revision: nextRev)
            }

            return EditorTabModel(
                id: tab.id,
                filePath: remapped,
                displayName: URL(fileURLWithPath: remapped).lastPathComponent,
                isDirty: resolvedDirty,
                cursorLine: tab.cursorLine,
                fileKind: resolvedKind
            )
        }
        if let selected = selectedDirectoryPath,
           let remappedDir = WorktreeFileTreeEngine.remapOpenTabPath(selected, movedFrom: oldPath, to: newPath)
        {
            selectedDirectoryPath = remappedDir
        }
        expandedDirectoryPaths = Set(
            expandedDirectoryPaths.map { path in
                WorktreeFileTreeEngine.remapOpenTabPath(path, movedFrom: oldPath, to: newPath) ?? path
            }
        )
        if let active = activeTab {
            if active.supportsTextEditing {
                runDiagnosticsNow(filePath: active.filePath, content: buffers[active.id] ?? "")
                runOutlineExtractionNow()
            } else {
                diagnosticsTask?.cancel()
                tier2DiagnosticsTask?.cancel()
                diagnostics = []
                outlineTask?.cancel()
                outlineGeneration &+= 1
                documentSymbols = []
                closeFindBar()
                dismissCompletions()
            }
        }
        persistState()
    }

    private func currentSavedState() -> EditorPaneSavedState {
        EditorPaneSavedState(
            worktreePath: worktreePath,
            tabs: tabs,
            activeTabID: activeTabID,
            buffers: buffers,
            bufferVersions: bufferVersions,
            scrollOffsetsByTabID: viewportTracker.scrollOffsetsByTabID,
            cursorSelectionsByTabID: viewportTracker.cursorSelectionsByTabID,
            showFileBrowser: showFileBrowser,
            showDiagnosticsPanel: showDiagnosticsPanel,
            markdownViewModeRawValue: dualPaneViewMode.rawValue,
            expandedDirectoryPaths: expandedDirectoryPaths,
            selectedDirectoryPath: selectedDirectoryPath,
            showFindBar: showFindBar,
            showReplaceRow: showReplaceRow,
            findQuery: findQuery,
            replaceQuery: replaceQuery,
            findCaseSensitive: findCaseSensitive,
            showSymbolOutline: showSymbolOutline,
            symbolFilterQuery: symbolFilterQuery
        )
    }

    private func persistState() {
        guard let paneID, let stateStore else { return }
        stateStore.save(currentSavedState(), for: paneID)
    }

    private func persistStateIfNotPruned() {
        guard let paneID, let stateStore else { return }
        stateStore.saveIfNotPruned(currentSavedState(), for: paneID)
    }

    private func notifyFilesMutated(_ paths: [String]) {
        guard let onWorkspaceFilesMutated else { return }
        Task { @MainActor in
            await onWorkspaceFilesMutated(paths)
        }
    }

    private func openFile(atPath rawPath: String, jumpToLine: Int? = nil) {
        guard let safePath = WorktreeFileTreeEngine.resolveSafePath(rawPath, insideRoot: worktreePath) else {
            showErrorMessage("Blocked opening file outside worktree sandbox: \(rawPath)")
            return
        }

        expandedDirectoryPaths.formUnion(
            WorktreeFileTreeEngine.ancestorDirectoryPaths(
                for: safePath,
                insideRoot: worktreePath,
                nodes: fileTreeNodes
            )
        )

        if let existing = tabs.first(where: { $0.filePath == safePath }) {
            selectTab(existing)
            if existing.supportsTextEditing, let jumpToLine {
                if (MarkdownDocumentParser.isMarkdownFile(path: existing.filePath) || existing.fileKind == .svg)
                    && dualPaneViewMode == .preview
                {
                    dualPaneViewMode = .split
                }
                jumpRequest = EditorJumpRequest(line: jumpToLine, column: 1)
            }
            return
        }

        let displayName = URL(fileURLWithPath: safePath).lastPathComponent
        let classifiedKind = EditorMediaClassifier.classify(path: safePath)

        if classifiedKind != .text && classifiedKind != .svg {
            guard FileManager.default.fileExists(atPath: safePath) else {
                showErrorMessage("Unable to find file: \(relativeDisplayPath(for: safePath))")
                return
            }
            let newTab = EditorTabModel(
                filePath: safePath,
                displayName: displayName,
                isDirty: false,
                cursorLine: 1,
                fileKind: classifiedKind
            )
            tabs.append(newTab)
            mediaFileStamps[newTab.id] = Self.readMediaFileStamp(atPath: safePath)
                ?? MediaFileStamp(modificationDate: nil, fileSize: 0, revision: 0)
            activeTabID = newTab.id
            errorMessage = nil
            dismissCompletions()
            clearTextAnalysisStateForMediaTab()
            persistState()
            return
        }

        if let content = try? String(contentsOfFile: safePath, encoding: .utf8) {
            let newTab = EditorTabModel(
                filePath: safePath,
                displayName: displayName,
                isDirty: false,
                cursorLine: jumpToLine ?? 1,
                fileKind: classifiedKind
            )
            tabs.append(newTab)
            buffers[newTab.id] = content
            bufferVersions[newTab.id] = 0
            activeTabID = newTab.id
            errorMessage = nil
            dismissCompletions()
            runDiagnosticsNow(filePath: safePath, content: content)
            if let jumpToLine {
                jumpRequest = EditorJumpRequest(line: jumpToLine, column: 1)
            }
            persistState()
            return
        }

        guard FileManager.default.fileExists(atPath: safePath) else {
            showErrorMessage("Unable to open file: \(relativeDisplayPath(for: safePath))")
            return
        }

        let binaryTab = EditorTabModel(
            filePath: safePath,
            displayName: displayName,
            isDirty: false,
            cursorLine: 1,
            fileKind: .binary
        )
        tabs.append(binaryTab)
        mediaFileStamps[binaryTab.id] = Self.readMediaFileStamp(atPath: safePath)
            ?? MediaFileStamp(modificationDate: nil, fileSize: 0, revision: 0)
        activeTabID = binaryTab.id
        errorMessage = nil
        dismissCompletions()
        clearTextAnalysisStateForMediaTab()
        persistState()
    }

    private func selectTab(_ tab: EditorTabModel) {
        activeTabID = tab.id
        dismissCompletions()
        dismissCopilotSuggestion()
        if tab.supportsTextEditing {
            let content = buffers[tab.id] ?? ""
            runDiagnosticsNow(filePath: tab.filePath, content: content)
        } else {
            ensureMediaFileStamp(for: tab)
            clearTextAnalysisStateForMediaTab()
        }
        persistState()
    }

    private func closeTab(_ tabID: UUID) {
        tabs.removeAll { $0.id == tabID }
        buffers.removeValue(forKey: tabID)
        bufferVersions.removeValue(forKey: tabID)
        mediaFileStamps.removeValue(forKey: tabID)
        viewportTracker.scrollOffsetsByTabID.removeValue(forKey: tabID)
        viewportTracker.cursorSelectionsByTabID.removeValue(forKey: tabID)
        if activeTabID == tabID {
            activeTabID = tabs.first?.id
            dismissCompletions()
            dismissCopilotSuggestion()
            if let next = activeTab, next.supportsTextEditing {
                runDiagnosticsNow(filePath: next.filePath, content: buffers[next.id] ?? "")
            } else {
                clearTextAnalysisStateForMediaTab()
            }
        }
        persistState()
    }

    private func clearTextAnalysisStateForMediaTab() {
        diagnosticsTask?.cancel()
        tier2DiagnosticsTask?.cancel()
        diagnostics = []
        outlineTask?.cancel()
        outlineGeneration &+= 1
        documentSymbols = []
        closeFindBar()
    }

    private func ensureMediaFileStamp(for tab: EditorTabModel) {
        guard tab.isMediaOnly, mediaFileStamps[tab.id] == nil else { return }
        if let safePath = WorktreeFileTreeEngine.resolveSafePath(tab.filePath, insideRoot: worktreePath),
           let stamp = Self.readMediaFileStamp(atPath: safePath)
        {
            mediaFileStamps[tab.id] = stamp
        } else {
            mediaFileStamps[tab.id] = MediaFileStamp(modificationDate: nil, fileSize: 0, revision: 0)
        }
    }

    private static func readMediaFileStamp(atPath path: String, revision: Int = 0) -> MediaFileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        let modDate = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return MediaFileStamp(modificationDate: modDate, fileSize: size, revision: revision)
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
            cursorLine: existing.cursorLine,
            fileKind: existing.fileKind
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
            cursorLine: line,
            fileKind: existing.fileKind
        )
        persistState()
    }

    private func showStatusMessage(_ message: String) {
        statusDismissTask?.cancel()
        statusBannerVersion &+= 1
        let version = statusBannerVersion
        statusMessage = message
        statusDismissTask = Task {
            try? await Task.sleep(for: Self.statusBannerAutoDismissDelay)
            guard !Task.isCancelled, statusBannerVersion == version else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                statusMessage = nil
            }
            statusDismissTask = nil
        }
    }

    private func dismissStatusMessage() {
        statusDismissTask?.cancel()
        statusDismissTask = nil
        statusBannerVersion &+= 1
        statusMessage = nil
    }

    private func showErrorMessage(_ message: String) {
        dismissStatusMessage()
        errorMessage = message
    }

    private func triggerSaveActiveTab() {
        guard !isReadOnly, !isSaving, activeTab?.supportsTextEditing == true else { return }
        dismissCompletions()
        isSaving = true
        Task {
            defer { isSaving = false }
            await saveActiveTab()
        }
    }

    private func saveActiveTab() async {
        guard !isReadOnly, let tab = activeTab, tab.supportsTextEditing else { return }
        guard let safePath = WorktreeFileTreeEngine.resolveSafePath(tab.filePath, insideRoot: worktreePath) else {
            showErrorMessage("Blocked saving outside worktree sandbox.")
            return
        }

        if formatOnSave {
            await applyFormatBeforeSave(for: tab, safePath: safePath)
        }

        let savedVersion = bufferVersions[tab.id] ?? 0
        let content = buffers[tab.id] ?? ""
        do {
            if let onSaveFile {
                try await onSaveFile(safePath, content)
            } else {
                try content.write(toFile: safePath, atomically: true, encoding: .utf8)
            }
            if (bufferVersions[tab.id] ?? 0) == savedVersion {
                markTabDirty(tab.id, isDirty: false)
                persistState()
            }
            errorMessage = nil
            showStatusMessage("Saved \(tab.displayName)")
            refreshWorkspaceFiles()
            if activeTab?.id == tab.id && (bufferVersions[tab.id] ?? 0) == savedVersion {
                runDiagnosticsNow(filePath: safePath, content: content)
            }
        } catch {
            showErrorMessage("Save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Formatting & Import Organization

    private func formatActiveDocument() {
        guard !isReadOnly, let tab = activeTab, tab.supportsTextEditing else { return }
        let content = buffers[tab.id] ?? ""
        let startVersion = bufferVersions[tab.id] ?? 0
        let service = formattingService
        let root = worktreePath
        let pref = formatterPreference
        let filePath = tab.filePath

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                service.formatDocument(
                    content: content,
                    filePath: filePath,
                    workspaceRoot: root,
                    preference: pref
                )
            }.value

            guard activeTab?.id == tab.id,
                  (bufferVersions[tab.id] ?? 0) == startVersion
            else {
                return
            }

            if let error = result.error, !error.isEmpty {
                showErrorMessage("\(result.formatterUsed) format failed: \(error)")
                return
            }

            applyFormattedBuffer(
                result.formattedCode,
                to: tab,
                previousContent: content,
                statusText: result.changed
                    ? "Formatted with \(result.formatterUsed)"
                    : "Already formatted (\(result.formatterUsed))"
            )
        }
    }

    private func organizeActiveDocumentImports() {
        guard !isReadOnly, let tab = activeTab, tab.supportsTextEditing else { return }
        let content = buffers[tab.id] ?? ""
        let startVersion = bufferVersions[tab.id] ?? 0
        let service = formattingService
        let root = worktreePath
        let filePath = tab.filePath

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                service.organizeImports(
                    content: content,
                    filePath: filePath,
                    workspaceRoot: root
                )
            }.value

            guard activeTab?.id == tab.id,
                  (bufferVersions[tab.id] ?? 0) == startVersion
            else {
                return
            }

            if let error = result.error, !error.isEmpty {
                showErrorMessage("Organize imports failed: \(error)")
                return
            }

            applyFormattedBuffer(
                result.formattedCode,
                to: tab,
                previousContent: content,
                statusText: result.changed ? "Organized imports (Biome)" : "Imports already organized"
            )
        }
    }

    private func applyFormatBeforeSave(for tab: EditorTabModel, safePath: String) async {
        let content = buffers[tab.id] ?? ""
        let startVersion = bufferVersions[tab.id] ?? 0
        let service = formattingService
        let root = worktreePath
        let pref = formatterPreference

        let result = await Task.detached(priority: .userInitiated) {
            service.formatDocument(
                content: content,
                filePath: safePath,
                workspaceRoot: root,
                preference: pref
            )
        }.value

        guard result.error == nil,
              result.changed,
              activeTab?.id == tab.id,
              (bufferVersions[tab.id] ?? 0) == startVersion
        else {
            return
        }

        applyFormattedBuffer(
            result.formattedCode,
            to: tab,
            previousContent: content,
            statusText: nil
        )
    }

    private func applyFormattedBuffer(
        _ formatted: String,
        to tab: EditorTabModel,
        previousContent: String,
        statusText: String?
    ) {
        errorMessage = nil
        guard formatted != previousContent else {
            if let statusText {
                showStatusMessage(statusText)
            }
            return
        }

        buffers[tab.id] = formatted
        let nextVersion = (bufferVersions[tab.id] ?? 0) + 1
        bufferVersions[tab.id] = nextVersion
        markTabDirty(tab.id, isDirty: true)
        persistState()
        findReplaceRequest = EditorRangeReplaceRequest(
            rangeToReplace: EditorTextRange(location: 0, length: (previousContent as NSString).length),
            replacementText: formatted,
            expectedResultText: formatted,
            nextSelectionRange: nil,
            preserveScrollOffset: true
        )
        scheduleDiagnostics(
            for: tab.id,
            filePath: tab.filePath,
            content: formatted,
            version: nextVersion
        )
        scheduleOutlineExtraction(
            for: tab.id,
            filePath: tab.filePath,
            content: formatted,
            debounceMilliseconds: 0
        )
        if let statusText {
            showStatusMessage(statusText)
        }
    }

    // MARK: - In-File Find & Replace

    private func toggleFindBar(showReplace: Bool) {
        guard activeTab?.supportsTextEditing == true else { return }
        if showFindBar && !showReplace {
            closeFindBar()
            return
        }
        openFindBar(showReplace: showReplace, prefillQuery: nil)
    }

    private func openFindBar(showReplace: Bool, prefillQuery: String?) {
        guard let tab = activeTab, tab.supportsTextEditing else { return }
        dismissCompletions()
        if (MarkdownDocumentParser.isMarkdownFile(path: tab.filePath) || tab.fileKind == .svg)
            && dualPaneViewMode == .preview
        {
            dualPaneViewMode = .split
        }
        showFindBar = true
        if showReplace && !isReadOnly {
            showReplaceRow = true
        }
        if let prefill = prefillQuery, !prefill.isEmpty {
            findQuery = prefill
        }
        recomputeFindMatches(selectNearest: true)
        focusedFindField = (showReplace && !isReadOnly && !findQuery.isEmpty) ? .replace : .find
    }

    private func closeFindBar() {
        showFindBar = false
        focusedFindField = nil
        findMatches = []
        activeFindMatchIndex = nil
    }

    private func recomputeFindMatches(selectNearest: Bool) {
        guard showFindBar, let tab = activeTab, !findQuery.isEmpty else {
            findMatches = []
            activeFindMatchIndex = nil
            return
        }
        let matches = EditorFindReplaceEngine.findMatches(
            in: buffers[tab.id] ?? "",
            query: findQuery,
            caseSensitive: findCaseSensitive
        )
        findMatches = matches
        guard !matches.isEmpty else {
            activeFindMatchIndex = nil
            return
        }
        if selectNearest {
            let idx = EditorFindReplaceEngine.initialMatchIndex(
                in: matches,
                nearUTF16Offset: currentCursorUTF16Offset
            ) ?? 0
            activeFindMatchIndex = idx
            findSelectionRequest = EditorRangeSelectionRequest(range: matches[idx])
        } else {
            activeFindMatchIndex = min(activeFindMatchIndex ?? 0, matches.count - 1)
        }
    }

    private func stepFindMatch(direction: EditorFindDirection) {
        guard showFindBar, !findMatches.isEmpty else { return }
        guard let nextIdx = EditorFindReplaceEngine.steppedMatchIndex(
            in: findMatches,
            currentIndex: activeFindMatchIndex,
            cursorUTF16Offset: currentCursorUTF16Offset,
            direction: direction
        ) else {
            return
        }
        activeFindMatchIndex = nextIdx
        findSelectionRequest = EditorRangeSelectionRequest(range: findMatches[nextIdx])
    }

    private func replaceCurrentMatch(direction: EditorFindDirection) {
        guard !isReadOnly, let tab = activeTab, !findQuery.isEmpty, !findMatches.isEmpty else { return }
        let index = activeFindMatchIndex.flatMap { findMatches.indices.contains($0) ? $0 : nil }
            ?? EditorFindReplaceEngine.initialMatchIndex(
                in: findMatches,
                nearUTF16Offset: currentCursorUTF16Offset
            )
            ?? 0
        guard let result = EditorFindReplaceEngine.replaceMatchAndStep(
            in: buffers[tab.id] ?? "",
            query: findQuery,
            replacement: replaceQuery,
            caseSensitive: findCaseSensitive,
            matches: findMatches,
            activeIndex: index,
            direction: direction
        ) else {
            return
        }

        buffers[tab.id] = result.updatedText
        let nextVersion = (bufferVersions[tab.id] ?? 0) + 1
        bufferVersions[tab.id] = nextVersion
        markTabDirty(tab.id, isDirty: true)
        persistState()
        scheduleDiagnostics(
            for: tab.id,
            filePath: tab.filePath,
            content: result.updatedText,
            version: nextVersion
        )
        scheduleOutlineExtraction(
            for: tab.id,
            filePath: tab.filePath,
            content: result.updatedText
        )

        findMatches = result.remainingMatches
        activeFindMatchIndex = result.nextActiveMatchIndex
        let nextSelectionRange: EditorTextRange?
        if let nextIdx = result.nextActiveMatchIndex, result.remainingMatches.indices.contains(nextIdx) {
            nextSelectionRange = result.remainingMatches[nextIdx]
        } else {
            nextSelectionRange = result.insertedRange
        }
        findReplaceRequest = EditorRangeReplaceRequest(
            rangeToReplace: result.replacedRange,
            replacementText: replaceQuery,
            expectedResultText: result.updatedText,
            nextSelectionRange: nextSelectionRange
        )
    }

    private func replaceAllMatches() {
        guard !isReadOnly, let tab = activeTab, !findQuery.isEmpty else { return }
        let currentContent = buffers[tab.id] ?? ""
        let result = EditorFindReplaceEngine.replaceAll(
            in: currentContent,
            query: findQuery,
            replacement: replaceQuery,
            caseSensitive: findCaseSensitive
        )
        guard result.replacementCount > 0 else { return }

        buffers[tab.id] = result.updatedText
        let nextVersion = (bufferVersions[tab.id] ?? 0) + 1
        bufferVersions[tab.id] = nextVersion
        markTabDirty(tab.id, isDirty: true)
        persistState()
        scheduleDiagnostics(
            for: tab.id,
            filePath: tab.filePath,
            content: result.updatedText,
            version: nextVersion
        )
        scheduleOutlineExtraction(
            for: tab.id,
            filePath: tab.filePath,
            content: result.updatedText
        )

        let remaining = EditorFindReplaceEngine.findMatches(
            in: result.updatedText,
            query: findQuery,
            caseSensitive: findCaseSensitive
        )
        findMatches = remaining
        activeFindMatchIndex = remaining.isEmpty ? nil : 0
        findReplaceRequest = EditorRangeReplaceRequest(
            rangeToReplace: EditorTextRange(location: 0, length: (currentContent as NSString).length),
            replacementText: result.updatedText,
            expectedResultText: result.updatedText,
            nextSelectionRange: remaining.first
        )
        errorMessage = nil
        showStatusMessage("Replaced \(result.replacementCount) occurrence\(result.replacementCount == 1 ? "" : "s")")
    }

    private func scheduleDiagnostics(
        for tabID: UUID,
        filePath: String,
        content: String,
        version: Int,
        debounceMilliseconds: Int = 150
    ) {
        diagnosticsTask?.cancel()
        tier2DiagnosticsTask?.cancel()
        let service = unifiedDiagnosticsService
        let root = worktreePath
        diagnosticsTask = Task {
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                guard !Task.isCancelled else { return }
            }

            let analysisTask = Task.detached(priority: .utility) {
                service.analyzeTier1(filePath: filePath, content: content, workspaceRoot: root)
            }
            let tier1Results = await withTaskCancellationHandler {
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
            diagnostics = tier1Results

            if service.hasESLintConfig(in: root) {
                scheduleTier2ESLint(
                    for: tabID,
                    filePath: filePath,
                    content: content,
                    version: version,
                    tier1Baseline: tier1Results
                )
            }
        }
    }

    private func scheduleTier2ESLint(
        for tabID: UUID,
        filePath: String,
        content: String,
        version: Int,
        tier1Baseline: [EditorDiagnostic]
    ) {
        tier2DiagnosticsTask?.cancel()
        let service = unifiedDiagnosticsService
        let root = worktreePath
        tier2DiagnosticsTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }

            let eslintTask = Task.detached(priority: .utility) {
                service.analyzeTier2ESLint(filePath: filePath, content: content, workspaceRoot: root)
            }
            let eslintResults = await withTaskCancellationHandler {
                await eslintTask.value
            } onCancel: {
                eslintTask.cancel()
            }

            guard !Task.isCancelled,
                  !eslintResults.isEmpty,
                  activeTab?.id == tabID,
                  (bufferVersions[tabID] ?? 0) == version
            else {
                return
            }
            diagnostics = UnifiedDiagnosticsService.deduplicate(tier1Baseline + eslintResults)
        }
    }

    private func runDiagnosticsNow(filePath: String, content: String) {
        guard let tab = activeTab else {
            diagnosticsTask?.cancel()
            tier2DiagnosticsTask?.cancel()
            diagnostics = []
            return
        }
        let version = bufferVersions[tab.id] ?? 0
        scheduleDiagnostics(
            for: tab.id,
            filePath: filePath,
            content: content,
            version: version,
            debounceMilliseconds: 0
        )
    }

    private var activeSymbolID: String? {
        guard let tab = activeTab else { return nil }
        return DocumentSymbolOutlineExtractor.activeSymbolID(
            in: documentSymbols,
            cursorLine: tab.cursorLine
        )
    }

    private func jumpToOutlineSymbol(_ symbol: DocumentSymbolItem) {
        guard let tab = activeTab, tab.supportsTextEditing else { return }
        if (MarkdownDocumentParser.isMarkdownFile(path: tab.filePath) || tab.fileKind == .svg)
            && dualPaneViewMode == .preview
        {
            dualPaneViewMode = .split
        }
        dismissCompletions()
        updateCursorLine(tab.id, line: symbol.line)
        jumpRequest = EditorJumpRequest(
            line: symbol.line,
            column: symbol.column,
            scrollAlignment: .upperThird,
            focusEditor: false
        )
    }

    private func scheduleOutlineExtraction(
        for tabID: UUID,
        filePath: String,
        content: String,
        debounceMilliseconds: Int = 200
    ) {
        outlineTask?.cancel()
        outlineGeneration &+= 1
        let generation = outlineGeneration
        outlineTask = Task {
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                guard !Task.isCancelled else { return }
            }

            let work = Task.detached(priority: .utility) {
                DocumentSymbolOutlineExtractor.extract(text: content, filePath: filePath)
            }
            let extracted = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard !Task.isCancelled,
                  activeTab?.id == tabID,
                  outlineGeneration == generation
            else {
                return
            }
            documentSymbols = extracted
        }
    }

    private func runOutlineExtractionNow() {
        guard let tab = activeTab else {
            outlineTask?.cancel()
            outlineGeneration &+= 1
            documentSymbols = []
            return
        }
        scheduleOutlineExtraction(
            for: tab.id,
            filePath: tab.filePath,
            content: buffers[tab.id] ?? "",
            debounceMilliseconds: 0
        )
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
        if let canonicalRoot = WorktreeFileTreeEngine.canonicalPath(for: worktreePath) {
            let canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            if filePath.hasPrefix(canonicalPrefix) {
                return String(filePath.dropFirst(canonicalPrefix.count))
            }
        }
        return URL(fileURLWithPath: filePath).lastPathComponent
    }
}

// MARK: - Helpers & Requests

private enum CompletionKeyAction {
    case moveDown
    case moveUp
    case accept
    case dismiss
    case triggerExplicit
}

private enum CopilotKeyAction {
    case acceptAll
    case acceptWord
    case dismiss
    case triggerExplicit
}

private struct EditorCursorContext {
    let line: Int
    let cursorUTF16Offset: Int
    let caretRect: CGRect
    let isTypingEdit: Bool
    let insertedDelta: (location: Int, text: String)?
    let hasSelectionOrMarkedText: Bool
}

private enum EditorScrollAlignment: Equatable, Sendable {
    case nearest
    case upperThird
}

private struct EditorJumpRequest: Equatable {
    let id = UUID()
    let line: Int
    let column: Int
    var scrollAlignment: EditorScrollAlignment = .nearest
    var focusEditor: Bool = true
}

private struct EditorCompletionInsertRequest: Equatable {
    let id = UUID()
    let prefixLength: Int
    let insertText: String
}

private struct EditorRangeSelectionRequest: Equatable {
    let id = UUID()
    let range: EditorTextRange
}

private struct EditorRangeReplaceRequest: Equatable {
    let id = UUID()
    let rangeToReplace: EditorTextRange
    let replacementText: String
    let expectedResultText: String
    let nextSelectionRange: EditorTextRange?
    var preserveScrollOffset: Bool = false
}

private struct FindHighlightSignature: Equatable {
    let matches: [EditorTextRange]
    let activeMatch: EditorTextRange?
    let colorScheme: ColorScheme
    let textLength: Int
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

// MARK: - Native UITextView + Synchronized Line Number Gutter

@MainActor
private final class EditorViewportTracker {
    var scrollOffsetsByTabID: [UUID: CGFloat]
    var cursorSelectionsByTabID: [UUID: EditorSavedTextSelection]

    init(
        scrollOffsetsByTabID: [UUID: CGFloat] = [:],
        cursorSelectionsByTabID: [UUID: EditorSavedTextSelection] = [:]
    ) {
        self.scrollOffsetsByTabID = scrollOffsetsByTabID
        self.cursorSelectionsByTabID = cursorSelectionsByTabID
    }
}

private struct PendingViewportRestore {
    let tabID: UUID
    let scrollOffsetY: CGFloat?
    let cursorSelection: EditorSavedTextSelection?
}

private struct NativeCodeTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    let activeTabID: UUID?
    let filePath: String
    let isReadOnly: Bool
    let editorFont: EditorFontChoice
    let fontSize: CGFloat
    let colorScheme: ColorScheme
    let isPaneFocused: Bool
    let isCompletionPopupVisible: Bool
    let isCopilotEnabled: Bool
    let isCopilotGhostVisible: Bool
    let copilotGhostText: String?
    let isFindBarVisible: Bool
    let findHighlights: [EditorTextRange]
    let activeFindHighlight: EditorTextRange?
    @Binding var jumpRequest: EditorJumpRequest?
    @Binding var completionInsertRequest: EditorCompletionInsertRequest?
    @Binding var findSelectionRequest: EditorRangeSelectionRequest?
    @Binding var findReplaceRequest: EditorRangeReplaceRequest?
    let savedScrollOffsetY: CGFloat?
    let savedCursorSelection: EditorSavedTextSelection?
    let onScrollOffsetChanged: @MainActor (UUID, CGFloat) -> Void
    let onCursorSelectionChanged: @MainActor (UUID, EditorSavedTextSelection) -> Void
    let onViewportRestored: @MainActor (Int) -> Void
    let onCursorContextChanged: @MainActor (EditorCursorContext) -> Void
    let onCompletionKeyAction: @MainActor (CompletionKeyAction) -> Void
    let onCopilotKeyAction: @MainActor (CopilotKeyAction) -> Void
    let onSaveRequested: @MainActor () -> Void
    let onFindRequested: @MainActor (Bool, String?) -> Void
    let onWorkspaceSearchRequested: @MainActor () -> Void
    let onFindStepRequested: @MainActor (EditorFindDirection) -> Void
    let onFormatRequested: @MainActor () -> Void
    let onEditorFocus: @MainActor () -> Void
    let onEditorBlur: @MainActor () -> Void

    init(
        text: Binding<String>,
        activeTabID: UUID? = nil,
        filePath: String,
        isReadOnly: Bool,
        editorFont: EditorFontChoice = .sfMono,
        fontSize: CGFloat = 13.5,
        colorScheme: ColorScheme = .light,
        isPaneFocused: Bool = true,
        isCompletionPopupVisible: Bool = false,
        isCopilotEnabled: Bool = false,
        isCopilotGhostVisible: Bool = false,
        copilotGhostText: String? = nil,
        isFindBarVisible: Bool = false,
        findHighlights: [EditorTextRange] = [],
        activeFindHighlight: EditorTextRange? = nil,
        jumpRequest: Binding<EditorJumpRequest?>,
        completionInsertRequest: Binding<EditorCompletionInsertRequest?>,
        findSelectionRequest: Binding<EditorRangeSelectionRequest?>,
        findReplaceRequest: Binding<EditorRangeReplaceRequest?>,
        savedScrollOffsetY: CGFloat? = nil,
        savedCursorSelection: EditorSavedTextSelection? = nil,
        onScrollOffsetChanged: @escaping @MainActor (UUID, CGFloat) -> Void = { _, _ in },
        onCursorSelectionChanged: @escaping @MainActor (UUID, EditorSavedTextSelection) -> Void = { _, _ in },
        onViewportRestored: @escaping @MainActor (Int) -> Void = { _ in },
        onCursorContextChanged: @escaping @MainActor (EditorCursorContext) -> Void,
        onCompletionKeyAction: @escaping @MainActor (CompletionKeyAction) -> Void,
        onCopilotKeyAction: @escaping @MainActor (CopilotKeyAction) -> Void,
        onSaveRequested: @escaping @MainActor () -> Void,
        onFindRequested: @escaping @MainActor (Bool, String?) -> Void,
        onWorkspaceSearchRequested: @escaping @MainActor () -> Void,
        onFindStepRequested: @escaping @MainActor (EditorFindDirection) -> Void,
        onFormatRequested: @escaping @MainActor () -> Void,
        onEditorFocus: @escaping @MainActor () -> Void,
        onEditorBlur: @escaping @MainActor () -> Void
    ) {
        self._text = text
        self.activeTabID = activeTabID
        self.filePath = filePath
        self.isReadOnly = isReadOnly
        self.editorFont = editorFont
        self.fontSize = fontSize
        self.colorScheme = colorScheme
        self.isPaneFocused = isPaneFocused
        self.isCompletionPopupVisible = isCompletionPopupVisible
        self.isCopilotEnabled = isCopilotEnabled
        self.isCopilotGhostVisible = isCopilotGhostVisible
        self.copilotGhostText = copilotGhostText
        self.isFindBarVisible = isFindBarVisible
        self.findHighlights = findHighlights
        self.activeFindHighlight = activeFindHighlight
        self._jumpRequest = jumpRequest
        self._completionInsertRequest = completionInsertRequest
        self._findSelectionRequest = findSelectionRequest
        self._findReplaceRequest = findReplaceRequest
        self.savedScrollOffsetY = savedScrollOffsetY
        self.savedCursorSelection = savedCursorSelection
        self.onScrollOffsetChanged = onScrollOffsetChanged
        self.onCursorSelectionChanged = onCursorSelectionChanged
        self.onViewportRestored = onViewportRestored
        self.onCursorContextChanged = onCursorContextChanged
        self.onCompletionKeyAction = onCompletionKeyAction
        self.onCopilotKeyAction = onCopilotKeyAction
        self.onSaveRequested = onSaveRequested
        self.onFindRequested = onFindRequested
        self.onWorkspaceSearchRequested = onWorkspaceSearchRequested
        self.onFindStepRequested = onFindStepRequested
        self.onFormatRequested = onFormatRequested
        self.onEditorFocus = onEditorFocus
        self.onEditorBlur = onEditorBlur
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: CodeEditorContainerView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeUIView(context: Context) -> CodeEditorContainerView {
        let container = CodeEditorContainerView()
        let textView = container.textView
        textView.isEditable = !isReadOnly
        textView.isSelectable = true
        textView.isPaneFocused = isPaneFocused
        textView.isCompletionPopupVisible = isCompletionPopupVisible
        textView.isCopilotEnabled = isCopilotEnabled
        textView.isCopilotGhostVisible = isCopilotGhostVisible
        textView.ghostRemainingText = copilotGhostText
        textView.ghostColorScheme = colorScheme
        textView.isFindBarVisible = isFindBarVisible
        textView.hasFindMatches = !findHighlights.isEmpty
        textView.onCompletionKeyAction = { [weak coordinator = context.coordinator] action in
            coordinator?.parent.onCompletionKeyAction(action)
        }
        textView.onCopilotKeyAction = { [weak coordinator = context.coordinator] action in
            coordinator?.parent.onCopilotKeyAction(action)
        }
        textView.onSaveRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSaveRequested()
        }
        textView.onFindRequested = { [weak coordinator = context.coordinator] showReplace, prefill in
            coordinator?.parent.onFindRequested(showReplace, prefill)
        }
        textView.onWorkspaceSearchRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onWorkspaceSearchRequested()
        }
        textView.onFindStepRequested = { [weak coordinator = context.coordinator] direction in
            coordinator?.parent.onFindStepRequested(direction)
        }
        textView.onFormatRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onFormatRequested()
        }
        container.updateEditorFont(choice: editorFont, size: fontSize)
        container.applyTheme(colorScheme: colorScheme)
        context.coordinator.isSyncingFromSwiftUI = true
        context.coordinator.lastIsPaneFocused = isPaneFocused
        context.coordinator.lastColorScheme = colorScheme
        context.coordinator.lastEditorFont = editorFont
        context.coordinator.lastFontSize = fontSize
        textView.text = text
        context.coordinator.lastSyncedText = text
        context.coordinator.lastUTF8ByteCount = text.utf8.count
        context.coordinator.lastHighlightedRange = nil
        context.coordinator.lastTabID = activeTabID
        context.coordinator.applySyntaxHighlighting(in: container, forceFull: true)
        context.coordinator.applyFindHighlightsIfNeeded(in: container, forceReset: true)
        container.gutterView.invalidateLineCache()
        container.gutterView.setNeedsDisplay()
        container.recalculateScrollContentSize()
        textView.updateGhostOverlay()
        if let activeTabID, (savedScrollOffsetY != nil || savedCursorSelection != nil) {
            context.coordinator.pendingViewportRestore = PendingViewportRestore(
                tabID: activeTabID,
                scrollOffsetY: savedScrollOffsetY,
                cursorSelection: savedCursorSelection
            )
            container.setNeedsLayout()
        }
        container.onDidLayout = { [weak coordinator = context.coordinator] container in
            coordinator?.flushPendingDeferredJumpIfReady(in: container)
            coordinator?.flushPendingViewportRestoreIfReady(in: container)
        }
        context.coordinator.isSyncingFromSwiftUI = false
        textView.delegate = context.coordinator
        return container
    }

    static func dismantleUIView(_ uiView: CodeEditorContainerView, coordinator: Coordinator) {
        if coordinator.pendingViewportRestore == nil,
           uiView.textView.bounds.height > 0,
           let tabID = coordinator.lastTabID
        {
            let selected = uiView.textView.selectedRange
            coordinator.parent.onScrollOffsetChanged(tabID, uiView.textView.contentOffset.y)
            coordinator.parent.onCursorSelectionChanged(
                tabID,
                EditorSavedTextSelection(location: selected.location, length: selected.length)
            )
        }
        uiView.onDidLayout = nil
        coordinator.clearJumpHighlight()
        coordinator.pendingDeferredJump = nil
        coordinator.pendingViewportRestore = nil
    }

    func updateUIView(_ container: CodeEditorContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.isSyncingFromSwiftUI = true
        defer { context.coordinator.isSyncingFromSwiftUI = false }

        let textView = container.textView
        if textView.isEditable == isReadOnly {
            textView.isEditable = !isReadOnly
        }
        if context.coordinator.lastIsPaneFocused && !isPaneFocused && textView.isFirstResponder {
            textView.resignFirstResponder()
        }
        context.coordinator.lastIsPaneFocused = isPaneFocused
        textView.isPaneFocused = isPaneFocused
        textView.isCompletionPopupVisible = isCompletionPopupVisible
        textView.isCopilotEnabled = isCopilotEnabled
        textView.isCopilotGhostVisible = isCopilotGhostVisible
        textView.ghostRemainingText = copilotGhostText
        textView.ghostColorScheme = colorScheme
        textView.isFindBarVisible = isFindBarVisible
        textView.hasFindMatches = !findHighlights.isEmpty
        textView.onCompletionKeyAction = { [weak coordinator = context.coordinator] action in
            coordinator?.parent.onCompletionKeyAction(action)
        }
        textView.onCopilotKeyAction = { [weak coordinator = context.coordinator] action in
            coordinator?.parent.onCopilotKeyAction(action)
        }
        textView.onSaveRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSaveRequested()
        }
        textView.onFindRequested = { [weak coordinator = context.coordinator] showReplace, prefill in
            coordinator?.parent.onFindRequested(showReplace, prefill)
        }
        textView.onWorkspaceSearchRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onWorkspaceSearchRequested()
        }
        textView.onFindStepRequested = { [weak coordinator = context.coordinator] direction in
            coordinator?.parent.onFindStepRequested(direction)
        }
        textView.onFormatRequested = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onFormatRequested()
        }

        container.onDidLayout = { [weak coordinator = context.coordinator] container in
            coordinator?.flushPendingDeferredJumpIfReady(in: container)
            coordinator?.flushPendingViewportRestoreIfReady(in: container)
        }

        let fontChanged = context.coordinator.lastEditorFont != editorFont
            || abs(context.coordinator.lastFontSize - fontSize) > 0.01
        if fontChanged {
            context.coordinator.lastEditorFont = editorFont
            context.coordinator.lastFontSize = fontSize
            context.coordinator.lastHighlightedRange = nil
            container.updateEditorFont(choice: editorFont, size: fontSize)
        }

        let themeChanged = context.coordinator.lastColorScheme != colorScheme
        if themeChanged {
            context.coordinator.lastColorScheme = colorScheme
            context.coordinator.lastHighlightedRange = nil
            container.applyTheme(colorScheme: colorScheme)
        }

        var replacedSynchronously = false
        if let replaceRequest = findReplaceRequest,
           context.coordinator.lastHandledFindReplaceID != replaceRequest.id
        {
            let handledID = replaceRequest.id
            context.coordinator.lastHandledFindReplaceID = handledID
            replacedSynchronously = context.coordinator.applyRangeReplace(replaceRequest, in: container)
            Task { @MainActor in
                if findReplaceRequest?.id == handledID {
                    findReplaceRequest = nil
                }
            }
        }

        let tabChanged = context.coordinator.lastTabID != activeTabID
        if tabChanged, let activeTabID {
            context.coordinator.pendingViewportRestore = PendingViewportRestore(
                tabID: activeTabID,
                scrollOffsetY: savedScrollOffsetY ?? -textView.adjustedContentInset.top,
                cursorSelection: savedCursorSelection ?? EditorSavedTextSelection(location: 0, length: 0)
            )
            container.setNeedsLayout()
        }

        let needsTextSync = text != context.coordinator.lastSyncedText || tabChanged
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
            context.coordinator.lastAppliedFindSignature = nil
            context.coordinator.lastAppliedFindRanges = []
            context.coordinator.lastTabID = activeTabID
            context.coordinator.clearJumpHighlight()
            context.coordinator.applySyntaxHighlighting(in: container, forceFull: true)
            container.gutterView.invalidateLineCache()
            container.gutterView.setNeedsDisplay()
            container.recalculateScrollContentSize()
            if tabChanged {
                container.setNeedsLayout()
            }
        } else if !replacedSynchronously && (themeChanged || fontChanged) && textView.markedTextRange == nil {
            context.coordinator.applySyntaxHighlighting(in: container, forceFull: false)
            if fontChanged {
                container.gutterView.invalidateLineCache()
                container.recalculateScrollContentSize()
            }
            container.gutterView.setNeedsDisplay()
        }

        if let request = jumpRequest, context.coordinator.lastHandledJumpID != request.id {
            if request.scrollAlignment == .upperThird && textView.bounds.height <= 0 {
                context.coordinator.pendingDeferredJump = request
                container.setNeedsLayout()
            } else {
                let handledID = request.id
                context.coordinator.lastHandledJumpID = handledID
                context.coordinator.pendingDeferredJump = nil
                context.coordinator.jump(request, in: container)
                Task { @MainActor in
                    if jumpRequest?.id == handledID {
                        jumpRequest = nil
                    }
                }
            }
        }

        if let selectionRequest = findSelectionRequest,
           context.coordinator.lastHandledFindSelectionID != selectionRequest.id
        {
            let handledID = selectionRequest.id
            context.coordinator.lastHandledFindSelectionID = handledID
            context.coordinator.selectRange(selectionRequest.range, in: container)
            Task { @MainActor in
                if findSelectionRequest?.id == handledID {
                    findSelectionRequest = nil
                }
            }
        }

        context.coordinator.applyFindHighlightsIfNeeded(
            in: container,
            forceReset: needsTextSync || replacedSynchronously || themeChanged
        )

        let hasPendingInsert: Bool = {
            guard let insertRequest = completionInsertRequest else { return false }
            return context.coordinator.lastHandledInsertID != insertRequest.id
        }()
        if !hasPendingInsert {
            textView.updateGhostOverlay()
        }

        if let insertRequest = completionInsertRequest,
           context.coordinator.lastHandledInsertID != insertRequest.id
        {
            let handledID = insertRequest.id
            context.coordinator.lastHandledInsertID = handledID
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.insertCompletion(insertRequest, in: container)
                if completionInsertRequest?.id == handledID {
                    completionInsertRequest = nil
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: NativeCodeTextViewRepresentable
        var isApplyingInternalEdit = false
        var isSyncingFromSwiftUI = false
        var lastIsPaneFocused = false
        var lastSyncedText: String = ""
        var lastUTF8ByteCount: Int = 0
        var lastHighlightedRange: NSRange?
        var lastTabID: UUID?
        var lastColorScheme: ColorScheme?
        var lastEditorFont: EditorFontChoice = .sfMono
        var lastFontSize: CGFloat = 13.5
        var lastHandledJumpID: UUID?
        var lastHandledInsertID: UUID?
        var lastHandledFindSelectionID: UUID?
        var lastHandledFindReplaceID: UUID?
        var lastAppliedFindSignature: FindHighlightSignature?
        var lastAppliedFindRanges: [EditorTextRange] = []
        var suppressNextSelectionDismissalAtOffset: Int?
        var pendingSingleInsertion: (location: Int, text: String)?
        var pendingDeferredJump: EditorJumpRequest?
        var pendingViewportRestore: PendingViewportRestore?
        weak var activeJumpHighlightView: UIView?
        var jumpHighlightTask: Task<Void, Never>?

        init(parent: NativeCodeTextViewRepresentable) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            guard !parent.isReadOnly, !isSyncingFromSwiftUI, !isApplyingInternalEdit else {
                pendingSingleInsertion = nil
                return true
            }
            if range.length == 0 && !text.isEmpty && textView.markedTextRange == nil {
                pendingSingleInsertion = (location: range.location, text: text)
            } else {
                pendingSingleInsertion = nil
            }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !parent.isReadOnly, !isSyncingFromSwiftUI, !isApplyingInternalEdit else {
                pendingSingleInsertion = nil
                return
            }
            let insertedDelta = pendingSingleInsertion
            pendingSingleInsertion = nil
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
                container.recalculateScrollContentSize()
            }
            isApplyingInternalEdit = false
            suppressNextSelectionDismissalAtOffset = textView.selectedRange.location
            if let tabID = parent.activeTabID {
                let selected = textView.selectedRange
                parent.onCursorSelectionChanged(
                    tabID,
                    EditorSavedTextSelection(location: selected.location, length: selected.length)
                )
            }
            emitCursorContext(for: textView, isTypingEdit: true, insertedDelta: insertedDelta)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isSyncingFromSwiftUI, !isApplyingInternalEdit else { return }
            if pendingViewportRestore == nil, let tabID = parent.activeTabID {
                let selected = textView.selectedRange
                parent.onCursorSelectionChanged(
                    tabID,
                    EditorSavedTextSelection(location: selected.location, length: selected.length)
                )
            }
            if let expectedOffset = suppressNextSelectionDismissalAtOffset {
                suppressNextSelectionDismissalAtOffset = nil
                if textView.selectedRange.location == expectedOffset {
                    return
                }
            }
            emitCursorContext(for: textView, isTypingEdit: false)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onEditorFocus()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onEditorBlur()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let container = scrollView.superview as? CodeEditorContainerView else { return }
            container.gutterView.setNeedsDisplay()
            if pendingViewportRestore == nil,
               !isSyncingFromSwiftUI,
               !isApplyingInternalEdit,
               scrollView.bounds.height > 0,
               let tabID = parent.activeTabID
            {
                parent.onScrollOffsetChanged(tabID, scrollView.contentOffset.y)
            }
            if scrollView.isDragging && parent.isCompletionPopupVisible {
                parent.onEditorBlur()
            }
            if container.textView.ghostRemainingText != nil {
                container.textView.updateGhostOverlay()
            }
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
            let preservedOffset = textView.contentOffset
            let visibleRange: NSRange? = forceFull ? nil : visibleCharacterRange(in: textView)
            let uiStyle: UIUserInterfaceStyle = parent.colorScheme == .dark ? .dark : .light
            lastHighlightedRange = SyntaxHighlighter.applyHighlighting(
                to: textView.textStorage,
                filePath: parent.filePath,
                baseFont: container.editorFont,
                boldFont: container.editorBoldFont,
                visibleRange: visibleRange,
                userInterfaceStyle: uiStyle
            )
            let total = (textView.text as NSString?)?.length ?? 0
            let clampedLoc = min(selected.location, total)
            let clampedLen = min(selected.length, max(0, total - clampedLoc))
            let clampedRange = NSRange(location: clampedLoc, length: clampedLen)
            if textView.selectedRange != clampedRange {
                textView.selectedRange = clampedRange
            }
            if !forceFull,
               (textView.isDragging || textView.isDecelerating),
               abs(textView.contentOffset.y - preservedOffset.y) > 0.5
            {
                textView.setContentOffset(preservedOffset, animated: false)
            }
        }

        private func isRange(_ inner: NSRange, containedIn outer: NSRange) -> Bool {
            inner.location != NSNotFound
                && outer.location != NSNotFound
                && inner.location >= outer.location
                && NSMaxRange(inner) <= NSMaxRange(outer)
        }

        func flushPendingDeferredJumpIfReady(in container: CodeEditorContainerView) {
            guard let request = pendingDeferredJump,
                  container.textView.bounds.height > 0
            else {
                return
            }
            pendingDeferredJump = nil
            lastHandledJumpID = request.id
            let savedSync = isSyncingFromSwiftUI
            isSyncingFromSwiftUI = true
            jump(request, in: container)
            isSyncingFromSwiftUI = savedSync
            let handledID = request.id
            Task { @MainActor in
                if parent.jumpRequest?.id == handledID {
                    parent.jumpRequest = nil
                }
            }
        }

        func flushPendingViewportRestoreIfReady(in container: CodeEditorContainerView) {
            guard let pending = pendingViewportRestore,
                  container.textView.bounds.width > 0,
                  container.textView.bounds.height > 0
            else {
                return
            }
            guard pending.tabID == parent.activeTabID else {
                pendingViewportRestore = nil
                return
            }
            if pendingDeferredJump != nil || parent.jumpRequest != nil {
                pendingViewportRestore = nil
                return
            }

            pendingViewportRestore = nil
            let textView = container.textView
            let savedSync = isSyncingFromSwiftUI
            isSyncingFromSwiftUI = true
            defer { isSyncingFromSwiftUI = savedSync }

            if let selection = pending.cursorSelection {
                let nsLength = (textView.text as NSString?)?.length ?? 0
                let safeLocation = max(0, min(selection.location, nsLength))
                let safeLength = max(0, min(selection.length, nsLength - safeLocation))
                let restoredRange = NSRange(location: safeLocation, length: safeLength)
                if textView.selectedRange != restoredRange {
                    textView.selectedRange = restoredRange
                }
                Task { @MainActor in
                    parent.onViewportRestored(safeLocation)
                }
            }

            if let savedOffsetY = pending.scrollOffsetY {
                container.recalculateScrollContentSize()
                let insets = textView.adjustedContentInset
                let minOffsetY = -insets.top
                let maxOffsetY = max(
                    minOffsetY,
                    textView.contentSize.height + insets.bottom - textView.bounds.height
                )
                let targetY = max(minOffsetY, min(maxOffsetY, savedOffsetY))
                if abs(textView.contentOffset.y - targetY) > 0.5 {
                    textView.setContentOffset(CGPoint(x: textView.contentOffset.x, y: targetY), animated: false)
                }
            }

            container.gutterView.setNeedsDisplay()
        }

        func clearJumpHighlight() {
            jumpHighlightTask?.cancel()
            jumpHighlightTask = nil
            activeJumpHighlightView?.removeFromSuperview()
            activeJumpHighlightView = nil
        }

        func jump(_ request: EditorJumpRequest, in container: CodeEditorContainerView) {
            let textView = container.textView
            let nsText = (textView.text ?? "") as NSString
            var currentLine = 1
            var offset = 0
            while currentLine < max(1, request.line) && offset < nsText.length {
                let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
                offset = NSMaxRange(lineRange)
                currentLine += 1
            }
            let targetLineRange = offset < nsText.length
                ? nsText.lineRange(for: NSRange(location: offset, length: 0))
                : NSRange(location: nsText.length, length: 0)
            let colOffset = max(0, request.column - 1)
            let finalOffset = min(nsText.length, min(NSMaxRange(targetLineRange), offset + colOffset))
            let range = NSRange(location: finalOffset, length: 0)
            textView.selectedRange = range

            switch request.scrollAlignment {
            case .nearest:
                textView.scrollRangeToVisible(range)
            case .upperThird:
                guard textView.bounds.height > 0 else {
                    pendingDeferredJump = request
                    container.setNeedsLayout()
                    return
                }
                container.recalculateScrollContentSize()
                let lineRect = lineHighlightRect(
                    forLineStartOffset: offset,
                    targetLineRange: targetLineRange,
                    textLength: nsText.length,
                    in: container
                )
                let insets = textView.adjustedContentInset
                let visibleHeight = max(0, textView.bounds.height - insets.top - insets.bottom)
                let minOffsetY = -insets.top
                let maxOffsetY = max(minOffsetY, textView.contentSize.height + insets.bottom - textView.bounds.height)
                let targetY = max(minOffsetY, min(maxOffsetY, lineRect.minY - insets.top - visibleHeight * 0.25))
                let reduceMotion = UIAccessibility.isReduceMotionEnabled
                // Do not call becomeFirstResponder() when focusEditor is false so outline taps do not raise the keyboard.
                textView.setContentOffset(CGPoint(x: textView.contentOffset.x, y: targetY), animated: !reduceMotion)
                flashJumpHighlight(at: lineRect, in: textView, reduceMotion: reduceMotion)
            }

            container.gutterView.setNeedsDisplay()
        }

        private func lineHighlightRect(
            forLineStartOffset offset: Int,
            targetLineRange: NSRange,
            textLength: Int,
            in container: CodeEditorContainerView
        ) -> CGRect {
            let textView = container.textView
            let defaultHeight = container.editorFont.lineHeight
            guard textLength > 0 else {
                return CGRect(
                    x: 0,
                    y: textView.textContainerInset.top,
                    width: max(1, textView.bounds.width),
                    height: defaultHeight
                )
            }

            if offset >= textLength {
                textView.layoutManager.ensureLayout(for: textView.textContainer)
                var extraRect = textView.layoutManager.extraLineFragmentRect
                if !extraRect.isEmpty {
                    extraRect.origin.y += textView.textContainerInset.top
                    return CGRect(
                        x: 0,
                        y: extraRect.minY,
                        width: max(1, textView.bounds.width),
                        height: max(extraRect.height, defaultHeight)
                    )
                }
            }

            let layoutEnd = min(textLength, max(1, NSMaxRange(targetLineRange)))
            textView.layoutManager.ensureLayout(
                forCharacterRange: NSRange(location: 0, length: layoutEnd)
            )

            let glyphCount = textView.layoutManager.numberOfGlyphs
            guard glyphCount > 0 else {
                return CGRect(
                    x: 0,
                    y: textView.textContainerInset.top,
                    width: max(1, textView.bounds.width),
                    height: defaultHeight
                )
            }

            let safeCharIndex = min(offset, textLength - 1)
            let glyphIndex = min(
                textView.layoutManager.glyphIndexForCharacter(at: safeCharIndex),
                glyphCount - 1
            )
            var fragmentRect = textView.layoutManager.lineFragmentRect(
                forGlyphAt: glyphIndex,
                effectiveRange: nil
            )
            fragmentRect.origin.y += textView.textContainerInset.top
            return CGRect(
                x: 0,
                y: fragmentRect.minY,
                width: max(1, textView.bounds.width),
                height: max(fragmentRect.height, defaultHeight)
            )
        }

        private func flashJumpHighlight(at lineRect: CGRect, in textView: UITextView, reduceMotion: Bool) {
            clearJumpHighlight()

            let highlightColor = (parent.colorScheme == .dark ? UIColor.systemCyan : UIColor.systemBlue)
                .withAlphaComponent(0.16)
            let highlightView = UIView(frame: lineRect)
            highlightView.isUserInteractionEnabled = false
            highlightView.backgroundColor = highlightColor
            highlightView.layer.cornerRadius = 3
            textView.addSubview(highlightView)
            activeJumpHighlightView = highlightView

            jumpHighlightTask = Task { @MainActor [weak self, weak highlightView] in
                try? await Task.sleep(for: .milliseconds(reduceMotion ? 900 : 350))
                guard !Task.isCancelled, let highlightView else { return }
                if reduceMotion {
                    highlightView.removeFromSuperview()
                } else {
                    UIView.animate(withDuration: 0.55, delay: 0, options: [.curveEaseOut]) {
                        highlightView.alpha = 0
                    } completion: { _ in
                        highlightView.removeFromSuperview()
                    }
                }
                if self?.activeJumpHighlightView === highlightView {
                    self?.activeJumpHighlightView = nil
                }
            }
        }

        func selectRange(_ range: EditorTextRange, in container: CodeEditorContainerView) {
            let textView = container.textView
            let nsLength = (textView.text ?? "" as String).utf16.count
            let safeLoc = min(max(0, range.location), nsLength)
            let safeLen = min(max(0, range.length), max(0, nsLength - safeLoc))
            let clamped = NSRange(location: safeLoc, length: safeLen)
            textView.selectedRange = clamped
            textView.scrollRangeToVisible(clamped)
            container.gutterView.setNeedsDisplay()
        }

        @discardableResult
        func applyRangeReplace(
            _ request: EditorRangeReplaceRequest,
            in container: CodeEditorContainerView
        ) -> Bool {
            guard !parent.isReadOnly else { return false }
            let textView = container.textView
            let currentNSString = (textView.text ?? "") as NSString
            let currentLength = currentNSString.length
            let previousSelection = textView.selectedRange
            let previousOffset = textView.contentOffset

            isApplyingInternalEdit = true
            let range = request.rangeToReplace
            let canApplyTargeted: Bool
            if range.location >= 0 && range.upperBound <= currentLength {
                canApplyTargeted = currentNSString.replacingCharacters(
                    in: range.nsRange,
                    with: request.replacementText
                ) == request.expectedResultText
            } else {
                canApplyTargeted = false
            }

            if canApplyTargeted,
               let startPos = textView.position(from: textView.beginningOfDocument, offset: range.location),
               let endPos = textView.position(from: textView.beginningOfDocument, offset: range.upperBound),
               let textRange = textView.textRange(from: startPos, to: endPos)
            {
                textView.replace(textRange, withText: request.replacementText)
            } else if let startPos = textView.position(from: textView.beginningOfDocument, offset: 0),
                      let endPos = textView.position(from: textView.beginningOfDocument, offset: currentLength),
                      let fullRange = textView.textRange(from: startPos, to: endPos)
            {
                textView.replace(fullRange, withText: request.expectedResultText)
            } else {
                textView.text = request.expectedResultText
            }

            let updatedText = textView.text ?? ""
            lastSyncedText = updatedText
            lastUTF8ByteCount = updatedText.utf8.count
            lastHighlightedRange = nil
            lastAppliedFindSignature = nil
            lastAppliedFindRanges = []
            isApplyingInternalEdit = false

            if textView.markedTextRange == nil {
                applySyntaxHighlighting(in: container, forceFull: true)
            }
            container.gutterView.invalidateLineCache()
            container.gutterView.setNeedsDisplay()
            container.recalculateScrollContentSize()

            if let nextSelectionRange = request.nextSelectionRange {
                selectRange(nextSelectionRange, in: container)
            } else if request.preserveScrollOffset {
                let maxLoc = (updatedText as NSString).length
                let safeLoc = min(max(0, previousSelection.location), maxLoc)
                textView.selectedRange = NSRange(location: safeLoc, length: 0)
                let maxOffsetY = max(0, textView.contentSize.height - textView.bounds.height)
                let clampedY = min(max(0, previousOffset.y), maxOffsetY)
                textView.setContentOffset(CGPoint(x: previousOffset.x, y: clampedY), animated: false)
                container.gutterView.setNeedsDisplay()
            }
            return true
        }

        func applyFindHighlightsIfNeeded(in container: CodeEditorContainerView, forceReset: Bool) {
            let textView = container.textView
            let textStorage = textView.textStorage
            let nsLength = textStorage.length
            let signature = FindHighlightSignature(
                matches: parent.findHighlights,
                activeMatch: parent.activeFindHighlight,
                colorScheme: parent.colorScheme,
                textLength: nsLength
            )
            guard forceReset || signature != lastAppliedFindSignature else {
                if textView.typingAttributes[.backgroundColor] != nil {
                    var sanitizedTyping = textView.typingAttributes
                    sanitizedTyping.removeValue(forKey: .backgroundColor)
                    textView.typingAttributes = sanitizedTyping
                }
                return
            }

            let isDark = parent.colorScheme == .dark
            let matchColor = UIColor.systemYellow.withAlphaComponent(isDark ? 0.28 : 0.32)
            let activeColor = UIColor.systemOrange.withAlphaComponent(isDark ? 0.55 : 0.45)

            if !forceReset,
               let previousSignature = lastAppliedFindSignature,
               previousSignature.textLength == nsLength,
               previousSignature.colorScheme == parent.colorScheme,
               parent.findHighlights == lastAppliedFindRanges
            {
                let oldActive = previousSignature.activeMatch
                let newActive = parent.activeFindHighlight
                if oldActive != newActive, nsLength > 0 {
                    textStorage.beginEditing()
                    if let oldActive, oldActive.location >= 0, oldActive.length > 0, oldActive.upperBound <= nsLength {
                        textStorage.addAttribute(.backgroundColor, value: matchColor, range: oldActive.nsRange)
                    }
                    if let newActive, newActive.location >= 0, newActive.length > 0, newActive.upperBound <= nsLength {
                        textStorage.addAttribute(.backgroundColor, value: activeColor, range: newActive.nsRange)
                    }
                    textStorage.endEditing()
                }
                if textView.typingAttributes[.backgroundColor] != nil {
                    var sanitizedTyping = textView.typingAttributes
                    sanitizedTyping.removeValue(forKey: .backgroundColor)
                    textView.typingAttributes = sanitizedTyping
                }
                lastAppliedFindSignature = signature
                return
            }

            let needsFullClear = forceReset || (lastAppliedFindSignature?.textLength != nsLength && !lastAppliedFindRanges.isEmpty)

            var applied: [EditorTextRange] = []
            applied.reserveCapacity(parent.findHighlights.count)

            if nsLength > 0 && (needsFullClear || !lastAppliedFindRanges.isEmpty || !parent.findHighlights.isEmpty) {
                textStorage.beginEditing()
                if needsFullClear {
                    textStorage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: nsLength))
                } else {
                    for oldRange in lastAppliedFindRanges {
                        guard oldRange.location >= 0, oldRange.location < nsLength else { continue }
                        let clampedLen = min(oldRange.length, nsLength - oldRange.location)
                        if clampedLen > 0 {
                            textStorage.removeAttribute(
                                .backgroundColor,
                                range: NSRange(location: oldRange.location, length: clampedLen)
                            )
                        }
                    }
                }

                for match in parent.findHighlights {
                    guard match.location >= 0, match.length > 0, match.upperBound <= nsLength else { continue }
                    let isActive = match == parent.activeFindHighlight
                    textStorage.addAttribute(
                        .backgroundColor,
                        value: isActive ? activeColor : matchColor,
                        range: match.nsRange
                    )
                    applied.append(match)
                }
                textStorage.endEditing()
            }

            if textView.typingAttributes[.backgroundColor] != nil {
                var sanitizedTyping = textView.typingAttributes
                sanitizedTyping.removeValue(forKey: .backgroundColor)
                textView.typingAttributes = sanitizedTyping
            }

            lastAppliedFindRanges = applied
            lastAppliedFindSignature = signature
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
            container.recalculateScrollContentSize()
            container.textView.updateGhostOverlay()
            emitCursorContext(for: textView, isTypingEdit: false)
        }

        private func emitCursorContext(
            for textView: UITextView,
            isTypingEdit: Bool,
            insertedDelta: (location: Int, text: String)? = nil
        ) {
            let nsText = (textView.text ?? "") as NSString
            let caret = min(textView.selectedRange.location, nsText.length)
            let prefixSubstring = nsText.substring(to: caret)
            let line = prefixSubstring.reduce(into: 1) { count, char in
                if char == "\n" { count += 1 }
            }
            let caretRect: CGRect
            if let container = textView.superview as? CodeEditorContainerView {
                caretRect = container.caretRectInContainer()
            } else {
                caretRect = .zero
            }
            let hasSelectionOrMarkedText = textView.markedTextRange != nil || textView.selectedRange.length > 0
            parent.onCursorContextChanged(
                EditorCursorContext(
                    line: line,
                    cursorUTF16Offset: caret,
                    caretRect: caretRect,
                    isTypingEdit: isTypingEdit,
                    insertedDelta: insertedDelta,
                    hasSelectionOrMarkedText: hasSelectionOrMarkedText
                )
            )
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

private final class CodeEditorTextView: UITextView {
    private var _ghostOverlay: CopilotGhostOverlayView?
    var isPaneFocused: Bool = true
    var isCompletionPopupVisible: Bool = false
    var isCopilotEnabled: Bool = false
    var isCopilotGhostVisible: Bool = false
    var ghostRemainingText: String?
    var ghostColorScheme: ColorScheme = .light
    var isFindBarVisible: Bool = false
    var hasFindMatches: Bool = false
    var onCompletionKeyAction: ((CompletionKeyAction) -> Void)?
    var onCopilotKeyAction: ((CopilotKeyAction) -> Void)?
    var onSaveRequested: (() -> Void)?
    var onFindRequested: ((Bool, String?) -> Void)?
    var onWorkspaceSearchRequested: (() -> Void)?
    var onFindStepRequested: ((EditorFindDirection) -> Void)?
    var onFormatRequested: (() -> Void)?

    private func ensureGhostOverlay() -> CopilotGhostOverlayView {
        if let existing = _ghostOverlay {
            if existing.superview !== self {
                addSubview(existing)
            }
            return existing
        }
        let overlay = CopilotGhostOverlayView()
        addSubview(overlay)
        _ghostOverlay = overlay
        return overlay
    }

    func updateGhostOverlay() {
        guard isEditable,
              let remaining = ghostRemainingText,
              !remaining.isEmpty,
              bounds.width > 0
        else {
            _ghostOverlay?.clear()
            return
        }

        let ghostOverlay = ensureGhostOverlay()
        let contentWidth = max(bounds.width, contentSize.width)
        let contentHeight = max(bounds.height, contentSize.height) + 320
        ghostOverlay.frame = CGRect(x: 0, y: 0, width: contentWidth, height: contentHeight)

        let nsText = (text ?? "") as NSString
        let safeCaretOffset = min(max(0, selectedRange.location), nsText.length)
        let caretPosition: UITextPosition? = selectedTextRange?.end
            ?? position(from: beginningOfDocument, offset: safeCaretOffset)
        guard let caretPosition else {
            ghostOverlay.clear()
            return
        }
        let rawCaretRect = caretRect(for: caretPosition)
        let lineRange = nsText.lineRange(for: NSRange(location: safeCaretOffset, length: 0))
        let trailingLen = max(0, NSMaxRange(lineRange) - safeCaretOffset)
        let trailingOnLine = trailingLen > 0
            ? nsText.substring(with: NSRange(location: safeCaretOffset, length: trailingLen))
            : ""
        let isMidLine = trailingOnLine.contains { !$0.isWhitespace }

        let resolvedFont = font ?? EditorFontResolver.uiFont(for: .sfMono, size: 13.5, weight: .regular)
        ghostOverlay.update(
            remainingText: remaining,
            caretRect: rawCaretRect,
            textView: self,
            font: resolvedFont,
            isMidLine: isMidLine,
            colorScheme: ghostColorScheme
        )
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = super.keyCommands ?? []
        guard isPaneFocused else {
            return commands
        }

        let findCommand = UIKeyCommand(
            title: "Find in File",
            action: #selector(handleFindCommand),
            input: "f",
            modifierFlags: .command
        )
        findCommand.wantsPriorityOverSystemBehavior = true
        commands.append(findCommand)

        let workspaceSearchCommand = UIKeyCommand(
            title: "Search Across Workspace",
            action: #selector(handleWorkspaceSearchCommand),
            input: "f",
            modifierFlags: [.command, .shift]
        )
        workspaceSearchCommand.wantsPriorityOverSystemBehavior = true
        commands.append(workspaceSearchCommand)

        if isEditable {
            let saveCommand = UIKeyCommand(
                title: "Save File",
                action: #selector(handleSaveCommand),
                input: "s",
                modifierFlags: .command
            )
            saveCommand.wantsPriorityOverSystemBehavior = true
            commands.append(saveCommand)

            let findReplaceCommand = UIKeyCommand(
                title: "Find & Replace",
                action: #selector(handleFindReplaceCommand),
                input: "f",
                modifierFlags: [.command, .alternate]
            )
            findReplaceCommand.wantsPriorityOverSystemBehavior = true
            commands.append(findReplaceCommand)

            let formatCommand = UIKeyCommand(
                title: "Format Document",
                action: #selector(handleFormatCommand),
                input: "f",
                modifierFlags: [.shift, .alternate]
            )
            formatCommand.wantsPriorityOverSystemBehavior = true
            commands.append(formatCommand)

            let triggerCommand = UIKeyCommand(
                input: " ",
                modifierFlags: .control,
                action: #selector(handleCompletionTrigger)
            )
            triggerCommand.wantsPriorityOverSystemBehavior = true
            commands.append(triggerCommand)
        }

        if isFindBarVisible && hasFindMatches {
            let findNext = UIKeyCommand(
                title: "Find Next",
                action: #selector(handleFindNextCommand),
                input: "g",
                modifierFlags: .command
            )
            findNext.wantsPriorityOverSystemBehavior = true
            commands.append(findNext)

            let findPrev = UIKeyCommand(
                title: "Find Previous",
                action: #selector(handleFindPreviousCommand),
                input: "g",
                modifierFlags: [.command, .shift]
            )
            findPrev.wantsPriorityOverSystemBehavior = true
            commands.append(findPrev)
        }

        if isEditable && isCompletionPopupVisible {
            let down = UIKeyCommand(
                input: UIKeyCommand.inputDownArrow,
                modifierFlags: [],
                action: #selector(handleCompletionDown)
            )
            down.wantsPriorityOverSystemBehavior = true

            let up = UIKeyCommand(
                input: UIKeyCommand.inputUpArrow,
                modifierFlags: [],
                action: #selector(handleCompletionUp)
            )
            up.wantsPriorityOverSystemBehavior = true

            let tab = UIKeyCommand(
                input: "\t",
                modifierFlags: [],
                action: #selector(handleCompletionAccept)
            )
            tab.wantsPriorityOverSystemBehavior = true

            let ret = UIKeyCommand(
                input: "\r",
                modifierFlags: [],
                action: #selector(handleCompletionAccept)
            )
            ret.wantsPriorityOverSystemBehavior = true

            let esc = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(handleCompletionDismiss)
            )
            esc.wantsPriorityOverSystemBehavior = true

            commands.append(contentsOf: [down, up, tab, ret, esc])
        } else if isEditable && isCopilotGhostVisible {
            let acceptAll = UIKeyCommand(
                input: "\t",
                modifierFlags: [],
                action: #selector(handleCopilotAcceptAll)
            )
            acceptAll.wantsPriorityOverSystemBehavior = true

            let acceptWord = UIKeyCommand(
                input: UIKeyCommand.inputRightArrow,
                modifierFlags: .alternate,
                action: #selector(handleCopilotAcceptWord)
            )
            acceptWord.wantsPriorityOverSystemBehavior = true

            let dismissGhost = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(handleCopilotDismiss)
            )
            dismissGhost.wantsPriorityOverSystemBehavior = true

            commands.append(contentsOf: [acceptAll, acceptWord, dismissGhost])
        }

        if isEditable && isCopilotEnabled {
            let triggerCopilot = UIKeyCommand(
                input: "\\",
                modifierFlags: .alternate,
                action: #selector(handleCopilotTriggerExplicit)
            )
            // Keep false so AZERTY/international Option key combinations continue working.
            triggerCopilot.wantsPriorityOverSystemBehavior = false
            commands.append(triggerCopilot)
        }
        return commands
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let isKeyCommandSender = sender == nil || sender is UIKeyCommand
        if action == #selector(handleFindCommand)
            || action == #selector(handleWorkspaceSearchCommand)
        {
            return isPaneFocused && isKeyCommandSender
        }
        if action == #selector(handleSaveCommand)
            || action == #selector(handleFindReplaceCommand)
            || action == #selector(handleFormatCommand)
            || action == #selector(handleCompletionTrigger)
        {
            return isPaneFocused && isEditable && isKeyCommandSender
        }
        if action == #selector(handleFindNextCommand)
            || action == #selector(handleFindPreviousCommand)
        {
            return isPaneFocused && isFindBarVisible && hasFindMatches && isKeyCommandSender
        }
        if action == #selector(handleCompletionDown)
            || action == #selector(handleCompletionUp)
            || action == #selector(handleCompletionAccept)
            || action == #selector(handleCompletionDismiss)
        {
            return isPaneFocused && isEditable && isCompletionPopupVisible && isKeyCommandSender
        }
        if action == #selector(handleCopilotAcceptAll)
            || action == #selector(handleCopilotAcceptWord)
            || action == #selector(handleCopilotDismiss)
        {
            return isPaneFocused && isEditable && !isCompletionPopupVisible && isCopilotGhostVisible && isKeyCommandSender
        }
        if action == #selector(handleCopilotTriggerExplicit) {
            return isPaneFocused && isEditable && isCopilotEnabled && isKeyCommandSender
        }
        return super.canPerformAction(action, withSender: sender)
    }

    private func selectedSingleLinePrefill() -> String? {
        let selection = selectedRange
        guard selection.length > 0, selection.length <= 200 else { return nil }
        let nsText = (text ?? "") as NSString
        guard selection.location >= 0, NSMaxRange(selection) <= nsText.length else { return nil }
        let snippet = nsText.substring(with: selection)
        guard !snippet.contains("\n"), !snippet.contains("\r") else { return nil }
        return snippet
    }

    @objc private func handleSaveCommand() {
        onSaveRequested?()
    }

    @objc private func handleFindCommand() {
        onFindRequested?(false, selectedSingleLinePrefill())
    }

    @objc private func handleFindReplaceCommand() {
        onFindRequested?(true, selectedSingleLinePrefill())
    }

    @objc private func handleFormatCommand() {
        onFormatRequested?()
    }

    @objc private func handleWorkspaceSearchCommand() {
        onWorkspaceSearchRequested?()
    }

    @objc private func handleFindNextCommand() {
        onFindStepRequested?(.next)
    }

    @objc private func handleFindPreviousCommand() {
        onFindStepRequested?(.previous)
    }

    @objc private func handleCompletionTrigger() {
        onCompletionKeyAction?(.triggerExplicit)
    }

    @objc private func handleCompletionDown() {
        onCompletionKeyAction?(.moveDown)
    }

    @objc private func handleCompletionUp() {
        onCompletionKeyAction?(.moveUp)
    }

    @objc private func handleCompletionAccept() {
        isCompletionPopupVisible = false
        onCompletionKeyAction?(.accept)
    }

    @objc private func handleCompletionDismiss() {
        isCompletionPopupVisible = false
        onCompletionKeyAction?(.dismiss)
    }

    @objc private func handleCopilotAcceptAll() {
        onCopilotKeyAction?(.acceptAll)
    }

    @objc private func handleCopilotAcceptWord() {
        onCopilotKeyAction?(.acceptWord)
    }

    @objc private func handleCopilotDismiss() {
        onCopilotKeyAction?(.dismiss)
    }

    @objc private func handleCopilotTriggerExplicit() {
        onCopilotKeyAction?(.triggerExplicit)
    }
}

private final class CodeEditorContainerView: UIView {
    private static let gutterWidth: CGFloat = 46

    var editorFont: UIFont = EditorFontResolver.uiFont(for: .sfMono, size: 13.5, weight: .regular)
    var editorBoldFont: UIFont = EditorFontResolver.uiFont(for: .sfMono, size: 13.5, weight: .semibold)
    let gutterView: LineNumberGutterView
    let textView: CodeEditorTextView
    var onDidLayout: ((CodeEditorContainerView) -> Void)?
    private var lastLayoutSize: CGSize = .zero

    override init(frame: CGRect) {
        self.textView = CodeEditorTextView(usingTextLayoutManager: false)
        self.gutterView = LineNumberGutterView(textView: textView)
        super.init(frame: frame)

        backgroundColor = .systemBackground

        textView.font = editorFont
        textView.accessibilityIdentifier = VibeArborAccessibilityID.Editor.textView
        textView.textColor = .label
        textView.backgroundColor = .systemBackground
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.spellCheckingType = .no
        textView.keyboardDismissMode = .interactive
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.layoutManager.allowsNonContiguousLayout = false
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.heightTracksTextView = false
        textView.textContainer.size = CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 6, bottom: 48, right: 10)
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

    override func layoutSubviews() {
        super.layoutSubviews()
        guard textView.bounds.width > 0 && textView.bounds.height > 0 else { return }
        if abs(lastLayoutSize.width - textView.bounds.width) > 0.5
            || abs(lastLayoutSize.height - textView.bounds.height) > 0.5
        {
            lastLayoutSize = textView.bounds.size
            if !textView.isDragging && !textView.isDecelerating {
                recalculateScrollContentSize()
            }
            gutterView.setNeedsDisplay()
            if textView.ghostRemainingText != nil {
                textView.updateGhostOverlay()
            }
        }
        onDidLayout?(self)
    }

    func recalculateScrollContentSize() {
        guard textView.bounds.width > 0 else { return }
        let availableWidth = max(
            1,
            textView.bounds.width - textView.textContainerInset.left - textView.textContainerInset.right
        )
        if abs(textView.textContainer.size.width - availableWidth) > 0.5
            || textView.textContainer.size.height < 1_000_000
        {
            textView.textContainer.size = CGSize(
                width: availableWidth,
                height: .greatestFiniteMagnitude
            )
        }
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        let usedRect = textView.layoutManager.usedRect(for: textView.textContainer)
        let requiredHeight = ceil(usedRect.height)
            + textView.textContainerInset.top
            + textView.textContainerInset.bottom
        let targetSize = CGSize(width: textView.bounds.width, height: requiredHeight)
        if abs(textView.contentSize.width - targetSize.width) > 0.5
            || abs(textView.contentSize.height - targetSize.height) > 0.5
        {
            textView.contentSize = targetSize
        }
    }

    func updateEditorFont(choice: EditorFontChoice, size: CGFloat) {
        let updatedFont = EditorFontResolver.uiFont(for: choice, size: size, weight: .regular)
        let updatedBoldFont = EditorFontResolver.uiFont(for: choice, size: size, weight: .semibold)
        editorFont = updatedFont
        editorBoldFont = updatedBoldFont
        textView.font = updatedFont
        var attributes = textView.typingAttributes
        attributes[.font] = updatedFont
        textView.typingAttributes = attributes
        gutterView.gutterFont = EditorFontResolver.gutterFont(forEditorFont: choice, editorFontSize: size)
        gutterView.invalidateLineCache()
        gutterView.setNeedsDisplay()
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

    func caretRectInContainer() -> CGRect {
        guard let end = textView.selectedTextRange?.end else {
            return CGRect(x: gutterView.frame.maxX + 8, y: 12, width: 2, height: editorFont.lineHeight)
        }
        let raw = textView.caretRect(for: end)
        guard !raw.isNull && !raw.isInfinite else {
            return CGRect(x: gutterView.frame.maxX + 8, y: 12, width: 2, height: editorFont.lineHeight)
        }
        return textView.convert(raw, to: self)
    }
}

private final class LineNumberGutterView: UIView {
    private weak var textView: UITextView?
    var gutterFont: UIFont = EditorFontResolver.gutterFont(forEditorFont: .sfMono, editorFontSize: 13.5)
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
            .font: gutterFont,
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
