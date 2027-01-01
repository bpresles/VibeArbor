import VibeArborContracts
import XCTest

@MainActor
final class CodeEditorUITests: VibeArborUITestCase {
    func testFileTreeEditSaveAndPersistenceAcrossTabReopen() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")

        let initialText = (editor.textView.value as? String) ?? ""
        XCTAssertTrue(initialText.contains("VibeArbor M8 Smoke"), "Expected App.tsx content, got: \(initialText)")

        appendText("\n// UITEST_SAVED", into: editor.textView)
        editor.save()
        XCTAssertTrue(app.staticTexts["Saved App.tsx"].waitForExistence(timeout: 10), "Expected Saved App.tsx banner")

        editor.openFile("package.json")
        XCTAssertTrue(waitUntil(timeout: 8) {
            ((editor.textView.value as? String) ?? "").contains("\"demo-app\"")
        })

        let closeAppTab = app.buttons["Close App.tsx"].firstMatch
        tapWhenReady(closeAppTab, timeout: 6)

        editor.openFile("src/App.tsx")
        XCTAssertTrue(waitUntil(timeout: 10) {
            ((editor.textView.value as? String) ?? "").contains("UITEST_SAVED")
        }, "Expected UITEST_SAVED in reopened App.tsx, got: \((editor.textView.value as? String) ?? "")")
    }

    func testFindReplaceBrokenTSDiagnosticsAndBiomeFormat() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")

        editor.findAndReplaceAll(find: "VibeArbor M8 Smoke", replace: "VibeArbor UI Edited")
        XCTAssertTrue(waitUntil(timeout: 8) {
            ((editor.textView.value as? String) ?? "").contains("VibeArbor UI Edited")
        })
        editor.save()
        XCTAssertTrue(waitUntil(timeout: 8) { !editor.saveButton.isEnabled })

        editor.createNewFile("src/broken.ts")
        XCTAssertTrue(editor.tab("broken.ts").waitForExistence(timeout: 8))
        appendText("export const broken: number = (;\n", into: editor.textView)

        XCTAssertTrue(waitUntil(timeout: 12) {
            let label = editor.diagnosticsBadge.label
            return editor.diagnosticsPanel.exists || (!label.isEmpty && !label.hasPrefix("Diagnostics: 0 errors"))
        }, "Expected TypeScript diagnostics badge/panel for invalid syntax")

        dismissKeyboardIfVisible()
        if editor.findField.exists {
            tapWhenReady(editor.findToggleButton)
        }
        editor.openFile("src/unformatted.ts")
        XCTAssertTrue(editor.tab("unformatted.ts").waitForExistence(timeout: 8), "Expected unformatted.ts tab to open")
        XCTAssertTrue(waitUntil(timeout: 8) {
            ((editor.textView.value as? String) ?? "").contains("answer:number=42")
        }, "Expected unformatted.ts content to load, got: \((editor.textView.value as? String) ?? "")")
        editor.formatDocument()
        XCTAssertTrue(waitUntil(timeout: 10) {
            let text = (editor.textView.value as? String) ?? ""
            return text.contains("answer: number = 42")
        }, "Expected Biome formatter to format src/unformatted.ts")
    }

    func testSymbolOutlineStartsCollapsedExpandsFiltersAndNavigates() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")

        XCTAssertTrue(editor.symbolOutlineToggle.waitForExistence(timeout: 8), "Expected Symbol Outline toggle header")
        XCTAssertFalse(editor.symbolOutlineContainer.exists, "Symbol Outline should start collapsed by default")

        tapWhenReady(editor.symbolOutlineToggle)
        XCTAssertTrue(editor.symbolOutlineContainer.waitForExistence(timeout: 8), "Symbol Outline container did not expand")
        XCTAssertTrue(editor.symbolOutlineRow(name: "App", line: 3).waitForExistence(timeout: 8), "Expected App symbol at line 3")

        editor.createNewFile("src/outlineDemo.ts")
        XCTAssertTrue(editor.tab("outlineDemo.ts").waitForExistence(timeout: 8))
        let padding = String(repeating: "\n", count: 65)
        appendText(
            "export function alphaSymbol() { return 1; }\(padding)export function omegaSymbol() { return 2; }\n",
            into: editor.textView
        )
        dismissKeyboardIfVisible()

        let alphaRow = editor.symbolOutlineRow(name: "alphaSymbol", line: 1)
        let omegaRow = editor.symbolOutlineRow(name: "omegaSymbol", line: 66)
        XCTAssertTrue(alphaRow.waitForExistence(timeout: 8), "Expected alphaSymbol at line 1 in outline")
        XCTAssertTrue(omegaRow.waitForExistence(timeout: 8), "Expected omegaSymbol at line 66 in outline")

        clearAndType("omega", into: editor.symbolOutlineSearchField)
        XCTAssertTrue(waitUntil(timeout: 6) {
            !alphaRow.exists && omegaRow.exists
        }, "Expected outline search to filter out alphaSymbol and retain omegaSymbol")
        dismissKeyboardIfVisible()
        XCTAssertFalse(omegaRow.isSelected, "Expected omegaSymbol not to be active before tapping")

        tapWhenReady(omegaRow)
        XCTAssertTrue(editor.textView.exists, "Expected editor textView to remain healthy after symbol navigation")
        XCTAssertTrue(waitUntil(timeout: 6) { omegaRow.exists && omegaRow.isSelected }, "Expected omegaSymbol row to become selected after jump")
        let hideKeyboardButton = app.keyboards.buttons["Hide keyboard"].firstMatch
        XCTAssertFalse(hideKeyboardButton.exists && hideKeyboardButton.isHittable, "Expected outline jump not to raise the software keyboard")

        tapWhenReady(editor.symbolOutlineToggle)
        XCTAssertTrue(waitUntil(timeout: 6) { !editor.symbolOutlineContainer.exists }, "Expected Symbol Outline to collapse when toggled")
    }

    func testMediaViewerImagesSVGPDFAndBinaryFallback() {
        launchApp()
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        splitPane.openRightSidebarEditor()

        // 1. PNG image viewer
        editor.openFile("assets/sample.png", expectTextView: false)
        XCTAssertTrue(editor.mediaMetadataBar.waitForExistence(timeout: 8), "Expected media metadata bar for sample.png")
        XCTAssertTrue(editor.mediaQuickLookButton.waitForExistence(timeout: 8), "Expected Quick Look button for sample.png")
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                self.app.staticTexts["PNG"].exists && self.app.staticTexts["64 × 64"].exists
            },
            "Expected PNG badge and 64 × 64 dimensions in metadata bar"
        )
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Unable to read UTF-8'")).firstMatch.exists,
            "Did not expect raw UTF-8 error banner for sample.png"
        )
        XCTAssertFalse(editor.saveButton.isEnabled, "Save button should be disabled for image tab")
        XCTAssertFalse(editor.formatButton.isEnabled, "Format button should be disabled for image tab")
        XCTAssertFalse(editor.findToggleButton.isEnabled, "Find button should be disabled for image tab")

        XCTAssertTrue(editor.imageCheckerboardToggle.waitForExistence(timeout: 6), "Expected checkerboard toggle")
        tapWhenReady(editor.imageCheckerboardToggle)
        XCTAssertTrue(editor.imageCheckerboardToggle.isSelected, "Expected checkerboard toggle to become selected")

        // 2. SVG dual-mode viewer
        editor.openFile("assets/logo.svg", expectTextView: true)
        XCTAssertTrue(editor.svgViewModePicker.waitForExistence(timeout: 8), "Expected SVG view mode picker")
        let previewSegment = editor.svgViewModePicker.buttons["Preview"].firstMatch
        let splitSegment = editor.svgViewModePicker.buttons["Split"].firstMatch
        XCTAssertTrue(previewSegment.waitForExistence(timeout: 6), "Expected Preview segment in svgViewModePicker")
        tapWhenReady(previewSegment)
        XCTAssertTrue(editor.imageCheckerboardToggle.waitForExistence(timeout: 6), "Expected checkerboard toggle in SVG Preview")
        XCTAssertTrue(splitSegment.waitForExistence(timeout: 6), "Expected Split segment in svgViewModePicker")
        tapWhenReady(splitSegment)
        XCTAssertTrue(editor.textView.waitForExistence(timeout: 6), "Expected code editor textView in SVG Split mode")

        // 3. PDF viewer
        editor.openFile("assets/sample.pdf", expectTextView: false)
        XCTAssertTrue(editor.pdfPageCounter.waitForExistence(timeout: 8), "Expected PDF page counter badge")
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                editor.pdfPageCounter.label.contains("/ 2")
            },
            "Expected PDF page counter to show '/ 2', got: \(editor.pdfPageCounter.label)"
        )

        // 4. Binary fallback card
        editor.openFile("assets/sample.bin", expectTextView: false)
        XCTAssertTrue(editor.binaryFallbackCard.waitForExistence(timeout: 8), "Expected binary fallback card for sample.bin")
        XCTAssertTrue(editor.mediaQuickLookButton.waitForExistence(timeout: 8), "Expected Quick Look button for sample.bin")
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Unable to read UTF-8'")).firstMatch.exists,
            "Did not expect raw UTF-8 error banner for sample.bin"
        )

        // 5. Audio player (.wav) and switching back across media tabs
        editor.openFile("assets/sample.wav", expectTextView: false)
        XCTAssertTrue(editor.audioPlayPauseButton.waitForExistence(timeout: 8), "Expected audio play/pause button for sample.wav")
        XCTAssertTrue(editor.mediaMetadataBar.waitForExistence(timeout: 6), "Expected media metadata bar for sample.wav")
        XCTAssertFalse(editor.saveButton.isEnabled, "Save button should be disabled for audio tab")

        tapWhenReady(editor.tab("sample.png"), timeout: 6)
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                self.app.staticTexts["PNG"].exists && self.app.staticTexts["64 × 64"].exists
            },
            "Expected clean switch back from audio tab to image tab"
        )
    }

    func testBYOKInlineAIGhostTextAndSensitiveFileGuard() {
        launchApp(extraArgs: ["--ui-testing-mock-copilot"])
        let sidebar = SidebarRobot(testCase: self)
        let settings = SettingsRobot(testCase: self)
        let splitPane = SplitPaneRobot(testCase: self)
        let editor = EditorRobot(testCase: self)

        // 1. Verify seeded BYOK provider, test connection, and enable inline suggestions
        sidebar.openSettings()
        XCTAssertTrue(settings.doneButton.waitForExistence(timeout: 10))
        settings.selectCategory("codeEditor")
        XCTAssertTrue(settings.copilotEnabledToggle.waitForExistence(timeout: 8), "Expected Inline AI enabled toggle")

        settings.scrollTo(settings.copilotStatusBadge)
        XCTAssertTrue(settings.copilotStatusBadge.waitForExistence(timeout: 10), "Expected inline AI endpoint status badge")
        XCTAssertTrue(
            settings.copilotStatusBadge.label.contains("api.openai.com"),
            "Expected api.openai.com status badge, got: \(settings.copilotStatusBadge.label)"
        )
        XCTAssertTrue(settings.copilotPlanBadge.waitForExistence(timeout: 6), "Expected consent status badge")
        XCTAssertTrue(
            settings.copilotPlanBadge.label.localizedCaseInsensitiveContains("consented"),
            "Expected Consented badge, got: \(settings.copilotPlanBadge.label)"
        )

        settings.scrollTo(settings.copilotTestConnectionButton)
        XCTAssertTrue(settings.copilotTestConnectionButton.waitForExistence(timeout: 6), "Expected Test Connection button")
        tapWhenReady(settings.copilotTestConnectionButton)
        XCTAssertTrue(settings.copilotStatusBanner.waitForExistence(timeout: 10), "Expected connection test status banner")

        settings.scrollTo(settings.copilotEnabledToggle)
        if (settings.copilotEnabledToggle.value as? String) != "1" {
            settings.copilotEnabledToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        XCTAssertTrue(waitUntil(timeout: 5) {
            (settings.copilotEnabledToggle.value as? String) == "1"
        }, "Expected Inline AI enabled toggle to switch ON")

        settings.closeSettings()

        // 2. Open src/App.tsx, trigger ghost text, accept word then accept all
        splitPane.openRightSidebarEditor()
        editor.openFile("src/App.tsx")

        appendText("\n", into: editor.textView)
        XCTAssertTrue(
            editor.copilotAcceptButton.waitForExistence(timeout: 10),
            "Expected Inline AI Accept pill after typing in App.tsx"
        )
        XCTAssertTrue(editor.copilotAcceptWordButton.exists, "Expected Inline AI Word accept pill button")

        tapWhenReady(editor.copilotAcceptWordButton)
        XCTAssertTrue(waitUntil(timeout: 6) {
            let text = (editor.textView.value as? String) ?? ""
            return text.contains("console")
        }, "Expected partial word 'console' to be inserted, got: \((editor.textView.value as? String) ?? "")")
        XCTAssertTrue(
            editor.copilotAcceptButton.exists,
            "Expected Inline AI Accept pill to remain visible for the remaining suggestion tail"
        )

        tapWhenReady(editor.copilotAcceptButton)
        XCTAssertTrue(waitUntil(timeout: 6) {
            let text = (editor.textView.value as? String) ?? ""
            return text.contains("console.log('inline ai ready');")
        }, "Expected full Inline AI suggestion to be inserted, got: \((editor.textView.value as? String) ?? "")")
        XCTAssertTrue(editor.saveButton.isEnabled, "Expected Save button to be enabled after accepting Inline AI suggestion")

        // 3. Open .env and verify sensitive file guard blocks Inline AI
        editor.openFile(".env")
        XCTAssertTrue(editor.copilotStatusButton.waitForExistence(timeout: 8), "Expected Inline AI status button in editor toolbar")
        XCTAssertTrue(waitUntil(timeout: 6) {
            let label = editor.copilotStatusButton.label
            return label.localizedCaseInsensitiveContains("sensitive")
                || label.localizedCaseInsensitiveContains("blocked")
        }, "Expected Inline AI status button to report blocked sensitive file, got: '\(editor.copilotStatusButton.label)'")

        appendText("\n# sensitive", into: editor.textView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(
            editor.copilotAcceptButton.exists,
            "Inline AI must NOT display ghost suggestions for sensitive .env files"
        )
    }
}
