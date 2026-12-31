import VibeArborContracts
import XCTest

@MainActor
final class BrowserPaneUITests: VibeArborUITestCase {
    func testDevServerHMRDevToolsInvalidURLAndLANToggle() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let terminal = TerminalRobot(testCase: self)
        let browser = BrowserRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        // Start dev server via Play menu -> "dev"
        splitPane.runPlayScript(label: "dev")
        XCTAssertTrue(terminal.surfaceShell.waitForExistence(timeout: 15))

        // Open Browser in right sidebar and navigate to the detected dev port (or wait for URL)
        splitPane.openRightSidebarBrowser()
        XCTAssertTrue(browser.urlField.waitForExistence(timeout: 10))

        // Wait for dev server port to become available via Ports menu
        let portReady = waitUntil(timeout: 25, pollInterval: 0.5) {
            let currentURL = (browser.urlField.value as? String) ?? ""
            if currentURL.contains("127.0.0.1:") && !currentURL.hasSuffix(":3000") {
                return true
            }
            if browser.portsMenu.exists && browser.portsMenu.isHittable {
                browser.portsMenu.tap()
                let portBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS ':'")).firstMatch
                if portBtn.waitForExistence(timeout: 2) {
                    portBtn.tap()
                    return true
                }
                // Dismiss menu if no port yet
                browser.urlField.tap()
            }
            return false
        }
        XCTAssertTrue(portReady, "Dev server did not expose a detected port")

        XCTAssertTrue(browser.webView.waitForExistence(timeout: 15))
        XCTAssertTrue(waitUntil(timeout: 20) {
            browser.webView.staticTexts["VibeArbor M8 Smoke"].exists
        }, "Initial React/Vite app text did not render in WKWebView")

        // Edit src/App.tsx in main split or right sidebar and verify HMR updates DOM
        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")
        editor.findAndReplaceAll(find: "VibeArbor M8 Smoke", replace: "VibeArbor HMR Updated")
        editor.save()
        XCTAssertTrue(waitUntil(timeout: 8) { !editor.saveButton.isEnabled })

        splitPane.openRightSidebarBrowser()
        XCTAssertTrue(waitUntil(timeout: 20) {
            browser.webView.staticTexts["VibeArbor HMR Updated"].exists
        }, "HMR did not update WKWebView DOM after saving src/App.tsx")

        // Mini-DevTools: JS Eval -> Console output, Network & Viewports tabs
        browser.toggleDevTools()
        XCTAssertTrue(browser.jsEvalField.waitForExistence(timeout: 8))
        browser.evalJS(#"console.log("UITEST_CONSOLE_OK")"#)
        XCTAssertTrue(waitUntil(timeout: 10) {
            browser.consoleOutput.staticTexts.matching(NSPredicate(format: "label CONTAINS 'UITEST_CONSOLE_OK'")).firstMatch.exists
        }, "JS eval console output did not appear")

        browser.selectDevToolsTab("Network")
        XCTAssertTrue(browser.networkList.waitForExistence(timeout: 6))

        browser.selectDevToolsTab("Viewports")
        XCTAssertTrue(browser.viewportMenu.waitForExistence(timeout: 6))

        // Security: invalid URL shows error banner
        browser.navigate(to: "file:///etc/passwd")
        XCTAssertTrue(browser.errorBanner.waitForExistence(timeout: 8), "Expected error banner for blocked file:// URL")

        // LAN toggle shows warning banner
        tapWhenReady(browser.lanToggleButton)
        XCTAssertTrue(browser.lanWarningBanner.waitForExistence(timeout: 6), "Expected LAN 0.0.0.0 warning banner")
    }
}
