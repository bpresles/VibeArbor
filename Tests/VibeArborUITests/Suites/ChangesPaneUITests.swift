import VibeArborContracts
import XCTest

@MainActor
final class ChangesPaneUITests: VibeArborUITestCase {
    func testModifyUntrackedDiscardFilterStageCommitAndPush() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)
        let changes = ChangesRobot(testCase: self)

        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")
        appendText("\n// UITEST_CHANGE_LINE", into: editor.textView)
        editor.save()
        XCTAssertTrue(waitUntil(timeout: 8) { !editor.saveButton.isEnabled })

        editor.createNewFile("scratch.txt")
        XCTAssertTrue(editor.tab("scratch.txt").waitForExistence(timeout: 8))
        appendText("temporary untracked line\n", into: editor.textView)
        editor.save()
        XCTAssertTrue(waitUntil(timeout: 8) { !editor.saveButton.isEnabled })

        XCTAssertTrue(waitUntil(timeout: 10) {
            sidebar.changesCounterButton.exists && !sidebar.changesCounterButton.label.contains("0 additions")
        }, "Sidebar Changes counter did not update")

        sidebar.openChanges()
        XCTAssertTrue(changes.diffCard("src/App.tsx").waitForExistence(timeout: 10))
        XCTAssertTrue(changes.diffCard("scratch.txt").waitForExistence(timeout: 10))

        XCTAssertTrue(changes.collapseAllButton.waitForExistence(timeout: 6))
        XCTAssertTrue(changes.collapseAllButton.isEnabled, "Expected Collapse All button enabled when diffs are expanded")
        tapWhenReady(changes.collapseAllButton)
        XCTAssertTrue(changes.expandAllButton.waitForExistence(timeout: 6))
        XCTAssertTrue(changes.expandAllButton.isEnabled, "Expected Expand All button enabled after collapsing diffs")
        tapWhenReady(changes.expandAllButton)

        let appRow = changes.fileRow("src/App.tsx")
        tapWhenReady(appRow, timeout: 8)
        XCTAssertTrue(changes.diffCard("src/App.tsx").waitForExistence(timeout: 6))
        XCTAssertTrue(waitUntil(timeout: 6) { !changes.diffCard("scratch.txt").exists })

        let allFilesRow = element(VibeArborAccessibilityID.Changes.allFilesButton)
        tapWhenReady(allFilesRow, timeout: 8)
        XCTAssertTrue(changes.diffCard("scratch.txt").waitForExistence(timeout: 6))

        changes.discardFile("scratch.txt")
        XCTAssertTrue(waitUntil(timeout: 10) { !changes.diffCard("scratch.txt").exists })

        changes.stageAll()
        XCTAssertTrue(changes.statusBanner.waitForExistence(timeout: 10))

        changes.commit(message: "feat: ui test commit")
        XCTAssertTrue(changes.emptyState.waitForExistence(timeout: 12), "Expected clean working tree after commit")

        changes.push()
        XCTAssertTrue(waitUntil(timeout: 12) {
            changes.statusBanner.exists && !changes.errorBanner.exists
        }, "Expected push to local bare origin remote to succeed")
    }
}
