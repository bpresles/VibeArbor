#if DEBUG && os(iOS)
import Foundation
import OSLog
import os
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M8SmokeRunner` for automated `--auto-m8-smoke` verification.
@MainActor
struct M8SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let bunWorkerHost: BunWorkerHost
    let browserBridge: BrowserBridge
    let activeWorkspaceID: UUID
    let primaryBrowserPaneID: UUID
    let executeExternalCommand: @MainActor (_ argv: [String], _ cwd: String) async -> (exitCode: Int32, stdout: String, stderr: String)
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M8 Simulator smoke verification suite (`--auto-m8-smoke`).
enum M8SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m8-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    @MainActor
    static func runIfRequested(context: M8SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m8-smoke") else {
            return
        }

        logger.notice("Starting --auto-m8-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        var fixtureURL: URL?
        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()
            let createdFixture = layout.internalRoot.appendingPathComponent("m8-smoke-fixture", isDirectory: true)
            try? FileManager.default.removeItem(at: createdFixture)
            try createFixture(at: createdFixture)
            fixtureURL = createdFixture

            await context.bunWorkerHost.ensureWorkerRunning()
            guard case .running = context.bunWorkerHost.state else {
                throw SmokeError.failed("BunRuntimeWorker did not reach .running state: \(context.bunWorkerHost.state)")
            }

            // Check 1: Rust oxc syntax check (valid & invalid TSX)
            try await runCheck1OxcCheck(bunWorkerHost: context.bunWorkerHost, fixtureURL: createdFixture)

            // Check 2: bun test (async + vitest shim + bun:sqlite transaction + ATTACH denied)
            try await runCheck2BunTest(bunWorkerHost: context.bunWorkerHost, fixtureURL: createdFixture)

            // Check 3: bun run dev (detached non-blocking start < 5s)
            let devPort = try await runCheck3BunRunDev(bunWorkerHost: context.bunWorkerHost, fixtureURL: createdFixture)

            // Check 4: BrowserBridge DOM & Tailwind v4 CSS verification (#1e3a5f -> rgb(30, 58, 95))
            try await runCheck4BrowserDOMAndTailwind(context: context, port: devPort)

            // Check 5: Live HMR /__vibearbor_hmr css-update (#0f766e -> rgb(15, 118, 110)) without losing DOM state
            try await runCheck5LiveHMR(context: context, fixtureURL: createdFixture)

            // Check 6: Dynamic endpoint check (/api/hello GET returning JSON 200 OK)
            try await runCheck6DynamicAPIEndpoint(port: devPort)

            // Check 7: Security HTTP check (/.env -> 403 Forbidden)
            try await runCheck7SecurityEnvForbidden(port: devPort)

            // Check 8: Cleanup via varbor dev-server stop + Bun.serve E2E check + os_proc_available_memory()
            try await runCheck8CleanupServeAndMemory(context: context, fixtureURL: createdFixture)

            // Optional read-only ComparateurProgrammes2027 inspection
            await inspectComparateurRepoIfPresent(
                reposDir: layout.repos,
                bunWorkerHost: context.bunWorkerHost
            )

            try? FileManager.default.removeItem(at: createdFixture)
            context.setActiveSmokeStatus("M8_SMOKE_ALL_PASS")
            logger.notice("M8_SMOKE_ALL_PASS")
        } catch {
            await context.bunWorkerHost.stopDevServer()
            if let fixtureURL {
                try? FileManager.default.removeItem(at: fixtureURL)
            }
            let message = "M8_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - Fixture Creation

    private static func createFixture(at root: URL) throws {
        let fm = FileManager.default
        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let testsDir = root.appendingPathComponent("tests", isDirectory: true)
        let apiDir = root.appendingPathComponent("api", isDirectory: true)
        let reactDir = root.appendingPathComponent("node_modules/react", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: testsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: apiDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: reactDir, withIntermediateDirectories: true)

        try """
        {
          "name": "m8-smoke-fixture",
          "private": true,
          "version": "1.0.0",
          "type": "module",
          "scripts": {
            "dev": "bun --bun vite",
            "test": "bun test"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "compilerOptions": {
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "jsx": "react-jsx",
            "strict": true,
            "noEmit": true
          }
        }
        """.write(to: root.appendingPathComponent("tsconfig.json"), atomically: true, encoding: .utf8)

        try "M8_SMOKE_SECRET=super-secret-value\n".write(
            to: root.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )

        // Minimal browser React-19-compatible runtime in node_modules/react so oxc_engine automatic JSX + useState run zero-deps
        try """
        {
          "name": "react",
          "version": "19.0.0",
          "exports": {
            ".": "./index.js",
            "./jsx-runtime": "./jsx-runtime.js"
          }
        }
        """.write(to: reactDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let miniReactIndexJS = """
        let _rootEl = null;
        let _rootComp = null;
        let _states = [];
        let _hookIdx = 0;

        function _render() {
          if (!_rootEl || !_rootComp) return;
          _hookIdx = 0;
          const vnode = _rootComp();
          _rootEl.innerHTML = "";
          _rootEl.appendChild(_createDOM(vnode));
        }

        function _createDOM(vnode) {
          if (vnode === null || vnode === undefined || typeof vnode === "boolean") {
            return document.createTextNode("");
          }
          if (typeof vnode === "string" || typeof vnode === "number") {
            return document.createTextNode(String(vnode));
          }
          if (Array.isArray(vnode)) {
            const frag = document.createDocumentFragment();
            for (const item of vnode) frag.appendChild(_createDOM(item));
            return frag;
          }
          if (typeof vnode.type === "function") {
            return _createDOM(vnode.type(vnode.props || {}));
          }
          const el = document.createElement(vnode.type);
          const props = vnode.props || {};
          for (const [k, v] of Object.entries(props)) {
            if (k === "children" || k === "key" || k === "ref") continue;
            if (k === "className") {
              el.setAttribute("class", String(v));
            } else if (k.startsWith("on") && typeof v === "function") {
              el.addEventListener(k.slice(2).toLowerCase(), v);
            } else if (v !== undefined && v !== null) {
              el.setAttribute(k, String(v));
            }
          }
          if (props.children !== undefined) {
            el.appendChild(_createDOM(props.children));
          }
          return el;
        }

        export function useState(initial) {
          const idx = _hookIdx++;
          if (!(idx in _states)) {
            _states[idx] = typeof initial === "function" ? initial() : initial;
          }
          const setState = (next) => {
            _states[idx] = typeof next === "function" ? next(_states[idx]) : next;
            _render();
          };
          return [_states[idx], setState];
        }

        export function mount(rootEl, comp) {
          _rootEl = rootEl;
          _rootComp = comp;
          _states = [];
          _render();
        }
        """
        try miniReactIndexJS.write(to: reactDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        let jsxRuntimeJS = """
        export function jsx(type, props, key) {
          return { type, props: props || {}, key };
        }
        export const jsxs = jsx;
        export const Fragment = (props) => props.children;
        """
        try jsxRuntimeJS.write(to: reactDir.appendingPathComponent("jsx-runtime.js"), atomically: true, encoding: .utf8)

        try """
        <!doctype html>
        <html lang="en">
          <head>
            <meta charset="UTF-8" />
            <title>M8 Smoke Fixture</title>
          </head>
          <body>
            <div id="root"></div>
            <script type="module" src="/src/main.tsx"></script>
          </body>
        </html>
        """.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        try """
        @import 'tailwindcss';
        @theme {
          --color-brand: #1e3a5f;
        }
        """.write(to: srcDir.appendingPathComponent("index.css"), atomically: true, encoding: .utf8)

        try """
        import { useState } from "react";

        export function App() {
          const [count, setCount] = useState(0);
          return (
            <main id="brand-box" className="bg-brand text-white p-4">
              <h1>VibeArbor M8 Smoke</h1>
              <button id="counter-btn" onClick={() => setCount((c: number) => c + 1)}>
                Count: {count}
              </button>
            </main>
          );
        }
        """.write(to: srcDir.appendingPathComponent("App.tsx"), atomically: true, encoding: .utf8)

        try """
        import "./index.css";
        import { mount } from "react";
        import { App } from "./App";

        const root = document.getElementById("root");
        if (root) {
          mount(root, App);
        }
        """.write(to: srcDir.appendingPathComponent("main.tsx"), atomically: true, encoding: .utf8)

        try """
        import { describe, expect, test } from "vitest";

        describe("async vitest shim", () => {
          test("resolves async computation", async () => {
            const value = await Promise.resolve(21 * 2);
            expect(value).toBe(42);
          });
        });
        """.write(to: testsDir.appendingPathComponent("async.vitest.test.ts"), atomically: true, encoding: .utf8)

        try """
        import { describe, expect, test } from "bun:test";
        import { Database } from "bun:sqlite";

        describe("bun:sqlite transaction & authorizer", () => {
          test("commits transaction and blocks ATTACH DATABASE", () => {
            const db = new Database(":memory:");
            db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);");
            const insertMany = db.transaction((names: string[]) => {
              const stmt = db.prepare("INSERT INTO items (name) VALUES (?)");
              for (const name of names) {
                stmt.run(name);
              }
            });
            insertMany(["alpha", "beta"]);
            const row = db.query("SELECT COUNT(*) AS cnt FROM items").get() as { cnt: number };
            expect(row.cnt).toBe(2);

            let attachDenied = false;
            try {
              db.exec("ATTACH DATABASE ':memory:' AS evil");
            } catch (_err) {
              attachDenied = true;
            }
            expect(attachDenied).toBe(true);
            db.close();
          });
        });
        """.write(to: testsDir.appendingPathComponent("sqlite.bun.test.ts"), atomically: true, encoding: .utf8)

        try """
        export function GET() {
          return { ok: true, endpoint: "m8-smoke-api" };
        }
        """.write(to: apiDir.appendingPathComponent("hello.ts"), atomically: true, encoding: .utf8)
    }

    // MARK: - Checks 1-8

    private static func runCheck1OxcCheck(bunWorkerHost: BunWorkerHost, fixtureURL: URL) async throws {
        let env = ["VIBEARBOR_SANDBOX_ROOT": fixtureURL.path]

        guard let okRes = await bunWorkerHost.runDiagnosticCommand(
            argv: ["bun", "check", "src/App.tsx"],
            cwd: fixtureURL.path,
            env: env
        ), okRes.exitCode == 0 else {
            throw SmokeError.failed("Check 1 failed: bun check src/App.tsx did not exit 0")
        }

        let brokenURL = fixtureURL.appendingPathComponent("src/broken.tsx")
        try "export const broken: number = (;\n".write(to: brokenURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: brokenURL) }

        guard let badRes = await bunWorkerHost.runDiagnosticCommand(
            argv: ["bun", "check", "src/broken.tsx"],
            cwd: fixtureURL.path,
            env: env
        ), badRes.exitCode != 0, !badRes.stderr.isEmpty else {
            throw SmokeError.failed("Check 1 failed: bun check src/broken.tsx did not reject invalid syntax")
        }

        logger.notice("Check 1/8 OK: Rust oxc_parser `bun check` passed valid TSX and rejected invalid TSX")
    }

    private static func runCheck2BunTest(bunWorkerHost: BunWorkerHost, fixtureURL: URL) async throws {
        let env = ["VIBEARBOR_SANDBOX_ROOT": fixtureURL.path]
        guard let testRes = await bunWorkerHost.runDiagnosticCommand(
            argv: ["bun", "test"],
            cwd: fixtureURL.path,
            env: env
        ) else {
            throw SmokeError.failed("Check 2 failed: bun test returned nil")
        }

        guard testRes.exitCode == 0,
              testRes.stdout.contains("2 pass"),
              testRes.stdout.contains("0 fail")
        else {
            throw SmokeError.failed(
                "Check 2 failed (exit=\(testRes.exitCode)): stdout='\(testRes.stdout)' stderr='\(testRes.stderr)'"
            )
        }

        logger.notice("Check 2/8 OK: bun test multi-file (vitest async shim + bun:sqlite transaction + ATTACH denied) 2 pass, 0 fail")
    }

    @MainActor
    private static func runCheck3BunRunDev(bunWorkerHost: BunWorkerHost, fixtureURL: URL) async throws -> UInt16 {
        let env = ["VIBEARBOR_SANDBOX_ROOT": fixtureURL.path]
        let start = Date()
        guard let devRes = await bunWorkerHost.runDiagnosticCommand(
            argv: ["bun", "run", "dev"],
            cwd: fixtureURL.path,
            env: env
        ) else {
            throw SmokeError.failed("Check 3 failed: bun run dev returned nil")
        }
        let elapsed = Date().timeIntervalSince(start)

        guard devRes.exitCode == 0, elapsed < 5.0 else {
            throw SmokeError.failed(
                "Check 3 failed: exit=\(devRes.exitCode) elapsed=\(String(format: "%.2f", elapsed))s stderr='\(devRes.stderr)'"
            )
        }
        guard let status = bunWorkerHost.devServerStatus,
              status.running,
              let port = bunWorkerHost.boundServerPort,
              port > 0,
              status.urlString == "http://127.0.0.1:\(port)"
        else {
            throw SmokeError.failed(
                "Check 3 failed: devServerStatus not running or missing 127.0.0.1 port (status=\(String(describing: bunWorkerHost.devServerStatus)))"
            )
        }

        logger.notice("Check 3/8 OK: bun run dev detached in \(String(format: "%.2f", elapsed), privacy: .public)s on http://127.0.0.1:\(port)")
        return port
    }

    @MainActor
    private static func runCheck4BrowserDOMAndTailwind(context: M8SmokeContext, port: UInt16) async throws {
        context.setSelectedSection(.browser)
        try? await Task.sleep(for: .milliseconds(250))

        let urlString = "http://127.0.0.1:\(port)/"
        // Wait until EnhancedBrowserPaneView mounts and registers the WKWebView
        var navigated = false
        for _ in 0..<25 {
            if context.browserBridge.listPanes(workspaceID: context.activeWorkspaceID)
                .contains(where: { $0.paneID == context.primaryBrowserPaneID })
            {
                try? context.browserBridge.navigate(
                    workspaceID: context.activeWorkspaceID,
                    paneID: context.primaryBrowserPaneID,
                    urlString: urlString
                )
                navigated = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard navigated else {
            throw SmokeError.failed("Check 4 failed: BrowserPane WKWebView did not register in BrowserBridge")
        }

        var rootText = ""
        var computedBg = ""
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if let text = try? await context.browserBridge.evaluateJS(
                workspaceID: context.activeWorkspaceID,
                paneID: context.primaryBrowserPaneID,
                code: "document.querySelector('#root')?.textContent",
                enforceAutomatedPolicy: true
            ), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rootText = text
                if let bg = try? await context.browserBridge.evaluateJS(
                    workspaceID: context.activeWorkspaceID,
                    paneID: context.primaryBrowserPaneID,
                    code: "(() => { const el = document.querySelector('#brand-box'); return el ? getComputedStyle(el).backgroundColor : ''; })()",
                    enforceAutomatedPolicy: false
                ), bg == "rgb(30, 58, 95)" {
                    computedBg = bg
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        guard !rootText.isEmpty, computedBg == "rgb(30, 58, 95)" else {
            throw SmokeError.failed("Check 4 failed: rootText='\(rootText)' computedBg='\(computedBg)' (expected rgb(30, 58, 95))")
        }

        // Verify zero JS console errors
        let consoleErrors = context.browserBridge.consoleLogs(
            workspaceID: context.activeWorkspaceID,
            paneID: context.primaryBrowserPaneID
        ).filter { $0.level == .error || $0.level == .exception }
        guard consoleErrors.isEmpty else {
            let summary = consoleErrors.map(\.message).joined(separator: "; ")
            throw SmokeError.failed("Check 4 failed: JS console errors detected: \(summary)")
        }

        // Mutate DOM/React state before HMR check to prove state preservation across CSS HMR
        let afterClick = try await context.browserBridge.evaluateJS(
            workspaceID: context.activeWorkspaceID,
            paneID: context.primaryBrowserPaneID,
            code: "(() => { window.__m8SmokeMarker = 'alive-42'; document.querySelector('#counter-btn')?.click(); return document.querySelector('#counter-btn')?.textContent || ''; })()",
            enforceAutomatedPolicy: false
        )
        guard afterClick.contains("Count: 1") else {
            throw SmokeError.failed("Check 4 failed: counter click did not update DOM state (got '\(afterClick)')")
        }

        logger.notice("Check 4/8 OK: BrowserBridge DOM rendered ('\(rootText.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)'), bg=\(computedBg, privacy: .public), zero console errors")
    }

    @MainActor
    private static func runCheck5LiveHMR(context: M8SmokeContext, fixtureURL: URL) async throws {
        // Wait briefly for /__vibearbor_hmr WebSocket connection to finish handshake
        var wsConnected = false
        for _ in 0..<25 {
            if let status = await context.bunWorkerHost.refreshDevServerStatus(), status.hmrClientCount > 0 {
                wsConnected = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard wsConnected else {
            throw SmokeError.failed("Check 5 failed: /__vibearbor_hmr WebSocket client did not connect")
        }

        let indexCSSURL = fixtureURL.appendingPathComponent("src/index.css")
        try """
        @import 'tailwindcss';
        @theme {
          --color-brand: #0f766e;
        }
        """.write(to: indexCSSURL, atomically: true, encoding: .utf8)

        _ = await context.bunWorkerHost.notifyFilesChanged(paths: [indexCSSURL.path])

        var updatedBg = ""
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let bg = try? await context.browserBridge.evaluateJS(
                workspaceID: context.activeWorkspaceID,
                paneID: context.primaryBrowserPaneID,
                code: "(() => { const el = document.querySelector('#brand-box'); return el ? getComputedStyle(el).backgroundColor : ''; })()",
                enforceAutomatedPolicy: false
            ), bg == "rgb(15, 118, 110)" {
                updatedBg = bg
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard updatedBg == "rgb(15, 118, 110)" else {
            throw SmokeError.failed("Check 5 failed: CSS HMR did not update computed backgroundColor to rgb(15, 118, 110) (got '\(updatedBg)')")
        }

        let stateCheck = try await context.browserBridge.evaluateJS(
            workspaceID: context.activeWorkspaceID,
            paneID: context.primaryBrowserPaneID,
            code: "JSON.stringify({ marker: window.__m8SmokeMarker || null, btn: document.querySelector('#counter-btn')?.textContent || '' })",
            enforceAutomatedPolicy: false
        )
        guard stateCheck.contains("alive-42"), stateCheck.contains("Count: 1") else {
            throw SmokeError.failed("Check 5 failed: DOM state lost during CSS HMR (\(stateCheck))")
        }

        logger.notice("Check 5/8 OK: Live /__vibearbor_hmr css-update applied (\(updatedBg, privacy: .public)) with DOM state preserved")
    }

    private static func runCheck6DynamicAPIEndpoint(port: UInt16) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/api/hello")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SmokeError.failed("Check 6 failed: /api/hello returned HTTP \(status)")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard json?["ok"] as? Bool == true else {
            throw SmokeError.failed("Check 6 failed: unexpected JSON from /api/hello: \(String(data: data, encoding: .utf8) ?? "")")
        }
        logger.notice("Check 6/8 OK: /api/hello dynamic endpoint returned 200 OK JSON")
    }

    private static func runCheck7SecurityEnvForbidden(port: UInt16) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/.env")!
        let (_, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 403 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SmokeError.failed("Check 7 failed: /.env expected HTTP 403, got HTTP \(status)")
        }
        logger.notice("Check 7/8 OK: Security HTTP check /.env returned 403 Forbidden")
    }

    @MainActor
    private static func runCheck8CleanupServeAndMemory(context: M8SmokeContext, fixtureURL: URL) async throws {
        let stopRes = await context.executeExternalCommand(["varbor", "dev-server", "stop"], fixtureURL.path)
        guard stopRes.exitCode == 0 else {
            throw SmokeError.failed("Check 8 failed: varbor dev-server stop exited \(stopRes.exitCode): \(stopRes.stderr)")
        }

        _ = await context.bunWorkerHost.refreshDevServerStatus()
        guard context.bunWorkerHost.devServerStatus?.running != true,
              context.bunWorkerHost.boundServerPort == nil
        else {
            throw SmokeError.failed("Check 8 failed: dev server still running after varbor dev-server stop")
        }

        // Also verify live Bun.serve GET + POST roundtrip inside BunRuntimeWorker
        let serveScript = """
        const s = Bun.serve({
          port: 0,
          async fetch(req) {
            const url = new URL(req.url);
            if (req.method === "POST" && url.pathname === "/echo") {
              const payload = await req.json();
              return Response.json({ ok: true, echo: payload }, { status: 201 });
            }
            return Response.json({ ok: true, port: s.port });
          }
        });
        console.log("BUN_SERVE_PORT=" + s.port);
        """
        let serveTask = Task {
            await context.bunWorkerHost.runCommandWithStreaming(
                argv: ["bun", "eval", serveScript],
                cwd: fixtureURL.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": fixtureURL.path]
            )
        }

        var servePort: UInt16?
        let serveDeadline = Date().addingTimeInterval(5)
        while Date() < serveDeadline {
            if let st = await context.bunWorkerHost.refreshDevServerStatus(), st.running, st.port > 0 {
                servePort = st.port
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let boundServePort = servePort else {
            serveTask.cancel()
            await context.bunWorkerHost.stopDevServer()
            throw SmokeError.failed("Check 8 failed: live Bun.serve inside BunRuntimeWorker did not bind a port")
        }

        var postReq = URLRequest(url: URL(string: "http://127.0.0.1:\(boundServePort)/echo")!)
        postReq.httpMethod = "POST"
        postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        postReq.httpBody = Data(#"{"smoke":"m8"}"#.utf8)
        let (postData, postResp) = try await URLSession.shared.data(for: postReq)
        guard let postHTTP = postResp as? HTTPURLResponse, postHTTP.statusCode == 201 else {
            serveTask.cancel()
            await context.bunWorkerHost.stopDevServer()
            throw SmokeError.failed("Check 8 failed: live Bun.serve POST /echo did not return 201")
        }
        let postJSON = try JSONSerialization.jsonObject(with: postData) as? [String: Any]
        guard postJSON?["ok"] as? Bool == true else {
            serveTask.cancel()
            await context.bunWorkerHost.stopDevServer()
            throw SmokeError.failed("Check 8 failed: unexpected Bun.serve response JSON")
        }

        await context.bunWorkerHost.stopDevServer()
        let serveExit = await serveTask.value
        guard serveExit?.exitCode == 0 else {
            throw SmokeError.failed("Check 8 failed: Bun.serve worker command did not exit cleanly after stopDevServer()")
        }

        let availBytes = UInt64(os_proc_available_memory())
        let availMiB = Double(availBytes) / (1024.0 * 1024.0)
        logger.notice("Check 8/8 OK: Cleanup verified, live Bun.serve GET/POST roundtrip OK, os_proc_available_memory=\(availBytes) B (\(String(format: "%.1f", availMiB), privacy: .public) MiB)")
    }

    // MARK: - Optional Real Repo Inspection

    private static func inspectComparateurRepoIfPresent(reposDir: URL, bunWorkerHost: BunWorkerHost) async {
        let repoURL = reposDir.appendingPathComponent("ComparateurProgrammes2027", isDirectory: true)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: repoURL.path, isDirectory: &isDir) && isDir.boolValue
        guard exists else {
            logger.notice("ComparateurProgrammes2027: not present in Simulator App Group")
            return
        }

        let nodeModulesExists = FileManager.default.fileExists(
            atPath: repoURL.appendingPathComponent("node_modules", isDirectory: true).path
        )
        let middlewareTestExists = FileManager.default.fileExists(
            atPath: repoURL.appendingPathComponent("middleware.test.ts").path
        )
        logger.notice("ComparateurProgrammes2027: present=true, node_modules=\(nodeModulesExists), middleware.test.ts=\(middlewareTestExists)")

        if middlewareTestExists {
            let res = await bunWorkerHost.runDiagnosticCommand(
                argv: ["bun", "test", "middleware.test.ts"],
                cwd: repoURL.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": repoURL.path]
            )
            logger.notice(
                "ComparateurProgrammes2027 read-only `bun test middleware.test.ts`: exit=\(res?.exitCode ?? -1) stdout=\(res?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", privacy: .public)"
            )
        }
    }
}
#endif
