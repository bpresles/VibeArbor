import VibeArborContracts
import XCTest

@MainActor
final class OMPDeterministicUITests: VibeArborUITestCase {
    func testOmpTuiHelpMockReplyMockToolAndStats() {
        launchApp(mockLLM: true)
        let omp = OMPRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let changes = ChangesRobot(testCase: self)
        let browser = BrowserRobot(testCase: self)

        splitPane.openFromEmptyLauncher(.omp)
        XCTAssertTrue(omp.waitUntilReady(timeout: 35), "OMP TUI did not become ready. Text: '\(omp.currentText())'")

        omp.sendInput("/help")
        XCTAssertTrue(
            omp.waitForContent(containing: "Commands: /help", timeout: 20),
            "Expected /help output in OMP TUI. Text: '\(omp.currentText())'"
        )

        omp.sendInput("Hello mock OMP")
        XCTAssertTrue(omp.waitForContent(containing: "UITEST_MOCK_REPLY_OK", timeout: 30), "Expected mock reply in OMP TUI. Text: '\(omp.currentText())'")

        omp.sendInput("Please execute UITEST_EDIT_FILE")
        XCTAssertTrue(omp.waitForContent(containing: "UITEST_MOCK_TOOL_DONE", timeout: 35), "Expected mock tool completion in OMP TUI. Text: '\(omp.currentText())'")

        splitPane.openRightSidebarChanges()
        XCTAssertTrue(changes.refreshButton.waitForExistence(timeout: 10))
        changes.refresh()
        XCTAssertTrue(changes.diffCard("omp-created.txt").waitForExistence(timeout: 15), "Expected omp-created.txt in Changes pane")

        omp.sendInput("/stats")
        browser.assertStatsLoaded()
    }
}
