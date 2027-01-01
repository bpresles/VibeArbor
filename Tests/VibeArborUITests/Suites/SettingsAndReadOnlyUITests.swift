import VibeArborContracts
import XCTest

@MainActor
final class SettingsAndReadOnlyUITests: VibeArborUITestCase {
    func testSettingsGeneralAndGit() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let settings = SettingsRobot(testCase: self)

        sidebar.openSettings()
        XCTAssertTrue(settings.doneButton.waitForExistence(timeout: 10))

        // General & Appearance
        settings.selectCategory("general")
        XCTAssertTrue(settings.appearancePicker.waitForExistence(timeout: 8))
        let searchField = app.textFields[VibeArborAccessibilityID.Settings.searchField].firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 6), "Expected Search Settings field in Settings sidebar")
        clearAndType("Format", into: searchField)
        XCTAssertTrue(settings.categoryRow("codeEditor").exists)
        XCTAssertTrue(waitUntil(timeout: 4) { !settings.categoryRow("general").exists })
        let clearSearchBtn = app.buttons["Clear Search"].firstMatch
        XCTAssertTrue(clearSearchBtn.waitForExistence(timeout: 4), "Expected Clear Search button in Settings search bar")
        tapWhenReady(clearSearchBtn)
        dismissKeyboardIfVisible()
        XCTAssertTrue(settings.categoryRow("general").waitForExistence(timeout: 5))
        XCTAssertTrue(settings.categoryRow("gitAndForges").waitForExistence(timeout: 5))
        settings.selectCategory("general")
        XCTAssertTrue(settings.appearancePicker.waitForExistence(timeout: 6))

        let lightBtn = app.buttons["Light"].firstMatch
        tapWhenReady(lightBtn, timeout: 6)
        let darkBtn = app.buttons["Dark"].firstMatch
        tapWhenReady(darkBtn, timeout: 6)
        settings.scrollTo(settings.terminalOptionAsMetaToggle)
        XCTAssertTrue(settings.terminalOptionAsMetaToggle.waitForExistence(timeout: 6), "Expected Use Option Key as Meta toggle")
        XCTAssertEqual(settings.terminalOptionAsMetaToggle.value as? String, "0", "Option-as-Meta must default to OFF")
        settings.scrollTo(settings.resetGeneralButton)
        tapWhenReady(settings.resetGeneralButton)

        // Code Editor
        settings.selectCategory("codeEditor")
        XCTAssertTrue(settings.editorFontPicker.waitForExistence(timeout: 8), "Expected Editor Font picker")
        XCTAssertTrue(settings.editorFontSizeStepper.waitForExistence(timeout: 6), "Expected Editor Font Size stepper")
        settings.scrollTo(settings.formatterPicker)
        XCTAssertTrue(settings.formatterPicker.waitForExistence(timeout: 6), "Expected Formatter picker")
        settings.scrollTo(settings.formatOnSaveToggle)
        XCTAssertTrue(settings.formatOnSaveToggle.waitForExistence(timeout: 6), "Expected Format on Save toggle")
        settings.formatOnSaveToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(waitUntil(timeout: 5) {
            (settings.formatOnSaveToggle.value as? String) == "1"
        }, "Expected Format on Save toggle to flip on")
        settings.scrollTo(settings.copilotEnabledToggle)
        XCTAssertTrue(settings.copilotEnabledToggle.waitForExistence(timeout: 6), "Expected Inline AI enabled toggle")
        XCTAssertEqual(settings.copilotEnabledToggle.value as? String, "0", "Inline AI must default to OFF")
        settings.scrollTo(settings.inlineAIConfigureProvidersLink)
        XCTAssertTrue(settings.inlineAIConfigureProvidersLink.waitForExistence(timeout: 6), "Expected Configure AI Providers link when no providers exist")
        settings.scrollTo(settings.resetCodeEditorButton)
        XCTAssertTrue(settings.resetCodeEditorButton.waitForExistence(timeout: 6), "Expected Reset Code Editor Settings button")
        tapWhenReady(settings.resetCodeEditorButton)
        settings.scrollTo(settings.formatOnSaveToggle)
        XCTAssertTrue(waitUntil(timeout: 5) {
            (settings.formatOnSaveToggle.value as? String) == "0"
        }, "Expected Format on Save toggle to reset off")

        // Git & Forges
        settings.selectCategory("gitAndForges")
        XCTAssertTrue(settings.gitUserNameField.waitForExistence(timeout: 8))
        clearAndType("UI Test Author", into: settings.gitUserNameField)
        clearAndType("uitest@vibearbor.dev", into: settings.gitUserEmailField)
        tapWhenReady(settings.gitSaveIdentityButton)

        settings.closeSettings()
    }

    func testCodeEditorDiscoveredModelsDisclosureStartsCollapsedAndExpandsCleanly() {
        launchApp(extraArgs: ["--ui-testing-mock-copilot"])
        let sidebar = SidebarRobot(testCase: self)
        let settings = SettingsRobot(testCase: self)

        sidebar.openSettings()
        XCTAssertTrue(settings.doneButton.waitForExistence(timeout: 10))
        settings.selectCategory("codeEditor")
        XCTAssertTrue(settings.copilotEnabledToggle.waitForExistence(timeout: 8))

        settings.scrollTo(settings.copilotAdvancedDisclosure)
        XCTAssertTrue(settings.copilotAdvancedDisclosure.waitForExistence(timeout: 6), "Expected Advanced disclosure in Code Editor settings")
        tapWhenReady(settings.copilotAdvancedDisclosure)
        settings.scrollTo(settings.copilotCustomModelField)
        if !settings.copilotCustomModelField.waitForExistence(timeout: 3) {
            settings.copilotAdvancedDisclosure.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            settings.scrollTo(settings.copilotCustomModelField)
        }
        XCTAssertTrue(settings.copilotCustomModelField.waitForExistence(timeout: 6), "Expected Model Override field")
        XCTAssertFalse(settings.copilotClearModelOverrideButton.exists, "Clear override button should be hidden when override is empty")

        settings.scrollTo(settings.copilotDiscoveredModelsDisclosure)
        XCTAssertTrue(settings.copilotDiscoveredModelsDisclosure.waitForExistence(timeout: 6), "Expected Discovered Models disclosure")

        let emptyCatalogCaption = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'No cached models discovered for Mock OpenAI yet'")
        ).firstMatch
        XCTAssertFalse(settings.copilotDiscoveredModelsSearchField.exists, "Discovered Models disclosure must start collapsed")
        XCTAssertFalse(emptyCatalogCaption.exists, "Discovered Models disclosure must start collapsed")

        tapWhenReady(settings.copilotDiscoveredModelsDisclosure)
        settings.scrollTo(emptyCatalogCaption)
        if !emptyCatalogCaption.waitForExistence(timeout: 3) {
            settings.copilotDiscoveredModelsDisclosure.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            settings.scrollTo(emptyCatalogCaption)
        }
        XCTAssertTrue(emptyCatalogCaption.waitForExistence(timeout: 6), "Expected empty catalog caption after expanding Discovered Models")

        settings.scrollTo(settings.copilotCustomModelField)
        clearAndType("gpt-4.1-mini", into: settings.copilotCustomModelField)
        dismissKeyboardIfVisible()
        XCTAssertTrue(settings.copilotClearModelOverrideButton.waitForExistence(timeout: 6), "Expected Clear Model Override button when override is non-empty")
        tapWhenReady(settings.copilotClearModelOverrideButton)
        XCTAssertTrue(waitUntil(timeout: 5) {
            !settings.copilotClearModelOverrideButton.exists
        }, "Expected Clear Model Override button to disappear after clearing override")

        settings.closeSettings()
    }

    func testSettingsOmpMcpAndRuntime() {
        launchApp()
        let sidebar = SidebarRobot(testCase: self)
        let settings = SettingsRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let terminal = TerminalRobot(testCase: self)

        sidebar.openSettings()
        XCTAssertTrue(settings.doneButton.waitForExistence(timeout: 10))

        // Oh My Pi (RTK, TUI toggles, MCP servers)
        settings.selectCategory("ohMyPi")
        settings.scrollTo(settings.rtkToggle)
        XCTAssertTrue(settings.rtkToggle.waitForExistence(timeout: 8))
        let rtkSwitch = app.switches[VibeArborAccessibilityID.Settings.rtkToggle].firstMatch
        let toggleTarget = rtkSwitch.exists ? rtkSwitch : settings.rtkToggle
        if (toggleTarget.value as? String) != "0" {
            toggleTarget.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            if (toggleTarget.value as? String) != "0" {
                tapWhenReady(toggleTarget)
            }
        }
        XCTAssertTrue(waitUntil(timeout: 5) {
            (toggleTarget.value as? String) == "0"
        }, "Expected RTK toggle to flip off, value was: \(String(describing: toggleTarget.value))")

        settings.scrollTo(settings.statuslineToggle)
        XCTAssertTrue(settings.statuslineToggle.exists)
        settings.scrollTo(settings.thinkingBlocksToggle)
        XCTAssertTrue(settings.thinkingBlocksToggle.exists)

        // Default Launch & Approval Mode: verify default `write`, switch to `Yolo`, confirm launch command updates
        settings.scrollTo(settings.approvalModePicker)
        XCTAssertTrue(settings.approvalModePicker.waitForExistence(timeout: 8))
        settings.scrollTo(settings.approvalModeLaunchCommand)
        XCTAssertTrue(settings.approvalModeLaunchCommand.waitForExistence(timeout: 6))
        XCTAssertTrue(
            settings.approvalModeLaunchCommand.label.contains("omp --approval-mode write"),
            "Expected default launch command 'omp --approval-mode write', got: \(settings.approvalModeLaunchCommand.label)"
        )
        tapWhenReady(settings.approvalModePicker)
        let yoloOption = app.buttons["Yolo"].firstMatch
        tapWhenReady(yoloOption, timeout: 6)
        settings.scrollTo(settings.approvalModeLaunchCommand)
        XCTAssertTrue(waitUntil(timeout: 6) {
            settings.approvalModeLaunchCommand.exists && settings.approvalModeLaunchCommand.label.contains("omp --yolo")
        }, "Expected launch command to update to 'omp --yolo', got: \(settings.approvalModeLaunchCommand.exists ? settings.approvalModeLaunchCommand.label : "<not found>")")

        // MCP Servers: verify invalid scheme rejected & valid HTTP server saved
        settings.scrollTo(settings.mcpServersLink)
        tapWhenReady(settings.mcpServersLink)
        XCTAssertTrue(settings.mcpNameField.waitForExistence(timeout: 8))
        clearAndType("BadStdio", into: settings.mcpNameField)
        clearAndType("stdio://local-server", into: settings.mcpURLField, pressReturn: true)
        dismissKeyboardIfVisible()
        settings.scrollTo(settings.mcpSaveButton)
        tapWhenReady(settings.mcpSaveButton)
        settings.scrollTo(settings.mcpErrorBanner)
        XCTAssertTrue(settings.mcpErrorBanner.waitForExistence(timeout: 6), "Expected stdio:// MCP server to be rejected")

        settings.scrollTo(settings.mcpNameField)
        clearAndType("Context7", into: settings.mcpNameField)
        clearAndType("https://mcp.example.com/mcp", into: settings.mcpURLField, pressReturn: true)
        dismissKeyboardIfVisible()
        settings.scrollTo(settings.mcpSaveButton)
        tapWhenReady(settings.mcpSaveButton)
        let context7Row = element(VibeArborAccessibilityID.MCPServers.serverRow(name: "Context7"))
        settings.scrollTo(context7Row)
        XCTAssertTrue(context7Row.waitForExistence(timeout: 8))

        // Runtime & Network
        settings.selectCategory("runtimeAndNetwork")
        settings.scrollTo(settings.purgeBunCacheButton)
        XCTAssertTrue(settings.purgeBunCacheButton.waitForExistence(timeout: 8))
        tapWhenReady(settings.purgeBunCacheButton)
        let purgeConfirm = app.buttons["Purge Cache"].firstMatch
        XCTAssertTrue(purgeConfirm.waitForExistence(timeout: 6), "Expected Purge Cache confirmation button")
        purgeConfirm.tap()

        settings.closeSettings()

        // Confirm RTK toggle state reflected in terminal `rtk status`
        splitPane.openFromEmptyLauncher(.terminal)
        XCTAssertTrue(terminal.surfaceShell.waitForExistence(timeout: 15))
        terminal.runCommand("rtk status")
        XCTAssertTrue(waitUntil(timeout: 15) {
            let output = terminal.currentText(on: terminal.surfaceShell)
            return output.contains("RTK") && (
                output.localizedCaseInsensitiveContains("disabled")
                    || output.localizedCaseInsensitiveContains("off")
                    || output.localizedCaseInsensitiveContains("false")
                    || output.localizedCaseInsensitiveContains("inactive")
            )
        }, "Expected disabled RTK status in terminal, got: \(terminal.currentText(on: terminal.surfaceShell))")

        // Confirm `omp status` in Terminal reflects updated `approvalMode=yolo`
        terminal.runCommand("omp status")
        XCTAssertTrue(waitUntil(timeout: 15) {
            let output = terminal.currentText(on: terminal.surfaceShell)
            return output.contains("approvalMode=yolo")
        }, "Expected approvalMode=yolo in `omp status`, got: \(terminal.currentText(on: terminal.surfaceShell))")
    }

    func testReadOnlyModeLocksMutationsAndAllowsExportAndUpgrade() {
        launchApp(forceReadOnly: true)
        let splitPane = SplitPaneRobot(testCase: self)
        let changes = ChangesRobot(testCase: self)

        let banner = element(VibeArborAccessibilityID.ReadOnly.banner)
        let exportBtn = app.buttons[VibeArborAccessibilityID.ReadOnly.exportButton].firstMatch
        let upgradeBtn = app.buttons[VibeArborAccessibilityID.ReadOnly.upgradeButton].firstMatch

        XCTAssertTrue(banner.waitForExistence(timeout: 10), "Read-Only banner must appear")
        XCTAssertTrue(exportBtn.exists && exportBtn.isEnabled, "Export ZIP must stay enabled in Read-Only mode")
        XCTAssertTrue(upgradeBtn.exists && upgradeBtn.isEnabled, "Unlock Pro button must be accessible")

        // Terminal/OMP execution locked
        splitPane.openFromEmptyLauncher(.omp)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Read & Export Only'")).firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(element(VibeArborAccessibilityID.Terminal.surfaceOmp).isHittable)

        // Changes pane blocks mutations
        splitPane.openRightSidebarChanges()
        XCTAssertTrue(changes.refreshButton.waitForExistence(timeout: 10))
        XCTAssertFalse(changes.stageAllButton.isEnabled)
        XCTAssertFalse(changes.commitButton.isEnabled)
        XCTAssertFalse(changes.pushButton.isEnabled)

        // Upgrade opens Paywall sheet
        tapWhenReady(upgradeBtn)
        let continueReadOnlyBtn = element(VibeArborAccessibilityID.Paywall.continueReadOnlyButton)
        XCTAssertTrue(continueReadOnlyBtn.waitForExistence(timeout: 8), "Expected Paywall Continue in Read-Only button")
        let paywallScroll = app.scrollViews[VibeArborAccessibilityID.Paywall.scrollView].firstMatch
        for _ in 0..<4 {
            if continueReadOnlyBtn.isHittable { break }
            XCTAssertTrue(paywallScroll.exists, "Expected Paywall ScrollView when scrolling to dismiss button")
            paywallScroll.swipeUp()
        }
        tapWhenReady(continueReadOnlyBtn, timeout: 8)
        XCTAssertTrue(banner.waitForExistence(timeout: 6), "Expected Read-Only banner visible after dismissing Paywall")
    }
}
