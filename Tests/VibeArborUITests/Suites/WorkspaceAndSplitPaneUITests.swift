import VibeArborContracts
import XCTest

@MainActor
final class WorkspaceAndSplitPaneUITests: VibeArborUITestCase {
    func testAutoOpensDemoAppWithEmptyLauncherAndOpensChosenPane() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let omp = OMPRobot(testCase: self)

        XCTAssertTrue(sidebar.repoRow("demo-app").exists)
        XCTAssertTrue(sidebar.worktreeRow("Main (main)").waitForExistence(timeout: 10))
        XCTAssertTrue(splitPane.emptyLauncher(inSidebar: false).waitForExistence(timeout: 10))
        XCTAssertFalse(splitPane.tabButton("Oh My Pi").exists)

        for kind: PaneKind in [.omp, .terminal, .browser, .editor, .changes, .gitHistory] {
            XCTAssertTrue(
                splitPane.emptyLauncherOption(kind, inSidebar: false).waitForExistence(timeout: 6),
                "Expected main empty launcher option for \(kind.rawValue)"
            )
        }

        splitPane.openFromEmptyLauncher(.omp)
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

        XCTAssertTrue(splitPane.emptyLauncher(inSidebar: false).waitForExistence(timeout: 10))
        XCTAssertFalse(splitPane.tabButton("Oh My Pi").exists)
        XCTAssertTrue(waitUntil(timeout: 8) { !splitPane.closeRightSidebar.exists })

        tapWhenReady(splitPane.toggleRightSidebarButton)
        XCTAssertTrue(waitUntilHittable(splitPane.closeRightSidebar, timeout: 8))
        XCTAssertTrue(splitPane.emptyLauncher(inSidebar: true).waitForExistence(timeout: 8))
        XCTAssertTrue(splitPane.emptyLauncherOption(.changes, inSidebar: true).waitForExistence(timeout: 6))

        splitPane.openFromEmptyLauncher(.changes, inSidebar: true)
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

        splitPane.openFromEmptyLauncher(.omp)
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

    func testMoveSidebarEditorAndChangesTabsToCenterPreservesDirtyEditsAndFocus() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)
        let changes = ChangesRobot(testCase: self)
        let omp = OMPRobot(testCase: self)

        splitPane.openFromEmptyLauncher(.omp)
        XCTAssertTrue(omp.surface.waitForExistence(timeout: 15))

        // Open Code Editor in right sidebar, open src/App.tsx, and make an unsaved edit.
        splitPane.openRightSidebarEditor()
        XCTAssertTrue(splitPane.closeRightSidebar.waitForExistence(timeout: 8))
        editor.openFile("src/App.tsx")
        XCTAssertTrue(waitUntil(timeout: 8) {
            ((editor.textView.value as? String) ?? "").contains("VibeArbor M8 Smoke")
        })

        appendText("\n// UNSAVED_PHASE5B_EDIT", into: editor.textView)
        XCTAssertTrue(waitUntil(timeout: 8) {
            ((editor.textView.value as? String) ?? "").contains("UNSAVED_PHASE5B_EDIT")
        })
        XCTAssertTrue(editor.saveButton.isEnabled, "Expected Save button enabled for dirty unsaved buffer")
        dismissKeyboardIfVisible()

        // Move Code Editor from right sidebar to center via arrow.left button.
        tapWhenReady(splitPane.moveSidebarTabToCenter)

        // Empty right sidebar auto-closes; Code Editor is active in central workspace with dirty edit intact.
        XCTAssertTrue(waitUntil(timeout: 8) {
            !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable
        }, "Expected empty right sidebar to auto-close after moving its only tab to center")
        XCTAssertTrue(waitUntilHittable(editor.textView, timeout: 8), "Expected moved Code Editor to be active in center")
        let centralText = (editor.textView.value as? String) ?? ""
        XCTAssertTrue(
            centralText.contains("UNSAVED_PHASE5B_EDIT"),
            "Expected unsaved dirty edit preserved after moving tab to center, got: \(centralText)"
        )
        XCTAssertTrue(editor.saveButton.isEnabled, "Expected Save button to remain enabled after reparenting")

        // Open Changes in right sidebar, move it to center too, verify toolbar active state & Decision #5.
        splitPane.openRightSidebarChanges()
        XCTAssertTrue(changes.refreshButton.waitForExistence(timeout: 10))
        tapWhenReady(splitPane.moveSidebarTabToCenter)

        XCTAssertTrue(waitUntil(timeout: 8) {
            !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable
        }, "Expected right sidebar to auto-close after moving Changes tab to center")
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8))
        XCTAssertTrue(
            waitUntil(timeout: 6) { splitPane.quickOpenChanges.isSelected },
            "Expected Changes toolbar icon to remain active while central Changes tab is focused"
        )

        // Switch to Oh My Pi, then re-click Changes -> focuses existing central Changes tab without opening sidebar.
        splitPane.selectTab("Oh My Pi")
        XCTAssertTrue(waitUntilHittable(omp.surface, timeout: 8))
        XCTAssertTrue(waitUntil(timeout: 6) { !splitPane.quickOpenChanges.isSelected })

        splitPane.openRightSidebarChanges()
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8))
        XCTAssertFalse(
            splitPane.closeRightSidebar.exists && splitPane.closeRightSidebar.isHittable,
            "Decision #5: re-clicking Changes should focus central tab without reopening right sidebar"
        )
        XCTAssertTrue(waitUntil(timeout: 6) { splitPane.quickOpenChanges.isSelected })

        // Select central Code Editor tab and move it back to the closed right sidebar via arrow.right button.
        splitPane.selectTab("Code Editor")
        XCTAssertTrue(waitUntilHittable(editor.textView, timeout: 8))
        XCTAssertTrue(splitPane.moveMainTabToSidebar.waitForExistence(timeout: 6))
        tapWhenReady(splitPane.moveMainTabToSidebar)

        XCTAssertTrue(
            waitUntilHittable(splitPane.closeRightSidebar, timeout: 8),
            "Expected moving central tab to sidebar to reopen closed right sidebar"
        )
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                splitPane.tabButton("Code Editor").frame.minX > splitPane.tabButton("Oh My Pi").frame.maxX
            },
            "Expected Code Editor tab to reside in right sidebar after clicking moveMainTabToSidebar"
        )
        XCTAssertTrue(waitUntilHittable(editor.textView, timeout: 8), "Expected moved Code Editor to remain active in sidebar")
        let sidebarText = (editor.textView.value as? String) ?? ""
        XCTAssertTrue(
            sidebarText.contains("UNSAVED_PHASE5B_EDIT"),
            "Expected unsaved dirty edit preserved after moving tab back to sidebar, got: \(sidebarText)"
        )
        XCTAssertTrue(editor.saveButton.isEnabled, "Expected Save button to remain enabled after moving tab to sidebar")
    }

    func testDragAndDropTabsWithinAndAcrossZones() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let changes = ChangesRobot(testCase: self)
        let gitHistory = GitHistoryRobot(testCase: self)
        let omp = OMPRobot(testCase: self)

        splitPane.openFromEmptyLauncher(.omp)
        XCTAssertTrue(omp.surface.waitForExistence(timeout: 15))

        // Open Changes and Git History in the right sidebar so we have 2 sidebar tabs.
        splitPane.openRightSidebarChanges()
        XCTAssertTrue(changes.refreshButton.waitForExistence(timeout: 10))
        splitPane.openRightSidebarGitHistory()
        XCTAssertTrue(gitHistory.commitList.waitForExistence(timeout: 10))

        XCTAssertTrue(splitPane.mainTabStripDropZone.waitForExistence(timeout: 8))
        XCTAssertTrue(splitPane.sidebarTabStripDropZone.waitForExistence(timeout: 8))

        let changesTab = splitPane.tabButton("Changes")
        let gitHistoryTab = splitPane.tabButton("Git History")
        let ompTab = splitPane.tabButton("Oh My Pi")
        XCTAssertTrue(changesTab.exists && gitHistoryTab.exists && ompTab.exists)

        // Reorder sidebar tabs: drag Git History onto the left half of Changes.
        let initialChangesX = changesTab.frame.minX
        let initialGitHistoryX = gitHistoryTab.frame.minX
        XCTAssertLessThan(initialChangesX, initialGitHistoryX)
        let changesLeftEdge = changesTab.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        gitHistoryTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 1.0, thenDragTo: changesLeftEdge, withVelocity: .slow, thenHoldForDuration: 0.2)

        XCTAssertTrue(waitUntil(timeout: 8) {
            splitPane.tabButton("Git History").frame.minX < splitPane.tabButton("Changes").frame.minX
        }, "Expected Git History tab to reorder before Changes tab")

        // Drag Changes from sidebar to central workspace trailing drop zone.
        splitPane.tabButton("Changes")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 1.0,
                thenDragTo: splitPane.mainTabStripDropZone.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8), "Expected Changes tab moved to center and focused")
        XCTAssertTrue(splitPane.closeRightSidebar.isHittable, "Expected right sidebar to stay open with Git History")

        // Reorder main tabs (main -> main): drag Changes onto the left half of Oh My Pi.
        XCTAssertLessThan(
            splitPane.tabButton("Oh My Pi").frame.minX,
            splitPane.tabButton("Changes").frame.minX
        )
        let ompLeftEdge = splitPane.tabButton("Oh My Pi").coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        splitPane.tabButton("Changes")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 1.0, thenDragTo: ompLeftEdge, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(waitUntil(timeout: 8) {
            splitPane.tabButton("Changes").frame.minX < splitPane.tabButton("Oh My Pi").frame.minX
        }, "Expected Changes tab to reorder before Oh My Pi in main tab strip")

        // Drag Changes back from central workspace to right sidebar trailing drop zone.
        splitPane.tabButton("Changes")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 1.0,
                thenDragTo: splitPane.sidebarTabStripDropZone.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        XCTAssertTrue(waitUntil(timeout: 8) {
            splitPane.tabButton("Changes").frame.minX > splitPane.tabButton("Git History").frame.minX
                && splitPane.tabButton("Changes").frame.minX > splitPane.tabButton("Oh My Pi").frame.maxX
        }, "Expected Changes tab moved back to right sidebar")

        // Move Changes to center again, collapse the right sidebar, then drop Changes onto the collapsed Toggle Right Sidebar button.
        tapWhenReady(splitPane.moveSidebarTabToCenter)
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8))
        tapWhenReady(splitPane.closeRightSidebar)
        XCTAssertTrue(waitUntil(timeout: 6) {
            !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable
        }, "Expected right sidebar to collapse before dropping onto Toggle Right Sidebar button")

        let toggleSidebarTarget = splitPane.toggleRightSidebarButton
        XCTAssertTrue(toggleSidebarTarget.waitForExistence(timeout: 6) && toggleSidebarTarget.isHittable)
        splitPane.tabButton("Changes")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 1.0,
                thenDragTo: toggleSidebarTarget.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )

        XCTAssertTrue(waitUntilHittable(splitPane.closeRightSidebar, timeout: 8), "Expected dropping tab on collapsed Toggle Right Sidebar button to open sidebar")
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8), "Expected dropped Changes tab active inside reopened sidebar")
        XCTAssertTrue(waitUntil(timeout: 8) {
            splitPane.tabButton("Changes").frame.minX > splitPane.tabButton("Oh My Pi").frame.maxX
        }, "Expected Changes tab to reside in right sidebar after dropping onto collapsed toggle button")

        // Move Changes and Git History to center to empty the right sidebar, reopen it, and drop Changes onto the empty launcher.
        tapWhenReady(splitPane.moveSidebarTabToCenter)
        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8))
        tapWhenReady(splitPane.moveSidebarTabToCenter)
        XCTAssertTrue(waitUntil(timeout: 8) {
            !splitPane.closeRightSidebar.exists || !splitPane.closeRightSidebar.isHittable
        }, "Expected empty right sidebar to auto-close after moving Git History to center")

        tapWhenReady(splitPane.toggleRightSidebarButton)
        XCTAssertTrue(waitUntilHittable(splitPane.closeRightSidebar, timeout: 8))
        let sidebarLauncher = splitPane.emptyLauncher(inSidebar: true)
        XCTAssertTrue(sidebarLauncher.waitForExistence(timeout: 8))

        splitPane.tabButton("Changes")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 1.0,
                thenDragTo: sidebarLauncher.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )

        XCTAssertTrue(waitUntilHittable(changes.refreshButton, timeout: 8), "Expected dropped Changes tab active inside empty sidebar launcher")
        XCTAssertTrue(waitUntil(timeout: 8) {
            splitPane.tabButton("Changes").frame.minX > splitPane.tabButton("Oh My Pi").frame.maxX
        }, "Expected Changes tab to reside in right sidebar after dropping onto empty launcher")
    }
}
