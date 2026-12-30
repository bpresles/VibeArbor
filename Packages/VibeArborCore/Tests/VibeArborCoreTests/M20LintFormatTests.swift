import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

private final class RecordedBiomeCalls: @unchecked Sendable {
    private let lock = NSLock()
    var projectCalls: [(rootDir: String, options: BiomeCheckProjectOptions)] = []
    var formatCalls: [(source: String, filePath: String, config: String?)] = []
    var organizeCalls: [(source: String, filePath: String, config: String?)] = []

    func recordProject(rootDir: String, options: BiomeCheckProjectOptions) {
        lock.withLock { projectCalls.append((rootDir, options)) }
    }

    func recordFormat(source: String, filePath: String, config: String?) {
        lock.withLock { formatCalls.append((source, filePath, config)) }
    }

    func recordOrganize(source: String, filePath: String, config: String?) {
        lock.withLock { organizeCalls.append((source, filePath, config)) }
    }
}

private struct MockBiomeEngine: BiomeEngineProviding {
    let recorder = RecordedBiomeCalls()
    var checkFileResult: BiomeCheckFileResult?
    var formatFileResult: BiomeTransformFileResult?
    var organizeResult: BiomeTransformFileResult?
    var checkProjectResult: BiomeCheckProjectResult?

    var isAvailable: Bool { true }
    var version: String { "2.6.12-vibearbor-native" }

    func checkFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?,
        applyFixes: Bool,
        unsafeFixes: Bool
    ) -> BiomeCheckFileResult {
        checkFileResult ?? BiomeCheckFileResult(
            formattedCode: source,
            changed: false,
            diagnostics: [
                BiomeDiagnosticPayload(
                    filePath: filePath,
                    line: 2,
                    column: 1,
                    severity: "warning",
                    rule: "lint/suspicious/noDebugger",
                    message: "Unexpected debugger statement",
                    category: "lint"
                ),
            ],
            fixedCount: 0,
            error: nil
        )
    }

    func formatFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        recorder.recordFormat(source: source, filePath: filePath, config: configJSONOrPath)
        return formatFileResult ?? BiomeTransformFileResult(
            formattedCode: "/* biome */\n" + source,
            changed: true,
            error: nil
        )
    }

    func organizeImports(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        recorder.recordOrganize(source: source, filePath: filePath, config: configJSONOrPath)
        return organizeResult ?? BiomeTransformFileResult(
            formattedCode: "import a from \"./a\";\nimport z from \"./z\";\n",
            changed: true,
            error: nil
        )
    }

    func checkProject(
        rootDir: String,
        options: BiomeCheckProjectOptions
    ) -> BiomeCheckProjectResult {
        recorder.recordProject(rootDir: rootDir, options: options)
        return checkProjectResult ?? BiomeCheckProjectResult(
            checkedFiles: 2,
            changedFiles: options.write ? 1 : 0,
            errorCount: 0,
            warningCount: 1,
            diagnostics: [
                BiomeDiagnosticPayload(
                    filePath: "src/app.ts",
                    line: 1,
                    column: 1,
                    severity: "warning",
                    rule: "lint/style/useConst",
                    message: "Use const instead of let",
                    category: "lint"
                ),
            ],
            changedPaths: options.write ? ["src/app.ts"] : [],
            error: nil
        )
    }
}

@Suite("M20 Lint & Format (Biome, ESLint, Prettier, Editor & Settings)", .serialized, .jsRuntimeGate)
struct M20LintFormatTests {
    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. BiomeRunner CLI & Discovery

    @Test("BiomeRunner CLI supports --version, check/lint/format/ci, --write, --reporter=json, biome.jsonc discovery, and sandbox confinement")
    func biomeRunnerCLIAndDiscovery() throws {
        let root = try makeTempDirectory(prefix: "m20-biome")
        defer { try? FileManager.default.removeItem(at: root) }

        let sub = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "{ /* comment */ \"formatter\": { \"indentWidth\": 2 } }\n"
            .write(to: root.appendingPathComponent("biome.jsonc"), atomically: true, encoding: .utf8)
        let targetFile = sub.appendingPathComponent("index.ts")
        try "const x = 1;\n".write(to: targetFile, atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let mockEngine = MockBiomeEngine()

        // --version
        let verRes = BiomeRunner.run(args: ["--version"], cwd: root.path, sandbox: sandbox, engine: mockEngine)
        #expect(verRes.exitCode == 0)
        #expect(verRes.stdout == "2.6.12-vibearbor-native\n")

        // check with --reporter=json and biome.jsonc auto-discovery from subdirectory
        let checkRes = BiomeRunner.run(
            args: ["check", "--reporter=json", "index.ts"],
            cwd: sub.path,
            sandbox: sandbox,
            engine: mockEngine
        )
        #expect(checkRes.exitCode == 0)
        let data = try #require(checkRes.stdout.data(using: .utf8))
        let decoded = try JSONDecoder().decode(BiomeCheckProjectResult.self, from: data)
        #expect(decoded.checkedFiles == 2)
        #expect(decoded.warningCount == 1)

        let firstCall = try #require(mockEngine.recorder.projectCalls.first)
        #expect(firstCall.options.mode == "check")
        #expect(firstCall.options.configPath?.hasSuffix("/biome.jsonc") == true)
        #expect(firstCall.options.paths == [try SandboxPolicy.normalize(targetFile.path)])

        // lint, format --write, ci (never writes even if --write is passed)
        let lintRes = BiomeRunner.run(args: ["lint", "."], cwd: root.path, sandbox: sandbox, engine: mockEngine)
        #expect(lintRes.exitCode == 0)
        #expect(mockEngine.recorder.projectCalls.last?.options.mode == "lint")

        let fmtRes = BiomeRunner.run(args: ["format", "--write", "."], cwd: root.path, sandbox: sandbox, engine: mockEngine)
        #expect(fmtRes.exitCode == 0)
        #expect(mockEngine.recorder.projectCalls.last?.options.mode == "format")
        #expect(mockEngine.recorder.projectCalls.last?.options.write == true)

        let ciRes = BiomeRunner.run(args: ["ci", "--write", "."], cwd: root.path, sandbox: sandbox, engine: mockEngine)
        #expect(ciRes.exitCode == 0)
        #expect(mockEngine.recorder.projectCalls.last?.options.mode == "ci")
        #expect(mockEngine.recorder.projectCalls.last?.options.write == false)

        // Sandbox confinement blocks `..` traversal outside root
        let escapeRes = BiomeRunner.run(
            args: ["check", "../../etc/passwd"],
            cwd: root.path,
            sandbox: sandbox,
            engine: mockEngine
        )
        #expect(escapeRes.exitCode == 1)
        #expect(escapeRes.stderr.contains("sandbox error"))
    }

    // MARK: - 2. ESLintRunner Flat Config, Project/Standalone Modes & CLI Flags

    @Test("ESLintRunner supports flat config (ComparateurProgrammes2027 style), standalone fallback, --fix, --max-warnings, --quiet, and --format json")
    func eslintRunnerFlatConfigAndFlags() throws {
        let root = try makeTempDirectory(prefix: "m20-eslint")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let nmGlobals = root.appendingPathComponent("node_modules/globals", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nmGlobals, withIntermediateDirectories: true)

        // Minimal `globals` package inside node_modules
        try "{\"name\":\"globals\",\"main\":\"index.js\"}"
            .write(to: nmGlobals.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "module.exports = { browser: { window: \"readonly\", document: \"readonly\" } };"
            .write(to: nmGlobals.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        // Flat config fixture modeled on ComparateurProgrammes2027 (`@eslint/js`, `globals`, `no-restricted-imports`, custom rule)
        try #"""
        const js = require("@eslint/js");
        const globals = require("globals");

        const customPlugin = {
          rules: {
            "no-todo-call": {
              meta: { type: "problem" },
              create(context) {
                return {
                  CallExpression(node) {
                    if (node.callee.type === "Identifier" && node.callee.name === "forbiddenTodo") {
                      context.report({ node, message: "Avoid calling forbiddenTodo()" });
                    }
                  }
                };
              }
            }
          }
        };

        module.exports = [
          js.configs.recommended,
          {
            languageOptions: {
              ecmaVersion: 2024,
              sourceType: "module",
              globals: globals.browser
            },
            plugins: {
              custom: customPlugin
            },
            rules: {
              "no-var": "error",
              "prefer-const": "warn",
              "no-restricted-imports": ["error", { patterns: ["**/internal/*"] }],
              "custom/no-todo-call": "error"
            }
          }
        ];
        """#.write(to: root.appendingPathComponent("eslint.config.js"), atomically: true, encoding: .utf8)

        let badFile = srcDir.appendingPathComponent("app.js")
        try #"""
        import { secret } from "../internal/secret";
        var count = 1;
        let immutable = 2;
        forbiddenTodo();
        window.title = String(count + immutable + secret);
        """#.write(to: badFile, atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let runner = ESLintRunner()

        // --version
        let verRes = ESLintRunner.run(args: ["--version"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(verRes.exitCode == 0)
        #expect(verRes.stdout == "10.17.0-vibearbor-jsc\n")

        // --format json
        let jsonRes = ESLintRunner.run(
            args: ["--format", "json", "src/app.js"],
            cwd: root.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(jsonRes.exitCode == 1)
        let reportData = try #require(jsonRes.stdout.data(using: .utf8))
        let reports = try JSONSerialization.jsonObject(with: reportData) as? [[String: Any]]
        let first = try #require(reports?.first)
        let messages = try #require(first["messages"] as? [[String: Any]])
        let ruleIds = messages.compactMap { $0["ruleId"] as? String }
        #expect(ruleIds.contains("no-var"))
        #expect(ruleIds.contains("prefer-const"))
        #expect(ruleIds.contains("no-restricted-imports"))
        #expect(ruleIds.contains("custom/no-todo-call"))

        // --quiet hides warnings (prefer-const) while preserving errors
        let quietRes = ESLintRunner.run(
            args: ["--quiet", "--format", "json", "src/app.js"],
            cwd: root.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(quietRes.exitCode == 1)
        let quietData = try #require(quietRes.stdout.data(using: .utf8))
        let quietReports = try JSONSerialization.jsonObject(with: quietData) as? [[String: Any]]
        let quietFirst = try #require(quietReports?.first)
        #expect((quietFirst["warningCount"] as? Int) == 0)

        // --fix rewrites `var count` -> `let count` and `let immutable` -> `const immutable`
        let cleanFixFile = srcDir.appendingPathComponent("fixable.js")
        try "let value = 42;\nexport default value;\n".write(to: cleanFixFile, atomically: true, encoding: .utf8)

        let maxWarnFail = ESLintRunner.run(
            args: ["--max-warnings", "0", "src/fixable.js"],
            cwd: root.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(maxWarnFail.exitCode == 1)

        let fixRes = ESLintRunner.run(
            args: ["--fix", "src/fixable.js"],
            cwd: root.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(fixRes.exitCode == 0)
        let fixedText = try String(contentsOf: cleanFixFile, encoding: .utf8)
        #expect(fixedText.contains("const value = 42;"))
    }

    // MARK: - 3. PrettierRunner Multi-Language, Config & Ignore

    @Test("PrettierRunner supports --check, --write, --list-different, .prettierrc, .editorconfig, .prettierignore across JS/TS/CSS/HTML/MD/JSON/YAML")
    func prettierRunnerAcrossLanguagesAndConfigs() throws {
        let root = try makeTempDirectory(prefix: "m20-prettier")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        {
          "singleQuote": true,
          "semi": false
        }
        """.write(to: root.appendingPathComponent(".prettierrc"), atomically: true, encoding: .utf8)

        try """
        root = true
        [*]
        indent_size = 4
        """.write(to: root.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)

        try "ignored/\n".write(to: root.appendingPathComponent(".prettierignore"), atomically: true, encoding: .utf8)

        let ignoredDir = root.appendingPathComponent("ignored", isDirectory: true)
        try FileManager.default.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
        try "const   ugly =   1;;;".write(to: ignoredDir.appendingPathComponent("skip.js"), atomically: true, encoding: .utf8)

        let jsFile = root.appendingPathComponent("sample.js")
        let tsFile = root.appendingPathComponent("sample.ts")
        let cssFile = root.appendingPathComponent("sample.css")
        let htmlFile = root.appendingPathComponent("sample.html")
        let mdFile = root.appendingPathComponent("sample.md")
        let jsonFile = root.appendingPathComponent("sample.json")
        let yamlFile = root.appendingPathComponent("sample.yaml")

        try "export function greet(name){return \"hi \"+name;}\n".write(to: jsFile, atomically: true, encoding: .utf8)
        try "export const add=(a:number,b:number):number=>{return a+b;};\n".write(to: tsFile, atomically: true, encoding: .utf8)
        try "body{color:red;margin:0}\n".write(to: cssFile, atomically: true, encoding: .utf8)
        try "<div><p>hello</p></div>\n".write(to: htmlFile, atomically: true, encoding: .utf8)
        try "#   Heading\n\n*   item\n".write(to: mdFile, atomically: true, encoding: .utf8)
        try "{\"a\":1,\"b\":[1,2]}\n".write(to: jsonFile, atomically: true, encoding: .utf8)
        try "name:    vibearbor\nversion:   1\n".write(to: yamlFile, atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let prettierRunner = PrettierRunner()

        // --version
        let verRes = PrettierRunner.run(args: ["--version"], cwd: root.path, sandbox: sandbox, runner: prettierRunner)
        #expect(verRes.exitCode == 0)
        #expect(verRes.stdout == "3.10.3-vibearbor-jsc\n")

        // --list-different excludes ignored/skip.js and detects unformatted files
        let listRes = PrettierRunner.run(args: ["-l", "."], cwd: root.path, sandbox: sandbox, runner: prettierRunner)
        #expect(listRes.exitCode == 1)
        #expect(!listRes.stdout.contains("ignored/skip.js"))
        #expect(listRes.stdout.contains("sample.js"))
        #expect(listRes.stdout.contains("sample.yaml"))

        // --write formats all 7 languages respecting .prettierrc (singleQuote/semi:false) + .editorconfig (indent_size = 4)
        let writeRes = PrettierRunner.run(args: ["--write", "."], cwd: root.path, sandbox: sandbox, runner: prettierRunner)
        #expect(writeRes.exitCode == 0)

        let formattedJS = try String(contentsOf: jsFile, encoding: .utf8)
        #expect(formattedJS.contains("'hi ' + name"))
        #expect(!formattedJS.contains(";"))
        #expect(formattedJS.contains("    return 'hi ' + name"))

        let formattedTS = try String(contentsOf: tsFile, encoding: .utf8)
        #expect(formattedTS.contains("a: number, b: number"))

        let formattedYAML = try String(contentsOf: yamlFile, encoding: .utf8)
        #expect(formattedYAML == "name: vibearbor\nversion: 1\n")

        // --check now passes cleanly
        let checkPass = PrettierRunner.run(args: ["--check", "."], cwd: root.path, sandbox: sandbox, runner: prettierRunner)
        #expect(checkPass.exitCode == 0)
        #expect(checkPass.stdout.contains("All matched files use Prettier code style."))
    }

    @Test("PrettierRunner rejects escaping --ignore-path and invalidates cached JS config when mtime changes")
    func prettierIgnorePathSandboxAndJSConfigMtimeInvalidation() throws {
        let root = try makeTempDirectory(prefix: "m20-prettier-sec")
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("prettier.config.mjs")
        let targetURL = root.appendingPathComponent("sample.js")
        try "export default { semi: false, singleQuote: true };\n"
            .write(to: configURL, atomically: true, encoding: .utf8)
        try "const greeting = \"hi\"\n".write(to: targetURL, atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let dedicatedRunner = PrettierRunner()

        // 1. Escaping --ignore-path must fail with sandbox error (never silently ignored)
        let escapeIgnore = PrettierRunner.run(
            args: ["--check", "--ignore-path", "../../outside/.prettierignore", "."],
            cwd: root.path,
            sandbox: sandbox,
            runner: dedicatedRunner
        )
        #expect(escapeIgnore.exitCode == 1)
        #expect(escapeIgnore.stderr.contains("sandbox error"))

        // 2. First format uses semi: false, singleQuote: true
        let firstFmt = dedicatedRunner.format(
            source: "const greeting = \"hi\"\n",
            filePath: targetURL.path,
            workspaceRoot: root.path,
            sandbox: sandbox
        )
        #expect(try firstFmt.get() == "const greeting = 'hi'\n")

        // 3. Modify prettier.config.mjs with updated mtime -> cached JSSession invalidates and picks up new config
        try "export default { semi: true, singleQuote: false };\n"
            .write(to: configURL, atomically: true, encoding: .utf8)
        let futureDate = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: configURL.path)

        let secondFmt = dedicatedRunner.format(
            source: "const greeting = 'hi'\n",
            filePath: targetURL.path,
            workspaceRoot: root.path,
            sandbox: sandbox
        )
        #expect(try secondFmt.get() == "const greeting = \"hi\";\n")
    }

    @Test("BiomeRunner --staged/--changed skips deleted files and VibeArborJSRuntime passes --relative to git diff")
    func biomeStagedChangedSkipsDeletedAndPassesRelative() async throws {
        let root = try makeTempDirectory(prefix: "m20-biome-git")
        defer { try? FileManager.default.removeItem(at: root) }

        let sub = root.appendingPathComponent("packages/app", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let liveFile = sub.appendingPathComponent("live.ts")
        try "export const a = 1;\n".write(to: liveFile, atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let mockEngine = MockBiomeEngine()

        // 1. Direct BiomeRunner --staged skips deleted file and only passes existing file
        let stagedRes = BiomeRunner.run(
            args: ["check", "--staged"],
            cwd: sub.path,
            sandbox: sandbox,
            engine: mockEngine,
            gitChangedFiles: { _, _ in
                ["deleted.ts", "live.ts"]
            }
        )
        #expect(stagedRes.exitCode == 0)
        let call = try #require(mockEngine.recorder.projectCalls.last)
        #expect(call.options.paths == [try SandboxPolicy.normalize(liveFile.path)])

        // 2. When all changed files are deleted, returns exit 0 cleanly without invoking checkProject
        let callCountBefore = mockEngine.recorder.projectCalls.count
        let onlyDeletedRes = BiomeRunner.run(
            args: ["check", "--changed"],
            cwd: sub.path,
            sandbox: sandbox,
            engine: mockEngine,
            gitChangedFiles: { _, _ in ["gone.ts"] }
        )
        #expect(onlyDeletedRes.exitCode == 0)
        #expect(mockEngine.recorder.projectCalls.count == callCountBefore)

        // 3. VibeArborJSRuntime passes `--relative` to `git diff` for `--staged` and `--changed`
        final class RecordedGitArgs: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [[String]] = []
            func append(_ argv: [String]) { lock.withLock { calls.append(argv) } }
            func snapshot() -> [[String]] { lock.withLock { calls } }
        }
        let gitArgsRecorder = RecordedGitArgs()
        let runtime = VibeArborJSRuntime(
            biomeEngine: mockEngine,
            onExternalCommand: { argv, _, _, _ in
                gitArgsRecorder.append(argv)
                return JSExecutionResult(exitCode: 0, stdout: "live.ts\n", stderr: "")
            }
        )
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]
        let rtStaged = await runtime.executeAsync(argv: ["biome", "check", "--staged"], cwd: sub.path, env: env)
        #expect(rtStaged.exitCode == 0)
        let rtChanged = await runtime.executeAsync(argv: ["biome", "check", "--changed"], cwd: sub.path, env: env)
        #expect(rtChanged.exitCode == 0)

        let recordedGitCalls = gitArgsRecorder.snapshot()
        #expect(recordedGitCalls.count == 2)
        #expect(recordedGitCalls[0] == ["git", "diff", "--cached", "--name-only", "--relative"])
        #expect(recordedGitCalls[1] == ["git", "diff", "--name-only", "--relative", "HEAD"])
    }

    // MARK: - 4. UnifiedDiagnosticsService & EditorFormattingService

    @Test("UnifiedDiagnosticsService deduplicates across sources prioritizing tsc/oxc-parser over biome/eslint")
    func unifiedDiagnosticsDeduplication() {
        let raw: [EditorDiagnostic] = [
            EditorDiagnostic(
                filePath: "/repo/src/a.ts",
                line: 4,
                column: 7,
                severity: .error,
                message: "Unexpected token [lint/syntax]",
                source: "biome"
            ),
            EditorDiagnostic(
                filePath: "/repo/src/a.ts",
                line: 4,
                column: 7,
                severity: .error,
                message: "Unexpected token",
                source: "oxc-parser"
            ),
            EditorDiagnostic(
                filePath: "/repo/src/a.ts",
                line: 10,
                column: 1,
                severity: .warning,
                message: "Unexpected debugger statement [no-debugger]",
                source: "eslint"
            ),
            EditorDiagnostic(
                filePath: "/repo/src/a.ts",
                line: 10,
                column: 1,
                severity: .warning,
                message: "Unexpected debugger statement [lint/suspicious/noDebugger]",
                source: "biome"
            ),
        ]

        let deduped = UnifiedDiagnosticsService.deduplicate(raw)
        #expect(deduped.count == 2)
        #expect(deduped[0].line == 4)
        #expect(deduped[0].source == "oxc-parser")
        #expect(deduped[1].line == 10)
        #expect(deduped[1].source == "biome")
    }

    @Test("EditorFormattingService resolves Auto formatter (biome.json -> Biome, .prettierrc -> Prettier, fallback -> Biome) and explicit overrides")
    func editorFormattingServiceAutoAndOverrides() throws {
        let biomeRoot = try makeTempDirectory(prefix: "m20-fmt-biome")
        let prettierRoot = try makeTempDirectory(prefix: "m20-fmt-prettier")
        let fallbackRoot = try makeTempDirectory(prefix: "m20-fmt-fallback")
        defer {
            try? FileManager.default.removeItem(at: biomeRoot)
            try? FileManager.default.removeItem(at: prettierRoot)
            try? FileManager.default.removeItem(at: fallbackRoot)
        }

        try "{}".write(to: biomeRoot.appendingPathComponent("biome.json"), atomically: true, encoding: .utf8)
        try "{\"semi\":false}".write(to: prettierRoot.appendingPathComponent(".prettierrc"), atomically: true, encoding: .utf8)

        let mockBiome = MockBiomeEngine()
        let service = EditorFormattingService(biomeEngine: mockBiome)

        let biomeFile = biomeRoot.appendingPathComponent("a.ts").path
        #expect(service.resolveFormatter(for: biomeFile, workspaceRoot: biomeRoot.path, preference: .auto) == .biome)
        let biomeFmt = service.formatDocument(content: "const x=1;\n", filePath: biomeFile, workspaceRoot: biomeRoot.path, preference: .auto)
        #expect(biomeFmt.formatterUsed == "Biome")
        #expect(biomeFmt.changed)

        let prettierFile = prettierRoot.appendingPathComponent("a.ts").path
        #expect(service.resolveFormatter(for: prettierFile, workspaceRoot: prettierRoot.path, preference: .auto) == .prettier)
        let prettierFmt = service.formatDocument(content: "const x = 1;\n", filePath: prettierFile, workspaceRoot: prettierRoot.path, preference: .auto)
        #expect(prettierFmt.formatterUsed == "Prettier")
        #expect(prettierFmt.formattedCode == "const x = 1\n")

        let fallbackFile = fallbackRoot.appendingPathComponent("a.ts").path
        #expect(service.resolveFormatter(for: fallbackFile, workspaceRoot: fallbackRoot.path, preference: .auto) == .biome)

        // Explicit ESLint override
        try "module.exports = [{ rules: { \"no-var\": \"error\" } }];\n"
            .write(to: fallbackRoot.appendingPathComponent("eslint.config.js"), atomically: true, encoding: .utf8)
        let jsFallbackFile = fallbackRoot.appendingPathComponent("a.js").path
        let eslintFmt = service.formatDocument(
            content: "var x = 1;\nconsole.log(x);\n",
            filePath: jsFallbackFile,
            workspaceRoot: fallbackRoot.path,
            preference: .eslint
        )
        #expect(eslintFmt.formatterUsed == "ESLint")
        #expect(eslintFmt.formattedCode.contains("let x = 1;"))

        // Organize imports delegates to BiomeEngineProviding
        let organized = service.organizeImports(content: "import z from './z';\nimport a from './a';\n", filePath: biomeFile, workspaceRoot: biomeRoot.path)
        #expect(organized.changed)
        #expect(organized.formatterUsed == "Biome")
    }

    // MARK: - 5. AppSettingsSnapshot Backward Compatibility & Default Format-on-Save OFF

    @MainActor
    @Test("AppSettingsSnapshot defaults editorFormatter to .auto, editorFormatOnSave to false, and preserves backward-compatible decoding")
    func settingsSnapshotCodableAndDefaults() throws {
        let defaults = AppSettingsSnapshot()
        #expect(defaults.editorFormatter == .auto)
        #expect(defaults.editorFormatOnSave == false)

        // Backward-compatible decode of legacy JSON lacking M20 keys
        let legacyJSON = """
        {
          "appearanceMode": "dark",
          "keepAwakeDuringAgentRuns": false,
          "terminalFont": "sfMono",
          "terminalFontSize": 14.0,
          "editorFontSize": 15.0,
          "defaultDevServerAllowLAN": true,
          "ompStatuslineEnabled": true,
          "ompShowThinkingBlocks": false,
          "ompSessionWarnCostUSD": 3.0,
          "ompSessionMaxCostUSD": 20.0,
          "gitUserName": "Jane",
          "gitUserEmail": "jane@example.com"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppSettingsSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.appearanceMode == .dark)
        #expect(decodedLegacy.editorFormatter == .auto)
        #expect(decodedLegacy.editorFormatOnSave == false)

        // Full roundtrip
        let custom = AppSettingsSnapshot(
            editorFormatter: .prettier,
            editorFormatOnSave: true
        )
        let encoded = try JSONEncoder().encode(custom)
        let roundtripped = try JSONDecoder().decode(AppSettingsSnapshot.self, from: encoded)
        #expect(roundtripped.editorFormatter == .prettier)
        #expect(roundtripped.editorFormatOnSave == true)

        // AppPreferencesStore UserDefaults persistence
        let suiteName = "vibearbor.m20.tests.\(UUID().uuidString)"
        let ud = try #require(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: ud)
        #expect(store.editorFormatter == .auto)
        #expect(store.editorFormatOnSave == false)
        store.editorFormatter = .eslint
        store.editorFormatOnSave = true

        let reloaded = AppPreferencesStore(defaults: ud)
        #expect(reloaded.editorFormatter == .eslint)
        #expect(reloaded.editorFormatOnSave == true)
        reloaded.resetToDefaults()
        #expect(reloaded.editorFormatter == .auto)
        #expect(reloaded.editorFormatOnSave == false)
    }

    @Test("ESLintRunner supports eslint.config.js using Error.captureStackTrace/prepareStackTrace and passes configDir as Linter cwd")
    func eslintRunnerStackTraceConfigAndLinterCwd() throws {
        let root = try makeTempDirectory(prefix: "m20-eslint-cwd")
        defer { try? FileManager.default.removeItem(at: root) }

        let subDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        // Config simulates typescript-eslint's getTSConfigRootDirFromStack + relative files/ignores globs
        try #"""
        const path = require("node:path");
        const { fileURLToPath } = require("node:url");

        function getTSConfigRootDirFromStack() {
          const prevLimit = Error.stackTraceLimit;
          Error.stackTraceLimit = Infinity;
          const prevPrep = Error.prepareStackTrace;
          Error.prepareStackTrace = (_, s) => s;
          const dummy = {};
          Error.captureStackTrace(dummy, getTSConfigRootDirFromStack);
          const stack = dummy.stack;
          Error.prepareStackTrace = prevPrep;
          Error.stackTraceLimit = prevLimit;
          for (const cs of stack) {
            const raw = cs.getFileName();
            if (!raw) continue;
            const p = raw.startsWith("file://") ? fileURLToPath(raw) : raw;
            if (/^eslint\.config\.js$/.test(path.basename(p))) {
              return path.dirname(p);
            }
          }
          return undefined;
        }

        const detectedRoot = getTSConfigRootDirFromStack();
        if (!detectedRoot) {
          throw new Error("Failed to infer eslint.config.js root dir from stack");
        }

        module.exports = [
          {
            files: ["src/**/*.js"],
            ignores: ["src/ignored.js"],
            languageOptions: { ecmaVersion: 2024, sourceType: "module" },
            rules: {
              "no-var": "error"
            }
          }
        ];
        """#.write(to: root.appendingPathComponent("eslint.config.js"), atomically: true, encoding: .utf8)

        try "var badInSrc = 1;\nexport default badInSrc;\n".write(
            to: subDir.appendingPathComponent("active.js"),
            atomically: true,
            encoding: .utf8
        )
        try "var ignoredInSrc = 2;\nexport default ignoredInSrc;\n".write(
            to: subDir.appendingPathComponent("ignored.js"),
            atomically: true,
            encoding: .utf8
        )

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let runner = ESLintRunner()

        // Invoke from `src/` subdirectory: Linter MUST still receive `configDir` (root.path) as `cwd`
        // so `files: ["src/**/*.js"]` matches `src/active.js` and `ignores: ["src/ignored.js"]` skips `src/ignored.js`.
        let activeRes = ESLintRunner.run(
            args: ["--format", "json", "active.js"],
            cwd: subDir.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(activeRes.exitCode == 1, "stdout: \(activeRes.stdout)\nstderr: \(activeRes.stderr)")
        #expect(activeRes.stdout.contains("no-var"))

        let ignoredRes = ESLintRunner.run(
            args: ["--format", "json", "ignored.js"],
            cwd: subDir.path,
            sandbox: sandbox,
            runner: runner
        )
        #expect(ignoredRes.exitCode == 0, "stdout: \(ignoredRes.stdout)\nstderr: \(ignoredRes.stderr)")
        #expect(!ignoredRes.stdout.contains("no-var"))
    }

    @Test("ESLint flat-config global ignores skips dist/ cleanly, and eslint/prettier/biome stream live without duplication")
    func eslintGlobalIgnoresAndLiveStreaming() async throws {
        let root = try makeTempDirectory(prefix: "m20-ignores-stream")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let distDir = root.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)

        try #"""
        module.exports = [
          { ignores: ["dist"] },
          {
            files: ["src/**/*.js"],
            languageOptions: { ecmaVersion: 2024, sourceType: "module" },
            rules: { "no-var": "error" }
          }
        ];
        """#.write(to: root.appendingPathComponent("eslint.config.js"), atomically: true, encoding: .utf8)
        try "export const ok = 1;\n".write(to: srcDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        try "var badInDist = 1;\n".write(to: distDir.appendingPathComponent("bundle.js"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let runner = ESLintRunner()
        let cleanRes = ESLintRunner.run(args: ["."], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(cleanRes.exitCode == 0, "stdout: \(cleanRes.stdout)\nstderr: \(cleanRes.stderr)")
        #expect(cleanRes.stdout.isEmpty)
        #expect(cleanRes.stderr.isEmpty)

        // Streaming via VibeArborJSRuntime: eslint, prettier, biome
        let mockBiome = MockBiomeEngine()
        let runtime = VibeArborJSRuntime(biomeEngine: mockBiome)
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        // 1. eslint stream with an error
        try "var badInSrc = 1;\nexport default badInSrc;\n".write(to: srcDir.appendingPathComponent("bad.js"), atomically: true, encoding: .utf8)
        let eslintChunks = M20LockedChunks()
        let eslintStreamRes = await runtime.executeAsync(
            argv: ["eslint", "."],
            cwd: root.path,
            env: env,
            onStreamOutput: { eslintChunks.append($0) }
        )
        let eslintStreamed = eslintChunks.joined()
        #expect(eslintStreamRes.exitCode == 1)
        #expect(eslintStreamRes.stdout.isEmpty)
        #expect(eslintStreamed.contains("ESLint:"))
        #expect(eslintStreamed.contains("no-var"))

        // 2. prettier --check stream
        let prettierChunks = M20LockedChunks()
        let prettierRes = await runtime.executeAsync(
            argv: ["prettier", "--check", "src/index.js"],
            cwd: root.path,
            env: env,
            onStreamOutput: { prettierChunks.append($0) }
        )
        let prettierStreamed = prettierChunks.joined()
        #expect(prettierRes.exitCode == 0)
        #expect(prettierRes.stdout.isEmpty)
        #expect(prettierStreamed.contains("Checking formatting..."))
        #expect(prettierStreamed.contains("All matched files use Prettier code style."))

        // 3. biome check stream
        let biomeChunks = M20LockedChunks()
        let biomeRes = await runtime.executeAsync(
            argv: ["biome", "check", "src/index.js"],
            cwd: root.path,
            env: env,
            onStreamOutput: { biomeChunks.append($0) }
        )
        let biomeStreamed = biomeChunks.joined()
        #expect(biomeRes.exitCode == 0)
        #expect(biomeRes.stdout.isEmpty)
        #expect(biomeStreamed.contains("Checked"))
        #expect(biomeStreamed.contains("warning"))
    }

    @Test("Step 4: ESLint synckit prettier bridge honors .prettierrc, .prettierignore, and SyntaxError propagation")
    func testStep4ESLintSynckitPrettierBridge() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeArborStep4Lint-\(UUID().uuidString)")
        let srcDir = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try #"""
        {
          "semi": false,
          "singleQuote": true
        }
        """#.write(to: root.appendingPathComponent(".prettierrc"), atomically: true, encoding: .utf8)

        try "src/ignored.js\n".write(to: root.appendingPathComponent(".prettierignore"), atomically: true, encoding: .utf8)

        try #"""
        const { createSyncFn } = require("synckit");
        const prettierFormat = createSyncFn("/workspace/node_modules/eslint-plugin-prettier/worker.mjs");

        let unsupportedErr = "";
        try {
          createSyncFn("/workspace/node_modules/other-plugin/worker.mjs");
        } catch (e) {
          unsupportedErr = e && e.message ? e.message : String(e);
        }

        const customPrettierPlugin = {
          rules: {
            prettier: {
              meta: { type: "layout", schema: [] },
              create(context) {
                return {
                  Program(node) {
                    const src = context.sourceCode.getText();
                    const filename = context.filename;
                    const formatted = prettierFormat(src, {
                      filepath: filename,
                      onDiskFilepath: filename,
                      usePrettierrc: true,
                      parserMeta: { name: "mock" }
                    });
                    if (formatted !== undefined && formatted !== src) {
                      context.report({
                        node,
                        message: "Prettier formatting mismatch (unsupported=" + (unsupportedErr.indexOf("SharedArrayBuffer") !== -1) + ")"
                      });
                    }
                  }
                };
              }
            }
          }
        };

        module.exports = [
          {
            files: ["src/**/*.js"],
            plugins: { prettier: customPrettierPlugin },
            languageOptions: { ecmaVersion: 2024, sourceType: "module" },
            rules: { "prettier/prettier": "error" }
          }
        ];
        """#.write(to: root.appendingPathComponent("eslint.config.js"), atomically: true, encoding: .utf8)

        // Formatted per .prettierrc (no semi, singleQuote) -> clean
        try "export const ok = 'hello'\n".write(to: srcDir.appendingPathComponent("clean.js"), atomically: true, encoding: .utf8)
        // Ignored by .prettierignore despite double quotes & semicolon -> clean
        try "export const ignoredFile = \"double\";\n".write(to: srcDir.appendingPathComponent("ignored.js"), atomically: true, encoding: .utf8)
        // Unformatted per .prettierrc -> flagged
        try "export const dirty = \"needs-single\";\n".write(to: srcDir.appendingPathComponent("dirty.js"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let runner = ESLintRunner()

        let cleanRes = ESLintRunner.run(args: ["src/clean.js", "src/ignored.js"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(cleanRes.exitCode == 0, "stdout: \(cleanRes.stdout)\nstderr: \(cleanRes.stderr)")

        let dirtyRes = ESLintRunner.run(args: ["src/dirty.js"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(dirtyRes.exitCode == 1, "stdout: \(dirtyRes.stdout)\nstderr: \(dirtyRes.stderr)")
        #expect(dirtyRes.stdout.contains("Prettier formatting mismatch (unsupported=true)"), "stdout: \(dirtyRes.stdout)")

        // Direct SyntaxError propagation check on PrettierRunner.formatForESLint
        let syntaxOutcome = PrettierRunner.shared.formatForESLint(
            source: "const broken = (;",
            filepath: srcDir.appendingPathComponent("broken.js").path,
            onDiskFilepath: srcDir.appendingPathComponent("broken.js").path,
            usePrettierrc: true,
            overrides: [:],
            cwd: root.path,
            sandbox: sandbox,
            moduleCompiler: NoOpJSModuleCompiler()
        )
        #expect(syntaxOutcome.syntaxError != nil)
        #expect(syntaxOutcome.formatted == nil)
    }

    @Test("PrettierRunner expands glob targets like src/**/*.ts while respecting .prettierignore and sandbox confinement")
    func prettierRunnerGlobExpansion() throws {
        let root = try makeTempDirectory(prefix: "m20-prettier-glob")
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let nestedDir = srcDir.appendingPathComponent("nested", isDirectory: true)
        let otherDir = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        try "src/nested/ignored.ts\n".write(to: root.appendingPathComponent(".prettierignore"), atomically: true, encoding: .utf8)
        try "export const a = 1;\n".write(to: srcDir.appendingPathComponent("a.ts"), atomically: true, encoding: .utf8)
        try "export const   b   =   2;\n".write(to: nestedDir.appendingPathComponent("b.ts"), atomically: true, encoding: .utf8)
        try "export const   ignored   =   3;\n".write(to: nestedDir.appendingPathComponent("ignored.ts"), atomically: true, encoding: .utf8)
        try "export const   outsideGlob   =   4;\n".write(to: otherDir.appendingPathComponent("c.ts"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let runner = PrettierRunner()

        // 1. Check finds only src/nested/b.ts (ignores src/nested/ignored.ts and skips other/c.ts)
        let checkDirty = PrettierRunner.run(args: ["--check", "src/**/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(checkDirty.exitCode == 1, "stdout: \(checkDirty.stdout)\nstderr: \(checkDirty.stderr)")
        #expect(checkDirty.stdout.contains("src/nested/b.ts"))
        #expect(!checkDirty.stdout.contains("ignored.ts"))
        #expect(!checkDirty.stdout.contains("other/c.ts"))

        // 2. Write formats only matched files in src/**/*.ts (leaves other/c.ts untouched)
        let writeRes = PrettierRunner.run(args: ["--write", "src/**/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(writeRes.exitCode == 0, "stderr: \(writeRes.stderr)")
        #expect(try String(contentsOf: nestedDir.appendingPathComponent("b.ts"), encoding: .utf8) == "export const b = 2;\n")
        #expect(try String(contentsOf: otherDir.appendingPathComponent("c.ts"), encoding: .utf8) == "export const   outsideGlob   =   4;\n")

        // 3. Re-check passes cleanly
        let checkClean = PrettierRunner.run(args: ["--check", "src/**/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(checkClean.exitCode == 0)
        #expect(checkClean.stdout.contains("All matched files use Prettier code style."))

        // 4. Escaping glob prefix fails with sandbox error
        let escapeGlob = PrettierRunner.run(args: ["--check", "../../**/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(escapeGlob.exitCode == 1)
        #expect(escapeGlob.stderr.contains("sandbox error"))

        // 5. File-as-prefix glob ("src/a.ts/*.ts") returns empty cleanly without formatting prefix file
        let filePrefixGlob = PrettierRunner.run(args: ["--check", "src/a.ts/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(filePrefixGlob.exitCode == 0)

        // 6. Nested node_modules directory is pruned cleanly even if dirty
        let nestedNm = srcDir.appendingPathComponent("sub/node_modules/pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedNm, withIntermediateDirectories: true)
        try "export const   dirtyNm   =   1;\n".write(to: nestedNm.appendingPathComponent("dirty.ts"), atomically: true, encoding: .utf8)
        let nestedNmCheck = PrettierRunner.run(args: ["--check", "src/**/*.ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(nestedNmCheck.exitCode == 0, "stdout: \(nestedNmCheck.stdout)\nstderr: \(nestedNmCheck.stderr)")

        // 7. Character-class glob [ab] matches cleanly
        try "export const   charClassDirty   =   1;\n".write(to: srcDir.appendingPathComponent("b.ts"), atomically: true, encoding: .utf8)
        let charClassCheck = PrettierRunner.run(args: ["--check", "src/[bc].ts"], cwd: root.path, sandbox: sandbox, runner: runner)
        #expect(charClassCheck.exitCode == 1)
        #expect(charClassCheck.stdout.contains("src/b.ts"))
        #expect(!charClassCheck.stdout.contains("src/a.ts"))
    }
}

private final class M20LockedChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []
    func append(_ s: String) { lock.withLock { parts.append(s) } }
    func joined() -> String { lock.withLock { parts.joined() } }
}
