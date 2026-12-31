import VibeArborContracts
import XCTest

@MainActor
final class WorkspaceAndSplitPaneUITests: VibeArborUITestCase {
    func testAutoOpensDemoAppWithOhMyPiTab() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let omp = OMPRobot(testCase: self)

        XCTAssertTrue(sidebar.repoRow("demo-app").exists)
        XCTAssertTrue(sidebar.worktreeRow("Main (main)").waitForExistence(timeout: 10))
        XCTAssertTrue(splitPane.tabButton("Oh My Pi").waitForExistence(timeout: 10))
        XCTAssertTrue(omp.surface.waitForExistence(timeout: 15))
    }

    func testCreateWorktreeAndLayoutIsolationAcrossWorktreeSwitches() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)

        XCTAssertTrue(sidebar.worktreeRow("Main (main)").waitForExistence(timeout: 10))
        splitPane.openRightSidebarEditor()
        let editor = EditorRobot(testCase: self)
        XCTAssertTrue(editor.fileTreeToggle.waitForExistence(timeout: 10))

        sidebar.createWorktree(worktreeName: "wt-alpha", branchName: "feat/wt-alpha")

        if !sidebar.worktreeRow("wt-alpha").isSelected {
            sidebar.selectWorktree("wt-alpha")
        }

        XCTAssertTrue(splitPane.tabButton("Oh My Pi").waitForExistence(timeout: 10))
        XCTAssertTrue(waitUntil(timeout: 8) { !splitPane.closeRightSidebar.exists })

        splitPane.openRightSidebarChanges()
        let changes = ChangesRobot(testCase: self)
        XCTAssertTrue(changes.refreshButton.waitForExistence(timeout: 10))

        sidebar.selectWorktree("Main (main)")
        XCTAssertTrue(editor.fileTreeToggle.waitForExistence(timeout: 10))
    }

    func testSplitMainPaneMaximizeAndCommandPalette() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let terminal = TerminalRobot(testCase: self)
        let omp = OMPRobot(testCase: self)

        XCTAssertTrue(omp.surface.waitForExistence(timeout: 15))
        splitPane.splitRight(kindLabel: "Terminal")
        XCTAssertTrue(terminal.surfaceShell.waitForExistence(timeout: 15))
        XCTAssertTrue(omp.surface.exists)

        tapWhenReady(splitPane.maximizeButton)
        XCTAssertTrue(splitPane.showLeftSidebarButton.waitForExistence(timeout: 8))
        XCTAssertFalse(sidebar.settingsButton.isHittable)

        tapWhenReady(splitPane.maximizeButton)
        XCTAssertTrue(sidebar.settingsButton.waitForExistence(timeout: 8))

        let commandPaletteBtn = app.buttons[VibeArborAccessibilityID.Sidebar.commandPaletteButton].firstMatch
        tapWhenReady(commandPaletteBtn)
        let paletteSearch = app.textFields[VibeArborAccessibilityID.CommandPalette.searchField].firstMatch
        XCTAssertTrue(paletteSearch.waitForExistence(timeout: 8))
        clearAndType("Browser", into: paletteSearch)
        let dismissBtn = app.buttons[VibeArborAccessibilityID.CommandPalette.dismissButton].firstMatch
        tapWhenReady(dismissBtn)
        XCTAssertTrue(waitUntil(timeout: 6) { !paletteSearch.exists })
    }
}
