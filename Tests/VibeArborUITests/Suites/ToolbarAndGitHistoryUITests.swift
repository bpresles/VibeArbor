import VibeArborContracts
import XCTest

@MainActor
final class ToolbarAndGitHistoryUITests: VibeArborUITestCase {
    func testToolbarSwapGitHistoryPaneBranchSidebarDetailAndCentralFocus() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let gitHistory = GitHistoryRobot(testCase: self)

        // 1. Verify quickOpenEditor is gone and quickOpenGitHistory + quickOpenChanges + quickOpenBrowser exist.
        XCTAssertTrue(splitPane.quickOpenGitHistory.waitForExistence(timeout: 10))
        XCTAssertTrue(splitPane.quickOpenChanges.exists)
        XCTAssertTrue(splitPane.quickOpenBrowser.exists)
        XCTAssertFalse(app.buttons["splitPane.quickOpenEditor"].exists)

        // 2. Open Git History in right sidebar via toolbar quick-open button.
        splitPane.openRightSidebarGitHistory()
        XCTAssertTrue(splitPane.closeRightSidebar.waitForExistence(timeout: 8))
        XCTAssertTrue(gitHistory.commitList.waitForExistence(timeout: 12))
        XCTAssertFalse(gitHistory.errorBanner.exists)

        // Seeded demo-app initial commit should be visible.
        let initialCommitText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'Initial demo-app commit'")
        ).firstMatch
        XCTAssertTrue(initialCommitText.waitForExistence(timeout: 12), "Expected seeded demo-app commit in Git History")

        // 3. Branch tree sidebar must be hidden by default, and toggle open/closed.
        XCTAssertFalse(gitHistory.branchSidebar.exists, "Branch sidebar must be hidden by default")
        gitHistory.toggleBranchSidebar()
        XCTAssertTrue(gitHistory.branchSidebar.waitForExistence(timeout: 6), "Expected branch sidebar to open")
        XCTAssertTrue(
            gitHistory.branchTreeRow("group:local").waitForExistence(timeout: 6),
            "Expected Local branch group in branch sidebar"
        )
        gitHistory.toggleBranchSidebar()
        XCTAssertTrue(waitUntil(timeout: 6) { !gitHistory.branchSidebar.exists })

        // 4. Tap the commit row to inspect detail panel + read-only DiffFileCard (no Discard button).
        tapWhenReady(initialCommitText)
        XCTAssertTrue(gitHistory.detailPanel.waitForExistence(timeout: 8))
        XCTAssertTrue(gitHistory.copySHAButton.waitForExistence(timeout: 6))

        let packageDiffCard = element(VibeArborAccessibilityID.Changes.diffCard(path: "package.json"))
        XCTAssertTrue(packageDiffCard.waitForExistence(timeout: 10), "Expected package.json diff card in commit detail")
        XCTAssertFalse(
            app.buttons[VibeArborAccessibilityID.Changes.discardButton(path: "package.json")].exists,
            "Commit detail DiffFileCard must be read-only without Discard button"
        )

        tapWhenReady(gitHistory.detailCloseButton)
        XCTAssertTrue(waitUntil(timeout: 6) { !gitHistory.detailPanel.exists })

        // 5. Verify scope menu and search field filtering.
        XCTAssertTrue(gitHistory.scopeMenu.exists)
        tapWhenReady(gitHistory.scopeMenu)
        let currentBranchOption = app.buttons["Current Branch"].firstMatch
        XCTAssertTrue(currentBranchOption.waitForExistence(timeout: 6))
        tapWhenReady(currentBranchOption)
        XCTAssertTrue(initialCommitText.waitForExistence(timeout: 10))

        XCTAssertTrue(gitHistory.searchField.waitForExistence(timeout: 6))
        clearAndType("NOMATCH_QUERY_XYZ", into: gitHistory.searchField)
        XCTAssertTrue(gitHistory.emptyState.waitForExistence(timeout: 6))

        clearAndType("", into: gitHistory.searchField)
        let clearSearchBtn = app.buttons["Clear Commit Search"].firstMatch
        if clearSearchBtn.exists && clearSearchBtn.isHittable {
            clearSearchBtn.tap()
        }
        XCTAssertTrue(initialCommitText.waitForExistence(timeout: 8))

        // 6. Verify + menu exposes Code Editor (replaced toolbar button) and Git History in central workspace (Decision #5).
        splitPane.openRightSidebarEditor()
        let editor = EditorRobot(testCase: self)
        XCTAssertTrue(editor.fileTreeToggle.waitForExistence(timeout: 8))

        // Close right sidebar, open Git History in a central workspace tab via + New Main Tab,
        // switch back to Oh My Pi, then click quickOpenGitHistory -> should focus central Git History tab without reopening sidebar.
        tapWhenReady(splitPane.closeRightSidebar)
        if !waitUntil(timeout: 4, condition: { !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable }),
           splitPane.closeRightSidebar.exists && splitPane.closeRightSidebar.isHittable
        {
            tapWhenReady(splitPane.closeRightSidebar)
        }
        XCTAssertTrue(waitUntil(timeout: 6) { !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable })

        splitPane.openFromEmptyLauncher(.omp)
        XCTAssertTrue(splitPane.tabButton("Oh My Pi").waitForExistence(timeout: 8))

        let newMainTabMenu = app.buttons["New Main Tab"].firstMatch
        tapWhenReady(newMainTabMenu)
        let gitHistoryMenuItem = app.buttons.matching(
            NSPredicate(
                format: "label == 'Git History' AND identifier != %@ AND identifier != %@",
                VibeArborAccessibilityID.SplitPane.quickOpenGitHistory,
                VibeArborAccessibilityID.SplitPane.tabButton(title: "Git History")
            )
        ).firstMatch
        tapWhenReady(gitHistoryMenuItem, timeout: 6)
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                app.buttons.matching(identifier: VibeArborAccessibilityID.GitHistory.branchSidebarToggle)
                    .allElementsBoundByIndex
                    .contains(where: \.isHittable)
            },
            "Expected central Git History pane to become visible"
        )

        splitPane.selectTab("Oh My Pi")
        XCTAssertTrue(waitUntilHittable(OMPRobot(testCase: self).surface, timeout: 8))

        splitPane.openRightSidebarGitHistory()
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                app.buttons.matching(identifier: VibeArborAccessibilityID.GitHistory.branchSidebarToggle)
                    .allElementsBoundByIndex
                    .contains(where: \.isHittable)
            },
            "Decision #5: clicking Git History should focus central Git History tab"
        )
        XCTAssertFalse(
            splitPane.closeRightSidebar.exists && splitPane.closeRightSidebar.isHittable,
            "Decision #5: clicking Git History should focus central tab without opening right sidebar"
        )
    }
}
