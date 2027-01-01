import Foundation

/// Shared accessibility identifiers consumed by `VibeArborUI`, `VibeArborApp`, and `VibeArborUITests`.
public enum VibeArborAccessibilityID {
    public enum Sidebar {
        public static let container = "sidebar.container"
        public static let commandPaletteButton = "sidebar.commandPaletteButton"
        public static let searchButton = "sidebar.searchButton"
        public static let searchField = "sidebar.searchField"
        public static let sortMenu = "sidebar.sortMenu"
        public static let cloneButton = "sidebar.cloneButton"
        public static let newWorktreeButton = "sidebar.newWorktreeButton"
        public static let settingsButton = "sidebar.settingsButton"
        public static let orchestrationButton = "sidebar.orchestrationButton"

        public static func repoRow(name: String) -> String {
            "sidebar.repoRow.\(sanitize(name))"
        }

        public static func worktreeRow(name: String) -> String {
            "sidebar.worktreeRow.\(sanitize(name))"
        }
    }

    public enum NewWorktree {
        public static let sheet = "newWorktree.sheet"
        public static let branchNameField = "newWorktree.branchNameField"
        public static let worktreeNameField = "newWorktree.worktreeNameField"
        public static let createButton = "newWorktree.createButton"
        public static let cancelButton = "newWorktree.cancelButton"
    }

    public enum SplitPane {
        public static let showLeftSidebarButton = "splitPane.showLeftSidebarButton"
        public static let maximizeButton = "splitPane.maximizeButton"
        public static let splitRightMenu = "splitPane.splitRightMenu"
        public static let splitDownMenu = "splitPane.splitDownMenu"
        public static let playMenu = "splitPane.playMenu"
        public static let quickOpenGitHistory = "splitPane.quickOpenGitHistory"
        public static let quickOpenChanges = "splitPane.quickOpenChanges"
        public static let quickOpenBrowser = "splitPane.quickOpenBrowser"
        public static let openOmpStats = "splitPane.openOmpStats"
        public static let closeRightSidebar = "splitPane.closeRightSidebar"
        public static let moveSidebarTabToCenter = "splitPane.moveSidebarTabToCenter"
        public static let moveMainTabToSidebar = "splitPane.moveMainTabToSidebar"
        public static let mainTabStripDropZone = "splitPane.mainTabStripDropZone"
        public static let sidebarTabStripDropZone = "splitPane.sidebarTabStripDropZone"

        public static func tabButton(title: String) -> String {
            "splitPane.tabButton.\(sanitize(title))"
        }

        public static func emptyLauncher(inSidebar: Bool) -> String {
            "splitPane.emptyLauncher.\(inSidebar ? "sidebar" : "main")"
        }

        public static func emptyLauncherOption(kind: String, inSidebar: Bool) -> String {
            "splitPane.emptyLauncher.\(inSidebar ? "sidebar" : "main").\(kind)"
        }
    }

    public enum Editor {
        public static let fileTreeToggle = "editor.fileTreeToggle"
        public static let fileTreeContainer = "editor.fileTreeContainer"
        public static let fileTreeRootBar = "editor.fileTreeRootBar"
        public static let fileTreeSearchField = "editor.fileTreeSearchField"
        public static let newFileButton = "editor.newFileButton"
        public static let saveButton = "editor.saveButton"
        public static let formatButton = "editor.formatButton"
        public static let findToggleButton = "editor.findToggleButton"
        public static let diagnosticsBadge = "editor.diagnosticsBadge"
        public static let diagnosticsPanel = "editor.diagnosticsPanel"
        public static let findField = "editor.findField"
        public static let replaceField = "editor.replaceField"
        public static let replaceAllButton = "editor.replaceAllButton"
        public static let textView = "editor.textView"
        public static let symbolOutlineToggle = "editor.symbolOutlineToggle"
        public static let symbolOutlineContainer = "editor.symbolOutlineContainer"
        public static let symbolOutlineSearchField = "editor.symbolOutlineSearchField"
        public static let copilotStatusButton = "editor.copilotStatusButton"
        public static let copilotAcceptButton = "editor.copilotAcceptButton"
        public static let copilotAcceptWordButton = "editor.copilotAcceptWordButton"
        public static let copilotDismissButton = "editor.copilotDismissButton"
        public static let mediaQuickLookButton = "editor.mediaQuickLookButton"
        public static let mediaMetadataBar = "editor.mediaMetadataBar"
        public static let imageZoomInButton = "editor.imageZoomInButton"
        public static let imageZoomOutButton = "editor.imageZoomOutButton"
        public static let imageZoomFitButton = "editor.imageZoomFitButton"
        public static let imageZoomActualButton = "editor.imageZoomActualButton"
        public static let imageCheckerboardToggle = "editor.imageCheckerboardToggle"
        public static let svgViewModePicker = "editor.svgViewModePicker"
        public static let pdfPageCounter = "editor.pdfPageCounter"
        public static let audioPlayPauseButton = "editor.audioPlayPauseButton"
        public static let binaryFallbackCard = "editor.binaryFallbackCard"

        public static func fileTreeRow(relativePath: String) -> String {
            "editor.fileTreeRow.\(sanitize(relativePath))"
        }

        public static func tab(name: String) -> String {
            "editor.tab.\(sanitize(name))"
        }

        public static func symbolOutlineRow(name: String, line: Int) -> String {
            "editor.symbolOutlineRow.\(sanitize(name)).\(line)"
        }
    }

    public enum Changes {
        public static let refreshButton = "changes.refreshButton"
        public static let expandCollapseAllButton = "changes.expandCollapseAllButton"
        public static let expandAllButton = "changes.expandAllButton"
        public static let collapseAllButton = "changes.collapseAllButton"
        public static let fileFilterMenu = "changes.fileFilterMenu"
        public static let allFilesButton = "changes.allFilesButton"
        public static let stageAllButton = "changes.stageAllButton"
        public static let commitMessageField = "changes.commitMessageField"
        public static let commitButton = "changes.commitButton"
        public static let pushButton = "changes.pushButton"
        public static let createPRButton = "changes.createPRButton"
        public static let statusBanner = "changes.statusBanner"
        public static let errorBanner = "changes.errorBanner"
        public static let emptyState = "changes.emptyState"

        public static func fileRow(path: String) -> String {
            "changes.fileRow.\(sanitize(path))"
        }

        public static func diffCard(path: String) -> String {
            "changes.diffCard.\(sanitize(path))"
        }

        public static func discardButton(path: String) -> String {
            "changes.discardButton.\(sanitize(path))"
        }
    }

    public enum GitHistory {
        public static let branchSidebarToggle = "gitHistory.branchSidebarToggle"
        public static let branchSidebar = "gitHistory.branchSidebar"
        public static let scopeMenu = "gitHistory.scopeMenu"
        public static let sortMenu = "gitHistory.sortMenu"
        public static let jumpToRefButton = "gitHistory.jumpToRefButton"
        public static let searchField = "gitHistory.searchField"
        public static let refreshButton = "gitHistory.refreshButton"
        public static let commitList = "gitHistory.commitList"
        public static let loadMoreButton = "gitHistory.loadMoreButton"
        public static let detailPanel = "gitHistory.detailPanel"
        public static let detailCloseButton = "gitHistory.detailCloseButton"
        public static let copySHAButton = "gitHistory.copySHAButton"
        public static let emptyState = "gitHistory.emptyState"
        public static let errorBanner = "gitHistory.errorBanner"

        public static func branchTreeRow(id: String) -> String {
            "gitHistory.branchTreeRow.\(sanitize(id))"
        }

        public static func commitRow(shortOID: String) -> String {
            "gitHistory.commitRow.\(sanitize(shortOID))"
        }

        public static func parentButton(shortOID: String) -> String {
            "gitHistory.parentButton.\(sanitize(shortOID))"
        }
    }

    public enum Browser {
        public static let urlField = "browser.urlField"
        public static let goReloadButton = "browser.goReloadButton"
        public static let reloadButton = "browser.reloadButton"
        public static let portsMenu = "browser.portsMenu"
        public static let lanToggleButton = "browser.lanToggleButton"
        public static let lanWarningBanner = "browser.lanWarningBanner"
        public static let devToolsToggleButton = "browser.devToolsToggleButton"
        public static let jsEvalField = "browser.jsEvalField"
        public static let jsEvalRunButton = "browser.jsEvalRunButton"
        public static let consoleOutput = "browser.consoleOutput"
        public static let networkList = "browser.networkList"
        public static let viewportMenu = "browser.viewportMenu"
        public static let errorBanner = "browser.errorBanner"
        public static let webView = "browser.webView"

        public static func devToolsTab(name: String) -> String {
            "browser.devToolsTab.\(sanitize(name))"
        }
    }

    public enum Terminal {
        public static let surfaceShell = "terminal.surfaceShell"
        public static let surfaceOmp = "terminal.surfaceOmp"
        public static let clearButton = "terminal.clearButton"
        public static let restartOmpButton = "terminal.restartOmpButton"
        public static let accessoryEsc = "terminal.accessoryEsc"
        public static let accessoryTab = "terminal.accessoryTab"
        public static let accessoryCtrl = "terminal.accessoryCtrl"
        public static let accessoryCtrlC = "terminal.accessoryCtrlC"
        public static let accessoryPaste = "terminal.accessoryPaste"
        public static let accessoryOptionAsMeta = "terminal.accessoryOptionAsMeta"
        public static let cwdLabel = "terminal.cwdLabel"
    }

    public enum Settings {
        public static let searchField = "settings.searchField"
        public static let doneButton = "settings.doneButton"
        public static let appearancePicker = "settings.appearancePicker"
        public static let keepAwakeToggle = "settings.keepAwakeToggle"
        public static let terminalFontPicker = "settings.terminalFontPicker"
        public static let terminalFontSizeStepper = "settings.terminalFontSizeStepper"
        public static let editorFontPicker = "settings.editorFontPicker"
        public static let editorFontSizeStepper = "settings.editorFontSizeStepper"
        public static let formatterPicker = "settings.formatterPicker"
        public static let formatOnSaveToggle = "settings.formatOnSaveToggle"
        public static let resetCodeEditorButton = "settings.resetCodeEditorButton"
        public static let terminalOptionAsMetaToggle = "settings.terminalOptionAsMetaToggle"
        public static let resetGeneralButton = "settings.resetGeneralButton"
        public static let gitUserNameField = "settings.gitUserNameField"
        public static let gitUserEmailField = "settings.gitUserEmailField"
        public static let gitSaveIdentityButton = "settings.gitSaveIdentityButton"
        public static let rtkToggle = "settings.rtkToggle"
        public static let statuslineToggle = "settings.statuslineToggle"
        public static let thinkingBlocksToggle = "settings.thinkingBlocksToggle"
        public static let purgeBunCacheButton = "settings.purgeBunCacheButton"
        public static let purgePGliteButton = "settings.purgePGliteButton"
        public static let llmProvidersLink = "settings.llmProvidersLink"
        public static let mcpServersLink = "settings.mcpServersLink"
        public static let approvalRulesLink = "settings.approvalRulesLink"
        public static let modelRolesLink = "settings.modelRolesLink"
        public static let approvalModePicker = "settings.approvalModePicker"
        public static let approvalModeLaunchCommand = "settings.approvalModeLaunchCommand"

        public static func categoryRow(id: String) -> String {
            "settings.categoryRow.\(sanitize(id))"
        }
    }

    public enum Copilot {
        public static let enabledToggle = "copilot.enabledToggle"
        public static let signInButton = "copilot.signInButton"
        public static let cancelSignInButton = "copilot.cancelSignInButton"
        public static let userCodeLabel = "copilot.userCodeLabel"
        public static let copyCodeButton = "copilot.copyCodeButton"
        public static let openGitHubButton = "copilot.openGitHubButton"
        public static let statusBadge = "copilot.statusBadge"
        public static let planBadge = "copilot.planBadge"
        public static let testConnectionButton = "copilot.testConnectionButton"
        public static let signOutButton = "copilot.signOutButton"
        public static let advancedDisclosure = "copilot.advancedDisclosure"
        public static let oauthClientIDField = "copilot.oauthClientIDField"
        public static let githubHostField = "copilot.githubHostField"
        public static let modelPicker = "copilot.modelPicker"
        public static let customModelField = "copilot.customModelField"
        public static let clearModelOverrideButton = "settings.copilot.clearModelOverrideButton"
        public static let discoveredModelsDisclosure = "settings.copilot.discoveredModelsDisclosure"
        public static let discoveredModelsSearchField = "settings.copilot.discoveredModelsSearchField"
        public static let debounceStepper = "copilot.debounceStepper"
        public static let blockSensitiveFilesToggle = "copilot.blockSensitiveFilesToggle"
        public static let statusBanner = "copilot.statusBanner"
        public static let errorBanner = "copilot.errorBanner"
    }

    public enum AIConsent {
        public static let sheet = "aiConsent.sheet"
        public static let allowButton = "aiConsent.allowButton"
        public static let cancelButton = "aiConsent.cancelButton"
    }

    public enum LLMProviders {
        public static let providerTypePicker = "llmProviders.providerTypePicker"
        public static let displayNameField = "llmProviders.displayNameField"
        public static let apiKeyField = "llmProviders.apiKeyField"
        public static let biometricsToggle = "llmProviders.biometricsToggle"
        public static let advancedDisclosure = "llmProviders.advancedDisclosure"
        public static let defaultModelField = "llmProviders.defaultModelField"
        public static let saveButton = "llmProviders.saveButton"
        public static let testConnectionButton = "llmProviders.testConnectionButton"
        public static let statusBanner = "llmProviders.statusBanner"
        public static let errorBanner = "llmProviders.errorBanner"

        public static func providerRow(name: String) -> String {
            "llmProviders.providerRow.\(sanitize(name))"
        }

        public static func providerTestButton(name: String) -> String {
            "llmProviders.providerTestButton.\(sanitize(name))"
        }

        public static func providerDeleteButton(name: String) -> String {
            "llmProviders.providerDeleteButton.\(sanitize(name))"
        }

        public static func providerModelsButton(name: String) -> String {
            "llmProviders.providerModelsButton.\(sanitize(name))"
        }
    }

    public enum MCPServers {
        public static let nameField = "mcpServers.nameField"
        public static let transportPicker = "mcpServers.transportPicker"
        public static let urlField = "mcpServers.urlField"
        public static let saveButton = "mcpServers.saveButton"
        public static let errorBanner = "mcpServers.errorBanner"

        public static func serverRow(name: String) -> String {
            "mcpServers.serverRow.\(sanitize(name))"
        }
    }

    public enum ReadOnly {
        public static let banner = "readOnly.banner"
        public static let exportButton = "readOnly.exportButton"
        public static let upgradeButton = "readOnly.upgradeButton"
    }

    public enum Paywall {
        public static let scrollView = "paywall.scrollView"
        public static let continueReadOnlyButton = "paywall.continueReadOnlyButton"
    }

    public enum CommandPalette {
        public static let searchField = "commandPalette.searchField"
        public static let dismissButton = "commandPalette.dismissButton"
    }

    private static func sanitize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
