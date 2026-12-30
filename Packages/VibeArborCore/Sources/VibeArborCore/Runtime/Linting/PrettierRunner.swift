import Foundation
import JavaScriptCore

/// Dedicated lazily-cached Prettier v3.10.3 (`ToolingRuntime/prettier-standalone.js`) runner
/// with full config discovery (`.prettierrc*`, `prettier.config.*`, `package.json#prettier`, `.editorconfig`, `.prettierignore`)
/// and strict `SandboxPolicy` confinement.
public final class PrettierRunner: @unchecked Sendable {
    public static let versionBanner = "3.10.3-vibearbor-jsc\n"
    public static let shared = PrettierRunner()

    private let lock = NSLock()
    private var cachedSession: JSSession?
    private var cachedSandboxRoot: String?
    private var cachedConfigPath: String?
    private var cachedConfigMtime: Date?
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
        let sessionToClose: JSSession? = lock.withLock {
            let s = cachedSession
            cachedSession = nil
            cachedSandboxRoot = nil
            cachedConfigPath = nil
            cachedConfigMtime = nil
            return s
        }
        sessionToClose?.closeAll()
    }

    // MARK: - CLI Entrypoint

    public static func run(
        args: [String],
        cwd: String,
        stdin: String? = nil,
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        runner: PrettierRunner = .shared,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> JSExecutionResult {
        if args.isEmpty || args.first == "--version" || args.first == "-v" {
            return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
        }

        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: cwd '\(cwd)' escapes sandbox root\n")
        }

        var checkMode = false
        var writeMode = false
        var listDifferent = false
        var ignoreUnknown = false
        var noConfig = false
        var explicitConfigPath: String?
        var explicitIgnorePath: String?
        var stdinFilepath: String?
        var parserOverride: String?
        var targets: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--version", "-v":
                return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
            case "--help", "-h":
                return JSExecutionResult(exitCode: 0, stdout: helpText, stderr: "")
            case "--check", "-c":
                checkMode = true
            case "--write", "-w":
                writeMode = true
            case "--list-different", "-l":
                listDifferent = true
            case "--ignore-unknown", "-u":
                ignoreUnknown = true
            case "--no-config":
                noConfig = true
            case "--config":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: --config requires a path\n")
                }
                explicitConfigPath = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--config="):
                explicitConfigPath = String(arg.dropFirst("--config=".count))
            case "--ignore-path":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: --ignore-path requires a path\n")
                }
                explicitIgnorePath = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--ignore-path="):
                explicitIgnorePath = String(arg.dropFirst("--ignore-path=".count))
            case "--stdin-filepath":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: --stdin-filepath requires a path\n")
                }
                stdinFilepath = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--stdin-filepath="):
                stdinFilepath = String(arg.dropFirst("--stdin-filepath=".count))
            case "--parser":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: --parser requires a value\n")
                }
                parserOverride = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--parser="):
                parserOverride = String(arg.dropFirst("--parser=".count))
            default:
                if arg.hasPrefix("-") {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: unknown flag '\(arg)'\n")
                }
                targets.append(arg)
            }
            i += 1
        }

        let resolvedExplicitConfig: String?
        if let explicitConfigPath {
            switch sandbox.resolvePath(explicitConfigPath, relativeTo: safeCwd) {
            case let .success(safeCfg):
                resolvedExplicitConfig = safeCfg
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        } else {
            resolvedExplicitConfig = nil
        }

        if let stdinFilepath {
            let virtualPath: String
            switch sandbox.resolvePath(stdinFilepath, relativeTo: safeCwd) {
            case let .success(safePath):
                virtualPath = safePath
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
            let input = stdin ?? ""
            switch runner.format(
                source: input,
                filePath: virtualPath,
                workspaceRoot: safeCwd,
                sandbox: sandbox,
                parserOverride: parserOverride,
                explicitConfigPath: resolvedExplicitConfig,
                noConfig: noConfig,
                moduleCompiler: moduleCompiler
            ) {
            case let .success(formatted):
                if checkMode || listDifferent {
                    let changed = formatted != input
                    if changed {
                        return JSExecutionResult(exitCode: 1, stdout: "\(stdinFilepath)\n", stderr: "")
                    }
                    return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
                }
                return JSExecutionResult(exitCode: 0, stdout: formatted, stderr: "")
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "prettier: \(err.localizedDescription)\n")
            }
        }

        if targets.isEmpty {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: prettier [--check|--write|-l] [--stdin-filepath <path>] <file|dir...>\n")
        }

        let ignorePatterns: [String]
        switch loadPrettierIgnorePatterns(
            explicitIgnorePath: explicitIgnorePath,
            cwd: safeCwd,
            sandbox: sandbox
        ) {
        case let .success(patterns):
            ignorePatterns = patterns
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        var resolvedFiles: [String] = []
        for target in targets {
            switch collectTargetFiles(
                rawTarget: target,
                cwd: safeCwd,
                sandbox: sandbox,
                ignorePatterns: ignorePatterns,
                ignoreUnknown: ignoreUnknown,
                parserOverride: parserOverride
            ) {
            case let .success(files):
                resolvedFiles.append(contentsOf: files)
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        // Deduplicate & sort deterministically
        resolvedFiles = Array(Set(resolvedFiles)).sorted()

        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        var unformattedFiles: [String] = []
        var hadError = false

        if checkMode {
            if let onStreamOutput {
                onStreamOutput("Checking formatting...\n")
            } else {
                stdoutLines.append("Checking formatting...")
            }
        }

        for filePath in resolvedFiles {
            guard let source = try? String(contentsOfFile: filePath, encoding: .utf8) else {
                let errLine = "prettier: failed to read '\(filePath)'"
                if let onStreamOutput {
                    onStreamOutput("\(errLine)\n")
                } else {
                    stderrLines.append(errLine)
                }
                hadError = true
                continue
            }

            let relPath = relativeDisplayPath(filePath, root: safeCwd)
            let fileStart = CFAbsoluteTimeGetCurrent()
            let result = runner.format(
                source: source,
                filePath: filePath,
                workspaceRoot: safeCwd,
                sandbox: sandbox,
                parserOverride: parserOverride,
                explicitConfigPath: resolvedExplicitConfig,
                noConfig: noConfig,
                moduleCompiler: moduleCompiler
            )
            let elapsedMs = Int(max(0, ((CFAbsoluteTimeGetCurrent() - fileStart) * 1000.0).rounded()))

            switch result {
            case let .success(formatted):
                let changed = formatted != source
                if writeMode {
                    if changed {
                        if filePath.lowercased().contains("/.git/") {
                            let errLine = "prettier: refusing to write inside .git directory: \(relPath)"
                            if let onStreamOutput {
                                onStreamOutput("\(errLine)\n")
                            } else {
                                stderrLines.append(errLine)
                            }
                            hadError = true
                            continue
                        }
                        do {
                            try formatted.write(toFile: filePath, atomically: true, encoding: .utf8)
                        } catch {
                            let errLine = "prettier: failed to write '\(relPath)': \(error.localizedDescription)"
                            if let onStreamOutput {
                                onStreamOutput("\(errLine)\n")
                            } else {
                                stderrLines.append(errLine)
                            }
                            hadError = true
                            continue
                        }
                    }
                    if let onStreamOutput {
                        if changed {
                            onStreamOutput("\(relPath) \(elapsedMs)ms\n")
                        } else {
                            onStreamOutput("\u{1B}[2m\(relPath) \(elapsedMs)ms (unchanged)\u{1B}[0m\n")
                        }
                    } else {
                        stdoutLines.append(relPath)
                    }
                } else if checkMode {
                    if changed {
                        unformattedFiles.append(relPath)
                        if let onStreamOutput {
                            onStreamOutput("\u{1B}[33m[warn]\u{1B}[39m \(relPath)\n")
                        } else {
                            stdoutLines.append("[warn] \(relPath)")
                        }
                    }
                } else if listDifferent {
                    if changed {
                        unformattedFiles.append(relPath)
                        if let onStreamOutput {
                            onStreamOutput("\(relPath)\n")
                        } else {
                            stdoutLines.append(relPath)
                        }
                    }
                } else {
                    if let onStreamOutput {
                        onStreamOutput(formatted)
                    } else {
                        stdoutLines.append(formatted)
                    }
                }
            case let .failure(err):
                if ignoreUnknown && err.localizedDescription.contains("No parser") {
                    continue
                }
                let errLine = "prettier: \(relPath): \(err.localizedDescription)"
                if let onStreamOutput {
                    onStreamOutput("\(errLine)\n")
                } else {
                    stderrLines.append(errLine)
                }
                hadError = true
            }
        }

        if checkMode {
            if unformattedFiles.isEmpty && !hadError {
                if let onStreamOutput {
                    onStreamOutput("All matched files use Prettier code style.\n")
                } else {
                    stdoutLines.append("All matched files use Prettier code style.")
                }
            } else if !unformattedFiles.isEmpty {
                if let onStreamOutput {
                    onStreamOutput("\u{1B}[33m[warn]\u{1B}[39m Code style issues found in \(unformattedFiles.count) file\(unformattedFiles.count == 1 ? "" : "s"). Run Prettier with --write to fix.\n")
                } else {
                    stderrLines.append("Code style issues found in \(unformattedFiles.count) file(s). Run Prettier with --write to fix.")
                }
            }
        }

        let exitCode: Int32 = (hadError || ((checkMode || listDifferent) && !unformattedFiles.isEmpty)) ? 1 : 0
        if onStreamOutput != nil {
            return JSExecutionResult(exitCode: exitCode, stdout: "", stderr: "")
        }
        let stdout = stdoutLines.isEmpty ? "" : (checkMode || writeMode || listDifferent ? stdoutLines.joined(separator: "\n") + "\n" : stdoutLines.joined())
        let stderr = stderrLines.isEmpty ? "" : stderrLines.joined(separator: "\n") + "\n"
        return JSExecutionResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    // MARK: - Single-File Format API

    public func format(
        source: String,
        filePath: String,
        workspaceRoot: String? = nil,
        sandbox: SandboxPolicy? = nil,
        parserOverride: String? = nil,
        explicitConfigPath: String? = nil,
        noConfig: Bool = false,
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler()
    ) -> Result<String, PrettierError> {
        let effectiveRoot = workspaceRoot ?? URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        let effectiveSandbox = sandbox ?? SandboxPolicy(sandboxRoot: effectiveRoot)
        return formatWithDetails(
            source: source,
            filePath: filePath,
            workspaceRoot: effectiveRoot,
            sandbox: effectiveSandbox,
            parserOverride: parserOverride,
            explicitConfigPath: explicitConfigPath,
            noConfig: noConfig,
            optionOverrides: [:],
            moduleCompiler: moduleCompiler
        ).result
    }

    func formatForESLint(
        source: String,
        filepath: String,
        onDiskFilepath: String,
        usePrettierrc: Bool,
        overrides: [String: Any],
        cwd: String,
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling
    ) -> (formatted: String?, ignored: Bool, syntaxError: String?, error: String?) {
        let rawTarget = onDiskFilepath.isEmpty ? filepath : onDiskFilepath
        let safePath: String
        switch sandbox.resolvePath(rawTarget, relativeTo: cwd) {
        case let .success(p):
            safePath = p
        case let .failure(err):
            return (nil, false, nil, err.localizedDescription)
        }

        switch Self.loadPrettierIgnorePatterns(explicitIgnorePath: nil, cwd: cwd, sandbox: sandbox) {
        case let .success(patterns):
            if !patterns.isEmpty {
                let relPath = Self.relativeDisplayPath(safePath, root: cwd)
                if Self.isIgnored(relativePath: relPath, patterns: patterns) {
                    return (nil, true, nil, nil)
                }
            }
        case let .failure(err):
            return (nil, false, nil, err.localizedDescription)
        }

        let excludedKeys: Set<String> = ["onDiskFilepath", "parserMeta", "parserPath", "usePrettierrc", "filepath"]
        var filteredOverrides: [String: Any] = [:]
        for (k, v) in overrides where !excludedKeys.contains(k) {
            filteredOverrides[k] = v
        }
        let parserOverride = filteredOverrides["parser"] as? String

        let detailed = formatWithDetails(
            source: source,
            filePath: safePath,
            workspaceRoot: cwd,
            sandbox: sandbox,
            parserOverride: parserOverride,
            explicitConfigPath: nil,
            noConfig: !usePrettierrc,
            optionOverrides: filteredOverrides,
            moduleCompiler: moduleCompiler
        )
        switch detailed.result {
        case let .success(formatted):
            return (formatted, false, nil, nil)
        case .failure(.unsupportedFileType):
            return (nil, true, nil, nil)
        case let .failure(err):
            if detailed.isSyntaxError {
                return (nil, false, err.localizedDescription, nil)
            }
            return (nil, false, nil, err.localizedDescription)
        }
    }

    private func formatWithDetails(
        source: String,
        filePath: String,
        workspaceRoot: String,
        sandbox: SandboxPolicy,
        parserOverride: String?,
        explicitConfigPath: String?,
        noConfig: Bool,
        optionOverrides: [String: Any],
        moduleCompiler: any JSModuleCompiling
    ) -> (result: Result<String, PrettierError>, isSyntaxError: Bool) {
        guard let parser = parserOverride ?? Self.inferParser(for: filePath) else {
            return (.failure(.unsupportedFileType(filePath)), false)
        }

        return lock.withLock {
            let configMeta = noConfig
                ? (path: String?.none, mtime: Date?.none)
                : Self.findConfigPathAndMtime(
                    for: filePath,
                    explicitConfigPath: explicitConfigPath,
                    sandbox: sandbox
                )

            guard let session = ensureSession(
                cwd: workspaceRoot,
                sandbox: sandbox,
                configPath: configMeta.path,
                configMtime: configMeta.mtime,
                moduleCompiler: moduleCompiler
            ) else {
                return (.failure(.runtimeUnavailable("Failed to initialize Prettier JavaScriptCore session (missing ToolingRuntime/prettier-standalone.js).")), false)
            }

            var options = noConfig
                ? [:]
                : Self.discoverOptions(
                    for: filePath,
                    explicitConfigPath: explicitConfigPath,
                    sandbox: sandbox,
                    session: session
                )
            for (k, v) in optionOverrides {
                options[k] = v
            }
            options["parser"] = parser
            options["filepath"] = filePath

            guard let optionsData = try? JSONSerialization.data(withJSONObject: options),
                  let optionsJSON = String(data: optionsData, encoding: .utf8)
            else {
                return (.failure(.executionFailed("Failed to serialize Prettier options.")), false)
            }

            let invokeResult = session.eventLoop.performSync { () -> Result<Void, PrettierError> in
                guard let ctx = session.context else {
                    return .failure(.runtimeUnavailable("Prettier JSContext closed."))
                }
                ctx.setObject(source, forKeyedSubscript: "__vaPrettierSrc" as NSString)
                ctx.setObject(optionsJSON, forKeyedSubscript: "__vaPrettierOpts" as NSString)
                ctx.setObject(NSNull(), forKeyedSubscript: "__vaPrettierOut" as NSString)
                ctx.setObject(NSNull(), forKeyedSubscript: "__vaPrettierErr" as NSString)
                ctx.setObject(false, forKeyedSubscript: "__vaPrettierIsSyntaxErr" as NSString)
                ctx.setObject(false, forKeyedSubscript: "__vaPrettierDone" as NSString)

                let script = """
                (function() {
                    var p = globalThis.__vibearborPrettier;
                    if (!p || typeof p.format !== "function") {
                        globalThis.__vaPrettierErr = "Prettier standalone global missing";
                        globalThis.__vaPrettierDone = true;
                        return;
                    }
                    var opts = JSON.parse(globalThis.__vaPrettierOpts);
                    Promise.resolve(p.format(globalThis.__vaPrettierSrc, opts)).then(
                        function(res) {
                            globalThis.__vaPrettierOut = String(res);
                            globalThis.__vaPrettierDone = true;
                        },
                        function(err) {
                            globalThis.__vaPrettierIsSyntaxErr = Boolean(
                                (err instanceof SyntaxError) || (err && err.name === "SyntaxError")
                            );
                            globalThis.__vaPrettierErr = err && err.message ? String(err.message) : String(err);
                            globalThis.__vaPrettierDone = true;
                        }
                    );
                })();
                """
                _ = ctx.evaluateScript(script)
                return .success(())
            }

            switch invokeResult {
            case .none:
                return (.failure(.runtimeUnavailable("Prettier event loop unavailable.")), false)
            case let .failure(err):
                return (.failure(err), false)
            case .success:
                break
            }

            _ = session.drainUntilIdle(timeout: 15.0)

            let readback = session.eventLoop.performSync { () -> (Result<String, PrettierError>, Bool) in
                guard let ctx = session.context else {
                    return (.failure(.runtimeUnavailable("Prettier JSContext closed.")), false)
                }
                let isSyntax = ctx.objectForKeyedSubscript("__vaPrettierIsSyntaxErr")?.toBool() == true
                if let errVal = ctx.objectForKeyedSubscript("__vaPrettierErr"),
                   !errVal.isNull, !errVal.isUndefined,
                   let errStr = errVal.toString(), !errStr.isEmpty
                {
                    return (.failure(.executionFailed(errStr)), isSyntax)
                }
                if let outVal = ctx.objectForKeyedSubscript("__vaPrettierOut"),
                   !outVal.isNull, !outVal.isUndefined,
                   let outStr = outVal.toString()
                {
                    return (.success(outStr), false)
                }
                return (.failure(.executionFailed("Prettier formatting did not complete within timeout.")), false)
            }

            return readback ?? (.failure(.executionFailed("Failed to read Prettier result.")), false)
        }
    }

    public static func inferParser(for filePath: String) -> String? {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        switch ext {
        case "js", "jsx", "mjs", "cjs":
            return "babel"
        case "ts", "tsx", "mts", "cts":
            return "typescript"
        case "css":
            return "css"
        case "scss":
            return "scss"
        case "less":
            return "less"
        case "json":
            return "json"
        case "json5":
            return "json5"
        case "html", "htm":
            return "html"
        case "md", "markdown":
            return "markdown"
        case "mdx":
            return "mdx"
        case "yml", "yaml":
            return "yaml"
        case "graphql", "gql":
            return "graphql"
        default:
            return nil
        }
    }

    // MARK: - Session Management

    private func ensureSession(
        cwd: String,
        sandbox: SandboxPolicy,
        configPath: String?,
        configMtime: Date?,
        moduleCompiler: any JSModuleCompiling
    ) -> JSSession? {
        if let existing = cachedSession, cachedSandboxRoot == sandbox.resolvedRoot {
            if cachedConfigPath == configPath && cachedConfigMtime == configMtime {
                return existing
            }
            // Config file path or mtime changed: clear module cache so JS configs re-evaluate cleanly.
            existing.eventLoop.performSync {
                existing.moduleLoader?.clearCache()
            }
            cachedConfigPath = configPath
            cachedConfigMtime = configMtime
            return existing
        }
        cachedSession?.closeAll()
        cachedSession = nil
        cachedSandboxRoot = nil
        cachedConfigPath = nil
        cachedConfigMtime = nil

        guard let script = ToolingAssetsLocator.shared.loadScript(named: "prettier-standalone.js") else {
            return nil
        }
        guard let session = JSSession(
            cwd: cwd,
            argv: ["prettier"],
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: moduleCompiler
        ) else {
            return nil
        }

        _ = session.evaluateScript(
            script,
            sourceURL: URL(fileURLWithPath: "ToolingRuntime/prettier-standalone.js")
        )
        let hasGlobal = session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__vibearborPrettier")?.isUndefined == false
        } ?? false

        guard hasGlobal else {
            session.closeAll()
            return nil
        }

        cachedSession = session
        cachedSandboxRoot = sandbox.resolvedRoot
        cachedConfigPath = configPath
        cachedConfigMtime = configMtime
        return session
    }

    private static func findConfigPathAndMtime(
        for filePath: String,
        explicitConfigPath: String?,
        sandbox: SandboxPolicy
    ) -> (path: String?, mtime: Date?) {
        if let explicitConfigPath {
            return (explicitConfigPath, modificationDate(at: explicitConfigPath))
        }
        let fm = FileManager.default
        var current = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        if case let .success(safeDir) = sandbox.resolvePath(current, relativeTo: sandbox.resolvedRoot) {
            current = safeDir
        } else {
            current = sandbox.resolvedRoot
        }

        let configNames = [
            ".prettierrc",
            ".prettierrc.json",
            ".prettierrc.yml",
            ".prettierrc.yaml",
            ".prettierrc.json5",
            ".prettierrc.js",
            ".prettierrc.cjs",
            ".prettierrc.mjs",
            "prettier.config.js",
            "prettier.config.cjs",
            "prettier.config.mjs",
        ]

        while true {
            for name in configNames {
                let candidate = (current as NSString).appendingPathComponent(name)
                if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: current),
                   fm.fileExists(atPath: safePath)
                {
                    return (safePath, modificationDate(at: safePath))
                }
            }
            let pkgPath = (current as NSString).appendingPathComponent("package.json")
            if case let .success(safePkg) = sandbox.resolvePath(pkgPath, relativeTo: current),
               let data = fm.contents(atPath: safePkg),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["prettier"] != nil
            {
                return (safePkg, modificationDate(at: safePkg))
            }
            if current == sandbox.resolvedRoot || current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") { break }
            current = parent
        }
        return (nil, nil)
    }

    private static func modificationDate(at path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // MARK: - Config & Ignore Discovery

    private static func discoverOptions(
        for filePath: String,
        explicitConfigPath: String?,
        sandbox: SandboxPolicy,
        session: JSSession
    ) -> [String: Any] {
        var options: [String: Any] = [:]

        // 1. Apply .editorconfig defaults first (overridden by .prettierrc*).
        let editorConfig = discoverEditorConfigOptions(for: filePath, sandbox: sandbox)
        for (k, v) in editorConfig {
            options[k] = v
        }

        if let explicitConfigPath {
            if let explicit = loadConfigFile(at: explicitConfigPath, session: session) {
                for (k, v) in explicit {
                    options[k] = v
                }
            }
            return options
        }

        // 2. Walk upward from file directory to sandbox root looking for Prettier config.
        let fm = FileManager.default
        var current = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        if case let .success(safeDir) = sandbox.resolvePath(current, relativeTo: sandbox.resolvedRoot) {
            current = safeDir
        } else {
            current = sandbox.resolvedRoot
        }

        let configNames = [
            ".prettierrc",
            ".prettierrc.json",
            ".prettierrc.yml",
            ".prettierrc.yaml",
            ".prettierrc.json5",
            ".prettierrc.js",
            ".prettierrc.cjs",
            ".prettierrc.mjs",
            "prettier.config.js",
            "prettier.config.cjs",
            "prettier.config.mjs",
        ]

        while true {
            for name in configNames {
                let candidate = (current as NSString).appendingPathComponent(name)
                if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: current),
                   fm.fileExists(atPath: safePath),
                   let loaded = loadConfigFile(at: safePath, session: session)
                {
                    for (k, v) in loaded {
                        options[k] = v
                    }
                    return options
                }
            }

            let pkgPath = (current as NSString).appendingPathComponent("package.json")
            if case let .success(safePkg) = sandbox.resolvePath(pkgPath, relativeTo: current),
               let data = fm.contents(atPath: safePkg),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let prettierSection = obj["prettier"] as? [String: Any]
            {
                for (k, v) in prettierSection {
                    options[k] = v
                }
                return options
            }

            if current == sandbox.resolvedRoot || current == "/" {
                break
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty {
                break
            }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") {
                break
            }
            current = parent
        }

        return options
    }

    private static func loadConfigFile(at path: String, session: JSSession) -> [String: Any]? {
        let lower = path.lowercased()
        if lower.hasSuffix(".js") || lower.hasSuffix(".cjs") || lower.hasSuffix(".mjs") {
            let loaded: [String: Any]? = session.eventLoop.performSync {
                guard let loader = session.moduleLoader,
                      let val = loader.loadEntry(filePath: path)
                else {
                    return nil
                }
                let unwrapped: JSValue
                if val.isObject,
                   val.hasProperty("default"),
                   let defVal = val.objectForKeyedSubscript("default"),
                   defVal.isObject,
                   !defVal.isNull,
                   !defVal.isUndefined
                {
                    unwrapped = defVal
                } else {
                    unwrapped = val
                }
                return unwrapped.toDictionary() as? [String: Any]
            } ?? nil
            return loaded
        }

        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return [:]
        }
        if lower.hasSuffix(".yml") || lower.hasSuffix(".yaml") || (!trimmed.hasPrefix("{") && !lower.hasSuffix(".json")) {
            return parseSimpleYAMLMap(text)
        }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    private static func parseSimpleYAMLMap(_ content: String) -> [String: Any] {
        var result: [String: Any] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("---") {
                continue
            }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            var valRaw = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if let hashIdx = valRaw.firstIndex(of: "#"), !valRaw.hasPrefix("\""), !valRaw.hasPrefix("'") {
                valRaw = String(valRaw[..<hashIdx]).trimmingCharacters(in: .whitespaces)
            }
            if valRaw.isEmpty { continue }
            if (valRaw.hasPrefix("\"") && valRaw.hasSuffix("\"")) || (valRaw.hasPrefix("'") && valRaw.hasSuffix("'")),
               valRaw.count >= 2
            {
                result[key] = String(valRaw.dropFirst().dropLast())
            } else if valRaw == "true" {
                result[key] = true
            } else if valRaw == "false" {
                result[key] = false
            } else if let intVal = Int(valRaw) {
                result[key] = intVal
            } else {
                result[key] = valRaw
            }
        }
        return result
    }

    private static func discoverEditorConfigOptions(for filePath: String, sandbox: SandboxPolicy) -> [String: Any] {
        let fm = FileManager.default
        var chain: [String] = []
        var current = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        if case let .success(safeDir) = sandbox.resolvePath(current, relativeTo: sandbox.resolvedRoot) {
            current = safeDir
        } else {
            current = sandbox.resolvedRoot
        }

        while true {
            let candidate = (current as NSString).appendingPathComponent(".editorconfig")
            if case let .success(safeCandidate) = sandbox.resolvePath(candidate, relativeTo: current),
               fm.fileExists(atPath: safeCandidate)
            {
                chain.append(safeCandidate)
            }
            if current == sandbox.resolvedRoot || current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") { break }
            current = parent
        }

        // Apply from root down to closest directory.
        var merged: [String: String] = [:]
        for path in chain.reversed() {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            if let parsed = parseEditorConfig(text, fileName: URL(fileURLWithPath: filePath).lastPathComponent) {
                if parsed.isRoot {
                    merged.removeAll()
                }
                for (k, v) in parsed.values {
                    merged[k] = v
                }
            }
        }

        var opts: [String: Any] = [:]
        if let indentStyle = merged["indent_style"]?.lowercased() {
            if indentStyle == "tab" {
                opts["useTabs"] = true
            } else if indentStyle == "space" {
                opts["useTabs"] = false
            }
        }
        if let indentSizeStr = merged["indent_size"] ?? merged["tab_width"],
           let indentSize = Int(indentSizeStr), indentSize > 0
        {
            opts["tabWidth"] = indentSize
        }
        if let maxLineStr = merged["max_line_length"],
           let maxLine = Int(maxLineStr), maxLine > 0
        {
            opts["printWidth"] = maxLine
        }
        if let eol = merged["end_of_line"]?.lowercased(), ["lf", "crlf", "cr"].contains(eol) {
            opts["endOfLine"] = eol
        }
        return opts
    }

    private static func parseEditorConfig(
        _ content: String,
        fileName: String
    ) -> (isRoot: Bool, values: [String: String])? {
        var isRoot = false
        var currentSectionMatches = false
        var inHeader = true
        var values: [String: String] = [:]

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                inHeader = false
                let glob = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                currentSectionMatches = editorConfigSectionMatches(glob: glob, fileName: fileName)
                continue
            }
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if inHeader && key == "root" {
                isRoot = (val.lowercased() == "true")
            } else if currentSectionMatches {
                values[key] = val
            }
        }
        return (isRoot, values)
    }

    private static func editorConfigSectionMatches(glob: String, fileName: String) -> Bool {
        if glob == "*" { return true }
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        if glob.hasPrefix("*.{") && glob.hasSuffix("}") {
            let inner = glob.dropFirst(3).dropLast()
            let exts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            return exts.contains(ext)
        }
        if glob.hasPrefix("*.") {
            return ext == String(glob.dropFirst(2)).lowercased()
        }
        return glob == fileName
    }

    private static func loadPrettierIgnorePatterns(
        explicitIgnorePath: String?,
        cwd: String,
        sandbox: SandboxPolicy
    ) -> Result<[String], PrettierError> {
        let candidatePath: String?
        if let explicitIgnorePath {
            switch sandbox.resolvePath(explicitIgnorePath, relativeTo: cwd) {
            case let .success(safe):
                candidatePath = safe
            case let .failure(err):
                return .failure(.executionFailed(err.localizedDescription))
            }
        } else {
            let def = (cwd as NSString).appendingPathComponent(".prettierignore")
            if case let .success(safe) = sandbox.resolvePath(def, relativeTo: cwd),
               FileManager.default.fileExists(atPath: safe)
            {
                candidatePath = safe
            } else {
                let rootDef = (sandbox.resolvedRoot as NSString).appendingPathComponent(".prettierignore")
                if case let .success(safeRoot) = sandbox.resolvePath(rootDef, relativeTo: sandbox.resolvedRoot),
                   FileManager.default.fileExists(atPath: safeRoot)
                {
                    candidatePath = safeRoot
                } else {
                    candidatePath = nil
                }
            }
        }

        guard let candidatePath,
              let contents = try? String(contentsOfFile: candidatePath, encoding: .utf8)
        else {
            return .success([])
        }

        let patterns = contents
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        return .success(patterns)
    }

    private static func isIgnored(relativePath: String, patterns: [String]) -> Bool {
        let cleanRel = relativePath.hasPrefix("./") ? String(relativePath.dropFirst(2)) : relativePath
        let fileName = (cleanRel as NSString).lastPathComponent
        for rawPattern in patterns {
            let pattern = rawPattern.hasPrefix("/") ? String(rawPattern.dropFirst()) : rawPattern
            let trimmed = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
            if trimmed.isEmpty { continue }
            if cleanRel == trimmed || cleanRel.hasPrefix(trimmed + "/") || cleanRel.contains("/" + trimmed + "/") {
                return true
            }
            if trimmed.hasPrefix("*.") {
                let extSuffix = String(trimmed.dropFirst(1))
                if fileName.hasSuffix(extSuffix) { return true }
            }
            if fileName == trimmed {
                return true
            }
        }
        return false
    }

    private static func collectTargetFiles(
        rawTarget: String,
        cwd: String,
        sandbox: SandboxPolicy,
        ignorePatterns: [String],
        ignoreUnknown: Bool,
        parserOverride: String?
    ) -> Result<[String], PrettierError> {
        let globChars: Set<Character> = ["*", "?", "[", "{"]
        if rawTarget.contains(where: { globChars.contains($0) }) {
            return collectGlobTargetFiles(
                rawTarget: rawTarget,
                cwd: cwd,
                sandbox: sandbox,
                ignorePatterns: ignorePatterns,
                parserOverride: parserOverride
            )
        }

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
            return .failure(.executionFailed("prettier: path not found: '\(rawTarget)'"))
        }

        if !isDir.boolValue {
            let rel = relativeDisplayPath(resolved, root: cwd)
            if isIgnored(relativePath: rel, patterns: ignorePatterns) {
                return .success([])
            }
            if parserOverride == nil && inferParser(for: resolved) == nil {
                if ignoreUnknown { return .success([]) }
                return .failure(.unsupportedFileType(rawTarget))
            }
            return .success([resolved])
        }

        return .success(enumerateFiles(
            under: resolved,
            cwd: cwd,
            sandbox: sandbox,
            ignorePatterns: ignorePatterns,
            parserOverride: parserOverride,
            matchFilter: nil
        ))
    }

    private static func collectGlobTargetFiles(
        rawTarget: String,
        cwd: String,
        sandbox: SandboxPolicy,
        ignorePatterns: [String],
        parserOverride: String?
    ) -> Result<[String], PrettierError> {
        let globChars: Set<Character> = ["*", "?", "[", "{"]
        let normalizedTarget = rawTarget.replacingOccurrences(of: "\\", with: "/")
        let isAbsolute = normalizedTarget.hasPrefix("/")
        let parts = normalizedTarget.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        var prefixParts: [String] = []
        var globParts: [String] = []
        var hitGlob = false
        for part in parts {
            if !hitGlob && !part.contains(where: { globChars.contains($0) }) {
                prefixParts.append(part)
            } else {
                hitGlob = true
                globParts.append(part)
            }
        }

        let rawPrefix: String
        if prefixParts.isEmpty {
            rawPrefix = isAbsolute ? "/" : "."
        } else {
            let joined = prefixParts.joined(separator: "/")
            rawPrefix = isAbsolute ? "/" + joined : joined
        }

        let resolvedPrefix: String
        switch sandbox.resolvePath(rawPrefix, relativeTo: cwd) {
        case let .success(safe):
            resolvedPrefix = safe
        case let .failure(err):
            return .failure(.executionFailed(err.localizedDescription))
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedPrefix, isDirectory: &isDir) else {
            return .failure(.executionFailed("prettier: path not found: '\(rawTarget)'"))
        }

        let globTail = globParts.joined(separator: "/")
        if !isDir.boolValue {
            if !globParts.isEmpty {
                return .success([])
            }
            let rel = relativeDisplayPath(resolvedPrefix, root: cwd)
            if isIgnored(relativePath: rel, patterns: ignorePatterns) {
                return .success([])
            }
            if parserOverride != nil || inferParser(for: resolvedPrefix) != nil {
                return .success([resolvedPrefix])
            }
            return .success([])
        }

        let files = enumerateFiles(
            under: resolvedPrefix,
            cwd: cwd,
            sandbox: sandbox,
            ignorePatterns: ignorePatterns,
            parserOverride: parserOverride,
            matchFilter: { safeFile in
                if globTail.isEmpty { return true }
                let relFromPrefix = relativeDisplayPath(safeFile, root: resolvedPrefix)
                return TestConfigLoader.matchesGlobs(
                    relativePath: relFromPrefix,
                    include: [globTail],
                    exclude: []
                )
            }
        )
        return .success(files)
    }

    private static func enumerateFiles(
        under directory: String,
        cwd: String,
        sandbox: SandboxPolicy,
        ignorePatterns: [String],
        parserOverride: String?,
        matchFilter: ((String) -> Bool)?
    ) -> [String] {
        let fm = FileManager.default
        var collected: [String] = []
        guard let enumerator = fm.enumerator(atPath: directory) else {
            return []
        }
        while let rel = enumerator.nextObject() as? String {
            let lower = rel.lowercased()
            if lower == ".git" || lower.hasPrefix(".git/") || lower.hasSuffix("/.git") || lower.contains("/.git/")
                || lower == "node_modules" || lower.hasPrefix("node_modules/") || lower.hasSuffix("/node_modules") || lower.contains("/node_modules/")
                || lower.contains("vibearborinternal.noindex/db")
            {
                enumerator.skipDescendants()
                continue
            }
            let full = (directory as NSString).appendingPathComponent(rel)
            guard case let .success(safeFile) = sandbox.resolvePath(full, relativeTo: directory) else {
                continue
            }
            var subIsDir: ObjCBool = false
            guard fm.fileExists(atPath: safeFile, isDirectory: &subIsDir), !subIsDir.boolValue else {
                continue
            }
            if let matchFilter, !matchFilter(safeFile) {
                continue
            }
            let relFromCwd = relativeDisplayPath(safeFile, root: cwd)
            if isIgnored(relativePath: relFromCwd, patterns: ignorePatterns) {
                continue
            }
            if parserOverride != nil || inferParser(for: safeFile) != nil {
                collected.append(safeFile)
            }
        }
        return collected
    }

    private static func relativeDisplayPath(_ path: String, root: String) -> String {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    private static let helpText = """
    Prettier v3.10.3 (vibearbor-jsc)
    Usage: prettier [options] [file/dir...]

    Options:
      -c, --check                Check if files are formatted
      -w, --write                Edit files in-place
      -l, --list-different       Print filenames of files that differ
      --stdin-filepath <path>    Path to file being piped via stdin
      --config <path>            Path to Prettier config file
      --no-config                Do not look for configuration files
      --ignore-path <path>       Path to ignore file (default .prettierignore)
      -u, --ignore-unknown       Ignore unknown files
      --parser <name>            Force parser (babel|typescript|css|html|markdown|yaml|json|graphql)
      -v, --version              Print Prettier version
    """
}

public enum PrettierError: Error, LocalizedError, Sendable {
    case unsupportedFileType(String)
    case runtimeUnavailable(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedFileType(path):
            return "No parser could be inferred for file '\(path)'"
        case let .runtimeUnavailable(msg):
            return msg
        case let .executionFailed(msg):
            return msg
        }
    }
}
