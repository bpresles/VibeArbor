import Foundation
import VibeArborContracts
import XCTest

@MainActor
class VibeArborUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDown() async throws {
        if (testRun?.totalFailureCount ?? 0) > 0 {
            let screenshot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "Failure-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        if let app, app.state != .notRunning {
            app.terminate()
        }
        app = nil
        try await super.tearDown()
    }

    @discardableResult
    func launchApp(
        resetState: Bool = true,
        seedDemoRepo: Bool = true,
        mockLLM: Bool = false,
        seedOpenRouter: Bool = false,
        forceReadOnly: Bool = false,
        extraArgs: [String] = [],
        extraEnv: [String: String] = [:]
    ) -> XCUIApplication {
        let application = XCUIApplication()
        if application.state != .notRunning {
            application.terminate()
            _ = application.wait(for: .notRunning, timeout: 10)
        }
        var args = ["--ui-testing"]
        if resetState {
            args.append("--ui-testing-reset-state")
        }
        if seedDemoRepo {
            args.append("--ui-testing-seed-demo-repo")
        }
        if mockLLM {
            args.append("--ui-testing-mock-llm")
        }
        if seedOpenRouter {
            args.append("--ui-testing-seed-openrouter")
        }
        if forceReadOnly {
            args.append("--debug-force-readonly")
        }
        args.append(contentsOf: extraArgs)

        application.launchArguments = args
        if !extraEnv.isEmpty {
            var env = application.launchEnvironment
            for (key, value) in extraEnv {
                env[key] = value
            }
            application.launchEnvironment = env
        }

        application.launch()
        XCTAssertTrue(application.wait(for: .runningForeground, timeout: 20), "VibeArborApp failed to launch")
        self.app = application

        if seedDemoRepo {
            let demoRepo = application.descendants(matching: .any)[VibeArborAccessibilityID.Sidebar.repoRow(name: "demo-app")].firstMatch
            if !demoRepo.waitForExistence(timeout: 12) {
                let staleDemoRepo = application.descendants(matching: .any)[VibeArborAccessibilityID.Sidebar.repoRow(name: "vibearbor-demo-app")].firstMatch
                if staleDemoRepo.exists {
                    application.terminate()
                    _ = application.wait(for: .notRunning, timeout: 10)
                    application.launch()
                    XCTAssertTrue(application.wait(for: .runningForeground, timeout: 20), "VibeArborApp failed to relaunch")
                } else {
                    let refreshBtn = application.buttons["Refresh Projects"].firstMatch
                    if refreshBtn.exists && refreshBtn.isHittable {
                        refreshBtn.tap()
                    }
                }
            }
            XCTAssertTrue(
                demoRepo.waitForExistence(timeout: 25),
                "Seeded demo-app repo did not appear in sidebar. Hierarchy:\n\(application.debugDescription)"
            )
        }
        return application
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @discardableResult
    func waitForExistence(
        of element: XCUIElement,
        timeout: TimeInterval = 10,
        message: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let exists = element.waitForExistence(timeout: timeout)
        if !exists, let message {
            XCTFail(message, file: file, line: line)
        }
        return exists
    }

    func tapWhenReady(
        _ element: XCUIElement,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Element did not appear before tap: \(element)", file: file, line: line)
        waitUntilHittable(element, timeout: timeout)
        element.tap()
    }

    @discardableResult
    func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isHittable {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        return element.exists && element.isHittable
    }

    func waitUntil(
        timeout: TimeInterval = 15,
        pollInterval: TimeInterval = 0.25,
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
        }
        return condition()
    }

    func clearAndType(
        _ text: String,
        into element: XCUIElement,
        pressReturn: Bool = false,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tapWhenReady(element, timeout: timeout, file: file, line: line)
        let target: XCUIElement = {
            let id = element.identifier
            if !id.isEmpty {
                let focused = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "identifier == %@ AND hasKeyboardFocus == YES", id))
                    .firstMatch
                if focused.exists {
                    return focused
                }
            }
            return element
        }()
        if let existing = target.value as? String,
           !existing.isEmpty,
           existing != target.placeholderValue
        {
            target.typeKey("a", modifierFlags: .command)
            target.typeText(XCUIKeyboardKey.delete.rawValue)
            if let afterDelete = target.value as? String,
               !afterDelete.isEmpty,
               afterDelete != target.placeholderValue
            {
                let deletes = String(repeating: XCUIKeyboardKey.delete.rawValue, count: afterDelete.count)
                target.typeText(deletes)
            }
        }
        if !text.isEmpty {
            target.typeText(text)
        }
        if pressReturn {
            target.typeText("\n")
        }
    }

    func dismissKeyboardIfVisible() {
        let hideKey = app.keyboards.buttons["Hide keyboard"].firstMatch
        if hideKey.exists && hideKey.isHittable {
            hideKey.tap()
            return
        }
        let dismissKey = app.keyboards.buttons["Dismiss"].firstMatch
        if dismissKey.exists && dismissKey.isHittable {
            dismissKey.tap()
        }
    }

    func appendText(
        _ text: String,
        into element: XCUIElement,
        pressReturn: Bool = false,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tapWhenReady(element, timeout: timeout, file: file, line: line)
        element.typeText(text)
        if pressReturn {
            element.typeText("\n")
        }
    }
}
