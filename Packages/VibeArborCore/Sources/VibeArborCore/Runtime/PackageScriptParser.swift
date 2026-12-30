import Foundation
import VibeArborContracts

/// Launch mode for a local Vite/static dev server.
public enum DevServerLaunchMode: String, Codable, Sendable, Equatable {
    case dev
    case preview
}

/// Configuration request emitted by `PackageScriptParser` when a command starts the dev server.
public struct DevServerLaunchRequest: Sendable, Equatable {
    public let rootPath: String
    public let port: UInt16
    public let allowLAN: Bool
    public let mode: DevServerLaunchMode
    public let foreground: Bool
    public let extraEnv: [String: String]
    public let publicDir: String?
    public let workspaceRoots: [String]
    public let proxyRules: [DevServerProxyRule]
    public let defines: [String: String]

    public init(
        rootPath: String,
        port: UInt16 = 5173,
        allowLAN: Bool = false,
        mode: DevServerLaunchMode = .dev,
        foreground: Bool = false,
        extraEnv: [String: String] = [:],
        publicDir: String? = nil,
        workspaceRoots: [String] = [],
        proxyRules: [DevServerProxyRule] = [],
        defines: [String: String] = [:]
    ) {
        self.rootPath = rootPath
        self.port = port
        self.allowLAN = allowLAN
        self.mode = mode
        self.foreground = foreground
        self.extraEnv = extraEnv
        self.publicDir = publicDir
        self.workspaceRoots = workspaceRoots
        self.proxyRules = proxyRules
        self.defines = defines
    }
}

/// Result returned after launching or attempting to launch the dev server.
public struct DevServerLaunchResult: Sendable, Equatable {
    public let started: Bool
    public let port: UInt16
    public let urlString: String?
    public let lanURLString: String?
    public let durationMs: Double
    public let errorMessage: String?

    public init(
        started: Bool,
        port: UInt16 = 0,
        urlString: String? = nil,
        lanURLString: String? = nil,
        durationMs: Double = 0,
        errorMessage: String? = nil
    ) {
        self.started = started
        self.port = port
        self.urlString = urlString
        self.lanURLString = lanURLString
        self.durationMs = durationMs
        self.errorMessage = errorMessage
    }
}

/// Single resolved execution step produced by `PackageScriptParser`.
public enum PackageScriptStep: Sendable, Equatable {
    case startDevServer(DevServerLaunchRequest)
    case jsRuntime(argv: [String], cwd: String, env: [String: String])
    case shellCommand(command: String, cwd: String, env: [String: String])
    case warningOutput(stdout: String, stderr: String)
    case unsupportedTool(tool: String, message: String)
}

/// Structured execution plan returned by `PackageScriptParser`.
public struct PackageScriptPlan: Sendable, Equatable {
    public let steps: [PackageScriptStep]
    public let serverEnv: [String: String]
    public let browserDefines: [String: String]
    public let warnings: [String]

    public init(
        steps: [PackageScriptStep],
        serverEnv: [String: String],
        browserDefines: [String: String],
        warnings: [String] = []
    ) {
        self.steps = steps
        self.serverEnv = serverEnv
        self.browserDefines = browserDefines
        self.warnings = warnings
    }
}

/// Errors raised during `package.json` script discovery or parsing.
public enum PackageScriptParserError: Error, LocalizedError, Sendable, Equatable {
    case sandboxViolation(String)
    case packageJSONNotFound(String)
    case invalidPackageJSON(String)
    case scriptNotFound(String, packageJSONPath: String)
    case recursionCycle([String])
    case emptyCommand

    public var errorDescription: String? {
        switch self {
        case let .sandboxViolation(msg):
            return msg
        case let .packageJSONNotFound(path):
            return "error: package.json not found at '\(path)'"
        case let .invalidPackageJSON(path):
            return "error: invalid JSON in '\(path)'"
        case let .scriptNotFound(name, path):
            return "error: script '\(name)' not found in '\(path)'"
        case let .recursionCycle(chain):
            return "error: script recursion cycle detected: \(chain.joined(separator: " -> "))"
        case .emptyCommand:
            return "error: empty script command"
        }
    }
}

/// Parses `package.json` scripts, compound shell lines, Vite/Bun CLI flags, and `.env*` files.
public enum PackageScriptParser: Sendable {
    public static let defaultVitePort: UInt16 = 5173
    public static let defaultVitePreviewPort: UInt16 = 4173

    private static let unsupportedIPadOSTools: Set<String> = [
        "remotion",
        "ffmpeg",
        "playwright",
        "docker",
    ]

    // MARK: - Public Entrypoints

    /// Reads `<rootPath>/package.json` `scripts` dictionary if present.
    public static func loadPackageScripts(at rootPath: String) -> Result<[String: String], PackageScriptParserError> {
        let pkgPath = (rootPath as NSString).appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: pkgPath) else {
            return .failure(.packageJSONNotFound(pkgPath))
        }
        guard let data = FileManager.default.contents(atPath: pkgPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .failure(.invalidPackageJSON(pkgPath))
        }
        let scripts = json["scripts"] as? [String: String] ?? [:]
        return .success(scripts)
    }

    private static let primaryScriptOrder: [String] = [
        "dev",
        "start",
        "build",
        "preview",
        "test",
        "lint",
        "typecheck",
        "check",
        "format",
    ]

    /// Returns valid `package.json` scripts ordered with canonical primary scripts first,
    /// followed by remaining scripts sorted via `localizedStandardCompare`.
    public static func orderedPackageScripts(at rootPath: String) -> [PackageScriptItem] {
        guard case let .success(rawScripts) = loadPackageScripts(at: rootPath),
              !rawScripts.isEmpty
        else {
            return []
        }

        let validEntries = rawScripts.filter { name, _ in
            !name.isEmpty && !name.contains("\0") && !name.contains("\r") && !name.contains("\n")
        }
        guard !validEntries.isEmpty else {
            return []
        }

        var ordered: [PackageScriptItem] = []
        ordered.reserveCapacity(validEntries.count)
        var consumedNames = Set<String>()

        for primaryName in primaryScriptOrder {
            if let command = validEntries[primaryName] {
                ordered.append(PackageScriptItem(name: primaryName, command: command))
                consumedNames.insert(primaryName)
            }
        }

        let remaining = validEntries
            .filter { !consumedNames.contains($0.key) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { PackageScriptItem(name: $0.key, command: $0.value) }

        ordered.append(contentsOf: remaining)
        return ordered
    }

    /// Formats a safe `<manager.runPrefix> <script>` shell invocation, single-quoting any non-POSIX-unquoted names.
    public static func shellCommand(
        forScriptName name: String,
        manager: PackageManagerKind
    ) -> String? {
        guard !name.isEmpty,
              !name.contains("\0"),
              !name.contains("\r"),
              !name.contains("\n")
        else {
            return nil
        }

        let isUnquotedSafe = name.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x30...0x39, // 0-9
                 0x5F, // _
                 0x2D, // -
                 0x2E, // .
                 0x3A, // :
                 0x2F, // /
                 0x40: // @
                return true
            default:
                return false
            }
        }

        if isUnquotedSafe {
            return "\(manager.runPrefix) \(name)"
        }
        let escaped = name.replacingOccurrences(of: "'", with: "'\\''")
        return "\(manager.runPrefix) '\(escaped)'"
    }

    /// Formats a safe `bun run <script>` shell invocation, single-quoting any non-POSIX-unquoted names.
    public static func shellCommand(forScriptName name: String) -> String? {
        shellCommand(forScriptName: name, manager: .bun)
    }

    private static let reservedRuntimeEnvKeys: Set<String> = [
        "VIBEARBOR_SANDBOX_ROOT",
        "VIBEARBOR_TOOLING_RUNTIME_DIR",
        "VIBEARBOR_CHILD_DEPTH",
        "VIBEARBOR_SHARED_PKG_STORE_DIR",
        "VIBEARBOR_PNPM_STORE_DIR",
        "VIBEARBOR_NPM_CACHE_DIR",
    ]

    /// Loads `.env`, `.env.local`, `.env.development`, `.env.development.local` in Vite precedence.
    ///
    /// - Returns:
    ///   - `serverEnv`: merged environment (`baseEnv` overrides `.env*` files; later `.env*` files override earlier ones).
    ///   - `browserDefines`: ONLY `VITE_*` keys from `.env*` (and `baseEnv` `VITE_*` overrides), formatted as
    ///     `"import.meta.env.VITE_..."` -> JSON-encoded string literal. Non-`VITE_` keys never enter `browserDefines`.
    public static func loadDotEnv(
        rootPath: String,
        baseEnv: [String: String] = [:]
    ) -> (serverEnv: [String: String], browserDefines: [String: String]) {
        let orderedFiles = [
            ".env",
            ".env.local",
            ".env.development",
            ".env.development.local",
        ]

        var mergedDotEnv: [String: String] = [:]
        for filename in orderedFiles {
            let filePath = (rootPath as NSString).appendingPathComponent(filename)
            guard let contents = try? String(contentsOfFile: filePath, encoding: .utf8) else {
                continue
            }
            for (key, value) in parseDotEnvContents(contents) where !reservedRuntimeEnvKeys.contains(key) {
                mergedDotEnv[key] = value
            }
        }

        // Caller/process environment wins over `.env*` files (standard dotenv / Vite behavior).
        var serverEnv = mergedDotEnv
        for (key, value) in baseEnv {
            serverEnv[key] = value
        }

        var browserDefines: [String: String] = [:]
        for (key, value) in mergedDotEnv where key.hasPrefix("VITE_") {
            if let literal = jsonStringLiteral(value) {
                browserDefines["import.meta.env.\(key)"] = literal
            }
        }
        for (key, value) in baseEnv where key.hasPrefix("VITE_") {
            if let literal = jsonStringLiteral(value) {
                browserDefines["import.meta.env.\(key)"] = literal
            }
        }

        return (serverEnv, browserDefines)
    }

    /// Parses a named script from `package.json` (plus optional forwarded CLI arguments).
    public static func parseScript(
        name: String,
        extraArgs: [String] = [],
        cwd: String,
        env: [String: String] = [:],
        sandboxRoot: String? = nil
    ) -> Result<PackageScriptPlan, PackageScriptParserError> {
        let effectiveRoot = sandboxRoot.flatMap { $0.isEmpty ? nil : $0 } ?? cwd
        let sandbox = SandboxPolicy(sandboxRoot: effectiveRoot)
        return parseScriptInternal(
            name: name,
            extraArgs: extraArgs,
            cwd: cwd,
            env: env,
            sandbox: sandbox,
            visitedScripts: []
        )
    }

    /// Parses a raw CLI command invocation (`vite ...`, `bun --bun vite`, `bunx vite`, `npx vite`, `bun run --cwd frontend dev -- --port 4000`, etc.).
    public static func parseCLI(
        argv: [String],
        cwd: String,
        env: [String: String] = [:],
        sandboxRoot: String? = nil
    ) -> Result<PackageScriptPlan, PackageScriptParserError> {
        let effectiveRoot = sandboxRoot.flatMap { $0.isEmpty ? nil : $0 } ?? cwd
        let sandbox = SandboxPolicy(sandboxRoot: effectiveRoot)

        guard let safeInitialCwd = resolveSandboxDir(cwd, relativeTo: effectiveRoot, sandbox: sandbox) else {
            return .failure(.sandboxViolation("sandbox error: cwd '\(cwd)' escapes sandbox root"))
        }

        var tokens = argv
        var runnerTool = "bun"
        if let first = tokens.first {
            let base = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            if ["bun", "bunx", "node", "npx", "npm", "pnpm", "yarn"].contains(base) {
                runnerTool = base
                tokens.removeFirst()
            }
        }

        // Consume leading `--bun`, `--cwd <dir>`, `--cwd=<dir>` before subcommand.
        var currentCwd = safeInitialCwd
        var preloads: [String] = []
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if tok == "--bun" {
                idx += 1
                continue
            }
            if tok == "--cwd", idx + 1 < tokens.count {
                guard let nextCwd = resolveSandboxDir(tokens[idx + 1], relativeTo: currentCwd, sandbox: sandbox) else {
                    return .failure(.sandboxViolation("sandbox error: --cwd '\(tokens[idx + 1])' escapes sandbox root"))
                }
                currentCwd = nextCwd
                idx += 2
                continue
            }
            if tok.hasPrefix("--cwd=") {
                let rawDir = String(tok.dropFirst("--cwd=".count))
                guard let nextCwd = resolveSandboxDir(rawDir, relativeTo: currentCwd, sandbox: sandbox) else {
                    return .failure(.sandboxViolation("sandbox error: --cwd '\(rawDir)' escapes sandbox root"))
                }
                currentCwd = nextCwd
                idx += 1
                continue
            }
            if (tok == "--preload" || tok == "-r"), idx + 1 < tokens.count {
                preloads.append(tokens[idx + 1])
                idx += 2
                continue
            }
            if tok.hasPrefix("--preload=") {
                preloads.append(String(tok.dropFirst("--preload=".count)))
                idx += 1
                continue
            }
            break
        }

        let remaining = Array(tokens.dropFirst(idx))
        if remaining.isEmpty {
            if runnerTool == "npm" || runnerTool == "pnpm" {
                let dotEnv = loadDotEnv(rootPath: currentCwd, baseEnv: env)
                return .success(
                    PackageScriptPlan(
                        steps: [.jsRuntime(argv: [runnerTool], cwd: currentCwd, env: dotEnv.serverEnv)],
                        serverEnv: dotEnv.serverEnv,
                        browserDefines: dotEnv.browserDefines
                    )
                )
            }
            return .failure(.emptyCommand)
        }

        if (runnerTool == "bun" || runnerTool == "npm" || runnerTool == "yarn" || runnerTool == "pnpm"),
           remaining[0] == "run"
        {
            let runArgs = Array(remaining.dropFirst())
            var runCwd = currentCwd
            var parseFlags = true
            var scriptName: String?
            var scriptArgs: [String] = []

            var rIdx = 0
            while rIdx < runArgs.count {
                let tok = runArgs[rIdx]
                if parseFlags && tok == "--" {
                    parseFlags = false
                    rIdx += 1
                    continue
                }
                if parseFlags && scriptName == nil {
                    if tok == "--bun" {
                        rIdx += 1
                        continue
                    }
                    if tok == "--cwd", rIdx + 1 < runArgs.count {
                        guard let nextCwd = resolveSandboxDir(runArgs[rIdx + 1], relativeTo: runCwd, sandbox: sandbox) else {
                            return .failure(.sandboxViolation("sandbox error: --cwd '\(runArgs[rIdx + 1])' escapes sandbox root"))
                        }
                        runCwd = nextCwd
                        rIdx += 2
                        continue
                    }
                    if tok.hasPrefix("--cwd=") {
                        let rawDir = String(tok.dropFirst("--cwd=".count))
                        guard let nextCwd = resolveSandboxDir(rawDir, relativeTo: runCwd, sandbox: sandbox) else {
                            return .failure(.sandboxViolation("sandbox error: --cwd '\(rawDir)' escapes sandbox root"))
                        }
                        runCwd = nextCwd
                        rIdx += 1
                        continue
                    }
                    scriptName = tok
                } else {
                    if tok == "--" && scriptArgs.isEmpty {
                        rIdx += 1
                        continue
                    }
                    scriptArgs.append(tok)
                }
                rIdx += 1
            }

            guard let scriptName, !scriptName.isEmpty else {
                return .failure(.emptyCommand)
            }
            return parseScriptInternal(
                name: scriptName,
                extraArgs: scriptArgs,
                cwd: runCwd,
                env: env,
                sandbox: sandbox,
                visitedScripts: []
            )
        }

        let dotEnv = loadDotEnv(rootPath: currentCwd, baseEnv: env)
        var effectiveTokens = remaining
        if !preloads.isEmpty && runnerTool == "bun" {
            var preloadTokens: [String] = []
            for p in preloads {
                preloadTokens.append("--preload")
                preloadTokens.append(p)
            }
            effectiveTokens = preloadTokens + remaining
        }

        let stepResult = parseSingleSegmentTokens(
            tokens: effectiveTokens,
            rawSegment: effectiveTokens.joined(separator: " "),
            runnerPrefix: runnerTool,
            cwd: currentCwd,
            baseServerEnv: dotEnv.serverEnv,
            baseBrowserDefines: dotEnv.browserDefines,
            sandbox: sandbox,
            visitedScripts: []
        )

        switch stepResult {
        case let .success(resolved):
            return .success(
                PackageScriptPlan(
                    steps: resolved.steps,
                    serverEnv: dotEnv.serverEnv,
                    browserDefines: dotEnv.browserDefines,
                    warnings: resolved.warnings
                )
            )
        case let .failure(err):
            return .failure(err)
        }
    }

    /// Parses a shell command line string (possibly containing quotes, `&&`, `;`, and leading `KEY=VAL`) into steps.
    public static func parseCommandLine(
        _ commandLine: String,
        extraArgs: [String] = [],
        cwd: String,
        env: [String: String] = [:],
        sandboxRoot: String? = nil
    ) -> Result<PackageScriptPlan, PackageScriptParserError> {
        let effectiveRoot = sandboxRoot.flatMap { $0.isEmpty ? nil : $0 } ?? cwd
        let sandbox = SandboxPolicy(sandboxRoot: effectiveRoot)
        guard let safeCwd = resolveSandboxDir(cwd, relativeTo: effectiveRoot, sandbox: sandbox) else {
            return .failure(.sandboxViolation("sandbox error: cwd '\(cwd)' escapes sandbox root"))
        }

        let dotEnv = loadDotEnv(rootPath: safeCwd, baseEnv: env)
        return parseCommandLineInternal(
            commandLine,
            extraArgs: extraArgs,
            cwd: safeCwd,
            serverEnv: dotEnv.serverEnv,
            browserDefines: dotEnv.browserDefines,
            sandbox: sandbox,
            visitedScripts: []
        )
    }

    // MARK: - Internal Recursive Resolution

    private static func parseScriptInternal(
        name: String,
        extraArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        visitedScripts: [String]
    ) -> Result<PackageScriptPlan, PackageScriptParserError> {
        let cycleKey = "\(cwd)::\(name)"
        if visitedScripts.contains(cycleKey) {
            let chain = visitedScripts.map { $0.components(separatedBy: "::").last ?? $0 } + [name]
            return .failure(.recursionCycle(chain))
        }

        guard let safeCwd = resolveSandboxDir(cwd, relativeTo: sandbox.resolvedRoot, sandbox: sandbox) else {
            return .failure(.sandboxViolation("sandbox error: cwd '\(cwd)' escapes sandbox root"))
        }

        let scripts: [String: String]
        switch loadPackageScripts(at: safeCwd) {
        case let .success(found):
            scripts = found
        case let .failure(err):
            return .failure(err)
        }

        let pkgPath = (safeCwd as NSString).appendingPathComponent("package.json")
        guard let commandLine = scripts[name] else {
            return .failure(.scriptNotFound(name, packageJSONPath: pkgPath))
        }

        let dotEnv = loadDotEnv(rootPath: safeCwd, baseEnv: env)
        return parseCommandLineInternal(
            commandLine,
            extraArgs: extraArgs,
            cwd: safeCwd,
            serverEnv: dotEnv.serverEnv,
            browserDefines: dotEnv.browserDefines,
            sandbox: sandbox,
            visitedScripts: visitedScripts + [cycleKey]
        )
    }

    private static func parseCommandLineInternal(
        _ commandLine: String,
        extraArgs: [String],
        cwd: String,
        serverEnv: [String: String],
        browserDefines: [String: String],
        sandbox: SandboxPolicy,
        visitedScripts: [String]
    ) -> Result<PackageScriptPlan, PackageScriptParserError> {
        let segments = splitCompoundSegments(commandLine)
        if segments.isEmpty {
            return .failure(.emptyCommand)
        }

        var allSteps: [PackageScriptStep] = []
        var allWarnings: [String] = []

        for (segIndex, segment) in segments.enumerated() {
            var tokens = tokenizeSegment(segment)
            if segIndex == segments.count - 1 && !extraArgs.isEmpty {
                tokens.append(contentsOf: extraArgs)
            }
            guard !tokens.isEmpty else { continue }

            // Extract leading `KEY=VALUE` env assignments.
            var inlineEnv: [String: String] = [:]
            while let first = tokens.first, let (k, v) = parseEnvAssignment(first) {
                inlineEnv[k] = v
                tokens.removeFirst()
            }
            guard !tokens.isEmpty else { continue }

            var stepServerEnv = serverEnv
            var stepBrowserDefines = browserDefines
            for (k, v) in inlineEnv where !reservedRuntimeEnvKeys.contains(k) {
                stepServerEnv[k] = v
                if k.hasPrefix("VITE_"), let literal = jsonStringLiteral(v) {
                    stepBrowserDefines["import.meta.env.\(k)"] = literal
                }
            }

            let resolved = parseSingleSegmentTokens(
                tokens: tokens,
                rawSegment: segment,
                runnerPrefix: nil,
                cwd: cwd,
                baseServerEnv: stepServerEnv,
                baseBrowserDefines: stepBrowserDefines,
                sandbox: sandbox,
                visitedScripts: visitedScripts
            )
            switch resolved {
            case let .success(segResult):
                allSteps.append(contentsOf: segResult.steps)
                allWarnings.append(contentsOf: segResult.warnings)
            case let .failure(err):
                return .failure(err)
            }
        }

        return .success(
            PackageScriptPlan(
                steps: allSteps,
                serverEnv: serverEnv,
                browserDefines: browserDefines,
                warnings: allWarnings
            )
        )
    }

    private static func parseSingleSegmentTokens(
        tokens: [String],
        rawSegment: String,
        runnerPrefix: String?,
        cwd: String,
        baseServerEnv: [String: String],
        baseBrowserDefines: [String: String],
        sandbox: SandboxPolicy,
        visitedScripts: [String]
    ) -> Result<(steps: [PackageScriptStep], warnings: [String]), PackageScriptParserError> {
        var remaining = tokens
        var activeCwd = cwd
        var toolPrefix = runnerPrefix

        // Strip leading `bun`, `bunx`, `npx`, `npm`, `pnpm`, `yarn` wrapper and flags (`--bun`, `--cwd`)
        if toolPrefix == nil, let head = remaining.first {
            let headName = URL(fileURLWithPath: head).lastPathComponent.lowercased()
            if ["bun", "bunx", "npx", "npm", "pnpm", "yarn"].contains(headName) {
                toolPrefix = headName
                remaining.removeFirst()
            }
        }

        var preloads: [String] = []
        while let flag = remaining.first {
            if flag == "--bun" {
                remaining.removeFirst()
                continue
            }
            if flag == "--cwd", remaining.count >= 2 {
                guard let nextCwd = resolveSandboxDir(remaining[1], relativeTo: activeCwd, sandbox: sandbox) else {
                    return .failure(.sandboxViolation("sandbox error: --cwd '\(remaining[1])' escapes sandbox root"))
                }
                activeCwd = nextCwd
                remaining.removeFirst(2)
                continue
            }
            if flag.hasPrefix("--cwd=") {
                let rawDir = String(flag.dropFirst("--cwd=".count))
                guard let nextCwd = resolveSandboxDir(rawDir, relativeTo: activeCwd, sandbox: sandbox) else {
                    return .failure(.sandboxViolation("sandbox error: --cwd '\(rawDir)' escapes sandbox root"))
                }
                activeCwd = nextCwd
                remaining.removeFirst()
                continue
            }
            if (flag == "--preload" || flag == "-r"), remaining.count >= 2 {
                preloads.append(remaining[1])
                remaining.removeFirst(2)
                continue
            }
            if flag.hasPrefix("--preload=") {
                preloads.append(String(flag.dropFirst("--preload=".count)))
                remaining.removeFirst()
                continue
            }
            break
        }

        guard let cmd = remaining.first else {
            if let toolPrefix, ["npm", "pnpm"].contains(toolPrefix) {
                return .success((
                    [.jsRuntime(argv: [toolPrefix], cwd: activeCwd, env: baseServerEnv)],
                    []
                ))
            }
            return .success(([], []))
        }
        let cmdName = URL(fileURLWithPath: cmd).lastPathComponent.lowercased()
        let argsAfterCmd = Array(remaining.dropFirst())

        // Recursive `bun run <script>` / `npm run <script>` / `pnpm run <script>` / `yarn run <script>`
        if let toolPrefix, ["bun", "npm", "pnpm", "yarn"].contains(toolPrefix), cmdName == "run" {
            let runFlags = argsAfterCmd
            var targetCwd = activeCwd
            var scriptName: String?
            var scriptArgs: [String] = []
            var parseFlags = true

            var idx = 0
            while idx < runFlags.count {
                let tok = runFlags[idx]
                if parseFlags && tok == "--" {
                    parseFlags = false
                    idx += 1
                    continue
                }
                if parseFlags && scriptName == nil {
                    if tok == "--bun" {
                        idx += 1
                        continue
                    }
                    if tok == "--cwd", idx + 1 < runFlags.count {
                        guard let nextCwd = resolveSandboxDir(runFlags[idx + 1], relativeTo: targetCwd, sandbox: sandbox) else {
                            return .failure(.sandboxViolation("sandbox error: --cwd '\(runFlags[idx + 1])' escapes sandbox root"))
                        }
                        targetCwd = nextCwd
                        idx += 2
                        continue
                    }
                    if tok.hasPrefix("--cwd=") {
                        let rawDir = String(tok.dropFirst("--cwd=".count))
                        guard let nextCwd = resolveSandboxDir(rawDir, relativeTo: targetCwd, sandbox: sandbox) else {
                            return .failure(.sandboxViolation("sandbox error: --cwd '\(rawDir)' escapes sandbox root"))
                        }
                        targetCwd = nextCwd
                        idx += 1
                        continue
                    }
                    scriptName = tok
                } else {
                    if tok == "--" && scriptArgs.isEmpty {
                        idx += 1
                        continue
                    }
                    scriptArgs.append(tok)
                }
                idx += 1
            }

            guard let scriptName else {
                return .failure(.emptyCommand)
            }

            if case let .success(pkgScripts) = loadPackageScripts(at: targetCwd),
               pkgScripts[scriptName] != nil
            {
                return parseScriptInternal(
                    name: scriptName,
                    extraArgs: scriptArgs,
                    cwd: targetCwd,
                    env: baseServerEnv,
                    sandbox: sandbox,
                    visitedScripts: visitedScripts
                ).map { ($0.steps, $0.warnings) }
            }

            // Fall back to executing `<scriptName>` as a JS/TS file
            return .success((
                [.jsRuntime(argv: ["bun", "run", scriptName] + scriptArgs, cwd: targetCwd, env: baseServerEnv)],
                []
            ))
        }

        // Non-`run` `npm` / `pnpm` commands (`npm install`, `npm --version`, `pnpm test`, etc.)
        if let toolPrefix, ["npm", "pnpm"].contains(toolPrefix) {
            return .success((
                [.jsRuntime(argv: [toolPrefix] + remaining, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        // Unsupported native/desktop tools
        if unsupportedIPadOSTools.contains(cmdName) {
            return .success((
                [.unsupportedTool(
                    tool: cmdName,
                    message: "'\(cmdName)' requires desktop native binaries, headless browsers, or containers and is outside the iPadOS sandbox runtime scope."
                )],
                []
            ))
        }

        // Vite CLI
        if cmdName == "vite" {
            return .success(
                parseViteStep(
                    args: argsAfterCmd,
                    cwd: activeCwd,
                    serverEnv: baseServerEnv,
                    browserDefines: baseBrowserDefines,
                    sandboxRoot: sandbox.resolvedRoot
                )
            )
        }

        // Vitest
        if cmdName == "vitest" {
            return .success((
                [.jsRuntime(argv: ["bun", "vitest"] + argsAfterCmd, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        // TypeScript compiler (`tsc`)
        if cmdName == "tsc" {
            return .success((
                [.jsRuntime(argv: ["bun", "tsc"] + argsAfterCmd, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        // M15 toolchain runners / stubs (`pnpx`, `jest`, `eslint`, `biome`, `prettier`, `rollup`, `rolldown`)
        if ["pnpx", "jest", "eslint", "biome", "prettier", "rollup", "rolldown"].contains(cmdName) {
            return .success((
                [.jsRuntime(argv: [cmdName] + argsAfterCmd, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        // `bun test` / `bun <file.ts>` / `node <file.js>`
        if toolPrefix == "bun" || cmdName == "bun" {
            let bunArgs = cmdName == "bun" ? argsAfterCmd : remaining
            var preloadPrefix: [String] = []
            for p in preloads {
                preloadPrefix.append("--preload")
                preloadPrefix.append(p)
            }
            return .success((
                [.jsRuntime(argv: ["bun"] + preloadPrefix + bunArgs, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        if toolPrefix == "node" || cmdName == "node" {
            let nodeArgs = cmdName == "node" ? argsAfterCmd : remaining
            return .success((
                [.jsRuntime(argv: ["node"] + nodeArgs, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        if isScriptFileToken(cmd) {
            let runtimeBin = (cmdName.hasSuffix(".js") || cmdName.hasSuffix(".cjs") || cmdName.hasSuffix(".mjs"))
                ? "node"
                : "bun"
            return .success((
                [.jsRuntime(argv: [runtimeBin] + remaining, cwd: activeCwd, env: baseServerEnv)],
                []
            ))
        }

        // Generic shell command in a compound script (e.g. `rm -rf dist`, `echo ...`)
        return .success((
            [.shellCommand(command: rawSegment.trimmingCharacters(in: .whitespacesAndNewlines), cwd: activeCwd, env: baseServerEnv)],
            []
        ))
    }

    private static func parseViteStep(
        args: [String],
        cwd: String,
        serverEnv: [String: String],
        browserDefines: [String: String],
        sandboxRoot: String
    ) -> (steps: [PackageScriptStep], warnings: [String]) {
        if args.contains("--version") || args.contains("-v") {
            return ([.jsRuntime(argv: ["vite", "--version"], cwd: cwd, env: serverEnv)], [])
        }

        var mode: DevServerLaunchMode = .dev
        var explicitPort: UInt16?
        var allowLAN = false
        var foreground = false
        let warnings: [String] = []

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if idx == 0 && !arg.hasPrefix("-") {
                switch arg.lowercased() {
                case "dev", "serve":
                    mode = .dev
                    idx += 1
                    continue
                case "preview":
                    mode = .preview
                    idx += 1
                    continue
                case "build":
                    let msg = "Warning: 'vite build' production bundling is not supported in this iPadOS dev runtime; use 'vite' / 'vite dev' for live preview."
                    return ([.warningOutput(stdout: "", stderr: msg + "\n")], [msg])
                default:
                    break
                }
            }

            if (arg == "--port" || arg == "-p"), idx + 1 < args.count {
                if let parsed = UInt16(args[idx + 1]), parsed > 0 {
                    explicitPort = parsed
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("--port=") {
                if let parsed = UInt16(String(arg.dropFirst("--port=".count))), parsed > 0 {
                    explicitPort = parsed
                }
                idx += 1
                continue
            }
            if arg == "--host" {
                if idx + 1 < args.count, !args[idx + 1].hasPrefix("-") {
                    let hostVal = args[idx + 1].lowercased()
                    allowLAN = (hostVal == "0.0.0.0" || hostVal == "true" || hostVal == "::")
                    idx += 2
                    continue
                }
                allowLAN = true
                idx += 1
                continue
            }
            if arg.hasPrefix("--host=") {
                let hostVal = String(arg.dropFirst("--host=".count)).lowercased()
                allowLAN = (hostVal.isEmpty || hostVal == "0.0.0.0" || hostVal == "true" || hostVal == "::")
                idx += 1
                continue
            }
            if arg == "--foreground" {
                foreground = true
                idx += 1
                continue
            }
            idx += 1
        }

        let port = explicitPort ?? (mode == .preview ? defaultVitePreviewPort : defaultVitePort)
        let publicCandidate = (cwd as NSString).appendingPathComponent("public")
        var isPublicDir: ObjCBool = false
        let publicDir = (FileManager.default.fileExists(atPath: publicCandidate, isDirectory: &isPublicDir) && isPublicDir.boolValue)
            ? publicCandidate
            : nil

        var workspaceRoots = [cwd]
        if sandboxRoot != cwd && !sandboxRoot.isEmpty {
            workspaceRoots.append(sandboxRoot)
        }

        let request = DevServerLaunchRequest(
            rootPath: cwd,
            port: port,
            allowLAN: allowLAN,
            mode: mode,
            foreground: foreground,
            extraEnv: serverEnv,
            publicDir: publicDir,
            workspaceRoots: workspaceRoots,
            proxyRules: [],
            defines: browserDefines
        )
        return ([.startDevServer(request)], warnings)
    }

    // MARK: - Tokenization & `.env` Parsing Helpers

    static func splitCompoundSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if ch == ";" {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { segments.append(trimmed) }
                    current = ""
                    i += 1
                    continue
                }
                if ch == "&", i + 1 < chars.count, chars[i + 1] == "&" {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { segments.append(trimmed) }
                    current = ""
                    i += 2
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            segments.append(tail)
        }
        return segments
    }

    static func tokenizeSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                hasToken = true
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                hasToken = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                hasToken = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                hasToken = true
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
                continue
            }
            current.append(ch)
            hasToken = true
        }
        if hasToken {
            tokens.append(current)
        }
        return tokens
    }

    private static func parseEnvAssignment(_ token: String) -> (key: String, value: String)? {
        guard let eqIdx = token.firstIndex(of: "=") else { return nil }
        let key = String(token[..<eqIdx])
        guard !key.isEmpty,
              let first = key.unicodeScalars.first,
              CharacterSet.letters.contains(first) || first == "_",
              key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" })
        else {
            return nil
        }
        let value = String(token[token.index(after: eqIdx)...])
        return (key, value)
    }

    private static func parseDotEnvContents(_ raw: String) -> [(String, String)] {
        var pairs: [(String, String)] = []
        let lines = raw.components(separatedBy: .newlines)
        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eqIdx = line.firstIndex(of: "=") else {
                continue
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            var val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)

            if val.count >= 2 && val.hasPrefix("\"") && val.hasSuffix("\"") {
                let inner = String(val.dropFirst().dropLast())
                val = inner
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\r", with: "\r")
                    .replacingOccurrences(of: "\\t", with: "\t")
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            } else if val.count >= 2 && val.hasPrefix("'") && val.hasSuffix("'") {
                val = String(val.dropFirst().dropLast())
            } else if let hashRange = val.range(of: " #") {
                val = String(val[..<hashRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            pairs.append((key, val))
        }
        return pairs
    }

    private static func resolveSandboxDir(_ path: String, relativeTo base: String, sandbox: SandboxPolicy) -> String? {
        switch sandbox.resolvePath(path, relativeTo: base) {
        case let .success(resolved):
            return resolved
        case .failure:
            return nil
        }
    }

    private static func isScriptFileToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        return lower.hasSuffix(".ts") || lower.hasSuffix(".tsx") || lower.hasSuffix(".mts")
            || lower.hasSuffix(".js") || lower.hasSuffix(".jsx") || lower.hasSuffix(".mjs") || lower.hasSuffix(".cjs")
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2
        else {
            return nil
        }
        return String(arrStr.dropFirst().dropLast())
    }
}
