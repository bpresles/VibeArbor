import VibeArborContracts
import XCTest

@MainActor
final class TerminalPaneUITests: VibeArborUITestCase {
    func testShellCommandsClearAndTabSessionPersistence() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let terminal = TerminalRobot(testCase: self)

        splitPane.splitRight(kindLabel: "Terminal")
        XCTAssertTrue(terminal.surfaceShell.waitForExistence(timeout: 15))
        XCTAssertTrue(terminal.accessoryOptionAsMeta.waitForExistence(timeout: 6), "Expected ⌥ Meta button in Terminal accessory bar")
        XCTAssertTrue(waitUntil(timeout: 10) {
            terminal.cwdLabel.label.contains("demo-app")
        }, "Expected terminal cwd label to show demo-app")

        terminal.runCommand("pwd")
        XCTAssertTrue(terminal.waitForShellOutput(containing: "demo-app"))

        terminal.runCommand("echo VIBEARBOR_TERM_OK")
        XCTAssertTrue(terminal.waitForShellOutput(containing: "VIBEARBOR_TERM_OK"))

        terminal.runCommand(#"rg "VibeArbor" src"#)
        XCTAssertTrue(terminal.waitForShellOutput(containing: "App.tsx"))

        terminal.runCommand("rtk status")
        XCTAssertTrue(terminal.waitForShellOutput(containing: "RTK"))

        terminal.runCommand("bun test")
        XCTAssertTrue(terminal.waitForShellOutput(containing: "2 pass", timeout: 25))
        XCTAssertTrue(terminal.waitForShellOutput(containing: "0 fail", timeout: 10))

        terminal.clear()
        XCTAssertTrue(waitUntil(timeout: 8) {
            !terminal.currentText(on: terminal.surfaceShell).contains("VIBEARBOR_TERM_OK")
        }, "Expected Clear Terminal to clear prior output")

        // Switch away to a new main tab and back to confirm shell session persists
        let newMainTabMenu = app.buttons["New Main Tab"].firstMatch
        tapWhenReady(newMainTabMenu)
        let editorMenuItem = app.buttons.matching(
            NSPredicate(format: "label == 'Code Editor' AND identifier != %@", VibeArborAccessibilityID.SplitPane.quickOpenEditor)
        ).firstMatch
        tapWhenReady(editorMenuItem, timeout: 6)
        splitPane.selectTab("Oh My Pi")
        XCTAssertTrue(terminal.surfaceShell.waitForExistence(timeout: 10))
        terminal.runCommand("echo STILL_ALIVE")
        XCTAssertTrue(terminal.waitForShellOutput(containing: "STILL_ALIVE"))
    }
}
