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

        let bareIPv6 = try BrowserURLPolicy.validateAndNormalize("[::1]:3000")
        #expect(bareIPv6.absoluteString == "http://[::1]:3000")

        let explicitIPv6 = try BrowserURLPolicy.validateAndNormalize("http://[::1]:8080/path")
        #expect(explicitIPv6.absoluteString == "http://[::1]:8080/path")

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

        for invalid in [
            "notaurl",
            "foo bar",
            "http://foo bar",
            "example..com",
            "localhost:99999",
            "localhost:0",
            "http://localhost:99999",
            "http://localhost:0",
            "http://[::1]:99999",
        ] {
            #expect(throws: BrowserBridgeError.invalidURL(invalid)) {
                _ = try BrowserURLPolicy.validateAndNormalize(invalid)
            }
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
            "document.title.length",
            "location.href",
            "location.pathname",
            "document.readyState",
            "document.body.innerText",
            "document.body.innerText.length",
            "document.body.textContent",
            "document.body.childElementCount",
            "document.links.length",
            "document.images.length",
            "document.forms.length",
            "document.scripts.length",
            "document.querySelector('h1').textContent",
            "document.querySelector(\"#app .title\")?.textContent",
            "document.querySelector('h1')?.textContent.length",
            "document.querySelector('a')?.href",
            "document.querySelectorAll('a').length",
            "document.querySelectorAll('h1, h2').length",
            "document.querySelectorAll('li')[0]?.textContent",
            "document.querySelectorAll('li')[1].innerText.length",
            "JSON.stringify([innerWidth, innerHeight])",
            "JSON.stringify([window.innerWidth, window.innerHeight])",
            "JSON.stringify([document.title, document.querySelectorAll('a').length])",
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
            "document.querySelector('input').disabled.length",
            "innerWidth.length",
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

    @Test("BrowserBridge.navigateAndWait resolves on finish, fails on error/timeout, and respects registration tokens")
    @MainActor
    func browserBridgeNavigateAndWait() async throws {
        let workspaceID = UUID()
        let bridge = BrowserBridge()
        let pane = try bridge.open(workspaceID: workspaceID, urlString: "http://127.0.0.1:3000", title: "Preview")

        let token1 = UUID()
        let host = MockNavigationWaitHost()
        bridge.registerPane(
            paneID: pane.paneID,
            workspaceID: workspaceID,
            title: "Preview",
            hostDelegate: host,
            registrationToken: token1
        )

        // 1. Succeeds when notifyNavigationFinished fires
        host.onLoad = { url in
            Task { @MainActor in
                bridge.notifyNavigationFinished(paneID: pane.paneID, urlString: url.absoluteString)
            }
        }
        let finishedURL = try await bridge.navigateAndWait(
            workspaceID: workspaceID,
            paneID: pane.paneID,
            urlString: "localhost:5173/ready",
            timeoutSeconds: 2
        )
        #expect(finishedURL == "http://localhost:5173/ready")

        // 2. Throws when notifyNavigationFailed fires
        host.onLoad = { _ in
            Task { @MainActor in
                bridge.notifyNavigationFailed(paneID: pane.paneID, errorMessage: "Connection refused")
            }
        }
        await #expect(throws: BrowserBridgeError.evaluationFailed("Navigation failed: Connection refused")) {
            _ = try await bridge.navigateAndWait(
                workspaceID: workspaceID,
                paneID: pane.paneID,
                urlString: "http://127.0.0.1:5999",
                timeoutSeconds: 2
            )
        }

        // 3. Throws on timeout when delegate never finishes
        host.onLoad = nil
        do {
            _ = try await bridge.navigateAndWait(
                workspaceID: workspaceID,
                paneID: pane.paneID,
                urlString: "http://127.0.0.1:3000/slow",
                timeoutSeconds: 0.15
            )
            Issue.record("Expected timeout error")
        } catch let error as BrowserBridgeError {
            if case let .evaluationFailed(message) = error {
                #expect(message.contains("Timed out waiting for navigation"))
            } else {
                Issue.record("Unexpected BrowserBridgeError: \(error)")
            }
        }

        // 4. Stale token unregister does NOT cancel live waiter; matching token DOES unblock with webViewUnavailable
        let token2 = UUID()
        bridge.registerPane(
            paneID: pane.paneID,
            workspaceID: workspaceID,
            title: "Preview",
            hostDelegate: host,
            registrationToken: token2
        )
        let waitTask = Task { @MainActor in
            try await bridge.navigateAndWait(
                workspaceID: workspaceID,
                paneID: pane.paneID,
                urlString: "http://127.0.0.1:3000/unreg",
                timeoutSeconds: 5
            )
        }
        await Task.yield()
        bridge.unregisterPane(paneID: pane.paneID, registrationToken: token1) // stale!
        bridge.unregisterPane(paneID: pane.paneID, registrationToken: token2) // live!
        await #expect(throws: BrowserBridgeError.webViewUnavailable(pane.paneID)) {
            _ = try await waitTask.value
        }

        // 5. Task cancellation cancels navigateAndWait with CancellationError
        let cancelHost = MockNavigationWaitHost()
        let cancelPane = try bridge.open(workspaceID: workspaceID, urlString: "http://127.0.0.1:3000", title: "Cancel")
        bridge.registerPane(
            paneID: cancelPane.paneID,
            workspaceID: workspaceID,
            title: "Cancel",
            hostDelegate: cancelHost
        )
        let cancellableTask = Task { @MainActor in
            try await bridge.navigateAndWait(
                workspaceID: workspaceID,
                paneID: cancelPane.paneID,
                urlString: "http://127.0.0.1:3000/slow-cancel",
                timeoutSeconds: 10
            )
        }
        await Task.yield()
        cancellableTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancellableTask.value
        }

        // 6. navigateAndWait before hostDelegate is mounted waits for host readiness
        let deferredPane = try bridge.open(workspaceID: workspaceID, urlString: "http://127.0.0.1:3000", title: "Deferred")
        let deferredHost = MockNavigationWaitHost()
        deferredHost.onLoad = { url in
            Task { @MainActor in
                bridge.notifyNavigationFinished(paneID: deferredPane.paneID, urlString: url.absoluteString)
            }
        }
        let mountTask = Task { @MainActor in
            try await Task.sleep(nanoseconds: 25_000_000)
            bridge.registerPane(
                paneID: deferredPane.paneID,
                workspaceID: workspaceID,
                title: "Deferred",
                hostDelegate: deferredHost
            )
        }
        let deferredFinalURL = try await bridge.navigateAndWait(
            workspaceID: workspaceID,
            paneID: deferredPane.paneID,
            urlString: "http://127.0.0.1:5173/mounted",
            timeoutSeconds: 2
        )
        try await mountTask.value
        #expect(deferredFinalURL == "http://127.0.0.1:5173/mounted")

        // 7. Re-registering same paneID under a different workspace drains prior navigationWaiters with paneNotFound
        let otherWorkspaceID = UUID()
        let reassignTask = Task { @MainActor in
            try await bridge.navigateAndWait(
                workspaceID: workspaceID,
                paneID: deferredPane.paneID,
                urlString: "http://127.0.0.1:3000/reassign",
                timeoutSeconds: 5
            )
        }
        await Task.yield()
        bridge.registerPane(
            paneID: deferredPane.paneID,
            workspaceID: otherWorkspaceID,
            title: "Reassigned",
            hostDelegate: MockNavigationWaitHost()
        )
        await #expect(throws: BrowserBridgeError.paneNotFound(deferredPane.paneID)) {
            _ = try await reassignTask.value
        }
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

    @Test("InternalCLIRouter dispatches panes, browser, and tasks verbs across aliases and rejects invalid subcommands")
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

        let r3 = await router.execute(argv: ["varbor", "tasks", "create", "Implement tests"], cwd: "/tmp")
        #expect(r3.exitCode == 0)
        #expect(r3.stdout == "tasks ok\n")

        let calls = await recorded.snapshot()
        #expect(calls == [
            "panes:list",
            "browser:open http://localhost:3000",
            "tasks:create Implement tests",
        ])

        // Reject unknown subcommands with exit code 2
        let invalidInvocations: [[String]] = [
            ["varbor", "panes", "invalid-action"],
            ["paradev", "browser", "invalid-action"],
            ["superset", "pages", "list"],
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

    @Test("InternalCLIRouter ssh list supports --json and rejects unknown flags")
    func internalCLIRouterSSHListFlags() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-ssh-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        _ = try container.prepareDirectoryLayout()
        let keychain = InMemoryKeychainStore()
        let sshManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        let keyMeta = try sshManager.generateKey(label: "Test SSH", algorithm: .ed25519)

        let router = InternalCLIRouter(appGroupContainer: container, sshKeyManager: sshManager)

        let jsonRes = await router.execute(argv: ["varbor", "ssh", "list", "--json"], cwd: tempRoot.path)
        #expect(jsonRes.exitCode == 0)
        let data = try #require(jsonRes.stdout.data(using: .utf8))
        let decoded = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(decoded.count == 1)
        #expect(decoded.first?["label"] as? String == "Test SSH")
        #expect(decoded.first?["algorithm"] as? String == "ed25519")
        #expect(decoded.first?["fingerprintSHA256"] as? String == keyMeta.fingerprintSHA256)
        #expect(decoded.first?["publicKeyOpenSSH"] as? String == keyMeta.publicKeyOpenSSH)

        let bogusRes = await router.execute(argv: ["varbor", "ssh", "list", "--bogus"], cwd: tempRoot.path)
        #expect(bogusRes.exitCode == 2)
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

@MainActor
private final class MockNavigationWaitHost: BrowserPaneHostDelegate {
    var supportsNavigationWait: Bool { true }
    var loadedURLs: [URL] = []
    var onLoad: ((URL) -> Void)?

    func load(url: URL) {
        loadedURLs.append(url)
        onLoad?(url)
    }

    func evaluateJavaScriptString(_ code: String) async throws -> String { "" }
    func captureSnapshotPNG() async throws -> Data { Data() }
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
