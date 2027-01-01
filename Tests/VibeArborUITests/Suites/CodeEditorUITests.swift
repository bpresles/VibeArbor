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
}
