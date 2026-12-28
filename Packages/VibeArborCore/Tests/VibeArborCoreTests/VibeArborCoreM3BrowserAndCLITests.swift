import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M3 Browser & CLI")
struct VibeArborCoreM3BrowserAndCLITests {

    // MARK: - BrowserURLPolicy

    @Test("BrowserURLPolicy accepts allowed schemes, upgrades bare hosts, and rejects dangerous schemes")
    func browserURLPolicyValidation() throws {
        let loopback = try BrowserURLPolicy.validateAndNormalize("http://127.0.0.1:3000")
        #expect(loopback.absoluteString == "http://127.0.0.1:3000")

        let httpsURL = try BrowserURLPolicy.validateAndNormalize("https://example.com")
        #expect(httpsURL.absoluteString == "https://example.com")

        let blankURL = try BrowserURLPolicy.validateAndNormalize("about:blank")
        #expect(blankURL.absoluteString == "about:blank")

        let upgradedLocalhost = try BrowserURLPolicy.validateAndNormalize("localhost:3000")
        #expect(upgradedLocalhost.absoluteString == "http://localhost:3000")

        let upgradedIPWithPath = try BrowserURLPolicy.validateAndNormalize("127.0.0.1:5173/test")
        #expect(upgradedIPWithPath.absoluteString == "http://127.0.0.1:5173/test")

        let upgradedDomain = try BrowserURLPolicy.validateAndNormalize("example.com")
        #expect(upgradedDomain.absoluteString == "http://example.com")

        let disallowedInputs: [(String, String)] = [
            ("file:///etc/passwd", "file"),
            ("chrome://settings", "chrome"),
            ("data:text/html,hi", "data"),
            ("javascript:alert(1)", "javascript"),
            ("blob:http://localhost/abc", "blob"),
            ("about:srcdoc", "about"),
            ("ftp://example.com/archive.tar", "ftp"),
        ]

        for (raw, expectedScheme) in disallowedInputs {
            #expect(throws: BrowserBridgeError.disallowedScheme(expectedScheme)) {
                _ = try BrowserURLPolicy.validateAndNormalize(raw)
            }
        }

        #expect(throws: BrowserBridgeError.invalidURL("   ")) {
            _ = try BrowserURLPolicy.validateAndNormalize("   ")
        }
    }

    @Test("BrowserURLPolicy.isForbiddenAutomatedEval blocks cookie/storage access and allows normal expressions")
    func forbiddenAutomatedEvalDetection() {
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("document.cookie") == true)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("window.document.cookie") == true)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("document . cookie") == true)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("localStorage.getItem('t')") == true)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("window.sessionStorage.clear()") == true)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("DOCUMENT['COOKIE']") == true)

        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("document.title") == false)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("1 + 1") == false)
        #expect(BrowserURLPolicy.isForbiddenAutomatedEval("JSON.stringify({ status: 'ok' })") == false)
    }

    @Test("BrowserURLPolicy.isAllowedReadOnlyAutomatedEval enforces strict read-only inspection allowlist")
    func allowedReadOnlyAutomatedEvalAllowlist() {
        let allowed = [
            "document.title",
            "window.document.title",
            "location.href",
            "location.pathname",
            "document.readyState",
            "document.querySelector('h1').textContent",
            "document.querySelector(\"#app .title\")?.textContent",
            "JSON.stringify([innerWidth, innerHeight])",
            "JSON.stringify([window.innerWidth, window.innerHeight])",
            "1 + 1",
            "(10 + 5) * 2",
            "'hello'",
            "\"world\"",
        ]
        for expr in allowed {
            #expect(BrowserURLPolicy.isAllowedReadOnlyAutomatedEval(expr) == true)
        }

        let rejected = [
            "",
            "   ",
            "document.cookie",
            "document['title']",
            "window['document']['cookie']",
            "localStorage.getItem('token')",
            "sessionStorage.getItem('token')",
            "eval('1 + 1')",
            "Function('return 1')()",
            "new Function('return 1')()",
            "atob('YWJj')",
            "Reflect.get(document, 'title')",
            "fetch('/api/secret')",
            "new XMLHttpRequest()",
            "new WebSocket('ws://127.0.0.1:8080')",
            "document.title = 'pwned'",
            "location.href = 'https://evil.example'",
            "document.querySelector('button').click()",
            "document.querySelector('input').value",
            "document.title; fetch('/')",
            "JSON.stringify([eval('1')])",
            "JSON.stringify([window['innerWidth']])",
            "JSON.stringify({ status: 'ok' })",
            "alert(1)",
        ]
        for expr in rejected {
            #expect(BrowserURLPolicy.isAllowedReadOnlyAutomatedEval(expr) == false)
        }
    }

    // MARK: - BrowserBridge

    @Test("BrowserBridge isolates panes, logs, navigation, eval, and snapshots per workspace")
    @MainActor
    func browserBridgeWorkspaceIsolationAndLogCaps() async throws {
        let workspaceA = UUID()
        let workspaceB = UUID()
        let bridge = BrowserBridge()

        let mockHostA = MockBrowserPaneHost(evalResult: "2", pngData: Data([0x89, 0x50, 0x4E, 0x47]))
        let paneA = try bridge.open(workspaceID: workspaceA, urlString: "localhost:3000", title: "App A")
        bridge.registerPane(
            paneID: paneA.paneID,
            workspaceID: workspaceA,
            title: "App A",
            currentURL: paneA.currentURL,
            allowLAN: false,
            hostDelegate: mockHostA
        )

        let paneB = try bridge.open(workspaceID: workspaceB, urlString: "https://example.com", title: "App B")

        #expect(bridge.listPanes(workspaceID: workspaceA).map(\.paneID) == [paneA.paneID])
        #expect(bridge.listPanes(workspaceID: workspaceB).map(\.paneID) == [paneB.paneID])

        // Workspace A cannot navigate, toggle LAN, eval, inspect logs, or capture screenshot for Workspace B's pane.
        #expect(throws: BrowserBridgeError.paneNotFound(paneB.paneID)) {
            try bridge.navigate(workspaceID: workspaceA, paneID: paneB.paneID, urlString: "https://example.org")
        }
        #expect(throws: BrowserBridgeError.paneNotFound(paneB.paneID)) {
            try bridge.setAllowLAN(workspaceID: workspaceA, paneID: paneB.paneID, allowLAN: true)
        }
        await #expect(throws: BrowserBridgeError.paneNotFound(paneB.paneID)) {
            _ = try await bridge.evaluateJS(workspaceID: workspaceA, paneID: paneB.paneID, code: "1 + 1")
        }
        await #expect(throws: BrowserBridgeError.paneNotFound(paneB.paneID)) {
            _ = try await bridge.captureScreenshotPNG(workspaceID: workspaceA, paneID: paneB.paneID)
        }

        // Navigate with valid & disallowed URLs on Workspace A
        try bridge.navigate(workspaceID: workspaceA, paneID: paneA.paneID, urlString: "127.0.0.1:5173/dashboard")
        #expect(mockHostA.loadedURLs.last?.absoluteString == "http://127.0.0.1:5173/dashboard")
        #expect(throws: BrowserBridgeError.disallowedScheme("javascript")) {
            try bridge.navigate(workspaceID: workspaceA, paneID: paneA.paneID, urlString: "javascript:alert(1)")
        }

        // Console & Network log caps (500 entries)
        for index in 0..<550 {
            bridge.recordConsoleEntry(
                paneID: paneA.paneID,
                entry: BrowserConsoleEntry(level: .log, message: "msg-\(index)")
            )
            bridge.recordNetworkEntry(
                paneID: paneA.paneID,
                entry: BrowserNetworkEntry(
                    kind: .fetch,
                    method: "GET",
                    url: "http://127.0.0.1:5173/api/\(index)",
                    statusCode: 200,
                    durationMs: 12
                )
            )
        }
        bridge.recordConsoleEntry(
            paneID: paneB.paneID,
            entry: BrowserConsoleEntry(level: .warn, message: "workspace-b-only")
        )

        let logsA = bridge.consoleLogs(workspaceID: workspaceA, paneID: paneA.paneID)
        #expect(logsA.count == 500)
        #expect(logsA.first?.message == "msg-50")
        #expect(logsA.last?.message == "msg-549")
        #expect(bridge.consoleLogs(workspaceID: workspaceA, paneID: paneA.paneID, maxLines: 3).map(\.message) == [
            "msg-547", "msg-548", "msg-549",
        ])

        let netA = bridge.networkLogs(workspaceID: workspaceA, paneID: paneA.paneID)
        #expect(netA.count == 500)
        #expect(netA.first?.url == "http://127.0.0.1:5173/api/50")
        #expect(netA.last?.url == "http://127.0.0.1:5173/api/549")

        // Cross-workspace log reads return empty
        #expect(bridge.consoleLogs(workspaceID: workspaceA, paneID: paneB.paneID).isEmpty)
        #expect(bridge.networkLogs(workspaceID: workspaceB, paneID: paneA.paneID).isEmpty)

        // Automated JS eval policy + host evaluation + PNG snapshot
        await #expect(throws: BrowserBridgeError.forbiddenEvaluation(
            "Access to document.cookie, localStorage, or sessionStorage is prohibited for automated CLI eval."
        )) {
            _ = try await bridge.evaluateJS(workspaceID: workspaceA, paneID: paneA.paneID, code: "document.cookie")
        }

        await #expect(throws: BrowserBridgeError.forbiddenEvaluation(
            "Automated CLI eval only permits explicit read-only DOM/expression inspection."
        )) {
            _ = try await bridge.evaluateJS(workspaceID: workspaceA, paneID: paneA.paneID, code: "fetch('/api')")
        }

        let interactiveOutput = try await bridge.evaluateJS(
            workspaceID: workspaceA,
            paneID: paneA.paneID,
            code: "fetch('/api')",
            enforceAutomatedPolicy: false
        )
        #expect(interactiveOutput == "2")

        let evalOutput = try await bridge.evaluateJS(workspaceID: workspaceA, paneID: paneA.paneID, code: "1 + 1")
        #expect(evalOutput == "2")

        let png = try await bridge.captureScreenshotPNG(workspaceID: workspaceA, paneID: paneA.paneID)
        #expect(png == Data([0x89, 0x50, 0x4E, 0x47]))

        // Detached pane raises webViewUnavailable
        await #expect(throws: BrowserBridgeError.webViewUnavailable(paneB.paneID)) {
            _ = try await bridge.captureScreenshotPNG(workspaceID: workspaceB, paneID: paneB.paneID)
        }
    }

    @Test("BrowserBridge registration tokens prevent stale teardown from unregistering a live replacement WKWebView")
    @MainActor
    func browserBridgeRegistrationTokenRace() async throws {
        let workspaceID = UUID()
        let paneID = UUID()
        let bridge = BrowserBridge()

        let token1 = UUID()
        let token2 = UUID()
        let host1 = MockBrowserPaneHost(evalResult: "old", pngData: Data([0x01]))
        let host2 = MockBrowserPaneHost(evalResult: "live", pngData: Data([0x02]))

        bridge.registerPane(
            paneID: paneID,
            workspaceID: workspaceID,
            title: "Preview",
            currentURL: "http://127.0.0.1:3000",
            hostDelegate: host1,
            registrationToken: token1
        )
        bridge.registerPane(
            paneID: paneID,
            workspaceID: workspaceID,
            title: "Preview",
            currentURL: "http://127.0.0.1:3000",
            hostDelegate: host2,
            registrationToken: token2
        )

        // Stale dismantle from old WKWebView must NOT remove the live pane.
        bridge.unregisterPane(paneID: paneID, registrationToken: token1)
        #expect(bridge.listPanes(workspaceID: workspaceID).map(\.paneID) == [paneID])
        let evalResult = try await bridge.evaluateJS(workspaceID: workspaceID, paneID: paneID, code: "document.title")
        #expect(evalResult == "live")

        // Live dismantle with matching token removes the pane.
        bridge.unregisterPane(paneID: paneID, registrationToken: token2)
        #expect(bridge.listPanes(workspaceID: workspaceID).isEmpty)
    }

    // MARK: - LocalPageStore

    @Test("LocalPageStore publishes valid pages, rejects traversal slugs, and blocks escaping symlinks")
    func localPageStoreSandboxing() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-pages-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pagesRoot = tempRoot.appendingPathComponent("pages", isDirectory: true)
        let store = LocalPageStore(pagesRoot: pagesRoot)

        let record = try store.publish(
            slug: "build_report-1",
            title: "Build Report",
            htmlContent: "<h1>Report OK</h1>"
        )
        #expect(record.slug == "build_report-1")
        #expect(store.listPages().map(\.slug) == ["build_report-1"])

        let resolved = try store.resolveSafeEntryURL(for: "build_report-1")
        #expect(resolved.entryURL.lastPathComponent == "index.html")
        #expect(try String(contentsOf: resolved.entryURL, encoding: .utf8) == "<h1>Report OK</h1>")

        for invalidSlug in ["../evil", "nested/path", "UpperCase", ".hidden", "", String(repeating: "a", count: 65)] {
            #expect(throws: BrowserBridgeError.invalidPageSlug(invalidSlug)) {
                _ = try store.publish(slug: invalidSlug, title: "Bad", htmlContent: "x")
            }
        }

        // Symlink escape on index.html pointing outside page directory
        let outsideSecret = tempRoot.appendingPathComponent("secret.txt", isDirectory: false)
        try Data("TOP_SECRET".utf8).write(to: outsideSecret)

        let escapeSlugDir = pagesRoot.appendingPathComponent("symlink-escape", isDirectory: true)
        try FileManager.default.createDirectory(at: escapeSlugDir, withIntermediateDirectories: true)
        let symlinkEntry = escapeSlugDir.appendingPathComponent("index.html", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: outsideSecret)

        #expect(throws: BrowserBridgeError.pagePathEscape) {
            _ = try store.resolveSafeEntryURL(for: "symlink-escape")
        }

        // Symlink escape on page directory itself
        let outsideDir = tempRoot.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data("<h1>Outside</h1>".utf8).write(to: outsideDir.appendingPathComponent("index.html"))
        let symlinkDir = pagesRoot.appendingPathComponent("dir-escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: outsideDir)

        #expect(throws: BrowserBridgeError.pagePathEscape) {
            _ = try store.resolveSafeEntryURL(for: "dir-escape")
        }
        #expect(store.listPages().map(\.slug) == ["build_report-1"])
    }

    // MARK: - LocalNetworkAddressResolver

    @Test("LocalNetworkAddressResolver builds loopback and LAN preview URLs")
    func localNetworkAddressResolverPreviewURL() {
        #expect(LocalNetworkAddressResolver.previewURL(port: 3000, allowLAN: false) == "http://127.0.0.1:3000")
        #expect(
            LocalNetworkAddressResolver.previewURL(port: 5173, allowLAN: true, lanAddress: "192.168.1.42")
                == "http://192.168.1.42:5173"
        )
        #expect(
            LocalNetworkAddressResolver.previewURL(port: 5173, allowLAN: true, lanAddress: nil)
                == "http://127.0.0.1:5173"
        )

        if let detected = LocalNetworkAddressResolver.currentIPv4Address() {
            #expect(detected != "127.0.0.1")
            #expect(detected.split(separator: ".").count == 4)
        }
    }

    // MARK: - InternalCLIRouter M3 Verbs

    @Test("InternalCLIRouter dispatches panes, browser, pages, and tasks verbs across aliases and rejects invalid subcommands")
    func internalCLIRouterM3Verbs() async {
        let recorded = LockedCommands()

        let router = InternalCLIRouter(
            panesHandler: { args, _ in
                await recorded.append("panes:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "panes ok\n", stderr: "", updatedCwd: "/tmp")
            },
            browserHandler: { args, _ in
                await recorded.append("browser:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "browser ok\n", stderr: "", updatedCwd: "/tmp")
            },
            pagesHandler: { args, _ in
                await recorded.append("pages:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "pages ok\n", stderr: "", updatedCwd: "/tmp")
            },
            tasksHandler: { args, _ in
                await recorded.append("tasks:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "tasks ok\n", stderr: "", updatedCwd: "/tmp")
            }
        )

        let r1 = await router.execute(argv: ["varbor", "panes", "list"], cwd: "/tmp")
        #expect(r1.exitCode == 0)
        #expect(r1.stdout == "panes ok\n")

        let r2 = await router.execute(argv: ["paradev", "browser", "open", "http://localhost:3000"], cwd: "/tmp")
        #expect(r2.exitCode == 0)
        #expect(r2.stdout == "browser ok\n")

        let r3 = await router.execute(argv: ["superset", "pages", "list"], cwd: "/tmp")
        #expect(r3.exitCode == 0)
        #expect(r3.stdout == "pages ok\n")

        let r4 = await router.execute(argv: ["varbor", "tasks", "create", "Implement tests"], cwd: "/tmp")
        #expect(r4.exitCode == 0)
        #expect(r4.stdout == "tasks ok\n")

        let calls = await recorded.snapshot()
        #expect(calls == [
            "panes:list",
            "browser:open http://localhost:3000",
            "pages:list",
            "tasks:create Implement tests",
        ])

        // Reject unknown subcommands with exit code 2
        let invalidInvocations: [[String]] = [
            ["varbor", "panes", "invalid-action"],
            ["paradev", "browser", "invalid-action"],
            ["superset", "pages", "delete"],
            ["varbor", "tasks", "purge"],
            ["varbor", "unknown-domain"],
        ]

        for argv in invalidInvocations {
            let result = await router.execute(argv: argv, cwd: "/tmp")
            #expect(result.exitCode == 2)
        }

        // Backward compatibility with default init
        let defaultRouter = InternalCLIRouter()
        let helpResult = await defaultRouter.execute(argv: ["varbor", "help"], cwd: "/tmp")
        #expect(helpResult.exitCode == 0)
        #expect(helpResult.stdout.contains("panes <list|split|new-tab|resize|equalize|swap|close|open|sidebar>"))
    }
}

// MARK: - Test Doubles

@MainActor
private final class MockBrowserPaneHost: BrowserPaneHostDelegate {
    var loadedURLs: [URL] = []
    let evalResult: String
    let pngData: Data

    init(evalResult: String, pngData: Data) {
        self.evalResult = evalResult
        self.pngData = pngData
    }

    func load(url: URL) {
        loadedURLs.append(url)
    }

    func evaluateJavaScriptString(_ code: String) async throws -> String {
        evalResult
    }

    func captureSnapshotPNG() async throws -> Data {
        pngData
    }
}

private actor LockedCommands {
    private var entries: [String] = []

    func append(_ entry: String) {
        entries.append(entry)
    }

    func snapshot() -> [String] {
        entries
    }
}
