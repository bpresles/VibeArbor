import UIKit
import VibeArborContracts
import XCTest

@MainActor
final class LiveOMPOpenRouterUITests: VibeArborUITestCase {
    func testLiveOpenRouterSettingsPromptAndStats() {
        let env = ProcessInfo.processInfo.environment
        let apiKey = (env["OMP_OPENROUTER_KEY"] ?? env["TEST_RUNNER_OMP_OPENROUTER_KEY"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            XCTFail("Missing OpenRouter test key in OMP_OPENROUTER_KEY. Ensure ~/.omp/test-key.txt exists and run via scripts/run-ui-tests.sh --plan live-omp.")
            return
        }

        let rawModel = (env["OMP_MODEL_ID"] ?? env["TEST_RUNNER_OMP_MODEL_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let modelSlug = rawModel.isEmpty ? "z-ai/glm-5.3-20260816:free" : rawModel

        launchApp(resetState: true, seedDemoRepo: true, mockLLM: false, seedOpenRouter: false)

        let sidebar = SidebarRobot(testCase: self)
        let settings = SettingsRobot(testCase: self)
        let omp = OMPRobot(testCase: self)
        let browser = BrowserRobot(testCase: self)

        // Configure OpenRouter through real Settings UI
        sidebar.openSettings()
        XCTAssertTrue(settings.doneButton.waitForExistence(timeout: 10))
        settings.selectCategory("ohMyPi")
        tapWhenReady(settings.llmProvidersLink)
        XCTAssertTrue(settings.providerTypePicker.waitForExistence(timeout: 10))

        // Select OpenRouter provider type
        tapWhenReady(settings.providerTypePicker)
        let openRouterOption = app.buttons["OpenRouter"].firstMatch
        tapWhenReady(openRouterOption)

        // Enter API key via UIPasteboard + Paste so the key is never logged into xcresult activity logs
        UIPasteboard.general.string = apiKey
        defer { UIPasteboard.general.string = "" }
        tapWhenReady(settings.providerAPIKeyField)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        var pastedKey = false
        for attempt in 1...2 {
            if attempt == 1 {
                settings.providerAPIKeyField.typeKey("v", modifierFlags: .command)
            } else {
                settings.providerAPIKeyField.tap()
                let pasteMenu = app.menuItems["Paste"].firstMatch
                let pasteEditButton = app.buttons.matching(
                    NSPredicate(format: "label == 'Paste' AND identifier != %@", VibeArborAccessibilityID.Terminal.accessoryPaste)
                ).firstMatch
                if pasteMenu.waitForExistence(timeout: 2) && pasteMenu.isHittable {
                    pasteMenu.tap()
                } else if pasteEditButton.waitForExistence(timeout: 2) && pasteEditButton.isHittable {
                    pasteEditButton.tap()
                } else {
                    settings.providerAPIKeyField.press(forDuration: 0.6)
                    if pasteMenu.waitForExistence(timeout: 2) && pasteMenu.isHittable {
                        pasteMenu.tap()
                    } else if pasteEditButton.waitForExistence(timeout: 2) && pasteEditButton.isHittable {
                        pasteEditButton.tap()
                    }
                }
            }
            let allowPaste = springboard.buttons["Allow Paste"].firstMatch
            if allowPaste.waitForExistence(timeout: 1.5) && allowPaste.isHittable {
                allowPaste.tap()
            }
            let currentVal = (settings.providerAPIKeyField.value as? String) ?? ""
            if !currentVal.isEmpty && currentVal != settings.providerAPIKeyField.placeholderValue {
                pastedKey = true
                break
            }
        }
        UIPasteboard.general.string = ""
        XCTAssertTrue(pastedKey, "Failed to paste OpenRouter API key into SecureField via UIPasteboard")
        dismissKeyboardIfVisible()

        // Expand Advanced and set default model
        settings.scrollTo(settings.providerAdvancedDisclosure)
        tapWhenReady(settings.providerAdvancedDisclosure)
        settings.scrollTo(settings.providerDefaultModelField)
        if !settings.providerDefaultModelField.waitForExistence(timeout: 3) {
            // Tap trailing chevron or disclosure label fallback if needed
            settings.providerAdvancedDisclosure.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            settings.scrollTo(settings.providerDefaultModelField)
        }
        XCTAssertTrue(
            settings.providerDefaultModelField.waitForExistence(timeout: 5),
            "Default model field did not appear after expanding Advanced. Hierarchy:\n\(app.debugDescription)"
        )
        clearAndType(modelSlug, into: settings.providerDefaultModelField)
        dismissKeyboardIfVisible()

        // Save Provider
        settings.scrollTo(settings.providerSaveButton)
        tapWhenReady(settings.providerSaveButton)
        if settings.aiConsentSheet.waitForExistence(timeout: 4) {
            tapWhenReady(settings.aiConsentAllowButton)
        }
        let testSavedBtn = settings.providerTestButton("OpenRouter")
        settings.scrollTo(testSavedBtn)
        XCTAssertTrue(testSavedBtn.waitForExistence(timeout: 10), "Saved OpenRouter provider row did not appear")

        // Tap Test on saved provider and assert Connection OK (OpenRouter), retrying transient free-tier 429
        var connectionOK = false
        var lastErrorText = ""
        let retryDelays: [TimeInterval] = [6.0, 8.0, 10.0, 12.0]
        let formScrollView = app.collectionViews
            .matching(NSPredicate(format: "identifier != 'Sidebar'"))
            .firstMatch
        for attempt in 1...5 {
            tapWhenReady(testSavedBtn)
            if !settings.providerStatusBanner.exists && !settings.providerErrorBanner.exists, formScrollView.exists {
                formScrollView.swipeDown()
            }
            var hitRateLimit = false
            let finished = waitUntil(timeout: 35, pollInterval: 0.4) {
                if settings.providerErrorBanner.exists {
                    let err = settings.providerErrorBanner.label
                    if err != "Warning" && !err.isEmpty {
                        lastErrorText = err
                        if err.contains("429") {
                            hitRateLimit = true
                            return true
                        }
                        XCTFail("OpenRouter Test Connection failed: \(err)")
                        return true
                    }
                }
                if settings.providerStatusBanner.exists
                    && settings.providerStatusBanner.label.contains("Connection OK (OpenRouter)") {
                    connectionOK = true
                    return true
                }
                return false
            }
            if connectionOK { break }
            if hitRateLimit && attempt <= retryDelays.count {
                RunLoop.current.run(until: Date().addingTimeInterval(retryDelays[attempt - 1]))
                settings.scrollTo(testSavedBtn)
                continue
            }
            if finished && hitRateLimit {
                XCTFail("OpenRouter free-tier HTTP 429 rate limit persisted across \(attempt) attempts during Test Connection: \(lastErrorText)")
            }
            break
        }
        XCTAssertTrue(connectionOK, "Expected 'Connection OK (OpenRouter)' banner after testing saved provider. Last error: \(lastErrorText)")

        if !settings.doneButton.exists {
            let backButton = app.navigationBars.buttons.matching(
                NSPredicate(format: "label CONTAINS 'Oh My Pi' OR label == 'Back'")
            ).firstMatch
            if backButton.waitForExistence(timeout: 5) && backButton.isHittable {
                backButton.tap()
            }
        }
        settings.closeSettings()
        SplitPaneRobot(testCase: self).openFromEmptyLauncher(.omp)

        // Wait for OMP TUI ready and send live prompt (allow 1 clean retry on transient 429)
        XCTAssertTrue(omp.waitUntilReady(timeout: 35), "OMP TUI did not become ready. Text: '\(omp.currentText())'")
        let prompt = "Join VIBEARBOR_OPENROUTER_ and OK with no space and reply with only that single token."
        var gotToken = false
        for promptAttempt in 1...2 {
            let prior429Count = omp.currentText().components(separatedBy: "HTTP 429").count - 1
            omp.sendInput(prompt)
            var settledOn429 = false
            let finished = waitUntil(timeout: 90, pollInterval: 0.5) {
                let text = omp.currentText()
                if text.contains("VIBEARBOR_OPENROUTER_OK") {
                    gotToken = true
                    return true
                }
                let current429Count = text.components(separatedBy: "HTTP 429").count - 1
                let isSettled429 = current429Count > prior429Count
                    && !text.contains("Retrying")
                    && !text.contains("to cancel")
                if isSettled429 {
                    settledOn429 = true
                    return true
                }
                return false
            }
            if gotToken { break }
            let tail = String(omp.currentText().suffix(600))
            let saw429 = settledOn429 || tail.contains("HTTP 429") || tail.contains("429")
            if saw429 && promptAttempt == 1 {
                RunLoop.current.run(until: Date().addingTimeInterval(15.0))
                continue
            }
            if saw429 {
                XCTFail("OpenRouter free-tier HTTP 429 rate limit persisted across \(promptAttempt) prompt attempts. TUI tail: \(tail)")
            } else if !finished {
                XCTFail("Did not receive VIBEARBOR_OPENROUTER_OK within 90s. TUI tail: \(tail)")
            }
            break
        }
        XCTAssertTrue(gotToken, "Did not receive VIBEARBOR_OPENROUTER_OK. TUI tail: \(String(omp.currentText().suffix(600)))")

        // Open /stats and verify loopback dashboard loads
        omp.sendInput("/stats")
        browser.assertStatsLoaded()
    }
}
