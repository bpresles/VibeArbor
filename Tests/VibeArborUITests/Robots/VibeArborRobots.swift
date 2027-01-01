import Foundation
import VibeArborContracts
import XCTest

@MainActor
struct SidebarRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var container: XCUIElement { testCase.element(VibeArborAccessibilityID.Sidebar.container) }
    var searchButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Sidebar.searchButton].firstMatch }
    var searchField: XCUIElement { app.textFields[VibeArborAccessibilityID.Sidebar.searchField].firstMatch }
    var sortMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.Sidebar.sortMenu) }
    var cloneButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Sidebar.cloneButton].firstMatch }
    var newWorktreeButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Sidebar.newWorktreeButton].firstMatch }
    var settingsButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Sidebar.settingsButton].firstMatch }
    var orchestrationButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Sidebar.orchestrationButton].firstMatch }

    func repoRow(_ name: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Sidebar.repoRow(name: name)].firstMatch
    }

    func worktreeRow(_ name: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Sidebar.worktreeRow(name: name)].firstMatch
    }

    func openSettings() {
        testCase.tapWhenReady(settingsButton)
        let done = app.buttons[VibeArborAccessibilityID.Settings.doneButton].firstMatch
        if !done.waitForExistence(timeout: 6), settingsButton.exists && settingsButton.isHittable {
            testCase.tapWhenReady(settingsButton)
        }
    }

    func selectWorktree(_ name: String) {
        testCase.tapWhenReady(worktreeRow(name))
    }

    func createWorktree(worktreeName: String, branchName: String? = nil) {
        testCase.tapWhenReady(newWorktreeButton)
        let sheet = testCase.element(VibeArborAccessibilityID.NewWorktree.sheet)
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), "New Worktree sheet did not appear")

        let wtField = app.textFields[VibeArborAccessibilityID.NewWorktree.worktreeNameField].firstMatch
        testCase.clearAndType(worktreeName, into: wtField)

        if let branchName {
            let bField = app.textFields[VibeArborAccessibilityID.NewWorktree.branchNameField].firstMatch
            testCase.clearAndType(branchName, into: bField)
        }

        let createBtn = app.buttons[VibeArborAccessibilityID.NewWorktree.createButton].firstMatch
        testCase.tapWhenReady(createBtn)
        XCTAssertTrue(worktreeRow(worktreeName).waitForExistence(timeout: 15), "New worktree '\(worktreeName)' did not appear in sidebar")
    }
}

@MainActor
struct SplitPaneRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var showLeftSidebarButton: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.showLeftSidebarButton].firstMatch }
    var maximizeButton: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.maximizeButton].firstMatch }
    var splitRightMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.SplitPane.splitRightMenu) }
    var splitDownMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.SplitPane.splitDownMenu) }
    var playMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.SplitPane.playMenu) }
    var quickOpenGitHistory: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.quickOpenGitHistory].firstMatch }
    var quickOpenChanges: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.quickOpenChanges].firstMatch }
    var quickOpenBrowser: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.quickOpenBrowser].firstMatch }
    var openOmpStats: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.openOmpStats].firstMatch }
    var closeRightSidebar: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.closeRightSidebar].firstMatch }
    var moveSidebarTabToCenter: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.moveSidebarTabToCenter].firstMatch }
    var moveMainTabToSidebar: XCUIElement { app.buttons[VibeArborAccessibilityID.SplitPane.moveMainTabToSidebar].firstMatch }
    var mainTabStripDropZone: XCUIElement { testCase.element(VibeArborAccessibilityID.SplitPane.mainTabStripDropZone) }
    var sidebarTabStripDropZone: XCUIElement { testCase.element(VibeArborAccessibilityID.SplitPane.sidebarTabStripDropZone) }
    var toggleRightSidebarButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == 'Toggle Right Sidebar'"))
            .allElementsBoundByIndex
            .first(where: \.isHittable)
            ?? app.buttons["Toggle Right Sidebar"].firstMatch
    }
    var newSidebarPaneMenu: XCUIElement { testCase.element("New Sidebar Pane") }

    func tabButton(_ title: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.SplitPane.tabButton(title: title)].firstMatch
    }

    func emptyLauncher(inSidebar: Bool = false) -> XCUIElement {
        testCase.element(VibeArborAccessibilityID.SplitPane.emptyLauncher(inSidebar: inSidebar))
    }

    func emptyLauncherOption(_ kind: PaneKind, inSidebar: Bool = false) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.SplitPane.emptyLauncherOption(kind: kind.rawValue, inSidebar: inSidebar)].firstMatch
    }

    func openFromEmptyLauncher(_ kind: PaneKind, inSidebar: Bool = false) {
        testCase.tapWhenReady(emptyLauncherOption(kind, inSidebar: inSidebar), timeout: 10)
    }

    func openRightSidebarEditor() {
        if !closeRightSidebar.exists || !closeRightSidebar.isHittable {
            let togglePredicate = NSPredicate(format: "label == 'Toggle Right Sidebar'")
            var hittableToggle: XCUIElement?
            let foundToggle = testCase.waitUntil(timeout: 10) {
                hittableToggle = app.buttons.matching(togglePredicate).allElementsBoundByIndex.first(where: \.isHittable)
                return hittableToggle != nil
            }
            XCTAssertTrue(foundToggle, "Hittable 'Toggle Right Sidebar' button did not appear")
            hittableToggle?.tap()
            XCTAssertTrue(testCase.waitUntilHittable(closeRightSidebar, timeout: 8), "Right sidebar did not open")
        }
        let editorTab = tabButton("Code Editor")
        if editorTab.exists && editorTab.isHittable {
            editorTab.tap()
            return
        }
        let emptyEditorOption = emptyLauncherOption(.editor, inSidebar: true)
        if emptyLauncher(inSidebar: true).exists || (emptyEditorOption.exists && emptyEditorOption.isHittable) {
            testCase.tapWhenReady(emptyEditorOption, timeout: 8)
            return
        }
        testCase.tapWhenReady(newSidebarPaneMenu)
        let menuItem = app.buttons.matching(
            NSPredicate(
                format: "label == 'Code Editor' AND identifier != %@",
                VibeArborAccessibilityID.SplitPane.tabButton(title: "Code Editor")
            )
        ).firstMatch
        testCase.tapWhenReady(menuItem)
    }

    func openRightSidebarGitHistory() {
        testCase.tapWhenReady(quickOpenGitHistory)
    }

    func openRightSidebarChanges() {
        testCase.tapWhenReady(quickOpenChanges)
    }

    func openRightSidebarBrowser() {
        testCase.tapWhenReady(quickOpenBrowser)
    }

    func openOmpStatsDashboard() {
        testCase.tapWhenReady(openOmpStats)
    }

    func splitRight(kindLabel: String) {
        testCase.tapWhenReady(splitRightMenu)
        let menuItem = app.buttons[kindLabel].firstMatch
        testCase.tapWhenReady(menuItem)
    }

    func runPlayScript(label: String) {
        testCase.tapWhenReady(playMenu)
        let menuItem = app.buttons[label].firstMatch
        testCase.tapWhenReady(menuItem)
    }

    func selectTab(_ title: String) {
        testCase.tapWhenReady(tabButton(title))
    }
}

@MainActor
struct EditorRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var fileTreeToggle: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.fileTreeToggle].firstMatch }
    var fileTreeContainer: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.fileTreeContainer) }
    var fileTreeRootBar: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.fileTreeRootBar) }
    var fileTreeSearchField: XCUIElement { app.textFields[VibeArborAccessibilityID.Editor.fileTreeSearchField].firstMatch }
    var newFileButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.newFileButton].firstMatch }
    var saveButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.saveButton].firstMatch }
    var formatButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.formatButton].firstMatch }
    var findToggleButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.findToggleButton].firstMatch }
    var diagnosticsBadge: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.diagnosticsBadge].firstMatch }
    var diagnosticsPanel: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.diagnosticsPanel) }
    var findField: XCUIElement { app.textFields[VibeArborAccessibilityID.Editor.findField].firstMatch }
    var replaceField: XCUIElement { app.textFields[VibeArborAccessibilityID.Editor.replaceField].firstMatch }
    var replaceAllButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.replaceAllButton].firstMatch }
    var textView: XCUIElement { app.textViews[VibeArborAccessibilityID.Editor.textView].firstMatch }
    var symbolOutlineToggle: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.symbolOutlineToggle].firstMatch }
    var symbolOutlineContainer: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.symbolOutlineContainer) }
    var symbolOutlineSearchField: XCUIElement { app.textFields[VibeArborAccessibilityID.Editor.symbolOutlineSearchField].firstMatch }
    var copilotStatusButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.copilotStatusButton].firstMatch }
    var copilotAcceptButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.copilotAcceptButton].firstMatch }
    var copilotAcceptWordButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.copilotAcceptWordButton].firstMatch }
    var copilotDismissButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.copilotDismissButton].firstMatch }
    var mediaQuickLookButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.mediaQuickLookButton].firstMatch }
    var mediaMetadataBar: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.mediaMetadataBar) }
    var svgViewModePicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.svgViewModePicker) }
    var pdfPageCounter: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.pdfPageCounter) }
    var audioPlayPauseButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.audioPlayPauseButton].firstMatch }
    var binaryFallbackCard: XCUIElement { testCase.element(VibeArborAccessibilityID.Editor.binaryFallbackCard) }
    var imageCheckerboardToggle: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.imageCheckerboardToggle].firstMatch }
    var imageZoomInButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Editor.imageZoomInButton].firstMatch }

    func fileTreeRow(_ relativePath: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Editor.fileTreeRow(relativePath: relativePath)].firstMatch
    }

    func tab(_ name: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Editor.tab(name: name)].firstMatch
    }

    func symbolOutlineRow(name: String, line: Int) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Editor.symbolOutlineRow(name: name, line: line)].firstMatch
    }

    func ensureFileTreeVisible() {
        if !fileTreeContainer.exists {
            testCase.tapWhenReady(fileTreeToggle)
            XCTAssertTrue(fileTreeContainer.waitForExistence(timeout: 8), "File tree container did not appear")
        }
    }

    func openFile(_ relativePath: String, expectTextView: Bool = true) {
        ensureFileTreeVisible()
        let targetRow = fileTreeRow(relativePath)
        if targetRow.exists && targetRow.isHittable {
            targetRow.tap()
            if expectTextView {
                XCTAssertTrue(textView.waitForExistence(timeout: 8), "Editor textView did not appear after opening \(relativePath)")
            }
            return
        }

        let fileName = URL(fileURLWithPath: relativePath).lastPathComponent
        if fileTreeSearchField.waitForExistence(timeout: 4) {
            testCase.clearAndType(fileName, into: fileTreeSearchField)
            testCase.tapWhenReady(targetRow, timeout: 10)
            let clearSearchBtn = app.buttons["Clear File Search"].firstMatch
            if clearSearchBtn.exists && clearSearchBtn.isHittable {
                clearSearchBtn.tap()
            }
            if expectTextView {
                XCTAssertTrue(textView.waitForExistence(timeout: 8), "Editor textView did not appear after opening \(relativePath)")
            }
            return
        }

        let components = relativePath.split(separator: "/").map(String.init)
        if components.count > 1 {
            var currentPath = ""
            for idx in 0..<(components.count - 1) {
                currentPath = currentPath.isEmpty ? components[idx] : "\(currentPath)/\(components[idx])"
                let nextPath = "\(currentPath)/\(components[idx + 1])"
                if !fileTreeRow(nextPath).exists {
                    let dirRow = fileTreeRow(currentPath)
                    if dirRow.waitForExistence(timeout: 4) {
                        dirRow.tap()
                    }
                }
            }
        }
        testCase.tapWhenReady(targetRow, timeout: 10)
        if expectTextView {
            XCTAssertTrue(textView.waitForExistence(timeout: 8), "Editor textView did not appear after opening \(relativePath)")
        }
    }

    func createNewFile(_ name: String) {
        ensureFileTreeVisible()
        if !name.contains("/") {
            let clearSearchBtn = app.buttons["Clear File Search"].firstMatch
            if clearSearchBtn.exists && clearSearchBtn.isHittable {
                clearSearchBtn.tap()
            }
            for _ in 0..<4 where !(fileTreeRootBar.exists && fileTreeRootBar.isHittable) {
                fileTreeContainer.swipeDown()
            }
            if fileTreeRootBar.exists && fileTreeRootBar.isHittable {
                fileTreeRootBar.tap()
            }
        }
        testCase.tapWhenReady(newFileButton)
        let alert = app.alerts["New File"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 6), "New File alert did not appear")
        let field = alert.textFields.firstMatch
        field.tap()
        field.typeText(name)
        alert.buttons["Create"].tap()
    }

    func save() {
        testCase.tapWhenReady(saveButton)
    }

    func formatDocument() {
        testCase.tapWhenReady(formatButton)
    }

    func findAndReplaceAll(find: String, replace: String) {
        if fileTreeContainer.exists && fileTreeToggle.exists {
            testCase.tapWhenReady(fileTreeToggle)
            _ = testCase.waitUntil(timeout: 4) { !fileTreeContainer.exists }
        }
        if !findField.exists {
            testCase.tapWhenReady(findToggleButton)
        }
        testCase.clearAndType(find, into: findField, pressReturn: true)
        if !replaceField.exists {
            let showReplace = app.buttons["Show Replace"].firstMatch
            testCase.tapWhenReady(showReplace)
        }
        testCase.clearAndType(replace, into: replaceField)
        testCase.tapWhenReady(replaceAllButton)
    }
}

@MainActor
struct ChangesRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var refreshButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.refreshButton].firstMatch }
    var expandAllButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.expandAllButton].firstMatch }
    var collapseAllButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.collapseAllButton].firstMatch }
    var fileFilterMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.Changes.fileFilterMenu) }
    var stageAllButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.stageAllButton].firstMatch }
    var commitMessageField: XCUIElement { app.textFields[VibeArborAccessibilityID.Changes.commitMessageField].firstMatch }
    var commitButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.commitButton].firstMatch }
    var pushButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.pushButton].firstMatch }
    var createPRButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Changes.createPRButton].firstMatch }
    var statusBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Changes.statusBanner) }
    var errorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Changes.errorBanner) }
    var emptyState: XCUIElement { testCase.element(VibeArborAccessibilityID.Changes.emptyState) }

    func fileRow(_ path: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Changes.fileRow(path: path)].firstMatch
    }

    func diffCard(_ path: String) -> XCUIElement {
        testCase.element(VibeArborAccessibilityID.Changes.diffCard(path: path))
    }

    func discardButton(_ path: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.Changes.discardButton(path: path)].firstMatch
    }

    func refresh() {
        testCase.tapWhenReady(refreshButton)
    }

    func stageAll() {
        testCase.tapWhenReady(stageAllButton)
    }

    func commit(message: String) {
        testCase.clearAndType(message, into: commitMessageField)
        testCase.tapWhenReady(commitButton)
    }

    func push() {
        testCase.tapWhenReady(pushButton)
    }

    func discardFile(_ path: String) {
        testCase.tapWhenReady(discardButton(path))
        let alert = app.alerts["Discard Changes?"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 6), "Discard Changes alert did not appear")
        alert.buttons["Discard"].tap()
    }
}

@MainActor
struct GitHistoryRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var branchSidebarToggle: XCUIElement { app.buttons[VibeArborAccessibilityID.GitHistory.branchSidebarToggle].firstMatch }
    var branchSidebar: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.branchSidebar) }
    var scopeMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.scopeMenu) }
    var sortMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.sortMenu) }
    var jumpToRefButton: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.jumpToRefButton) }
    var searchField: XCUIElement { app.textFields[VibeArborAccessibilityID.GitHistory.searchField].firstMatch }
    var refreshButton: XCUIElement { app.buttons[VibeArborAccessibilityID.GitHistory.refreshButton].firstMatch }
    var commitList: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.commitList) }
    var loadMoreButton: XCUIElement { app.buttons[VibeArborAccessibilityID.GitHistory.loadMoreButton].firstMatch }
    var detailPanel: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.detailPanel) }
    var detailCloseButton: XCUIElement { app.buttons[VibeArborAccessibilityID.GitHistory.detailCloseButton].firstMatch }
    var copySHAButton: XCUIElement { app.buttons[VibeArborAccessibilityID.GitHistory.copySHAButton].firstMatch }
    var emptyState: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.emptyState) }
    var errorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.GitHistory.errorBanner) }

    func branchTreeRow(_ id: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.GitHistory.branchTreeRow(id: id)].firstMatch
    }

    func commitRow(_ shortOID: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.GitHistory.commitRow(shortOID: shortOID)].firstMatch
    }

    func parentButton(_ shortOID: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.GitHistory.parentButton(shortOID: shortOID)].firstMatch
    }

    func toggleBranchSidebar() {
        testCase.tapWhenReady(branchSidebarToggle)
    }

    func refresh() {
        testCase.tapWhenReady(refreshButton)
    }
}

@MainActor
struct BrowserRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var urlField: XCUIElement { app.textFields[VibeArborAccessibilityID.Browser.urlField].firstMatch }
    var goReloadButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Browser.goReloadButton].firstMatch }
    var reloadButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Browser.reloadButton].firstMatch }
    var portsMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.portsMenu) }
    var lanToggleButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Browser.lanToggleButton].firstMatch }
    var lanWarningBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.lanWarningBanner) }
    var devToolsToggleButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Browser.devToolsToggleButton].firstMatch }
    var jsEvalField: XCUIElement { app.textFields[VibeArborAccessibilityID.Browser.jsEvalField].firstMatch }
    var jsEvalRunButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Browser.jsEvalRunButton].firstMatch }
    var consoleOutput: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.consoleOutput) }
    var networkList: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.networkList) }
    var viewportMenu: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.viewportMenu) }
    var errorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Browser.errorBanner) }
    var webView: XCUIElement { app.webViews[VibeArborAccessibilityID.Browser.webView].firstMatch }

    func navigate(to urlString: String) {
        testCase.clearAndType(urlString, into: urlField, pressReturn: true)
    }

    func toggleDevTools() {
        testCase.tapWhenReady(devToolsToggleButton)
    }

    func selectDevToolsTab(_ name: String) {
        let byID = testCase.element(VibeArborAccessibilityID.Browser.devToolsTab(name: name))
        if byID.exists && byID.isHittable {
            byID.tap()
            return
        }
        let segmented = app.segmentedControls.buttons[name].firstMatch
        testCase.tapWhenReady(segmented)
    }

    func evalJS(_ code: String) {
        testCase.clearAndType(code, into: jsEvalField)
        testCase.tapWhenReady(jsEvalRunButton)
    }

    func assertStatsLoaded(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(urlField.waitForExistence(timeout: 20), "Expected /stats to open Browser pane", file: file, line: line)
        XCTAssertTrue(testCase.waitUntil(timeout: 15) {
            ((urlField.value as? String) ?? "").contains("127.0.0.1:")
        }, "Expected loopback stats server URL in Browser", file: file, line: line)
        let bannerText = errorBanner.exists
            ? errorBanner.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
            : ""
        XCTAssertFalse(errorBanner.exists, "Unexpected browser error banner when loading /stats: '\(bannerText)'", file: file, line: line)
        XCTAssertTrue(webView.waitForExistence(timeout: 15), "Expected Browser WKWebView for /stats", file: file, line: line)
        let statsContent = webView.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS[c] 'Overview' OR label CONTAINS[c] 'Models' OR label CONTAINS[c] 'Costs'")
        ).firstMatch
        XCTAssertTrue(
            statsContent.waitForExistence(timeout: 15),
            "Expected visible stats content inside WKWebView",
            file: file,
            line: line
        )
        let postBannerText = errorBanner.exists
            ? errorBanner.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
            : ""
        XCTAssertFalse(errorBanner.exists, "Unexpected browser error banner after /stats loaded: '\(postBannerText)'", file: file, line: line)
    }
}

@MainActor
struct TerminalRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var surfaceShell: XCUIElement { testCase.element(VibeArborAccessibilityID.Terminal.surfaceShell) }
    var surfaceOmp: XCUIElement { testCase.element(VibeArborAccessibilityID.Terminal.surfaceOmp) }
    var clearButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.clearButton].firstMatch }
    var restartOmpButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.restartOmpButton].firstMatch }
    var accessoryEsc: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryEsc].firstMatch }
    var accessoryTab: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryTab].firstMatch }
    var accessoryCtrl: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryCtrl].firstMatch }
    var accessoryCtrlC: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryCtrlC].firstMatch }
    var accessoryPaste: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryPaste].firstMatch }
    var accessoryOptionAsMeta: XCUIElement { app.buttons[VibeArborAccessibilityID.Terminal.accessoryOptionAsMeta].firstMatch }
    var cwdLabel: XCUIElement { app.staticTexts[VibeArborAccessibilityID.Terminal.cwdLabel].firstMatch }

    func currentText(on surface: XCUIElement) -> String {
        (surface.value as? String) ?? ""
    }

    func runCommand(_ command: String) {
        testCase.tapWhenReady(surfaceShell, timeout: 15)
        surfaceShell.typeText(command + "\n")
    }

    @discardableResult
    func waitForShellOutput(containing text: String, timeout: TimeInterval = 20) -> Bool {
        testCase.waitUntil(timeout: timeout) {
            currentText(on: surfaceShell).contains(text)
        }
    }

    func clear() {
        testCase.tapWhenReady(clearButton)
    }
}

@MainActor
struct OMPRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }
    var surface: XCUIElement { testCase.element(VibeArborAccessibilityID.Terminal.surfaceOmp) }

    func currentText() -> String {
        (surface.value as? String) ?? ""
    }

    @discardableResult
    func waitUntilReady(timeout: TimeInterval = 35) -> Bool {
        guard surface.waitForExistence(timeout: timeout) else { return false }
        return testCase.waitUntil(timeout: timeout) {
            let content = currentText()
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            guard !content.contains("Unable to start"), !content.contains("TUI exited") else {
                return false
            }
            return content.contains("╰─")
                || content.contains("context")
                || content.contains("tokens")
                || content.contains("❯")
                || content.contains("›")
                || content.contains(">")
                || content.contains("oh-my-pi")
                || content.contains("omp")
                || content.contains("demo-app")
                || content.contains("OpenRouter")
                || content.localizedCaseInsensitiveContains("glm")
                || content.contains("Ask")
                || content.contains("Type")
                || content.contains("╭")
        }
    }

    func sendInput(_ text: String) {
        testCase.tapWhenReady(surface, timeout: 15)
        surface.typeText(text + "\n")
    }

    @discardableResult
    func waitForContent(containing text: String, timeout: TimeInterval = 45) -> Bool {
        testCase.waitUntil(timeout: timeout) {
            currentText().contains(text)
        }
    }
}

@MainActor
struct SettingsRobot {
    let testCase: VibeArborUITestCase
    var app: XCUIApplication { testCase.app }

    var doneButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.doneButton].firstMatch }
    var appearancePicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.appearancePicker) }
    var keepAwakeToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Settings.keepAwakeToggle].firstMatch }
    var terminalFontSizeStepper: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.terminalFontSizeStepper) }
    var editorFontPicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.editorFontPicker) }
    var editorFontSizeStepper: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.editorFontSizeStepper) }
    var formatterPicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.formatterPicker) }
    var formatOnSaveToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Settings.formatOnSaveToggle].firstMatch }
    var resetCodeEditorButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.resetCodeEditorButton].firstMatch }
    var copilotEnabledToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Copilot.enabledToggle].firstMatch }
    var copilotSignInButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.signInButton].firstMatch }
    var inlineAIConfigureProvidersLink: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.signInButton) }
    var inlineAIProviderPicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.modelPicker) }
    var copilotCancelSignInButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.cancelSignInButton].firstMatch }
    var copilotUserCodeLabel: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.userCodeLabel) }
    var copilotCopyCodeButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.copyCodeButton].firstMatch }
    var copilotOpenGitHubButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.openGitHubButton].firstMatch }
    var copilotStatusBadge: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.statusBadge) }
    var copilotPlanBadge: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.planBadge) }
    var copilotTestConnectionButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.testConnectionButton].firstMatch }
    var copilotSignOutButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.signOutButton].firstMatch }
    var copilotAdvancedDisclosure: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.advancedDisclosure) }
    var copilotCustomModelField: XCUIElement { app.textFields[VibeArborAccessibilityID.Copilot.customModelField].firstMatch }
    var copilotClearModelOverrideButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Copilot.clearModelOverrideButton].firstMatch }
    var copilotDiscoveredModelsDisclosure: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.discoveredModelsDisclosure) }
    var copilotDiscoveredModelsSearchField: XCUIElement { app.textFields[VibeArborAccessibilityID.Copilot.discoveredModelsSearchField].firstMatch }
    var copilotStatusBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.statusBanner) }
    var copilotErrorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.Copilot.errorBanner) }
    var aiConsentSheet: XCUIElement { testCase.element(VibeArborAccessibilityID.AIConsent.sheet) }
    var aiConsentAllowButton: XCUIElement { app.buttons[VibeArborAccessibilityID.AIConsent.allowButton].firstMatch }
    var aiConsentCancelButton: XCUIElement { app.buttons[VibeArborAccessibilityID.AIConsent.cancelButton].firstMatch }
    var terminalOptionAsMetaToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Settings.terminalOptionAsMetaToggle].firstMatch }
    var resetGeneralButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.resetGeneralButton].firstMatch }
    var gitUserNameField: XCUIElement { app.textFields[VibeArborAccessibilityID.Settings.gitUserNameField].firstMatch }
    var gitUserEmailField: XCUIElement { app.textFields[VibeArborAccessibilityID.Settings.gitUserEmailField].firstMatch }
    var gitSaveIdentityButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.gitSaveIdentityButton].firstMatch }
    var rtkToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Settings.rtkToggle].firstMatch }
    var statuslineToggle: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.statuslineToggle) }
    var thinkingBlocksToggle: XCUIElement { app.switches[VibeArborAccessibilityID.Settings.thinkingBlocksToggle].firstMatch }
    var llmProvidersLink: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.llmProvidersLink) }
    var mcpServersLink: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.mcpServersLink) }
    var approvalModePicker: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.approvalModePicker) }
    var approvalModeLaunchCommand: XCUIElement { testCase.element(VibeArborAccessibilityID.Settings.approvalModeLaunchCommand) }
    var purgeBunCacheButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.purgeBunCacheButton].firstMatch }
    var purgePGliteButton: XCUIElement { app.buttons[VibeArborAccessibilityID.Settings.purgePGliteButton].firstMatch }

    // LLM Providers
    var providerTypePicker: XCUIElement { testCase.element(VibeArborAccessibilityID.LLMProviders.providerTypePicker) }
    var providerDisplayNameField: XCUIElement { app.textFields[VibeArborAccessibilityID.LLMProviders.displayNameField].firstMatch }
    var providerAPIKeyField: XCUIElement { app.secureTextFields[VibeArborAccessibilityID.LLMProviders.apiKeyField].firstMatch }
    var providerAdvancedDisclosure: XCUIElement { testCase.element(VibeArborAccessibilityID.LLMProviders.advancedDisclosure) }
    var providerDefaultModelField: XCUIElement { app.textFields[VibeArborAccessibilityID.LLMProviders.defaultModelField].firstMatch }
    var providerSaveButton: XCUIElement { app.buttons[VibeArborAccessibilityID.LLMProviders.saveButton].firstMatch }
    var providerStatusBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.LLMProviders.statusBanner) }
    var providerErrorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.LLMProviders.errorBanner) }

    func providerTestButton(_ name: String) -> XCUIElement {
        app.buttons[VibeArborAccessibilityID.LLMProviders.providerTestButton(name: name)].firstMatch
    }

    // MCP Servers
    var mcpNameField: XCUIElement { app.textFields[VibeArborAccessibilityID.MCPServers.nameField].firstMatch }
    var mcpURLField: XCUIElement { app.textFields[VibeArborAccessibilityID.MCPServers.urlField].firstMatch }
    var mcpSaveButton: XCUIElement { app.buttons[VibeArborAccessibilityID.MCPServers.saveButton].firstMatch }
    var mcpErrorBanner: XCUIElement { testCase.element(VibeArborAccessibilityID.MCPServers.errorBanner) }

    func categoryRow(_ id: String) -> XCUIElement {
        testCase.element(VibeArborAccessibilityID.Settings.categoryRow(id: id))
    }

    func selectCategory(_ id: String) {
        testCase.tapWhenReady(categoryRow(id))
    }

    func closeSettings() {
        testCase.tapWhenReady(doneButton)
    }

    func scrollTo(_ element: XCUIElement, maxSwipes: Int = 5) {
        if element.exists && element.isHittable { return }
        let collectionViews = app.collectionViews.allElementsBoundByIndex
        let detailContainer = collectionViews.first {
            $0.label != "Sidebar" && $0.identifier != "Sidebar" && $0.frame.width > 400
        } ?? collectionViews.first {
            $0.label != "Sidebar" && $0.identifier != "Sidebar"
        } ?? app.collectionViews.firstMatch
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return }
            if !doneButton.exists { return }
            if detailContainer.exists {
                detailContainer.swipeUp()
            } else {
                app.swipeUp()
            }
        }
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return }
            if !doneButton.exists { return }
            if detailContainer.exists {
                let start = detailContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.35))
                let end = detailContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.70))
                start.press(forDuration: 0.05, thenDragTo: end)
            } else {
                break
            }
        }
    }
}
