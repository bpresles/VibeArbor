import Foundation
import JavaScriptCore
import VibeArborContracts

/// ESLint v10.17 runner supporting:
/// 1. Project mode (priority): loads workspace `node_modules/eslint` + `eslint.config.{js,mjs,cjs,ts,mts,cts}`
///    inside a cached `JSSession` (invalidated on config/tsconfig mtime change, evicted on memory pressure,
///    and guarded by the 700 MiB available memory threshold).
/// 2. Standalone fallback: loads `ToolingRuntime/eslint-standalone.js` when `node_modules/eslint` is absent.
public final class ESLintRunner: @unchecked Sendable {
    public static let versionBanner = "10.17.0-vibearbor-jsc\n"
    public static let shared = ESLintRunner()

    private static let supportedExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs",
        "ts", "tsx", "mts", "cts",
    ]
    private static let configFilenames = [
        "eslint.config.js",
        "eslint.config.mjs",
        "eslint.config.cjs",
        "eslint.config.ts",
        "eslint.config.mts",
        "eslint.config.cts",
    ]

    private struct CachedWorkspaceSession {
        let sandboxRoot: String
        let linterCwd: String
        let configPath: String?
        let configMtime: Date?
        let tsconfigMtime: Date?
        let isProjectMode: Bool
        let session: JSSession
    }

    private let lock = NSLock()
    private var cached: CachedWorkspaceSession?
    private let memoryPressureSource: DispatchSourceMemoryPressure?

    public init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        self.memoryPressureSource = source
        source.setEventHandler { [weak self] in
            self?.evictCaches()
        }
        source.resume()
    }

    deinit {
        memoryPressureSource?.cancel()
        evictCaches()
    }

    public func evictCaches() {
        let toClose: JSSession? = lock.withLock {
            let s = cached?.session
            cached = nil
            return s
        }
        toClose?.closeAll()
    }

    // MARK: - Discovery Helpers

    public static func findFlatConfig(from startDir: String, sandbox: SandboxPolicy) -> String? {
        guard case let .success(safeStart) = sandbox.resolvePath(startDir, relativeTo: startDir) else {
            return nil
        }
        let fm = FileManager.default
        var current = safeStart
        while true {
            for name in configFilenames {
                let candidate = (current as NSString).appendingPathComponent(name)
                if case let .success(safeCandidate) = sandbox.resolvePath(candidate, relativeTo: current) {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: safeCandidate, isDirectory: &isDir), !isDir.boolValue {
                        return safeCandidate
                    }
                }
            }
            if current == sandbox.resolvedRoot || current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") { break }
            current = parent
        }
        return nil
    }

    public static func findProjectESLintPackage(from startDir: String, sandbox: SandboxPolicy) -> String? {
        guard case let .success(safeStart) = sandbox.resolvePath(startDir, relativeTo: startDir) else {
            return nil
        }
        let fm = FileManager.default
        var current = safeStart
        while true {
            let candidate = (current as NSString).appendingPathComponent("node_modules/eslint/package.json")
            if case let .success(safeCandidate) = sandbox.resolvePath(candidate, relativeTo: current) {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: safeCandidate, isDirectory: &isDir), !isDir.boolValue {
                    return (safeCandidate as NSString).deletingLastPathComponent
                }
            }
            if current == sandbox.resolvedRoot || current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") { break }
            current = parent
        }
        return nil
    }

    // MARK: - Single-File Editor Integration

    public static func lintSingleFile(
        source: String,
        filePath: String,
        cwd: String,
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        availableMemoryBytes: UInt64? = TypeScriptCheckerRunner.defaultAvailableMemoryBytes(),
        runner: ESLintRunner = .shared
    ) -> [EditorDiagnostic] {
        let outcome = runner.lintBuffer(
            source: source,
            filePath: filePath,
            cwd: cwd,
            sandbox: sandbox,
            explicitConfigPath: nil,
            applyFix: false,
            moduleCompiler: moduleCompiler,
            availableMemoryBytes: availableMemoryBytes
        )
        return outcome.diagnostics
    }

    public static func fixSingleFile(
        source: String,
        filePath: String,
        cwd: String,
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        availableMemoryBytes: UInt64? = TypeScriptCheckerRunner.defaultAvailableMemoryBytes(),
        runner: ESLintRunner = .shared
    ) -> (output: String, changed: Bool, diagnostics: [EditorDiagnostic], error: String?) {
        runner.lintBuffer(
            source: source,
            filePath: filePath,
            cwd: cwd,
            sandbox: sandbox,
            explicitConfigPath: nil,
            applyFix: true,
            moduleCompiler: moduleCompiler,
            availableMemoryBytes: availableMemoryBytes
        )
    }

    // MARK: - CLI Entrypoint

    public static func run(
        args: [String],
        cwd: String,
        env: [String: String] = [:],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        availableMemoryBytes: UInt64? = TypeScriptCheckerRunner.defaultAvailableMemoryBytes(),
        runner: ESLintRunner = .shared
    ) -> JSExecutionResult {
        _ = env
        if args.isEmpty || args.first == "--version" || args.first == "-v" {
            return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
        }
        if args.first == "--help" || args.first == "-h" {
            return JSExecutionResult(exitCode: 0, stdout: helpText, stderr: "")
        }

        if let available = availableMemoryBytes, available < TypeScriptCheckerRunner.minimumAvailableMemoryBytes {
            let availableMiB = Double(available) / (1024.0 * 1024.0)
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: String(
                    format: "eslint refused: %.0f MiB available memory is below the 700 MiB safety threshold.\n",
                    availableMiB
                )
            )
        }

        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: cwd '\(cwd)' escapes sandbox root\n")
        }

        var fix = false
        var fixDryRun = false
        var quiet = false
        var noIgnore = false
        var maxWarnings: Int?
        var format = "stylish"
        var explicitConfig: String?
        var ignorePatterns: [String] = []
        var rawTargets: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--version", "-v":
                return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
            case "--help", "-h":
                return JSExecutionResult(exitCode: 0, stdout: helpText, stderr: "")
            case "--fix":
                fix = true
            case "--fix-dry-run":
                fixDryRun = true
            case "--quiet":
                quiet = true
            case "--no-ignore":
                noIgnore = true
            case "--max-warnings":
                guard i + 1 < args.count, let val = Int(args[i + 1]) else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: --max-warnings requires an integer\n")
                }
                maxWarnings = val
                i += 1
            case _ where arg.hasPrefix("--max-warnings="):
                let raw = String(arg.dropFirst("--max-warnings=".count))
                guard let val = Int(raw) else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: invalid --max-warnings '\(raw)'\n")
                }
                maxWarnings = val
            case "-f", "--format":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: --format requires a format name\n")
                }
                format = args[i + 1].lowercased()
                i += 1
            case _ where arg.hasPrefix("--format="):
                format = String(arg.dropFirst("--format=".count)).lowercased()
            case "-c", "--config":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: --config requires a path\n")
                }
                explicitConfig = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--config="):
                explicitConfig = String(arg.dropFirst("--config=".count))
            case "--ignore-pattern":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: --ignore-pattern requires a pattern\n")
                }
                ignorePatterns.append(args[i + 1])
                i += 1
            case _ where arg.hasPrefix("--ignore-pattern="):
                ignorePatterns.append(String(arg.dropFirst("--ignore-pattern=".count)))
            default:
                if arg.hasPrefix("-") {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: unknown flag '\(arg)'\n")
                }
                rawTargets.append(arg)
            }
            i += 1
        }

        guard ["stylish", "json", "compact"].contains(format) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "eslint: unsupported format '\(format)'. Expected stylish, json, or compact.\n"
            )
        }

        let resolvedConfigPath: String?
        if let explicitConfig {
            switch sandbox.resolvePath(explicitConfig, relativeTo: safeCwd) {
            case let .success(safeCfg):
                guard FileManager.default.fileExists(atPath: safeCfg) else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: config file not found: '\(explicitConfig)'\n")
                }
                resolvedConfigPath = safeCfg
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        } else {
            resolvedConfigPath = findFlatConfig(from: safeCwd, sandbox: sandbox)
        }

        let targets = rawTargets.isEmpty ? ["."] : rawTargets
        var filePaths: [String] = []
        for target in targets {
            switch collectTargetFiles(
                rawTarget: target,
                cwd: safeCwd,
                sandbox: sandbox,
                ignorePatterns: noIgnore ? [] : ignorePatterns
            ) {
            case let .success(files):
                filePaths.append(contentsOf: files)
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }
        filePaths = Array(Set(filePaths)).sorted()

        var fileReports: [ESLintFileReport] = []
        var totalErrors = 0
        var totalWarnings = 0

        for filePath in filePaths {
            guard let source = try? String(contentsOfFile: filePath, encoding: .utf8) else {
                continue
            }

            let res = runner.lintBuffer(
                source: source,
                filePath: filePath,
                cwd: safeCwd,
                sandbox: sandbox,
                explicitConfigPath: resolvedConfigPath,
                applyFix: fix || fixDryRun,
                moduleCompiler: moduleCompiler,
                availableMemoryBytes: availableMemoryBytes
            )
            if let err = res.error, !err.isEmpty {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: \(err)\n")
            }

            if fix && !fixDryRun && res.changed {
                if filePath.lowercased().contains("/.git/") {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "EACCES: refusing to write inside .git directory\n")
                }
                do {
                    try res.output.write(toFile: filePath, atomically: true, encoding: .utf8)
                } catch {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "eslint: failed to write '\(filePath)': \(error.localizedDescription)\n")
                }
            }

            var filteredDiagnostics: [EditorDiagnostic] = []
            for diag in res.diagnostics {
                if quiet && diag.severity != .error {
                    continue
                }
                if diag.severity == .error {
                    totalErrors += 1
                } else if diag.severity == .warning {
                    totalWarnings += 1
                }
                filteredDiagnostics.append(diag)
            }

            fileReports.append(
                ESLintFileReport(
                    filePath: filePath,
                    diagnostics: filteredDiagnostics,
                    errorCount: filteredDiagnostics.filter { $0.severity == .error }.count,
                    warningCount: filteredDiagnostics.filter { $0.severity == .warning }.count,
                    output: fixDryRun && res.changed ? res.output : nil
                )
            )
        }

        let formattedOutput = formatReport(
            reports: fileReports,
            format: format,
            rootDir: safeCwd
        )

        let exceededMaxWarnings = maxWarnings.map { totalWarnings > $0 } ?? false
        let exitCode: Int32 = (totalErrors > 0 || exceededMaxWarnings) ? 1 : 0
        return JSExecutionResult(exitCode: exitCode, stdout: formattedOutput, stderr: "")
    }

    // MARK: - Core JS Execution

    private func lintBuffer(
        source: String,
        filePath: String,
        cwd: String,
        sandbox: SandboxPolicy,
        explicitConfigPath: String?,
        applyFix: Bool,
        moduleCompiler: any JSModuleCompiling,
        availableMemoryBytes: UInt64?
    ) -> (output: String, changed: Bool, diagnostics: [EditorDiagnostic], error: String?) {
        if let available = availableMemoryBytes, available < TypeScriptCheckerRunner.minimumAvailableMemoryBytes {
            return (source, false, [], "Insufficient memory (< 700 MiB) for ESLint execution.")
        }

        let safeCwd: String
        switch sandbox.resolvePath(cwd, relativeTo: cwd) {
        case let .success(c):
            safeCwd = c
        case let .failure(err):
            return (source, false, [], err.localizedDescription)
        }

        let safeFilePath: String
        switch sandbox.resolvePath(filePath, relativeTo: safeCwd) {
        case let .success(p):
            safeFilePath = p
        case let .failure(err):
            return (source, false, [], err.localizedDescription)
        }

        let configPath = explicitConfigPath ?? Self.findFlatConfig(from: safeCwd, sandbox: sandbox)

        return lock.withLock {
            let sessionInit = ensureSessionLocked(
                cwd: safeCwd,
                sandbox: sandbox,
                configPath: configPath,
                moduleCompiler: moduleCompiler
            )
            let session: JSSession
            let isProjectMode: Bool
            switch sessionInit {
            case let .success(info):
                session = info.session
                isProjectMode = info.isProjectMode
            case let .failure(err):
                return (source, false, [], err.localizedDescription)
            }

            let evalSource: String
            let effectiveFilename: String
            let isTS = Self.isTypeScriptFile(safeFilePath)
            if isTS && !isProjectMode {
                // Standalone fallback uses espree which only parses JS/JSX; strip types if no custom TS parser is loaded.
                let stripped = Self.stripTypeScriptForStandalone(source: source, filePath: safeFilePath, moduleCompiler: moduleCompiler)
                evalSource = stripped
                effectiveFilename = Self.replaceExtensionForStandalone(safeFilePath)
            } else {
                evalSource = source
                effectiveFilename = safeFilePath
            }

            let execResult = session.eventLoop.performSync { () -> (String, Bool, [EditorDiagnostic], String?) in
                guard let ctx = session.context else {
                    return (source, false, [], "ESLint JSContext closed.")
                }
                ctx.setObject(evalSource, forKeyedSubscript: "__vaEslintSource" as NSString)
                ctx.setObject(effectiveFilename, forKeyedSubscript: "__vaEslintFilename" as NSString)
                ctx.setObject(applyFix, forKeyedSubscript: "__vaEslintFix" as NSString)

                let runnerScript = """
                (function() {
                    try {
                        var state = globalThis.__vaEslintState;
                        if (!state || !state.linter) {
                            return JSON.stringify({ error: "ESLint Linter is not initialized" });
                        }
                        var linter = state.linter;
                        var cfg = state.config;
                        var code = globalThis.__vaEslintSource;
                        var filename = globalThis.__vaEslintFilename;
                        var fix = Boolean(globalThis.__vaEslintFix);
                        if (fix) {
                            var res = linter.verifyAndFix(code, cfg, filename);
                            return JSON.stringify({
                                fixed: Boolean(res && res.fixed),
                                output: res && typeof res.output === "string" ? res.output : code,
                                messages: (res && Array.isArray(res.messages)) ? res.messages : []
                            });
                        } else {
                            var msgs = linter.verify(code, cfg, filename);
                            return JSON.stringify({
                                fixed: false,
                                output: code,
                                messages: Array.isArray(msgs) ? msgs : []
                            });
                        }
                    } catch (err) {
                        return JSON.stringify({
                            error: err && err.message ? String(err.message) : String(err)
                        });
                    }
                })();
                """

                guard let rawJSON = ctx.evaluateScript(runnerScript)?.toString(),
                      let data = rawJSON.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(ESLintRawVerifyResponse.self, from: data)
                else {
                    return (source, false, [], "Failed to decode ESLint JSON output.")
                }

                if let err = payload.error, !err.isEmpty {
                    return (source, false, [], err)
                }

                let diags: [EditorDiagnostic] = (payload.messages ?? []).map { msg in
                    let severity: EditorDiagnosticSeverity = switch msg.severity ?? 2 {
                    case 2: .error
                    case 1: .warning
                    default: .info
                    }
                    let ruleSuffix = msg.ruleId.map { $0.isEmpty ? "" : " [\($0)]" } ?? ""
                    return EditorDiagnostic(
                        filePath: safeFilePath,
                        line: max(1, msg.line ?? 1),
                        column: max(1, msg.column ?? 1),
                        severity: severity,
                        message: "\(msg.message ?? "ESLint error")\(ruleSuffix)",
                        source: "eslint"
                    )
                }

                let finalOutput = (isTS && !isProjectMode) ? source : (payload.output ?? source)
                let changed = (isTS && !isProjectMode) ? false : (payload.fixed == true && finalOutput != source)
                return (finalOutput, changed, diags, nil)
            }

            return execResult ?? (source, false, [], "ESLint event loop unavailable.")
        }
    }

    private func ensureSessionLocked(
        cwd: String,
        sandbox: SandboxPolicy,
        configPath: String?,
        moduleCompiler: any JSModuleCompiling
    ) -> Result<(session: JSSession, isProjectMode: Bool), ESLintError> {
        let configDir = configPath.map { ($0 as NSString).deletingLastPathComponent }
        let linterCwd = configDir ?? cwd
        let tsconfigPath = (linterCwd as NSString).appendingPathComponent("tsconfig.json")
        let configMtime = configPath.flatMap { Self.modificationDate(at: $0) }
        let tsconfigMtime = Self.modificationDate(at: tsconfigPath)
        let projectESLintDir = Self.findProjectESLintPackage(from: cwd, sandbox: sandbox)
        let desiredProjectMode = projectESLintDir != nil

        if let existing = cached,
           existing.sandboxRoot == sandbox.resolvedRoot,
           existing.linterCwd == linterCwd,
           existing.configPath == configPath,
           existing.configMtime == configMtime,
           existing.tsconfigMtime == tsconfigMtime,
           existing.isProjectMode == desiredProjectMode
        {
            return .success((existing.session, existing.isProjectMode))
        }

        cached?.session.closeAll()
        cached = nil

        guard let session = JSSession(
            cwd: cwd,
            argv: ["eslint"],
            env: ["NODE_ENV": "development"],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: moduleCompiler
        ) else {
            return .failure(.runtimeUnavailable("Failed to initialize ESLint JavaScriptCore session."))
        }

        // Always load standalone asset if available as fallback / module shim.
        let standaloneScript = ToolingAssetsLocator.shared.loadScript(named: "eslint-standalone.js")
        if let standaloneScript {
            _ = session.evaluateScript(
                standaloneScript,
                sourceURL: URL(fileURLWithPath: "ToolingRuntime/eslint-standalone.js")
            )
        }

        let setupResult = session.eventLoop.performSync { () -> Result<Bool, ESLintError> in
            guard let ctx = session.context else {
                return .failure(.runtimeUnavailable("ESLint JSContext closed."))
            }

            // Register standalone fallbacks in ModuleLoader so `node_modules` takes priority,
            // while missing `eslint`, `eslint/config`, and `@eslint/js` resolve seamlessly.
            if let loader = session.moduleLoader {
                if let eslintMod = ctx.evaluateScript("""
                (function() {
                    var s = globalThis.__vibearborESLintStandalone;
                    return s ? { Linter: s.Linter, defineConfig: s.defineConfig, globalIgnores: s.globalIgnores } : null;
                })();
                """), !eslintMod.isNull, !eslintMod.isUndefined {
                    loader.registerFallbackModule(specifier: "eslint", exports: eslintMod)
                }
                if let configMod = ctx.evaluateScript("""
                (function() {
                    var s = globalThis.__vibearborESLintStandalone;
                    return s ? { defineConfig: s.defineConfig, globalIgnores: s.globalIgnores } : null;
                })();
                """), !configMod.isNull, !configMod.isUndefined {
                    loader.registerFallbackModule(specifier: "eslint/config", exports: configMod)
                }
                if let jsMod = ctx.evaluateScript("""
                (function() {
                    var s = globalThis.__vibearborESLintStandalone;
                    return s ? (s.jsPlugin || { configs: s.jsConfigs }) : null;
                })();
                """), !jsMod.isNull, !jsMod.isUndefined {
                    loader.registerFallbackModule(specifier: "@eslint/js", exports: jsMod)
                }
            }

            ctx.setObject(linterCwd, forKeyedSubscript: "__vaEslintCwd" as NSString)

            var linterCtorLoaded = false
            if let projectESLintDir {
                let entryPath = (projectESLintDir as NSString).appendingPathComponent("lib/linter/linter.js")
                if FileManager.default.fileExists(atPath: entryPath),
                   let mod = session.moduleLoader?.loadEntry(filePath: entryPath)
                {
                    ctx.setObject(mod, forKeyedSubscript: "__vaProjectLinterMod" as NSString)
                    let initProject = ctx.evaluateScript("""
                    (function() {
                        var m = globalThis.__vaProjectLinterMod;
                        var Ctor = (m && (m.Linter || (m.default && m.default.Linter))) || m;
                        if (typeof Ctor === "function") {
                            globalThis.__vaEslintState = { linter: new Ctor({ configType: "flat", cwd: globalThis.__vaEslintCwd }), config: [] };
                            return true;
                        }
                        return false;
                    })();
                    """)
                    linterCtorLoaded = initProject?.toBool() == true
                }
            }

            if !linterCtorLoaded {
                let initStandalone = ctx.evaluateScript("""
                (function() {
                    var s = globalThis.__vibearborESLintStandalone;
                    if (!s || typeof s.Linter !== "function") return false;
                    var defaultCfg = s.jsConfigs && s.jsConfigs.recommended ? [s.jsConfigs.recommended] : [];
                    globalThis.__vaEslintState = { linter: new s.Linter({ configType: "flat", cwd: globalThis.__vaEslintCwd }), config: defaultCfg };
                    return true;
                })();
                """)
                if initStandalone?.toBool() != true {
                    ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaEslintCwd" as NSString)
                    return .failure(.runtimeUnavailable("ESLint runtime unavailable (neither node_modules/eslint nor ToolingRuntime/eslint-standalone.js could be loaded)."))
                }
            }
            ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaEslintCwd" as NSString)

            if let configPath {
                // Ensure `require` inside loaded config also falls back to standalone shims if needed.
                let exported = session.moduleLoader?.loadEntry(filePath: configPath)
                if let err = session.lastError, !err.isEmpty {
                    return .failure(.executionFailed("Failed to load ESLint config '\(configPath)': \(err)"))
                }
                if let exported, !exported.isUndefined, !exported.isNull {
                    ctx.setObject(exported, forKeyedSubscript: "__vaLoadedEslintConfig" as NSString)
                    _ = ctx.evaluateScript("""
                    (function() {
                        var cfg = globalThis.__vaLoadedEslintConfig;
                        if (cfg && !Array.isArray(cfg) && cfg.default) {
                            cfg = cfg.default;
                        }
                        if (cfg && !Array.isArray(cfg)) {
                            cfg = [cfg];
                        }
                        if (Array.isArray(cfg)) {
                            globalThis.__vaEslintState.config = cfg;
                        }
                    })();
                    """)
                }
            }

            return .success(desiredProjectMode && linterCtorLoaded)
        }

        switch setupResult {
        case let .success(usingProjectMode):
            cached = CachedWorkspaceSession(
                sandboxRoot: sandbox.resolvedRoot,
                linterCwd: linterCwd,
                configPath: configPath,
                configMtime: configMtime,
                tsconfigMtime: tsconfigMtime,
                isProjectMode: usingProjectMode,
                session: session
            )
            return .success((session, usingProjectMode))
        case let .failure(err):
            session.closeAll()
            return .failure(err)
        case .none:
            session.closeAll()
            return .failure(.runtimeUnavailable("ESLint event loop unavailable."))
        }
    }

    // MARK: - Helpers

    private static func modificationDate(at path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        return attrs[.modificationDate] as? Date
    }

    private static func isTypeScriptFile(_ filePath: String) -> Bool {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        return ext == "ts" || ext == "tsx" || ext == "mts" || ext == "cts"
    }

    private static func replaceExtensionForStandalone(_ filePath: String) -> String {
        let url = URL(fileURLWithPath: filePath)
        let ext = url.pathExtension.lowercased()
        let newExt = (ext == "tsx") ? "jsx" : "js"
        return url.deletingPathExtension().appendingPathExtension(newExt).path
    }

    private static func stripTypeScriptForStandalone(
        source: String,
        filePath: String,
        moduleCompiler: any JSModuleCompiling
    ) -> String {
        if !(moduleCompiler is NoOpJSModuleCompiler) {
            let res = moduleCompiler.transform(source: source, filename: filePath, mode: .browserESM)
            if res.exitCode == 0 && !res.code.isEmpty {
                return res.code
            }
        }
        return LinePreservingTypeScriptStripper.strip(source)
    }

    private static func collectTargetFiles(
        rawTarget: String,
        cwd: String,
        sandbox: SandboxPolicy,
        ignorePatterns: [String]
    ) -> Result<[String], ESLintError> {
        let resolved: String
        switch sandbox.resolvePath(rawTarget, relativeTo: cwd) {
        case let .success(safe):
            resolved = safe
        case let .failure(err):
            return .failure(.executionFailed(err.localizedDescription))
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved, isDirectory: &isDir) else {
            return .failure(.executionFailed("eslint: No files matching the pattern '\(rawTarget)' were found."))
        }

        if !isDir.boolValue {
            let rel = relativeDisplayPath(resolved, root: cwd)
            if matchesIgnorePatterns(rel, patterns: ignorePatterns) {
                return .success([])
            }
            return .success([resolved])
        }

        var files: [String] = []
        guard let enumerator = fm.enumerator(atPath: resolved) else {
            return .success([])
        }
        while let rel = enumerator.nextObject() as? String {
            let lower = rel.lowercased()
            if lower == ".git" || lower.hasPrefix(".git/") || lower == "node_modules" || lower.hasPrefix("node_modules/")
                || lower.contains("/.git/") || lower.contains("/node_modules/")
                || lower.contains("vibearborinternal.noindex/db")
            {
                enumerator.skipDescendants()
                continue
            }
            let full = (resolved as NSString).appendingPathComponent(rel)
            guard case let .success(safeFile) = sandbox.resolvePath(full, relativeTo: resolved) else {
                continue
            }
            var subIsDir: ObjCBool = false
            guard fm.fileExists(atPath: safeFile, isDirectory: &subIsDir), !subIsDir.boolValue else {
                continue
            }
            let ext = URL(fileURLWithPath: safeFile).pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            let relFromCwd = relativeDisplayPath(safeFile, root: cwd)
            if matchesIgnorePatterns(relFromCwd, patterns: ignorePatterns) {
                continue
            }
            files.append(safeFile)
        }
        return .success(files)
    }

    private static func matchesIgnorePatterns(_ relPath: String, patterns: [String]) -> Bool {
        let fileName = (relPath as NSString).lastPathComponent
        for raw in patterns {
            let p = raw.trimmingCharacters(in: .whitespaces)
            if p.isEmpty { continue }
            if relPath == p || relPath.hasPrefix(p + "/") || relPath.contains("/" + p + "/") {
                return true
            }
            if p.hasPrefix("*."), fileName.hasSuffix(String(p.dropFirst(1))) {
                return true
            }
            if fileName == p {
                return true
            }
        }
        return false
    }

    private static func relativeDisplayPath(_ path: String, root: String) -> String {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    private static func formatReport(
        reports: [ESLintFileReport],
        format: String,
        rootDir: String
    ) -> String {
        switch format {
        case "json":
            let jsonModels = reports.map { report in
                ESLintJSONFileReport(
                    filePath: report.filePath,
                    messages: report.diagnostics.map { diag in
                        ESLintJSONMessage(
                            line: diag.line,
                            column: diag.column,
                            severity: diag.severity == .error ? 2 : (diag.severity == .warning ? 1 : 0),
                            message: diag.message,
                            ruleId: extractRuleID(from: diag.message)
                        )
                    },
                    errorCount: report.errorCount,
                    warningCount: report.warningCount,
                    output: report.output
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(jsonModels),
               let json = String(data: data, encoding: .utf8)
            {
                return json + "\n"
            }
            return "[]\n"

        case "compact":
            var lines: [String] = []
            for report in reports {
                let rel = relativeDisplayPath(report.filePath, root: rootDir)
                for diag in report.diagnostics {
                    let sev = diag.severity == .error ? "Error" : "Warning"
                    lines.append("\(rel): line \(diag.line), col \(diag.column), \(sev) - \(diag.message)")
                }
            }
            return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"

        default: // stylish
            var lines: [String] = []
            var totalErrors = 0
            var totalWarnings = 0
            for report in reports where !report.diagnostics.isEmpty {
                lines.append(relativeDisplayPath(report.filePath, root: rootDir))
                for diag in report.diagnostics {
                    let sev = diag.severity == .error ? "error" : "warning"
                    lines.append("  \(diag.line):\(diag.column)  \(sev)  \(diag.message)")
                }
                totalErrors += report.errorCount
                totalWarnings += report.warningCount
            }
            let total = totalErrors + totalWarnings
            if total > 0 {
                lines.append("")
                lines.append("✖ \(total) problem\(total == 1 ? "" : "s") (\(totalErrors) error\(totalErrors == 1 ? "" : "s"), \(totalWarnings) warning\(totalWarnings == 1 ? "" : "s"))")
            }
            return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        }
    }

    private static func extractRuleID(from message: String) -> String? {
        guard message.hasSuffix("]"), let idx = message.lastIndex(of: "[") else {
            return nil
        }
        let inner = String(message[message.index(after: idx)..<message.index(before: message.endIndex)])
        return inner.isEmpty ? nil : inner
    }

    private static let helpText = """
    ESLint v10.17.0 (vibearbor-jsc)
    Usage: eslint [options] [file.js ...]

    Options:
      --fix                      Automatically fix problems
      --fix-dry-run              Automatically fix problems without saving
      --max-warnings <number>    Number of warnings to trigger nonzero exit code
      --quiet                    Report errors only
      -f, --format <name>        Use a specific output format (stylish|json|compact)
      -c, --config <path>        Use this configuration instead of eslint.config.*
      --ignore-pattern <pattern> Patterns of files to ignore
      --no-ignore                Disable ignore patterns
      -v, --version              Output the version number
    """
}

private struct ESLintRawVerifyResponse: Decodable {
    let fixed: Bool?
    let output: String?
    let messages: [ESLintRawMessage]?
    let error: String?
}

private struct ESLintRawMessage: Decodable {
    let ruleId: String?
    let severity: Int?
    let message: String?
    let line: Int?
    let column: Int?
}

private struct ESLintFileReport {
    let filePath: String
    let diagnostics: [EditorDiagnostic]
    let errorCount: Int
    let warningCount: Int
    let output: String?
}

private struct ESLintJSONFileReport: Encodable {
    let filePath: String
    let messages: [ESLintJSONMessage]
    let errorCount: Int
    let warningCount: Int
    let output: String?
}

private struct ESLintJSONMessage: Encodable {
    let line: Int
    let column: Int
    let severity: Int
    let message: String
    let ruleId: String?
}

public enum ESLintError: Error, LocalizedError, Sendable {
    case runtimeUnavailable(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .runtimeUnavailable(msg):
            return msg
        case let .executionFailed(msg):
            return msg
        }
    }
}
