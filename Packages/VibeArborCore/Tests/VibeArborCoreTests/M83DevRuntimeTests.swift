import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M8.3 Tailwind Compiler Host, PackageScriptParser, dev-server CLI & OmpVfsBridge Mutation Debounce", .serialized, .jsRuntimeGate)
struct M83DevRuntimeTests {

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func bunRuntimeAssetsURL() throws -> URL {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // VibeArborCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // VibeArborCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let assetsURL = repoRoot.appendingPathComponent("Native/build/BunRuntime", isDirectory: true)
        let v4Path = assetsURL.appendingPathComponent("tailwind-v4-compiler.js").path
        #expect(FileManager.default.fileExists(atPath: v4Path), "Expected real BunRuntime assets at \(assetsURL.path)")
        return assetsURL
    }

    // MARK: - TailwindCompilerHost (Real BunRuntime JS Assets)

    @Test("TailwindCompilerHost compiles Tailwind v4 (@import 'tailwindcss', @theme, @custom-variant dark, bg-(--brand)), rewrites @fontsource-variable .woff2 URLs to /@fs/, and keeps v3 lazy")
    func tailwindV4RealCompilationFontRewriteAndCacheLifecycle() throws {
        let assetsURL = try bunRuntimeAssetsURL()
        let root = try makeTempDirectory(prefix: "m83-tw4")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        // Create @fontsource-variable/inter package in node_modules with relative .woff2 URL
        let fontPkgDir = root.appendingPathComponent("node_modules/@fontsource-variable/inter", isDirectory: true)
        let fontFilesDir = fontPkgDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: fontFilesDir, withIntermediateDirectories: true)
        try """
        {
          "name": "@fontsource-variable/inter",
          "version": "5.0.0",
          "exports": {
            ".": {
              "style": "./index.css",
              "default": "./index.css"
            }
          }
        }
        """.write(to: fontPkgDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let woff2URL = fontFilesDir.appendingPathComponent("inter-latin-wght-normal.woff2")
        try Data("wOF2-mock".utf8).write(to: woff2URL)
        try """
        @font-face {
          font-family: 'Inter Variable';
          src: url(./files/inter-latin-wght-normal.woff2) format('woff2-variations');
        }
        """.write(to: fontPkgDir.appendingPathComponent("index.css"), atomically: true, encoding: .utf8)

        // Relative stylesheet with data: and https: URLs that must remain untouched
        try """
        .icon {
          background-image: url("data:image/svg+xml,<svg></svg>");
        }
        .remote {
          background-image: url(https://cdn.example.com/bg.png);
        }
        """.write(to: srcDir.appendingPathComponent("extra.css"), atomically: true, encoding: .utf8)

        let entryCSS = srcDir.appendingPathComponent("index.css")
        try """
        @import 'tailwindcss';
        @import '@fontsource-variable/inter';
        @import './extra.css';
        @custom-variant dark (&:where(.dark, .dark *));
        @theme {
          --brand: #6366f1;
        }
        """.write(to: entryCSS, atomically: true, encoding: .utf8)

        let scanner = MutableCandidateScanner(candidates: ["bg-(--brand)", "dark:text-white", "flex"])
        let host = TailwindCompilerHost(
            assetsDirectoryURL: assetsURL,
            moduleCompiler: NoOpJSModuleCompiler(),
            candidateScanner: scanner
        )

        let first = host.compileStylesheet(
            entryCSSPath: "src/index.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(first.error == nil, "Unexpected v4 error: \(first.error ?? "")")
        #expect(first.version.hasPrefix("4."))
        #expect(first.css.contains("--brand"))
        #expect(first.css.contains("#6366f1"))
        #expect(first.css.contains("bg-\\(--brand\\)"))
        #expect(first.css.contains("dark\\:text-white"))
        #expect(first.css.contains("display: flex"))
        #expect(first.css.contains("/@fs"))
        #expect(first.css.contains("inter-latin-wght-normal.woff2"))
        #expect(first.css.contains("data:image/svg+xml"))
        #expect(first.css.contains("https://cdn.example.com/bg.png"))

        // Tailwind v3 JSContext must remain unloaded during v4 compilation!
        let stateAfterV4 = host.loadedContextState
        #expect(stateAfterV4.v4Loaded == true)
        #expect(stateAfterV4.v3Loaded == false)

        // Incremental candidate addition uses cached compiler
        scanner.setCandidates(["bg-(--brand)", "dark:text-white", "flex", "p-4"])
        let second = host.compileStylesheet(
            entryCSSPath: "src/index.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: ["src/App.tsx"]
        )
        #expect(second.error == nil)
        #expect(second.css.contains("padding"))

        // Shrinking candidate guard: removing `p-4` must recreate compiler so `p-4` is NOT retained!
        scanner.setCandidates(["bg-(--brand)", "flex"])
        let third = host.compileStylesheet(
            entryCSSPath: "src/index.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(third.error == nil)
        #expect(third.css.contains("display: flex"))
        #expect(!third.css.contains(".p-4"))

        // Wrap as Vite CSS module
        let viteModule = host.wrapAsViteCSSModule(css: third.css, urlPath: "/src/index.css")
        #expect(viteModule.contains("data-vite-dev-id"))
        #expect(viteModule.contains("/src/index.css"))
        #expect(viteModule.contains("import.meta.hot"))
        #expect(viteModule.contains("accept()"))

        // Evict caches releases v4 JSContext
        host.evictCaches()
        let stateAfterEvict = host.loadedContextState
        #expect(stateAfterEvict.v4Loaded == false)
        #expect(stateAfterEvict.v3Loaded == false)
    }

    @Test("TailwindCompilerHost denies .env, .env.*, .git/, and VibeArborInternal.noindex/db/ in entry or @import")
    func tailwindSandboxDenials() throws {
        let assetsURL = try bunRuntimeAssetsURL()
        let root = try makeTempDirectory(prefix: "m83-tw-sandbox")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try "SECRET=123\n".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "LOCAL=456\n".write(to: root.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)

        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try "body { color: red; }\n".write(to: gitDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try "body { color: red; }\n".write(to: dbDir.appendingPathComponent("state.css"), atomically: true, encoding: .utf8)

        let host = TailwindCompilerHost(
            assetsDirectoryURL: assetsURL,
            moduleCompiler: NoOpJSModuleCompiler(),
            candidateScanner: NoOpTailwindCandidateScanner()
        )

        // Direct entry denials (case-insensitive)
        for deniedPath in [".env", ".ENV.local", ".git/config", "VibeArborInternal.noindex/db/state.css"] {
            let res = host.compileStylesheet(
                entryCSSPath: deniedPath,
                projectRoot: root.path,
                workspaceRoots: [],
                changedPaths: nil
            )
            #expect(res.error != nil, "Expected denial for entryCSSPath '\(deniedPath)'")
        }

        // @import traversal / sensitive file denial
        let envImportCSS = srcDir.appendingPathComponent("bad-env.css")
        try "@import 'tailwindcss';\n@import '../.env';\n".write(to: envImportCSS, atomically: true, encoding: .utf8)
        let envImportRes = host.compileStylesheet(
            entryCSSPath: "src/bad-env.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(envImportRes.error != nil)

        let dbImportCSS = srcDir.appendingPathComponent("bad-db.css")
        try "@import 'tailwindcss';\n@import '../vibearborinternal.noindex/db/state.css';\n".write(to: dbImportCSS, atomically: true, encoding: .utf8)
        let dbImportRes = host.compileStylesheet(
            entryCSSPath: "src/bad-db.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(dbImportRes.error != nil)

        // Symlink escape: src/link.css -> ../.env (both direct entry and @import)
        let linkCSS = srcDir.appendingPathComponent("link.css")
        try FileManager.default.createSymbolicLink(atPath: linkCSS.path, withDestinationPath: "../.env")
        let directSymlinkRes = host.compileStylesheet(
            entryCSSPath: "src/link.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(directSymlinkRes.error != nil, "Expected denial for symlink entry src/link.css -> ../.env")

        let importSymlinkCSS = srcDir.appendingPathComponent("import-symlink.css")
        try "@import 'tailwindcss';\n@import './link.css';\n".write(to: importSymlinkCSS, atomically: true, encoding: .utf8)
        let importSymlinkRes = host.compileStylesheet(
            entryCSSPath: "src/import-symlink.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(importSymlinkRes.error != nil, "Expected denial for @import './link.css' -> ../.env")

        // Symlink escape: url(./link.woff2) -> /etc/passwd must NOT rewrite to /@fs/...
        let linkWoff2 = srcDir.appendingPathComponent("link.woff2")
        try FileManager.default.createSymbolicLink(atPath: linkWoff2.path, withDestinationPath: "/etc/passwd")
        let fontEscapeCSS = srcDir.appendingPathComponent("font-escape.css")
        try """
        @import 'tailwindcss';
        @font-face {
          font-family: 'Escape';
          src: url(./link.woff2) format('woff2');
        }
        """.write(to: fontEscapeCSS, atomically: true, encoding: .utf8)
        let fontEscapeRes = host.compileStylesheet(
            entryCSSPath: "src/font-escape.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(fontEscapeRes.error == nil, "Unexpected error on font-escape.css: \(fontEscapeRes.error ?? "")")
        #expect(!fontEscapeRes.css.contains("/@fs"), "Symlink asset escaping sandbox must not be rewritten to /@fs")
        #expect(!fontEscapeRes.css.contains("/etc/passwd"), "Symlink target /etc/passwd must not leak into compiled CSS")
    }

    @Test("TailwindCompilerHost provides sandboxed require() in @plugin modules and blocks denied relative requires")
    func tailwindV4PluginSandboxedRequire() throws {
        let assetsURL = try bunRuntimeAssetsURL()
        let root = try makeTempDirectory(prefix: "m83-tw-plugin")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try "SECRET=nope\n".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        try """
        module.exports = {
          ruleName: "custom-card",
          color: "#abcdef"
        };
        """.write(to: srcDir.appendingPathComponent("helper.js"), atomically: true, encoding: .utf8)

        try """
        const helper = require("./helper");
        module.exports = function({ addUtilities }) {
          addUtilities({
            ["." + helper.ruleName]: { color: helper.color }
          });
        };
        """.write(to: srcDir.appendingPathComponent("plugin.js"), atomically: true, encoding: .utf8)

        try """
        @import 'tailwindcss';
        @plugin './plugin.js';
        """.write(to: srcDir.appendingPathComponent("index.css"), atomically: true, encoding: .utf8)

        let scanner = MutableCandidateScanner(candidates: ["custom-card"])
        let host = TailwindCompilerHost(
            assetsDirectoryURL: assetsURL,
            moduleCompiler: NoOpJSModuleCompiler(),
            candidateScanner: scanner
        )

        let okRes = host.compileStylesheet(
            entryCSSPath: "src/index.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(okRes.error == nil, "Unexpected @plugin error: \(okRes.error ?? "")")
        #expect(okRes.css.contains(".custom-card"))
        #expect(okRes.css.contains("#abcdef"))

        // Denied relative require inside @plugin must fail
        try """
        require("../.env");
        module.exports = function() {};
        """.write(to: srcDir.appendingPathComponent("bad-plugin.js"), atomically: true, encoding: .utf8)
        try """
        @import 'tailwindcss';
        @plugin './bad-plugin.js';
        """.write(to: srcDir.appendingPathComponent("bad.css"), atomically: true, encoding: .utf8)

        let badRes = host.compileStylesheet(
            entryCSSPath: "src/bad.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(badRes.error != nil, "Expected @plugin require('../.env') to be denied")
    }

    @Test("TailwindCompilerHost lazy-loads Tailwind v3 ONLY for @tailwind directives and releases on evictCaches()")
    func tailwindV3LazyLoadAndConfig() throws {
        let assetsURL = try bunRuntimeAssetsURL()
        let root = try makeTempDirectory(prefix: "m83-tw3")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        module.exports = {
          theme: {
            extend: {
              colors: {
                brand: "#123456"
              }
            }
          }
        };
        """.write(to: root.appendingPathComponent("tailwind.config.js"), atomically: true, encoding: .utf8)

        let entryCSS = root.appendingPathComponent("styles.css")
        try "@tailwind utilities;\n".write(to: entryCSS, atomically: true, encoding: .utf8)

        let scanner = MutableCandidateScanner(candidates: ["text-brand", "flex"])
        let host = TailwindCompilerHost(
            assetsDirectoryURL: assetsURL,
            moduleCompiler: NoOpJSModuleCompiler(),
            candidateScanner: scanner
        )

        #expect(host.loadedContextState.v3Loaded == false)

        let result = host.compileStylesheet(
            entryCSSPath: "styles.css",
            projectRoot: root.path,
            workspaceRoots: [],
            changedPaths: nil
        )
        #expect(result.error == nil, "Unexpected v3 error: \(result.error ?? "")")
        #expect(result.version.hasPrefix("3."))
        #expect(result.css.contains(".text-brand"))
        #expect(result.css.contains("rgb(18 52 86"))
        #expect(result.css.contains("display: flex"))

        let state = host.loadedContextState
        #expect(state.v3Loaded == true)
        #expect(state.v4Loaded == false)

        host.evictCaches()
        #expect(host.loadedContextState == (false, false))
    }

    // MARK: - PackageScriptParser & VibeArborJSRuntime Dispatch

    @Test("PackageScriptParser parses bun --bun vite, --cwd frontend dev -- --port, && chaining, .env VITE_* filtering, cycles, and file fallback")
    func packageScriptParserAndDotEnv() throws {
        let root = try makeTempDirectory(prefix: "m83-scripts")
        defer { try? FileManager.default.removeItem(at: root) }

        let frontend = root.appendingPathComponent("frontend", isDirectory: true)
        try FileManager.default.createDirectory(at: frontend, withIntermediateDirectories: true)

        // Write .env chain in frontend/
        try "VITE_API=https://base.example\nSECRET_KEY=topsecret\n".write(
            to: frontend.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )
        try "VITE_API=https://local.example\n".write(
            to: frontend.appendingPathComponent(".env.local"),
            atomically: true,
            encoding: .utf8
        )
        try "VITE_MODE_FLAG=dev\n".write(
            to: frontend.appendingPathComponent(".env.development"),
            atomically: true,
            encoding: .utf8
        )
        try "VITE_API=https://devlocal.example\n".write(
            to: frontend.appendingPathComponent(".env.development.local"),
            atomically: true,
            encoding: .utf8
        )

        try """
        {
          "name": "frontend-app",
          "scripts": {
            "dev": "rm -rf dist && VITE_INLINE=yes bun --bun vite --port 5173",
            "cycleA": "bun run cycleB",
            "cycleB": "bun run cycleA",
            "video": "npx remotion render"
          }
        }
        """.write(to: frontend.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        // 1. Direct `bun --bun vite --host`
        let directVite = PackageScriptParser.parseCLI(
            argv: ["bun", "--bun", "vite", "--host"],
            cwd: frontend.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(directPlan) = directVite else {
            Issue.record("Expected direct vite plan")
            return
        }
        #expect(directPlan.steps.count == 1)
        if case let .startDevServer(req) = directPlan.steps[0] {
            #expect(req.allowLAN == true)
            #expect(req.port == 5173)
            #expect(req.defines["import.meta.env.VITE_API"] == #""https://devlocal.example""#)
            #expect(req.defines["import.meta.env.VITE_MODE_FLAG"] == #""dev""#)
            #expect(req.defines["import.meta.env.SECRET_KEY"] == nil)
            #expect(req.extraEnv["SECRET_KEY"] == "topsecret")
        } else {
            Issue.record("Expected startDevServer step")
        }

        // 2. `bun run --cwd frontend dev -- --port 4000` with && chaining
        let chainedPlanResult = PackageScriptParser.parseCLI(
            argv: ["bun", "run", "--cwd", "frontend", "dev", "--", "--port", "4000"],
            cwd: root.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(chainedPlan) = chainedPlanResult else {
            Issue.record("Expected chained plan")
            return
        }
        let canonicalFrontendPath = try SandboxPolicy.normalize(frontend.path)
        #expect(chainedPlan.steps.count == 2)
        #expect(chainedPlan.steps[0] == .shellCommand(command: "rm -rf dist", cwd: canonicalFrontendPath, env: chainedPlan.serverEnv))
        if case let .startDevServer(req) = chainedPlan.steps[1] {
            #expect(req.port == 4000)
            #expect(req.rootPath == canonicalFrontendPath)
            #expect(req.defines["import.meta.env.VITE_INLINE"] == #""yes""#)
            #expect(req.defines["import.meta.env.SECRET_KEY"] == nil)
        } else {
            Issue.record("Expected second step to be startDevServer")
        }

        // 3. Recursion cycle detection
        let cycleResult = PackageScriptParser.parseCLI(
            argv: ["bun", "run", "--cwd", "frontend", "cycleA"],
            cwd: root.path,
            env: [:],
            sandboxRoot: root.path
        )
        if case let .failure(err) = cycleResult {
            #expect(err.localizedDescription.contains("cycle"))
        } else {
            Issue.record("Expected recursion cycle error")
        }
    }

    @Test("VibeArborJSRuntime executes package scripts, prints detached Vite ready output, falls back to file execution, and errors cleanly on unsupported tools")
    func jsRuntimePackageScriptExecutionAndFallback() async throws {
        let root = try makeTempDirectory(prefix: "m83-runtime")
        defer { try? FileManager.default.removeItem(at: root) }

        let distDir = root.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)
        try "old".write(to: distDir.appendingPathComponent("bundle.js"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "demo",
          "scripts": {
            "dev": "rm -rf dist && vite --port 5175",
            "render": "remotion render src/index.ts"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try "console.log('file-fallback-ok');\n".write(
            to: root.appendingPathComponent("hello.ts"),
            atomically: true,
            encoding: .utf8
        )

        let capturedRequests = CapturedLaunchRequests()
        let runtime = VibeArborJSRuntime(
            onStartDevServer: { req in
                await capturedRequests.append(req)
                return DevServerLaunchResult(
                    started: true,
                    port: req.port,
                    urlString: "http://127.0.0.1:\(req.port)/",
                    durationMs: 42
                )
            }
        )

        // 1. `bun run dev` removes dist/ and prints detached Vite output
        let devRes = await runtime.executeAsync(
            argv: ["bun", "run", "dev"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(devRes.exitCode == 0, "stderr: \(devRes.stderr)")
        #expect(!FileManager.default.fileExists(atPath: distDir.path))
        #expect(devRes.stdout.contains("VITE (VibeArbor) ready in 42 ms"))
        #expect(devRes.stdout.contains("http://127.0.0.1:5175/"))
        #expect(devRes.stdout.contains("varbor dev-server stop"))

        let requests = await capturedRequests.snapshot()
        #expect(requests.count == 1)
        #expect(requests.first?.port == 5175)

        // 2. `bun run hello.ts` falls back to file execution when not in package.json scripts
        let fileRes = await runtime.executeAsync(
            argv: ["bun", "run", "hello.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(fileRes.exitCode == 0)
        #expect(fileRes.stdout.contains("file-fallback-ok"))

        // 3. `bun run render` fails cleanly explaining iPadOS scope
        let unsupportedRes = await runtime.executeAsync(
            argv: ["bun", "run", "render"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(unsupportedRes.exitCode == 1)
        #expect(unsupportedRes.stderr.contains("remotion"))
        #expect(unsupportedRes.stderr.contains("iPadOS"))

        // 4. Port fallback prints "Port <requested> is in use, trying another one..."
        let fallbackRuntime = VibeArborJSRuntime(
            onStartDevServer: { req in
                DevServerLaunchResult(
                    started: true,
                    port: req.port &+ 1,
                    urlString: "http://127.0.0.1:\(req.port &+ 1)/",
                    durationMs: 17
                )
            }
        )
        let fallbackRes = await fallbackRuntime.executeAsync(
            argv: ["bun", "run", "dev"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(fallbackRes.exitCode == 0, "stderr: \(fallbackRes.stderr)")
        #expect(fallbackRes.stdout.contains("Port 5175 is in use, trying another one..."))
        #expect(fallbackRes.stdout.contains("VITE (VibeArbor) ready in 17 ms"))
        #expect(fallbackRes.stdout.contains("http://127.0.0.1:5176/"))
    }

    // MARK: - InternalCLIRouter `dev-server`

    @Test("InternalCLIRouter routes varbor dev-server {status|start|stop|logs} and rejects invalid actions")
    func internalCLIRouterDevServer() async {
        let recorded = RecordedCLICalls()
        let router = InternalCLIRouter(
            devServerHandler: { args, cwd in
                await recorded.append(args.joined(separator: " "))
                return ShellExecutionResult(exitCode: 0, stdout: "dev-server:\(args.joined(separator: " "))\n", stderr: "", updatedCwd: cwd)
            }
        )

        for action in ["status", "start", "stop", "logs"] {
            let res = await router.execute(argv: ["varbor", "dev-server", action], cwd: "/tmp")
            #expect(res.exitCode == 0)
            #expect(res.stdout == "dev-server:\(action)\n")
        }

        // Bare `varbor dev-server` defaults to `status`
        let bareRes = await router.execute(argv: ["varbor", "dev-server"], cwd: "/tmp")
        #expect(bareRes.exitCode == 0)
        #expect(bareRes.stdout == "dev-server:status\n")

        // Unknown action exits with 2
        let badRes = await router.execute(argv: ["varbor", "dev-server", "restart"], cwd: "/tmp")
        #expect(badRes.exitCode == 2)

        // Default router without devServerHandler returns clear unavailable message
        let defaultRouter = InternalCLIRouter()
        let unconfigured = await defaultRouter.execute(argv: ["varbor", "dev-server", "status"], cwd: "/tmp")
        #expect(unconfigured.exitCode == 1)
        #expect(unconfigured.stderr.lowercased().contains("unavailable"))

        let calls = await recorded.snapshot()
        #expect(calls == ["status", "start", "stop", "logs", "status"])
    }

    // MARK: - OmpVfsBridge.onFilesMutated 150ms Debounce

    @Test("OmpVfsBridge.onFilesMutated batches rapid workspace writes/mkdir/rename/rm within 150ms debounce")
    func ompVfsBridgeOnFilesMutatedDebounce() async throws {
        let root = try makeTempDirectory(prefix: "m83-vfs-debounce")
        defer { try? FileManager.default.removeItem(at: root) }

        let container = AppGroupContainer(rootURL: root, isUsingFallback: true)
        let layout = try container.prepareDirectoryLayout()
        let worktree = layout.worktrees.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)

        let batchRecorder = MutationBatchRecorder()
        let bridge = OmpVfsBridge(
            appGroupContainer: container,
            allowedWorktreeRoots: [layout.repos, layout.worktrees],
            protectedDBURL: layout.db
        )
        bridge.onFilesMutated = { paths in
            batchRecorder.record(paths)
        }

        // Perform rapid mutations inside workspace
        let writeA = await bridge.handleAsyncOp(
            ["op": "write", "path": "src/a.ts", "contentBase64": Data("export const a = 1;".utf8).base64EncodedString()],
            worktreeRoot: worktree.path,
            canMutateWorktree: true
        )
        #expect(writeA["ok"] as? Bool == true)

        let writeB = await bridge.handleAsyncOp(
            ["op": "write", "path": "src/b.ts", "contentBase64": Data("export const b = 2;".utf8).base64EncodedString()],
            worktreeRoot: worktree.path,
            canMutateWorktree: true
        )
        #expect(writeB["ok"] as? Bool == true)

        let renameB = await bridge.handleAsyncOp(
            ["op": "rename", "path": "src/b.ts", "newPath": "src/b2.ts"],
            worktreeRoot: worktree.path,
            canMutateWorktree: true
        )
        #expect(renameB["ok"] as? Bool == true)

        let rmB2 = await bridge.handleAsyncOp(
            ["op": "rm", "path": "src/b2.ts"],
            worktreeRoot: worktree.path,
            canMutateWorktree: true
        )
        #expect(rmB2["ok"] as? Bool == true)

        // Wait past the 150ms debounce window
        try await Task.sleep(for: .milliseconds(350))

        let batches = batchRecorder.snapshot()
        #expect(batches.count == 1, "Expected 1 debounced batch, got \(batches.count)")
        let paths = batches.first ?? []
        #expect(paths.contains(where: { $0.hasSuffix("/src/a.ts") }))
        #expect(paths.contains(where: { $0.hasSuffix("/src/b.ts") }))
        #expect(paths.contains(where: { $0.hasSuffix("/src/b2.ts") }))
    }

    // MARK: - FetchURLSecurityPolicy (Proxy Initial Target & Redirect SSRF)

    @Test("FetchURLSecurityPolicy enforces proxy initial-target rules, redirect SSRF CIDRs, loopback cross-origin denial, and Authorization stripping")
    func fetchURLSecurityPolicyProxyAndRedirectValidation() throws {
        // Initial proxy target host blocking (169.254.0.0/16, 0.0.0.0/8, ::) while allowing loopback
        for blockedInitial in ["169.254.169.254", "0.0.0.0", "0.1.2.3", "::", "[::]", "::ffff:169.254.169.254", "::ffff:0.0.0.0"] {
            #expect(FetchURLSecurityPolicy.isBlockedInitialProxyHost(blockedInitial), "Expected initial host '\(blockedInitial)' to be blocked")
        }
        for allowedInitial in ["127.0.0.1", "localhost", "::1", "192.168.1.20", "api.example.com"] {
            #expect(!FetchURLSecurityPolicy.isBlockedInitialProxyHost(allowedInitial), "Expected initial host '\(allowedInitial)' to be allowed")
        }

        // Redirects to private/CGNAT/link-local/metadata/unspecified/multicast/IPv4-mapped targets are rejected
        let publicInitial = try #require(URL(string: "https://api.example.com/v1/items"))
        let blockedRedirectURLs = [
            "http://10.0.0.1/admin",
            "https://172.16.0.1/",
            "https://192.168.1.1/",
            "https://100.64.0.1/",
            "http://169.254.169.254/latest/meta-data/",
            "http://0.0.0.0:8080/",
            "http://[fe80::1]/",
            "http://[fc00::1]/",
            "http://[::]/",
            "http://[ff02::1]/",
            "http://224.0.0.1/",
            "http://[::ffff:169.254.169.254]/",
            "http://[::ffff:10.0.0.1]/",
            // Cross-origin redirects to loopback when initial target was NOT loopback
            "http://127.0.0.1:3001/",
            "http://127.0.0.2:8080/",
            "http://localhost:5173/",
            "http://[::1]:5173/",
            "http://[::ffff:127.0.0.1]:3001/",
        ]
        for raw in blockedRedirectURLs {
            let redirectURL = try #require(URL(string: raw))
            var req = URLRequest(url: redirectURL)
            req.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            let outcome = FetchURLSecurityPolicy.validateProxyRedirect(
                initialURL: publicInitial,
                currentURL: publicInitial,
                redirectRequest: req
            )
            #expect(outcome == nil, "Expected proxy redirect to '\(raw)' to be rejected")
        }

        // Loopback redirect is allowed when initial proxy target WAS loopback
        let loopbackInitial = try #require(URL(string: "http://127.0.0.1:3001/api"))
        var loopbackRedirectReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:3001/login")))
        loopbackRedirectReq.setValue("Bearer local-token", forHTTPHeaderField: "Authorization")
        let sameOriginLoopback = FetchURLSecurityPolicy.validateProxyRedirect(
            initialURL: loopbackInitial,
            currentURL: loopbackInitial,
            redirectRequest: loopbackRedirectReq
        )
        #expect(sameOriginLoopback != nil)
        #expect(sameOriginLoopback?.value(forHTTPHeaderField: "Authorization") == "Bearer local-token")

        // Cross-origin public redirect strips Authorization
        var crossOriginReq = URLRequest(url: try #require(URL(string: "https://cdn.other.example/asset")))
        crossOriginReq.setValue("Bearer top-secret", forHTTPHeaderField: "Authorization")
        let sanitizedCrossOrigin = FetchURLSecurityPolicy.validateProxyRedirect(
            initialURL: publicInitial,
            currentURL: publicInitial,
            redirectRequest: crossOriginReq
        )
        #expect(sanitizedCrossOrigin != nil)
        #expect(sanitizedCrossOrigin?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    // MARK: - SandboxPolicy.resolveConfinedAPIFile

    @Test("SandboxPolicy.resolveConfinedAPIFile confines api/* routes, blocks dotfiles, denied patterns, and symlink escapes")
    func localAPIRouteConfinementAndDotfileProtection() throws {
        let root = try makeTempDirectory(prefix: "m83-api-confine")
        defer { try? FileManager.default.removeItem(at: root) }

        let apiDir = root.appendingPathComponent("api", isDirectory: true)
        let nestedDir = apiDir.appendingPathComponent("nested", isDirectory: true)
        let hiddenDir = apiDir.appendingPathComponent(".hidden", isDirectory: true)
        let gitDir = apiDir.appendingPathComponent(".git", isDirectory: true)
        let dbDir = apiDir.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)

        try "export default () => 'root';".write(to: apiDir.appendingPathComponent("index.ts"), atomically: true, encoding: .utf8)
        try "export default () => 'hello';".write(to: apiDir.appendingPathComponent("hello.ts"), atomically: true, encoding: .utf8)
        try "export default () => 'nested';".write(to: nestedDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        try "SECRET=1".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "SECRET=2".write(to: apiDir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "SECRET=3".write(to: apiDir.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)
        try "export default () => 'hidden';".write(to: hiddenDir.appendingPathComponent("secret.ts"), atomically: true, encoding: .utf8)
        try "export default () => 'dotfile';".write(to: apiDir.appendingPathComponent(".secret.ts"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/main".write(to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try "export default () => 'db';".write(to: dbDir.appendingPathComponent("leak.ts"), atomically: true, encoding: .utf8)

        // Symlink escapes inside api/
        try FileManager.default.createSymbolicLink(
            atPath: apiDir.appendingPathComponent("escape.ts").path,
            withDestinationPath: "/etc/passwd"
        )
        try FileManager.default.createSymbolicLink(
            atPath: apiDir.appendingPathComponent("envlink.ts").path,
            withDestinationPath: "../.env"
        )
        try FileManager.default.createSymbolicLink(
            atPath: apiDir.appendingPathComponent("dotlink.ts").path,
            withDestinationPath: ".secret.ts"
        )

        // Valid routes resolve canonically inside apiRoot
        let resolvedIndex = SandboxPolicy.resolveConfinedAPIFile(for: "/api", rootPath: root.path)
        #expect(resolvedIndex?.hasSuffix("/api/index.ts") == true)
        let resolvedHello = SandboxPolicy.resolveConfinedAPIFile(for: "/api/hello", rootPath: root.path)
        #expect(resolvedHello?.hasSuffix("/api/hello.ts") == true)
        let resolvedNested = SandboxPolicy.resolveConfinedAPIFile(for: "/api/nested", rootPath: root.path)
        #expect(resolvedNested?.hasSuffix("/api/nested/index.js") == true)

        // Denied routes (dotfiles, percent-encoded dots, traversal, .git, db, symlinks)
        let deniedRoutes = [
            "/api/.env",
            "/api/.env.local",
            "/api/%2eenv",
            "/api/.secret.ts",
            "/api/.hidden/secret",
            "/api/.git/HEAD",
            "/api/VibeArborInternal.noindex/db/leak",
            "/api/../.env",
            "/api/escape",
            "/api/escape.ts",
            "/api/envlink",
            "/api/dotlink",
        ]
        for route in deniedRoutes {
            #expect(
                SandboxPolicy.resolveConfinedAPIFile(for: route, rootPath: root.path) == nil,
                "Expected API route '\(route)' to be denied"
            )
        }
    }
}

// MARK: - Test Doubles

private final class MutableCandidateScanner: TailwindCandidateScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var candidates: [String]

    init(candidates: [String]) {
        self.candidates = candidates
    }

    func setCandidates(_ next: [String]) {
        lock.withLock { candidates = next }
    }

    func scanCandidates(rootPath: String, changedPaths: [String]) -> [String] {
        lock.withLock { candidates }
    }
}

private actor CapturedLaunchRequests {
    private var requests: [DevServerLaunchRequest] = []
    func append(_ req: DevServerLaunchRequest) { requests.append(req) }
    func snapshot() -> [DevServerLaunchRequest] { requests }
}

private actor RecordedCLICalls {
    private var items: [String] = []
    func append(_ item: String) { items.append(item) }
    func snapshot() -> [String] { items }
}

private final class MutationBatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[String]] = []

    func record(_ batch: [String]) {
        lock.withLock { batches.append(batch) }
    }

    func snapshot() -> [[String]] {
        lock.withLock { batches }
    }
}
