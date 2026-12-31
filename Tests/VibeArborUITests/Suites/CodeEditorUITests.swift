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
}
