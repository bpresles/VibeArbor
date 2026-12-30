import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

private final class RecordingProductionBundler: ProductionBundling, @unchecked Sendable {
    private let lock = NSLock()
    private var _recordedConfigs: [ProductionBuildConfig] = []
    private var _recordedEvents: [ProductionBundlerHookEvent] = []
    private let hookDriver: (@Sendable (ProductionBuildConfig, (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?) -> ProductionBuildReport)?

    init(
        hookDriver: (@Sendable (ProductionBuildConfig, (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?) -> ProductionBuildReport)? = nil
    ) {
        self.hookDriver = hookDriver
    }

    var recordedConfigs: [ProductionBuildConfig] {
        lock.withLock { _recordedConfigs }
    }

    var recordedEvents: [ProductionBundlerHookEvent] {
        lock.withLock { _recordedEvents }
    }

    func recordEvent(_ event: ProductionBundlerHookEvent) {
        lock.withLock { _recordedEvents.append(event) }
    }

    func buildBundle(
        config: ProductionBuildConfig,
        pluginHandler: (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?
    ) -> ProductionBuildReport {
        lock.withLock {
            _recordedConfigs.append(config)
        }
        if let hookDriver {
            return hookDriver(config, pluginHandler)
        }
        let fileName = config.entryFileNames?
            .replacingOccurrences(of: "[name]", with: config.input.first?.name ?? "index")
            .replacingOccurrences(of: "[hash]", with: "deadbeef")
            ?? "assets/index-deadbeef.js"
        let fullOut = (config.outDir as NSString).appendingPathComponent(fileName)
        let parent = (fullOut as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try? "export const ok = true;\n".write(toFile: fullOut, atomically: true, encoding: .utf8)

        return ProductionBuildReport(
            exitCode: 0,
            outputs: [
                ProductionBuildOutputItem(
                    fileName: fileName,
                    kind: "chunk",
                    isEntry: true,
                    isDynamicEntry: false,
                    imports: [],
                    dynamicImports: [],
                    sizeBytes: 24,
                    sourceMapFile: nil
                ),
            ],
            warnings: [],
            error: nil
        )
    }

    func minifyModule(source: String, filename: String, optionsJSON: String) -> JSTransformOutput {
        _ = filename
        _ = optionsJSON
        return JSTransformOutput(exitCode: 0, code: source.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

@Suite("M18 Production Build, Bundling & ViteBuildOrchestrator", .jsRuntimeGate)
struct M18ProductionBundlerTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("NoOpJSModuleCompiler reports unavailable defaults for ProductionBundling")
    func noOpCompilerProductionBundlingDefaults() {
        let compiler = NoOpJSModuleCompiler()
        let report = compiler.buildBundle(
            config: ProductionBuildConfig(
                sandboxRoot: "/tmp",
                cwd: "/tmp",
                input: [ProductionBuildInput(import: "main.ts")]
            ),
            pluginHandler: nil
        )
        #expect(report.exitCode == 1)
        #expect(report.error?.contains("VibeArborRuntimeFullFFI") == true)

        let minified = compiler.minifyModule(source: "const x = 1;", filename: "a.js", optionsJSON: "{}")
        #expect(minified.exitCode == 1)
        #expect(minified.error?.contains("VibeArborRuntimeFullFFI") == true)
    }

    @Test("PackageScriptParser emits .jsRuntime for vite build and vite build --ssr")
    func packageScriptParserEmitsJSRuntimeForViteBuild() throws {
        let root = try makeTempDir(prefix: "m18-pkg-parser")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        {
          "name": "comparateur",
          "scripts": {
            "build": "vite build",
            "build:ssr": "vite build --ssr src/entry-server.ts --outDir dist/server"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let clientRes = PackageScriptParser.parseScript(name: "build", cwd: root.path, sandboxRoot: root.path)
        guard case let .success(clientPlan) = clientRes else {
            Issue.record("Expected build script to parse")
            return
        }
        #expect(clientPlan.steps.count == 1)
        if case let .jsRuntime(argv, _, _) = clientPlan.steps[0] {
            #expect(argv == ["vite", "build"])
        } else {
            Issue.record("Expected .jsRuntime for vite build, got \(clientPlan.steps[0])")
        }

        let ssrRes = PackageScriptParser.parseScript(name: "build:ssr", cwd: root.path, sandboxRoot: root.path)
        guard case let .success(ssrPlan) = ssrRes else {
            Issue.record("Expected build:ssr script to parse")
            return
        }
        #expect(ssrPlan.steps.count == 1)
        if case let .jsRuntime(argv, _, _) = ssrPlan.steps[0] {
            #expect(argv == ["vite", "build", "--ssr", "src/entry-server.ts", "--outDir", "dist/server"])
        } else {
            Issue.record("Expected .jsRuntime for vite build --ssr, got \(ssrPlan.steps[0])")
        }
    }

    @Test("ViteBuildOrchestrator client build: vite.config.ts, .env VITE_* filtering, public/ copy, CSS, assets, index.html rewrite, manifest")
    func clientViteBuildOrchestration() async throws {
        let root = try makeTempDir(prefix: "m18-vite-client")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let publicDir = root.appendingPathComponent("public", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: publicDir, withIntermediateDirectories: true)

        // Public static asset
        try "User-agent: *\nAllow: /\n".write(
            to: publicDir.appendingPathComponent("robots.txt"),
            atomically: true,
            encoding: .utf8
        )

        // .env chain with secret that must NEVER leak into browser defines
        try """
        VITE_APP_NAME=ComparateurProgrammes2027
        SECRET_API_KEY=must-not-leak
        """.write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try """
        VITE_APP_NAME=ComparateurProd
        DATABASE_URL=postgres://secret
        """.write(to: root.appendingPathComponent(".env.production"), atomically: true, encoding: .utf8)

        // vite.config.ts using defineConfig + @vitejs/plugin-react + @tailwindcss/vite + unknown plugin warning
        try """
        import { defineConfig } from "vite";
        import react from "@vitejs/plugin-react";
        import tailwindcss from "@tailwindcss/vite";
        import customPlugin from "vite-plugin-custom-demo";

        export default defineConfig({
          base: "/app/",
          plugins: [react(), tailwindcss(), customPlugin()],
          resolve: {
            alias: { "@": "./src" }
          },
          build: {
            outDir: "dist",
            assetsDir: "assets",
            manifest: true,
            sourcemap: "linked",
            assetsInlineLimit: 32
          }
        });
        """.write(to: root.appendingPathComponent("vite.config.ts"), atomically: true, encoding: .utf8)

        try """
        <!doctype html>
        <html>
          <head>
            <title>Comparateur</title>
            <link rel="stylesheet" href="/src/styles.css" />
          </head>
          <body>
            <div id="root"></div>
            <script type="module" src="/src/main.tsx"></script>
          </body>
        </html>
        """.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        try "/* banner */\nbody {\n  color: #111827;\n  margin: 0px;\n}\n".write(
            to: srcDir.appendingPathComponent("styles.css"),
            atomically: true,
            encoding: .utf8
        )
        try "export const rawText = 'hello raw';\n".write(
            to: srcDir.appendingPathComponent("snippet.txt"),
            atomically: true,
            encoding: .utf8
        )
        try Data(repeating: 0x41, count: 64).write(to: srcDir.appendingPathComponent("large.png"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: srcDir.appendingPathComponent("tiny.png"))
        try "import './styles.css';\nconsole.log('app');\n".write(
            to: srcDir.appendingPathComponent("main.tsx"),
            atomically: true,
            encoding: .utf8
        )

        // Pre-seed stale file in dist/ to verify emptyOutDir cleanup
        let distDir = root.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)
        try "stale".write(to: distDir.appendingPathComponent("stale.txt"), atomically: true, encoding: .utf8)

        let bundler = RecordingProductionBundler { config, pluginHandler in
            // Exercise pluginHandler hooks for ?raw, ?url, ?inline, small/large PNG, and CSS
            let rawResolve = pluginHandler?(ProductionBundlerHookEvent(
                hook: "resolve_id",
                specifier: "@/snippet.txt?raw",
                importer: srcDir.appendingPathComponent("main.tsx").path
            ))
            #expect(rawResolve?.resolvedId?.hasSuffix("/src/snippet.txt?raw") == true)

            let rawLoad = pluginHandler?(ProductionBundlerHookEvent(
                hook: "load",
                id: rawResolve?.resolvedId,
                rawId: srcDir.appendingPathComponent("snippet.txt").path
            ))
            #expect(rawLoad?.code?.contains("hello raw") == true)

            let tinyLoad = pluginHandler?(ProductionBundlerHookEvent(
                hook: "load",
                id: srcDir.appendingPathComponent("tiny.png").path,
                rawId: srcDir.appendingPathComponent("tiny.png").path
            ))
            #expect(tinyLoad?.code?.contains("data:image/png;base64,") == true)

            let largeLoad = pluginHandler?(ProductionBundlerHookEvent(
                hook: "load",
                id: srcDir.appendingPathComponent("large.png").path,
                rawId: srcDir.appendingPathComponent("large.png").path
            ))
            #expect(largeLoad?.code?.contains("/app/assets/large-") == true)

            let urlLoad = pluginHandler?(ProductionBundlerHookEvent(
                hook: "load",
                id: srcDir.appendingPathComponent("snippet.txt").path + "?url",
                rawId: srcDir.appendingPathComponent("snippet.txt").path
            ))
            #expect(urlLoad?.code?.contains("/app/assets/snippet-") == true)

            let inlineLoad = pluginHandler?(ProductionBundlerHookEvent(
                hook: "load",
                id: srcDir.appendingPathComponent("large.png").path + "?inline",
                rawId: srcDir.appendingPathComponent("large.png").path
            ))
            #expect(inlineLoad?.code?.contains("data:image/png;base64,") == true)

            // Write synthetic entry + vendor chunk
            let assetsOut = URL(fileURLWithPath: config.outDir).appendingPathComponent("assets", isDirectory: true)
            try? FileManager.default.createDirectory(at: assetsOut, withIntermediateDirectories: true)
            try? "console.log('entry');".write(to: assetsOut.appendingPathComponent("main-abc12345.js"), atomically: true, encoding: .utf8)
            try? "export const v=1;".write(to: assetsOut.appendingPathComponent("vendor-11223344.js"), atomically: true, encoding: .utf8)

            return ProductionBuildReport(
                exitCode: 0,
                outputs: [
                    ProductionBuildOutputItem(
                        fileName: "assets/main-abc12345.js",
                        kind: "chunk",
                        isEntry: true,
                        imports: ["assets/vendor-11223344.js"],
                        sizeBytes: 21
                    ),
                    ProductionBuildOutputItem(
                        fileName: "assets/vendor-11223344.js",
                        kind: "chunk",
                        isEntry: false,
                        sizeBytes: 17
                    ),
                ]
            )
        }

        let runtime = VibeArborJSRuntime(productionBundler: bundler)
        let res = await runtime.executeAsync(
            argv: ["vite", "build"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )

        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains("Ignoring unsupported Vite plugin/package 'vite-plugin-custom-demo'"))
        #expect(!FileManager.default.fileExists(atPath: distDir.appendingPathComponent("stale.txt").path))
        #expect(FileManager.default.fileExists(atPath: distDir.appendingPathComponent("robots.txt").path))

        // Verify recorded ProductionBuildConfig
        let cfg = try #require(bundler.recordedConfigs.first)
        #expect(cfg.platform == "browser")
        #expect(cfg.format == "esm")
        #expect(cfg.sourcemap == "linked")
        #expect(cfg.define["process.env.NODE_ENV"] == #""production""#)
        #expect(cfg.define["import.meta.env.MODE"] == #""production""#)
        #expect(cfg.define["import.meta.env.PROD"] == "true")
        #expect(cfg.define["import.meta.env.DEV"] == "false")
        #expect(cfg.define["import.meta.env.BASE_URL"] == #""/app/""#)
        #expect(cfg.define["import.meta.env.VITE_APP_NAME"] == #""ComparateurProd""#)
        #expect(cfg.define["import.meta.env.SECRET_API_KEY"] == nil)
        #expect(cfg.define["import.meta.env.DATABASE_URL"] == nil)

        // Verify rewritten index.html
        let outHTML = try String(contentsOf: distDir.appendingPathComponent("index.html"), encoding: .utf8)
        #expect(outHTML.contains(#"<script type="module" crossorigin src="/app/assets/main-abc12345.js"></script>"#))
        #expect(outHTML.contains(#"<link rel="modulepreload" crossorigin href="/app/assets/vendor-11223344.js">"#))
        #expect(outHTML.contains(#"<link rel="stylesheet" crossorigin href="/app/assets/styles-"#))
        #expect(!outHTML.contains(#"src="/src/main.tsx""#))

        // Verify minified CSS exists in dist/assets/
        let assetFiles = try FileManager.default.contentsOfDirectory(atPath: distDir.appendingPathComponent("assets").path)
        let cssFile = try #require(assetFiles.first(where: { $0.hasSuffix(".css") }))
        let cssContents = try String(contentsOf: distDir.appendingPathComponent("assets/\(cssFile)"), encoding: .utf8)
        #expect(!cssContents.contains("/* banner */"))
        #expect(cssContents.contains("color:#111827"))

        // Verify .vite/manifest.json exists and contains entry + css
        let manifestData = try Data(contentsOf: distDir.appendingPathComponent(".vite/manifest.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        #expect(manifest["src/main.tsx"] != nil)
    }

    @Test("ViteBuildOrchestrator SSR build configures node platform, format, and externals")
    func ssrViteBuildConfiguration() async throws {
        let root = try makeTempDir(prefix: "m18-vite-ssr")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        try """
        {
          "name": "ssr-app",
          "type": "module",
          "dependencies": {
            "react": "^19.0.0",
            "marked": "^15.0.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        export default {
          ssr: {
            noExternal: ["marked"]
          }
        };
        """.write(to: root.appendingPathComponent("vite.config.js"), atomically: true, encoding: .utf8)

        try "export function render() { return '<p>ssr</p>'; }\n".write(
            to: srcDir.appendingPathComponent("entry-server.ts"),
            atomically: true,
            encoding: .utf8
        )

        let bundler = RecordingProductionBundler()
        let runtime = VibeArborJSRuntime(productionBundler: bundler)
        let res = await runtime.executeAsync(
            argv: ["vite", "build", "--ssr", "src/entry-server.ts", "--outDir", "dist/server"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )

        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        let cfg = try #require(bundler.recordedConfigs.first)
        #expect(cfg.platform == "node")
        #expect(cfg.format == "esm")
        #expect(cfg.splitting == false)
        #expect(cfg.define["import.meta.env.SSR"] == "true")
        #expect(cfg.external.contains("node:*"))
        #expect(cfg.external.contains("bun:*"))
        #expect(cfg.external.contains("fs"))
        #expect(cfg.external.contains("react"))
        #expect(!cfg.external.contains("marked"))
    }

    @Test("ViteBuildOrchestrator refuses outDir escaping sandboxRoot or targeting root/.git")
    func outDirSandboxConfinement() throws {
        let root = try makeTempDir(prefix: "m18-outdir-sandbox")
        defer { try? FileManager.default.removeItem(at: root) }

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let normalizedRoot = try SandboxPolicy.normalize(root.path)

        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely("../outside", cwd: normalizedRoot, sandbox: sandbox).get()) == nil)
        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely(".", cwd: normalizedRoot, sandbox: sandbox).get()) == nil)
        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely(".git/hooks", cwd: normalizedRoot, sandbox: sandbox).get()) == nil)
        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely("VibeArborInternal.noindex/db", cwd: normalizedRoot, sandbox: sandbox).get()) == nil)

        let valid = try ViteBuildOrchestrator.resolveOutDirSafely("dist/client", cwd: normalizedRoot, sandbox: sandbox).get()
        #expect(valid == "\(normalizedRoot)/dist/client")
    }

    @Test("bun build, rolldown, and rollup CLI flags map cleanly to ProductionBundling")
    func directBundlerCLIFlags() async throws {
        let root = try makeTempDir(prefix: "m18-direct-cli")
        defer { try? FileManager.default.removeItem(at: root) }

        let bundler = RecordingProductionBundler()
        let runtime = VibeArborJSRuntime(productionBundler: bundler)
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let bunBuildRes = await runtime.executeAsync(
            argv: [
                "bun", "build", "src/index.ts",
                "--outdir", "out/bun",
                "--target=node",
                "--format=cjs",
                "--minify",
                "--sourcemap=inline",
                "--external", "fsevents,chokidar",
                "--define", "APP_ENV=\"prod\"",
            ],
            cwd: root.path,
            env: env
        )
        #expect(bunBuildRes.exitCode == 0, "stderr: \(bunBuildRes.stderr)")

        let rolldownRes = await runtime.executeAsync(
            argv: [
                "rolldown", "-i", "src/app.ts",
                "--dir", "out/rolldown",
                "-f", "esm",
                "-p", "browser",
                "--splitting",
                "--production",
            ],
            cwd: root.path,
            env: env
        )
        #expect(rolldownRes.exitCode == 0, "stderr: \(rolldownRes.stderr)")

        let rollupRes = await runtime.executeAsync(
            argv: [
                "rollup", "src/lib.ts",
                "-o", "out/rollup/bundle.js",
                "-f", "iife",
                "-n", "MyLib",
            ],
            cwd: root.path,
            env: env
        )
        #expect(rollupRes.exitCode == 0, "stderr: \(rollupRes.stderr)")

        let configs = bundler.recordedConfigs
        #expect(configs.count == 3)

        #expect(configs[0].platform == "node")
        #expect(configs[0].format == "cjs")
        #expect(configs[0].minify == true)
        #expect(configs[0].sourcemap == "inline")
        #expect(configs[0].external == ["fsevents", "chokidar"])
        #expect(configs[0].define["APP_ENV"] == #""prod""#)

        #expect(configs[1].platform == "browser")
        #expect(configs[1].format == "esm")
        #expect(configs[1].splitting == true)
        #expect(configs[1].minify == true)

        #expect(configs[2].format == "iife")
        #expect(configs[2].globalName == "MyLib")
        #expect(configs[2].entryFileNames == "bundle.js")
    }

    @Test("ViteBuildOrchestrator rejects outDir ancestor of cwd, assetsDir/template traversal, invalid mode, and publicDir symlink escapes")
    func securityRegressionsAncestorAssetsDirPublicSymlink() async throws {
        let root = try makeTempDir(prefix: "m18-sec-reg")
        defer { try? FileManager.default.removeItem(at: root) }

        let sub = root.appendingPathComponent("packages/web", isDirectory: true)
        let srcDir = sub.appendingPathComponent("src", isDirectory: true)
        let publicDir = sub.appendingPathComponent("public", isDirectory: true)
        let secretDir = root.appendingPathComponent("secrets", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: publicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        try "TOP_SECRET".write(to: secretDir.appendingPathComponent("key.txt"), atomically: true, encoding: .utf8)
        try "console.log(1);".write(to: srcDir.appendingPathComponent("main.ts"), atomically: true, encoding: .utf8)
        try "<script type=\"module\" src=\"/src/main.ts\"></script>".write(
            to: sub.appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let normalizedSub = try SandboxPolicy.normalize(sub.path)

        // 1. outDir ancestor of cwd (`..` resolves to `packages`, which is ancestor of `packages/web`)
        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely("..", cwd: normalizedSub, sandbox: sandbox).get()) == nil)
        #expect((try? ViteBuildOrchestrator.resolveOutDirSafely("../..", cwd: normalizedSub, sandbox: sandbox).get()) == nil)

        // 2. assetsDir & filename template traversal validation
        #expect((try? ViteBuildOrchestrator.validateRelativeOutputSubpath("../escape", label: "assetsDir").get()) == nil)
        #expect((try? ViteBuildOrchestrator.validateRelativeOutputSubpath("/abs", label: "assetsDir").get()) == nil)
        #expect((try? ViteBuildOrchestrator.validateRelativeOutputSubpath("a\\b", label: "entryFileNames").get()) == nil)
        #expect((try? ViteBuildOrchestrator.validateRelativeOutputSubpath("assets/../../x.js", label: "chunkFileNames").get()) == nil)
        #expect((try? ViteBuildOrchestrator.sanitizeMode("../prod").get()) == nil)
        #expect((try? ViteBuildOrchestrator.sanitizeMode("a/b").get()) == nil)

        let bundler = RecordingProductionBundler()
        let runtime = VibeArborJSRuntime(productionBundler: bundler)
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let badAssetsDirRes = await runtime.executeAsync(
            argv: ["vite", "build", "--assetsDir", "../escape"],
            cwd: sub.path,
            env: env
        )
        #expect(badAssetsDirRes.exitCode == 1)
        #expect(badAssetsDirRes.stderr.contains("assetsDir"))

        let badModeRes = await runtime.executeAsync(
            argv: ["vite", "build", "--mode", "../evil"],
            cwd: sub.path,
            env: env
        )
        #expect(badModeRes.exitCode == 1)
        #expect(badModeRes.stderr.contains("invalid --mode"))

        let badTemplateRes = await runtime.executeAsync(
            argv: ["rolldown", "-i", "src/main.ts", "-d", "dist", "--entry-file-names", "../escape.js"],
            cwd: sub.path,
            env: env
        )
        #expect(badTemplateRes.exitCode == 1)
        #expect(badTemplateRes.stderr.contains("entryFileNames"))

        // 3. publicDir symlink pointing outside publicDir (even inside sandboxRoot) is rejected
        let symlinkPath = publicDir.appendingPathComponent("leaked-key.txt")
        try FileManager.default.createSymbolicLink(atPath: symlinkPath.path, withDestinationPath: secretDir.appendingPathComponent("key.txt").path)
        let symlinkPublicRes = await runtime.executeAsync(
            argv: ["vite", "build"],
            cwd: sub.path,
            env: env
        )
        #expect(symlinkPublicRes.exitCode == 1)
        #expect(symlinkPublicRes.stderr.contains("escapes publicDir"))
    }

    @Test("minifyCSS preserves quoted string literals verbatim and HTML parser handles unquoted/spaced attributes")
    func cssMinifierQuotedStringsAndHTMLAttrParsing() {
        let css = """
        /* header comment */
        .badge::before {
          content: "Step: 1; a, b";
          background: url('data:image/svg+xml;utf8,<svg xmlns="http://www.w3.org/2000/svg"></svg>');
          margin: 0px 4px;
        }
        """
        let minified = ViteBuildOrchestrator.minifyCSS(css)
        #expect(!minified.contains("header comment"))
        #expect(minified.contains(#"content:"Step: 1; a, b""#))
        #expect(minified.contains(#"url('data:image/svg+xml;utf8,<svg xmlns="http://www.w3.org/2000/svg"></svg>')"#))

        let html = """
        <html>
          <head>
            <link rel = stylesheet href = /src/app.css />
          </head>
          <body>
            <script type = module src = /src/main.tsx></script>
          </body>
        </html>
        """
        let refs = ViteBuildOrchestrator.parseHTMLReferences(html)
        #expect(refs.moduleScripts == ["/src/main.tsx"])
        #expect(refs.stylesheets == ["/src/app.css"])

        let rewritten = ViteBuildOrchestrator.rewriteIndexHTML(
            html,
            base: "/",
            outputs: [ProductionBuildOutputItem(fileName: "assets/main-12345678.js", kind: "chunk", isEntry: true)],
            cssFiles: ["assets/app-abcdef01.css"]
        )
        #expect(!rewritten.contains("/src/main.tsx"))
        #expect(!rewritten.contains("/src/app.css"))
        #expect(rewritten.contains("assets/main-12345678.js"))
        #expect(rewritten.contains("assets/app-abcdef01.css"))
    }

    @Test("rolldown -d, --entry-file-names, --name= flags and VibeArborJSRuntime candidateScanner wiring")
    func rolldownShortDirAndCandidateScannerWiring() async throws {
        let root = try makeTempDir(prefix: "m18-rolldown-flags")
        defer { try? FileManager.default.removeItem(at: root) }

        let bundler = RecordingProductionBundler()
        let scanner = NoOpTailwindCandidateScanner()
        let runtime = VibeArborJSRuntime(
            productionBundler: bundler,
            candidateScanner: scanner
        )
        #expect(runtime.candidateScanner != nil)

        let res = await runtime.executeAsync(
            argv: [
                "rolldown", "-i", "src/main.ts",
                "-d", "out/rd",
                "--entry-file-names=custom-[name].js",
                "--chunk-file-names=chunk-[hash].js",
                "--asset-file-names=media/[name][extname]",
                "--name=AppGlobal",
            ],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")

        let cfg = try #require(bundler.recordedConfigs.first)
        #expect(cfg.outDir.hasSuffix("/out/rd"))
        #expect(cfg.entryFileNames == "custom-[name].js")
        #expect(cfg.chunkFileNames == "chunk-[hash].js")
        #expect(cfg.assetFileNames == "media/[name][extname]")
        #expect(cfg.globalName == "AppGlobal")
    }
}
