import Darwin
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Execution output returned by `VibeArborJSRuntime`.
public struct JSExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Real Apple `JavaScriptCore` + `SQLite3` runtime powering `bun` / `node` / `vitest` commands on iPadOS without JIT.
public final class VibeArborJSRuntime: @unchecked Sendable {
    public static let runtimeVersion = "1.5.0-vibearbor-jsc (Apple JavaScriptCore + SQLite3)"
    public static let nodeVersion = "v26.0.0-vibearbor-jsc"
    public static let defaultScriptTimeoutSeconds: TimeInterval = 60.0

    public let moduleCompiler: any JSModuleCompiling
    public let archiveExtractor: any PackageArchiveExtracting
    public let productionBundler: (any ProductionBundling)?
    public let candidateScanner: (any TailwindCandidateScanning)?
    public let biomeEngine: any BiomeEngineProviding
    public let wasmEngine: any WebAssemblyEngineProviding
    public let tailwindAssetsURL: URL?
    public let urlSession: URLSession
    public let onServeRequest: (@Sendable (BunServeRegistration) -> String?)?
    public let onServeStop: (@Sendable (Int) -> Void)?
    public let onStartDevServer: (@Sendable (DevServerLaunchRequest) async -> DevServerLaunchResult)?
    public let onShellStep: (@Sendable (String, String, [String: String]) async -> JSExecutionResult)?
    public let onExternalCommand: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)?

    public init(
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        archiveExtractor: any PackageArchiveExtracting = NoOpPackageArchiveExtractor(),
        productionBundler: (any ProductionBundling)? = nil,
        candidateScanner: (any TailwindCandidateScanning)? = nil,
        biomeEngine: any BiomeEngineProviding = NoOpBiomeEngine(),
        wasmEngine: any WebAssemblyEngineProviding = NoOpWebAssemblyEngine(),
        tailwindAssetsURL: URL? = nil,
        urlSession: URLSession = NpmInstaller.makeDefaultURLSession(),
        onServeRequest: (@Sendable (BunServeRegistration) -> String?)? = nil,
        onServeStop: (@Sendable (Int) -> Void)? = nil,
        onStartDevServer: (@Sendable (DevServerLaunchRequest) async -> DevServerLaunchResult)? = nil,
        onShellStep: (@Sendable (String, String, [String: String]) async -> JSExecutionResult)? = nil,
        onExternalCommand: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)? = nil
    ) {
        self.moduleCompiler = moduleCompiler
        self.archiveExtractor = archiveExtractor
        self.productionBundler = productionBundler
        self.candidateScanner = candidateScanner
        self.biomeEngine = biomeEngine
        self.wasmEngine = wasmEngine
        self.tailwindAssetsURL = tailwindAssetsURL
        self.urlSession = urlSession
        self.onServeRequest = onServeRequest
        self.onServeStop = onServeStop
        self.onStartDevServer = onStartDevServer
        self.onShellStep = onShellStep
        self.onExternalCommand = onExternalCommand
    }

    public func execute(argv: [String], cwd: String, env: [String: String]) -> JSExecutionResult {
        let parsed = parseCommand(argv: argv, cwd: cwd, env: env, cancelCheck: nil)
        switch parsed {
        case let .syncResult(result):
            return result
        case let .scriptPlan(plan, sandboxRoot):
            return executePlanSync(plan, sandboxRoot: sandboxRoot)
        case let .packageCommand(subcommand, args, effectiveCwd):
            if env["VIBEARBOR_OFFLINE_SHIM_ONLY"] == "1" && (subcommand == "install" || subcommand == "i") {
                let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
                let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)
                let targetDir = args.first(where: { !$0.hasPrefix("-") }) ?? effectiveCwd
                return runInstall(targetDir: targetDir, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            return runPackageCommandSync(subcommand: subcommand, args: args, cwd: effectiveCwd, env: env)
        case let .multiPMPackageCommand(packageManager, subcommand, args, effectiveCwd):
            return runMultiPMPackageCommandSync(
                packageManager: packageManager,
                subcommand: subcommand,
                args: args,
                cwd: effectiveCwd,
                env: env
            )
        }
    }

    public func executeAsync(
        argv: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        if Task.isCancelled {
            return JSExecutionResult(exitCode: 130, stdout: "", stderr: "Command cancelled.\n")
        }

        let cancelFlag = JSCancelFlag()
        let parsed = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let resolved = self.parseCommand(
                        argv: argv,
                        cwd: cwd,
                        env: env,
                        cancelCheck: { cancelFlag.isCancelled },
                        onStreamOutput: onStreamOutput
                    )
                    continuation.resume(returning: resolved)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }

        switch parsed {
        case let .syncResult(result):
            return result
        case let .scriptPlan(plan, sandboxRoot):
            return await executePlanAsync(plan, sandboxRoot: sandboxRoot, onStreamOutput: onStreamOutput)
        case let .packageCommand(subcommand, args, effectiveCwd):
            if env["VIBEARBOR_OFFLINE_SHIM_ONLY"] == "1" && (subcommand == "install" || subcommand == "i") {
                let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
                let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)
                let targetDir = args.first(where: { !$0.hasPrefix("-") }) ?? effectiveCwd
                return runInstall(targetDir: targetDir, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            return await runPackageCommandAsync(
                subcommand: subcommand,
                args: args,
                cwd: effectiveCwd,
                env: env,
                onStreamOutput: onStreamOutput
            )
        case let .multiPMPackageCommand(packageManager, subcommand, args, effectiveCwd):
            return await runMultiPMPackageCommandAsync(
                packageManager: packageManager,
                subcommand: subcommand,
                args: args,
                cwd: effectiveCwd,
                env: env,
                onStreamOutput: onStreamOutput
            )
        }
    }

    private static let lintAndFormatTools: Set<String> = [
        "biome", "eslint", "prettier",
    ]

    private func executeLintOrFormatTool(
        tool: String,
        args: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> JSExecutionResult {
        switch tool {
        case "biome":
            let extCmd = onExternalCommand
            let gitChangedFiles: (@Sendable (Bool, String) -> [String])?
            if let extCmd {
                gitChangedFiles = { (stagedOnly: Bool, targetCwd: String) -> [String] in
                    final class PathsBox: @unchecked Sendable {
                        var paths: [String] = []
                    }
                    let box = PathsBox()
                    let sem = DispatchSemaphore(value: 0)
                    let capturedEnv = env
                    Task.detached {
                        let gitArgv = stagedOnly
                            ? ["git", "diff", "--cached", "--name-only", "--relative"]
                            : ["git", "diff", "--name-only", "--relative", "HEAD"]
                        let res = await extCmd(gitArgv, targetCwd, capturedEnv, nil)
                        if res.exitCode == 0 {
                            box.paths = res.stdout
                                .components(separatedBy: .newlines)
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                        }
                        sem.signal()
                    }
                    sem.wait()
                    return box.paths
                }
            } else {
                gitChangedFiles = nil
            }
            return BiomeRunner.run(
                args: args,
                cwd: cwd,
                sandbox: sandbox,
                engine: biomeEngine,
                gitChangedFiles: gitChangedFiles,
                onStreamOutput: onStreamOutput
            )
        case "eslint":
            return ESLintRunner.run(
                args: args,
                cwd: cwd,
                env: env,
                sandbox: sandbox,
                moduleCompiler: moduleCompiler,
                onStreamOutput: onStreamOutput
            )
        case "prettier":
            return PrettierRunner.run(
                args: args,
                cwd: cwd,
                stdin: env["__VIBEARBOR_STDIN"],
                sandbox: sandbox,
                moduleCompiler: moduleCompiler,
                onStreamOutput: onStreamOutput
            )
        default:
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(tool): unsupported tool\n")
        }
    }

    private enum ParsedExecution {
        case syncResult(JSExecutionResult)
        case scriptPlan(PackageScriptPlan, sandboxRoot: String)
        case packageCommand(subcommand: String, args: [String], cwd: String)
        case multiPMPackageCommand(packageManager: PackageManagerKind, subcommand: String, args: [String], cwd: String)
    }

    private func parseCommand(
        argv: [String],
        cwd: String,
        env: [String: String],
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        var effectiveCwd = cwd.isEmpty ? FileManager.default.currentDirectoryPath : cwd
        let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
        let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)

        var args = argv
        var invokedAsNode = false
        var invokedTool: String = "bun"
        if let first = args.first {
            let cmdName = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            if cmdName == "bun" || cmdName == "node" || cmdName == "bunx" || cmdName == "npx"
                || cmdName == "npm" || cmdName == "pnpm" || cmdName == "pnpx"
                || cmdName == "rolldown" || cmdName == "rollup"
                || cmdName == "jest" || cmdName == "vitest"
                || Self.lintAndFormatTools.contains(cmdName)
            {
                invokedTool = cmdName
                invokedAsNode = (cmdName == "node" || cmdName == "npx")
                args.removeFirst()
            }
        }

        if Self.lintAndFormatTools.contains(invokedTool) {
            return .syncResult(
                executeLintOrFormatTool(
                    tool: invokedTool,
                    args: args,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    onStreamOutput: onStreamOutput
                )
            )
        }

        if invokedTool == "jest" || invokedTool == "vitest" {
            return .syncResult(
                runDedicatedTestTool(
                    tool: invokedTool,
                    args: args,
                    preloads: [],
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    cancelCheck: cancelCheck,
                    onStreamOutput: onStreamOutput
                )
            )
        }

        if invokedTool == "rolldown" || invokedTool == "rollup" {
            return .syncResult(
                ViteBuildOrchestrator.runDirectBundler(
                    tool: invokedTool,
                    args: args,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    moduleCompiler: moduleCompiler,
                    productionBundler: productionBundler,
                    candidateScanner: candidateScanner,
                    urlSession: urlSession,
                    tailwindAssetsURL: tailwindAssetsURL
                )
            )
        }

        if invokedTool == "npm" {
            return parseNpmCommand(args: args, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        }
        if invokedTool == "pnpm" {
            return parsePnpmCommand(args: args, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        }
        if invokedTool == "pnpx" {
            return parsePnpxCommand(args: args, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        }
        if invokedTool == "npx" {
            return parseNpxCommand(args: args, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        }

        if invokedTool == "node" {
            return parseNodeCommand(
                args: args,
                cwd: effectiveCwd,
                env: env,
                sandbox: sandbox,
                cancelCheck: cancelCheck
            )
        }

        // Parse global runtime flags (`--bun`, `--cwd <dir>`, `--preload <file>`, `-r <file>`)
        var preloads: [String] = []
        while let flag = args.first {
            if flag == "--bun" {
                args.removeFirst()
                continue
            }
            if flag == "--cwd", args.count >= 2 {
                switch sandbox.resolvePath(args[1], relativeTo: effectiveCwd) {
                case let .success(safeDir):
                    effectiveCwd = safeDir
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                args.removeFirst(2)
                continue
            }
            if flag.hasPrefix("--cwd=") {
                let rawDir = String(flag.dropFirst("--cwd=".count))
                switch sandbox.resolvePath(rawDir, relativeTo: effectiveCwd) {
                case let .success(safeDir):
                    effectiveCwd = safeDir
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                args.removeFirst()
                continue
            }
            if (flag == "--preload" || flag == "-r") && args.count >= 2 {
                preloads.append(args[1])
                args.removeFirst(2)
                continue
            }
            if flag.hasPrefix("--preload=") {
                preloads.append(String(flag.dropFirst("--preload=".count)))
                args.removeFirst()
                continue
            }
            break
        }

        guard let rawSub = args.first else {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.runtimeVersion)\n", stderr: ""))
        }
        let sub = rawSub.lowercased()

        switch sub {
        case "--version", "-v":
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.runtimeVersion)\n", stderr: ""))
        case "eval", "-e":
            let code = args.dropFirst().joined(separator: " ")
            let filename = (effectiveCwd as NSString).appendingPathComponent("<eval>.ts")
            return .syncResult(
                runScript(
                    source: code,
                    filename: filename,
                    processArgv: [invokedTool, "eval"],
                    preloads: preloads,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    cancelCheck: cancelCheck
                )
            )
        case "run":
            let rest = Array(args.dropFirst())
            var runCwd = effectiveCwd
            var parseRunFlags = true
            var target: String?
            var scriptArgs: [String] = []

            var rIdx = 0
            while rIdx < rest.count {
                let tok = rest[rIdx]
                if parseRunFlags && tok == "--" {
                    parseRunFlags = false
                    rIdx += 1
                    continue
                }
                if parseRunFlags && target == nil {
                    if tok == "--bun" {
                        rIdx += 1
                        continue
                    }
                    if tok == "--cwd", rIdx + 1 < rest.count {
                        switch sandbox.resolvePath(rest[rIdx + 1], relativeTo: runCwd) {
                        case let .success(safeDir):
                            runCwd = safeDir
                        case let .failure(err):
                            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                        }
                        rIdx += 2
                        continue
                    }
                    if tok.hasPrefix("--cwd=") {
                        let rawDir = String(tok.dropFirst("--cwd=".count))
                        switch sandbox.resolvePath(rawDir, relativeTo: runCwd) {
                        case let .success(safeDir):
                            runCwd = safeDir
                        case let .failure(err):
                            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                        }
                        rIdx += 1
                        continue
                    }
                    target = tok
                } else {
                    if tok == "--" && scriptArgs.isEmpty {
                        rIdx += 1
                        continue
                    }
                    scriptArgs.append(tok)
                }
                rIdx += 1
            }

            guard let target else {
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun run <script|file.ts|js>\n"))
            }

            if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: runCwd),
               scripts[target] != nil
            {
                switch PackageScriptParser.parseScript(
                    name: target,
                    extraArgs: scriptArgs,
                    cwd: runCwd,
                    env: env,
                    sandboxRoot: sandbox.resolvedRoot
                ) {
                case let .success(plan):
                    return .scriptPlan(plan, sandboxRoot: sandbox.resolvedRoot)
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
            }

            return .syncResult(
                runFile(
                    path: target,
                    scriptArgs: scriptArgs,
                    preloads: preloads,
                    cwd: runCwd,
                    env: env,
                    sandbox: sandbox,
                    cancelCheck: cancelCheck
                )
            )
        case "test":
            let opts = TestRunner.parseOptions(from: Array(args.dropFirst()), preloads: preloads)
            return .syncResult(
                TestRunner.runTests(
                    options: opts,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    wasmEngine: wasmEngine,
                    cancelCheck: cancelCheck,
                    onStreamOutput: onStreamOutput
                )
            )
        case "vitest", "jest":
            return .syncResult(
                runDedicatedTestTool(
                    tool: sub,
                    args: Array(args.dropFirst()),
                    preloads: preloads,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    cancelCheck: cancelCheck,
                    onStreamOutput: onStreamOutput
                )
            )
        case "install", "i", "add", "remove", "rm":
            let rest = Array(args.dropFirst())
            if let validationError = validatePackageCommandSandbox(subcommand: sub, args: rest, cwd: effectiveCwd, sandbox: sandbox) {
                return .syncResult(validationError)
            }
            return .packageCommand(subcommand: sub, args: rest, cwd: effectiveCwd)
        case "check":
            guard let target = args.dropFirst().first else {
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun check <file.ts|js>\n"))
            }
            return .syncResult(runCheck(path: target, cwd: effectiveCwd, sandbox: sandbox))
        case "build":
            return .syncResult(
                ViteBuildOrchestrator.runDirectBundler(
                    tool: "bun",
                    args: Array(args.dropFirst()),
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    moduleCompiler: moduleCompiler,
                    productionBundler: productionBundler,
                    candidateScanner: candidateScanner,
                    urlSession: urlSession,
                    tailwindAssetsURL: tailwindAssetsURL
                )
            )
        case "npm":
            return parseNpmCommand(args: Array(args.dropFirst()), cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        case "pnpm":
            return parsePnpmCommand(args: Array(args.dropFirst()), cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        case "pnpx":
            return parsePnpxCommand(args: Array(args.dropFirst()), cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        case "eslint", "biome", "prettier":
            return .syncResult(
                executeLintOrFormatTool(
                    tool: sub,
                    args: Array(args.dropFirst()),
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    onStreamOutput: onStreamOutput
                )
            )
        case "rollup", "rolldown":
            return .syncResult(
                ViteBuildOrchestrator.runDirectBundler(
                    tool: sub,
                    args: Array(args.dropFirst()),
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    moduleCompiler: moduleCompiler,
                    productionBundler: productionBundler,
                    candidateScanner: candidateScanner,
                    urlSession: urlSession,
                    tailwindAssetsURL: tailwindAssetsURL
                )
            )
        case "tsc":
            return .syncResult(runTsc(args: Array(args.dropFirst()), cwd: effectiveCwd, env: env, sandbox: sandbox))
        case "vite":
            let viteArgs = Array(args.dropFirst())
            if viteArgs.contains("--version") || viteArgs.contains("-v") {
                return .syncResult(runViteCommand(args: viteArgs))
            }
            if viteArgs.first?.lowercased() == "build" {
                return .syncResult(
                    ViteBuildOrchestrator.runViteBuild(
                        args: viteArgs,
                        cwd: effectiveCwd,
                        env: env,
                        sandbox: sandbox,
                        moduleCompiler: moduleCompiler,
                        productionBundler: productionBundler,
                        candidateScanner: candidateScanner,
                        urlSession: urlSession,
                        tailwindAssetsURL: tailwindAssetsURL
                    )
                )
            }
            switch PackageScriptParser.parseCLI(
                argv: [invokedTool] + args,
                cwd: effectiveCwd,
                env: env,
                sandboxRoot: sandbox.resolvedRoot
            ) {
            case let .success(plan):
                return .scriptPlan(plan, sandboxRoot: sandbox.resolvedRoot)
            case let .failure(err):
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
            }
        case "remotion", "ffmpeg", "playwright", "docker":
            return .syncResult(
                JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "'\(rawSub)' requires desktop native binaries, headless browsers, or containers and is outside the iPadOS sandbox runtime scope.\n"
                )
            )
        default:
            let hasScriptExt = sub.hasSuffix(".ts") || sub.hasSuffix(".tsx") || sub.hasSuffix(".mts")
                || sub.hasSuffix(".js") || sub.hasSuffix(".jsx") || sub.hasSuffix(".mjs") || sub.hasSuffix(".cjs")
            if invokedAsNode || hasScriptExt {
                return .syncResult(
                    runFile(
                        path: rawSub,
                        scriptArgs: Array(args.dropFirst()),
                        preloads: preloads,
                        cwd: effectiveCwd,
                        env: env,
                        sandbox: sandbox,
                        cancelCheck: cancelCheck
                    )
                )
            }
            return .syncResult(JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "bun: unsupported subcommand '\(rawSub)'\n"
            ))
        }
    }

    private func runDedicatedTestTool(
        tool: String,
        args: [String],
        preloads: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> JSExecutionResult {
        if let first = args.first, first == "--version" || first == "-v" {
            let banner = tool == "jest" ? "30.5.2-vibearbor-jsc\n" : "vitest/5.1.0-vibearbor-jsc\n"
            return JSExecutionResult(exitCode: 0, stdout: banner, stderr: "")
        }
        let opts = TestRunner.parseOptions(from: args, preloads: preloads)
        return TestRunner.runTests(
            options: opts,
            cwd: cwd,
            env: env,
            sandbox: sandbox,
            urlSession: urlSession,
            moduleCompiler: moduleCompiler,
            wasmEngine: wasmEngine,
            invokedTool: tool,
            cancelCheck: cancelCheck,
            onStreamOutput: onStreamOutput
        )
    }

    private func executePlanAsync(
        _ plan: PackageScriptPlan,
        sandboxRoot: String,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        var stdout = ""
        var stderr = ""
        let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)

        for step in plan.steps {
            switch step {
            case let .startDevServer(request):
                if let onStartDevServer {
                    let result = await onStartDevServer(request)
                    guard result.started else {
                        let msg = result.errorMessage ?? "Failed to start VibeArbor Dev Server."
                        if let onStreamOutput {
                            onStreamOutput("\(msg)\n")
                        } else {
                            stderr += "\(msg)\n"
                        }
                        return JSExecutionResult(exitCode: 1, stdout: stdout, stderr: stderr)
                    }
                    let readyText = Self.formatDevServerReadyOutput(result: result, requestedPort: request.port)
                    if let onStreamOutput {
                        onStreamOutput(readyText)
                    } else {
                        stdout += readyText
                    }
                } else {
                    let msg = "Use VibeArbor Dev Server (Preview pane) to run Vite dev/HMR server on iPadOS.\n"
                    if let onStreamOutput {
                        onStreamOutput(msg)
                    } else {
                        stdout += msg
                    }
                }

            case let .jsRuntime(stepArgv, stepCwd, stepEnv):
                var mergedEnv = stepEnv
                if mergedEnv["VIBEARBOR_SANDBOX_ROOT"] == nil {
                    mergedEnv["VIBEARBOR_SANDBOX_ROOT"] = sandboxRoot
                }
                if let onStreamOutput {
                    onStreamOutput("\u{1B}[2m$ \(stepArgv.joined(separator: " "))\u{1B}[0m\n")
                }
                let res = await executeAsync(
                    argv: stepArgv,
                    cwd: stepCwd,
                    env: mergedEnv,
                    onStreamOutput: onStreamOutput
                )
                if let onStreamOutput {
                    if !res.stdout.isEmpty { onStreamOutput(res.stdout) }
                    if !res.stderr.isEmpty { onStreamOutput(res.stderr) }
                } else {
                    stdout += res.stdout
                    stderr += res.stderr
                }
                if res.exitCode != 0 {
                    return JSExecutionResult(exitCode: res.exitCode, stdout: stdout, stderr: stderr)
                }

            case let .shellCommand(command, stepCwd, stepEnv):
                if let onStreamOutput {
                    onStreamOutput("\u{1B}[2m$ \(command)\u{1B}[0m\n")
                }
                let res: JSExecutionResult
                if let onShellStep {
                    res = await onShellStep(command, stepCwd, stepEnv)
                } else {
                    res = Self.runFallbackShellStep(command: command, cwd: stepCwd, sandbox: sandbox)
                }
                if let onStreamOutput {
                    if !res.stdout.isEmpty { onStreamOutput(res.stdout) }
                    if !res.stderr.isEmpty { onStreamOutput(res.stderr) }
                } else {
                    stdout += res.stdout
                    stderr += res.stderr
                }
                if res.exitCode != 0 {
                    return JSExecutionResult(exitCode: res.exitCode, stdout: stdout, stderr: stderr)
                }

            case let .warningOutput(warnOut, warnErr):
                if let onStreamOutput {
                    if !warnOut.isEmpty { onStreamOutput(warnOut) }
                    if !warnErr.isEmpty { onStreamOutput(warnErr) }
                } else {
                    stdout += warnOut
                    stderr += warnErr
                }

            case let .unsupportedTool(_, message):
                if let onStreamOutput {
                    onStreamOutput("\(message)\n")
                } else {
                    stderr += "\(message)\n"
                }
                return JSExecutionResult(exitCode: 1, stdout: stdout, stderr: stderr)
            }
        }

        return JSExecutionResult(exitCode: 0, stdout: stdout, stderr: stderr)
    }

    private func executePlanSync(_ plan: PackageScriptPlan, sandboxRoot: String) -> JSExecutionResult {
        final class Box: @unchecked Sendable {
            var result = JSExecutionResult(exitCode: 1, stdout: "", stderr: "Script execution cancelled\n")
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            box.result = await self.executePlanAsync(plan, sandboxRoot: sandboxRoot)
            semaphore.signal()
        }
        semaphore.wait()
        return box.result
    }

    private static func formatDevServerReadyOutput(
        result: DevServerLaunchResult,
        requestedPort: UInt16
    ) -> String {
        let durationInt = Int(max(0, result.durationMs.rounded()))
        let rawLocal = result.urlString ?? "http://127.0.0.1:\(result.port)/"
        let localURL = rawLocal.hasSuffix("/") ? rawLocal : rawLocal + "/"
        var lines: [String] = []
        if requestedPort != 0 && result.port != requestedPort {
            lines.append("Port \(requestedPort) is in use, trying another one...")
        }
        lines.append("  VITE (VibeArbor) ready in \(durationInt) ms")
        lines.append("  ➜  Local:   \(localURL)")
        if let rawLAN = result.lanURLString, !rawLAN.isEmpty {
            let lanURL = rawLAN.hasSuffix("/") ? rawLAN : rawLAN + "/"
            lines.append("  ➜  Network: \(lanURL)")
        }
        lines.append("  ➜  Control: `varbor dev-server stop` or Browser Stop button")
        return lines.joined(separator: "\n") + "\n"
    }

    static func runFallbackShellStep(
        command: String,
        cwd: String,
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
        let tokens = PackageScriptParser.tokenizeSegment(command)
        guard let head = tokens.first else {
            return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }
        let args = Array(tokens.dropFirst())
        switch head {
        case "true", ":":
            return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
        case "false":
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "")
        case "echo":
            return JSExecutionResult(exitCode: 0, stdout: args.joined(separator: " ") + "\n", stderr: "")
        case "mkdir":
            let paths = args.filter { !$0.hasPrefix("-") }
            for rawPath in paths {
                switch sandbox.resolvePath(rawPath, relativeTo: cwd) {
                case let .success(safe):
                    try? FileManager.default.createDirectory(atPath: safe, withIntermediateDirectories: true)
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
            }
            return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
        case "rm":
            let paths = args.filter { !$0.hasPrefix("-") }
            for rawPath in paths {
                switch sandbox.resolvePath(rawPath, relativeTo: cwd) {
                case let .success(safe):
                    if FileManager.default.fileExists(atPath: safe) {
                        try? FileManager.default.removeItem(atPath: safe)
                    }
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
            }
            return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
        default:
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Unsupported shell step '\(head)' in package script.\n"
            )
        }
    }

    private func validatePackageCommandSandbox(
        subcommand: String,
        args: [String],
        cwd: String,
        sandbox: SandboxPolicy
    ) -> JSExecutionResult? {
        if case let .failure(err) = sandbox.resolvePath(cwd, relativeTo: cwd) {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }
        var effectiveDir = cwd
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--cwd", i + 1 < args.count {
                switch sandbox.resolvePath(args[i + 1], relativeTo: cwd) {
                case let .success(safe):
                    effectiveDir = safe
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
                i += 2
                continue
            }
            if arg.hasPrefix("--cwd=") {
                let dir = String(arg.dropFirst("--cwd=".count))
                switch sandbox.resolvePath(dir, relativeTo: cwd) {
                case let .success(safe):
                    effectiveDir = safe
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
            } else if (subcommand == "install" || subcommand == "i"), !arg.hasPrefix("-") {
                if case let .failure(err) = sandbox.resolvePath(arg, relativeTo: effectiveDir) {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
            }
            i += 1
        }
        return nil
    }

    private func runPackageCommandAsync(
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        let installer = NpmInstaller(urlSession: urlSession, archiveExtractor: archiveExtractor)
        return await installer.executeCLI(
            subcommand: subcommand,
            args: args,
            cwd: cwd,
            env: env,
            onStreamOutput: onStreamOutput
        )
    }

    private func runPackageCommandSync(
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String]
    ) -> JSExecutionResult {
        final class ResultBox: @unchecked Sendable {
            var value = JSExecutionResult(exitCode: 1, stdout: "", stderr: "package command cancelled\n")
        }
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            box.value = await self.runPackageCommandAsync(subcommand: subcommand, args: args, cwd: cwd, env: env)
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    private func runMultiPMPackageCommandAsync(
        packageManager: PackageManagerKind,
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        let installer = NpmInstaller(urlSession: urlSession, archiveExtractor: archiveExtractor)
        return await installer.executePackageManagerCLI(
            packageManager: packageManager,
            subcommand: subcommand,
            args: args,
            cwd: cwd,
            env: env,
            onStreamOutput: onStreamOutput
        )
    }

    private func runMultiPMPackageCommandSync(
        packageManager: PackageManagerKind,
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String]
    ) -> JSExecutionResult {
        final class ResultBox: @unchecked Sendable {
            var value = JSExecutionResult(exitCode: 1, stdout: "", stderr: "package command cancelled\n")
        }
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            box.value = await self.runMultiPMPackageCommandAsync(
                packageManager: packageManager,
                subcommand: subcommand,
                args: args,
                cwd: cwd,
                env: env
            )
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    // MARK: - npm v12, npx, pnpm v12, pnpx CLI Dispatch (M17)

    private func parseNpmCommand(
        args rawArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        var effectiveCwd = cwd
        var rest: [String] = []
        var i = 0
        var seenSubcommand = false

        while i < rawArgs.count {
            let tok = rawArgs[i]
            if !seenSubcommand && (tok == "-C" || tok == "--prefix" || tok == "--cwd") && i + 1 < rawArgs.count {
                switch sandbox.resolvePath(rawArgs[i + 1], relativeTo: effectiveCwd) {
                case let .success(safe):
                    effectiveCwd = safe
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                i += 2
                continue
            }
            if !seenSubcommand && (tok.hasPrefix("--prefix=") || tok.hasPrefix("--cwd=")) {
                let rawDir = tok.hasPrefix("--prefix=")
                    ? String(tok.dropFirst("--prefix=".count))
                    : String(tok.dropFirst("--cwd=".count))
                switch sandbox.resolvePath(rawDir, relativeTo: effectiveCwd) {
                case let .success(safe):
                    effectiveCwd = safe
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                i += 1
                continue
            }
            if !tok.hasPrefix("-") {
                seenSubcommand = true
            }
            rest.append(tok)
            i += 1
        }

        guard let first = rest.first else {
            return .syncResult(JSExecutionResult(
                exitCode: 0,
                stdout: "npm 12.2.3-vibearbor-jsc\nusage: npm <install|ci|add|remove|update|run|test|start|build|exec|ls|why|outdated|cache|init|pkg>\n",
                stderr: ""
            ))
        }

        if first == "-v" || first == "--version" {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.2.3-vibearbor-jsc\n", stderr: ""))
        }

        let sub = first.lowercased()
        let subArgs = Array(rest.dropFirst())

        if let dirError = validateMultiPMDirectoryFlags(args: subArgs, cwd: effectiveCwd, sandbox: sandbox) {
            return .syncResult(dirError)
        }

        switch sub {
        case "install", "i", "ci", "add", "uninstall", "remove", "rm", "un", "update", "up",
             "ls", "list", "why", "explain", "outdated", "cache":
            return .multiPMPackageCommand(packageManager: .npm, subcommand: sub, args: subArgs, cwd: effectiveCwd)

        case "run", "run-script":
            return parsePackageRunSubcommand(
                toolLabel: "npm",
                args: subArgs,
                cwd: effectiveCwd,
                env: env,
                sandbox: sandbox,
                cancelCheck: cancelCheck
            )

        case "test", "t":
            if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: effectiveCwd),
               scripts["test"] != nil
            {
                return parsePackageScriptByName("test", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            let opts = TestRunner.parseOptions(from: subArgs, preloads: [])
            return .syncResult(
                TestRunner.runTests(
                    options: opts,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    wasmEngine: wasmEngine,
                    cancelCheck: cancelCheck,
                    onStreamOutput: onStreamOutput
                )
            )

        case "start":
            return parsePackageScriptByName("start", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)

        case "build":
            return parsePackageScriptByName("build", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)

        case "exec", "x":
            return parseExecCommand(toolLabel: "npm exec", args: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)

        case "init":
            return .syncResult(runNpmInit(args: subArgs, cwd: effectiveCwd, sandbox: sandbox))

        case "pkg":
            return .syncResult(runNpmPkg(args: subArgs, cwd: effectiveCwd, sandbox: sandbox))

        default:
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "npm: unsupported subcommand '\(first)'\n"))
        }
    }

    private func parseNpxCommand(
        args rawArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        guard let first = rawArgs.first else {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.2.3-vibearbor-jsc\n", stderr: ""))
        }
        if first == "-v" || first == "--version" {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.2.3-vibearbor-jsc\n", stderr: ""))
        }
        var filtered: [String] = []
        var pastCmd = false
        for tok in rawArgs {
            if !pastCmd && (tok == "-y" || tok == "--yes" || tok == "-q" || tok == "--quiet" || tok == "--no-install") {
                continue
            }
            if !tok.hasPrefix("-") {
                pastCmd = true
            }
            filtered.append(tok)
        }
        return parseExecCommand(toolLabel: "npx", args: filtered, cwd: cwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
    }

    private func parsePnpmCommand(
        args rawArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        var effectiveCwd = cwd
        var filterArg: String?
        var recursive = false
        var rest: [String] = []
        var seenSubcommand = false

        var i = 0
        while i < rawArgs.count {
            let tok = rawArgs[i]
            if !seenSubcommand && (tok == "-C" || tok == "--dir" || tok == "--cwd") && i + 1 < rawArgs.count {
                switch sandbox.resolvePath(rawArgs[i + 1], relativeTo: effectiveCwd) {
                case let .success(safe):
                    effectiveCwd = safe
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                i += 2
                continue
            }
            if !seenSubcommand && (tok.hasPrefix("--dir=") || tok.hasPrefix("--cwd=")) {
                let rawDir = tok.hasPrefix("--dir=")
                    ? String(tok.dropFirst("--dir=".count))
                    : String(tok.dropFirst("--cwd=".count))
                switch sandbox.resolvePath(rawDir, relativeTo: effectiveCwd) {
                case let .success(safe):
                    effectiveCwd = safe
                case let .failure(err):
                    return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                }
                i += 1
                continue
            }
            if !seenSubcommand && (tok == "-F" || tok == "--filter") && i + 1 < rawArgs.count {
                filterArg = rawArgs[i + 1]
                rest.append(tok)
                rest.append(rawArgs[i + 1])
                i += 2
                continue
            }
            if !seenSubcommand && tok.hasPrefix("--filter=") {
                filterArg = String(tok.dropFirst("--filter=".count))
                rest.append(tok)
                i += 1
                continue
            }
            if !seenSubcommand && (tok == "-r" || tok == "--recursive") {
                recursive = true
                rest.append(tok)
                i += 1
                continue
            }
            if !tok.hasPrefix("-") {
                seenSubcommand = true
            }
            rest.append(tok)
            i += 1
        }

        // Remove leading filter/recursive flags to inspect the subcommand token cleanly, while keeping them for package manager CLI
        var nonGlobalTokens: [String] = []
        var j = 0
        while j < rest.count {
            let tok = rest[j]
            if nonGlobalTokens.isEmpty && (tok == "-F" || tok == "--filter") && j + 1 < rest.count {
                j += 2
                continue
            }
            if nonGlobalTokens.isEmpty && (tok.hasPrefix("--filter=") || tok == "-r" || tok == "--recursive") {
                j += 1
                continue
            }
            nonGlobalTokens.append(tok)
            j += 1
        }

        guard let first = nonGlobalTokens.first else {
            return .syncResult(JSExecutionResult(
                exitCode: 0,
                stdout: "pnpm 12.31.0-vibearbor-jsc\nusage: pnpm <install|add|remove|update|run|test|start|build|exec|dlx|ls|why|outdated|store>\n",
                stderr: ""
            ))
        }

        if first == "-v" || first == "--version" {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.31.0-vibearbor-jsc\n", stderr: ""))
        }

        let sub = first.lowercased()
        let subArgs = Array(nonGlobalTokens.dropFirst())

        if let dirError = validateMultiPMDirectoryFlags(args: subArgs, cwd: effectiveCwd, sandbox: sandbox) {
            return .syncResult(dirError)
        }

        switch sub {
        case "install", "i", "add", "remove", "rm", "uninstall", "update", "up",
             "ls", "list", "why", "explain", "outdated", "store":
            var combinedArgs = subArgs
            if let filterArg {
                combinedArgs.append(contentsOf: ["--filter", filterArg])
            }
            if recursive {
                combinedArgs.append("--recursive")
            }
            return .multiPMPackageCommand(packageManager: .pnpm, subcommand: sub, args: combinedArgs, cwd: effectiveCwd)

        case "run":
            if filterArg != nil || recursive {
                return parsePnpmWorkspaceScriptRun(
                    args: subArgs,
                    filter: filterArg,
                    recursive: recursive,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox
                )
            }
            return parsePackageRunSubcommand(
                toolLabel: "pnpm",
                args: subArgs,
                cwd: effectiveCwd,
                env: env,
                sandbox: sandbox,
                cancelCheck: cancelCheck
            )

        case "test":
            if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: effectiveCwd),
               scripts["test"] != nil
            {
                return parsePackageScriptByName("test", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            let opts = TestRunner.parseOptions(from: subArgs, preloads: [])
            return .syncResult(
                TestRunner.runTests(
                    options: opts,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    wasmEngine: wasmEngine,
                    cancelCheck: cancelCheck,
                    onStreamOutput: onStreamOutput
                )
            )

        case "start":
            return parsePackageScriptByName("start", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)

        case "build":
            return parsePackageScriptByName("build", extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)

        case "exec", "dlx":
            return parseExecCommand(toolLabel: "pnpm \(sub)", args: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)

        default:
            if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: effectiveCwd),
               scripts[first] != nil
            {
                return parsePackageScriptByName(first, extraArgs: subArgs, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "pnpm: unsupported subcommand '\(first)'\n"))
        }
    }

    private func parsePnpxCommand(
        args rawArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        guard let first = rawArgs.first else {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.31.0-vibearbor-jsc\n", stderr: ""))
        }
        if first == "-v" || first == "--version" {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "12.31.0-vibearbor-jsc\n", stderr: ""))
        }
        return parseExecCommand(toolLabel: "pnpx", args: rawArgs, cwd: cwd, env: env, sandbox: sandbox, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
    }

    private func validateMultiPMDirectoryFlags(
        args: [String],
        cwd: String,
        sandbox: SandboxPolicy
    ) -> JSExecutionResult? {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if (arg == "-C" || arg == "--cwd" || arg == "--dir" || arg == "--prefix"), i + 1 < args.count {
                if case let .failure(err) = sandbox.resolvePath(args[i + 1], relativeTo: cwd) {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
                i += 2
                continue
            }
            for prefix in ["--cwd=", "--dir=", "--prefix="] where arg.hasPrefix(prefix) {
                let rawDir = String(arg.dropFirst(prefix.count))
                if case let .failure(err) = sandbox.resolvePath(rawDir, relativeTo: cwd) {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
                }
            }
            i += 1
        }
        return nil
    }

    private func parsePackageRunSubcommand(
        toolLabel: String,
        args rest: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> ParsedExecution {
        var runCwd = cwd
        var parseRunFlags = true
        var target: String?
        var scriptArgs: [String] = []

        var rIdx = 0
        while rIdx < rest.count {
            let tok = rest[rIdx]
            if parseRunFlags && tok == "--" {
                parseRunFlags = false
                rIdx += 1
                continue
            }
            if parseRunFlags && target == nil {
                if (tok == "--cwd" || tok == "-C" || tok == "--dir" || tok == "--prefix"), rIdx + 1 < rest.count {
                    switch sandbox.resolvePath(rest[rIdx + 1], relativeTo: runCwd) {
                    case let .success(safeDir):
                        runCwd = safeDir
                    case let .failure(err):
                        return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                    }
                    rIdx += 2
                    continue
                }
                if tok.hasPrefix("--cwd=") || tok.hasPrefix("--dir=") || tok.hasPrefix("--prefix=") {
                    let rawDir: String
                    if tok.hasPrefix("--cwd=") { rawDir = String(tok.dropFirst("--cwd=".count)) }
                    else if tok.hasPrefix("--dir=") { rawDir = String(tok.dropFirst("--dir=".count)) }
                    else { rawDir = String(tok.dropFirst("--prefix=".count)) }
                    switch sandbox.resolvePath(rawDir, relativeTo: runCwd) {
                    case let .success(safeDir):
                        runCwd = safeDir
                    case let .failure(err):
                        return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                    }
                    rIdx += 1
                    continue
                }
                target = tok
            } else {
                if tok == "--" && scriptArgs.isEmpty {
                    rIdx += 1
                    continue
                }
                scriptArgs.append(tok)
            }
            rIdx += 1
        }

        guard let target else {
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: \(toolLabel) run <script>\n"))
        }

        if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: runCwd),
           scripts[target] != nil
        {
            return parsePackageScriptByName(target, extraArgs: scriptArgs, cwd: runCwd, env: env, sandbox: sandbox)
        }

        return .syncResult(
            runFile(
                path: target,
                scriptArgs: scriptArgs,
                preloads: [],
                cwd: runCwd,
                env: env,
                sandbox: sandbox,
                cancelCheck: cancelCheck
            )
        )
    }

    private func parsePackageScriptByName(
        _ name: String,
        extraArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> ParsedExecution {
        switch PackageScriptParser.parseScript(
            name: name,
            extraArgs: extraArgs,
            cwd: cwd,
            env: env,
            sandboxRoot: sandbox.resolvedRoot
        ) {
        case let .success(plan):
            return .scriptPlan(plan, sandboxRoot: sandbox.resolvedRoot)
        case let .failure(err):
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
        }
    }

    private func parsePnpmWorkspaceScriptRun(
        args: [String],
        filter: String?,
        recursive: Bool,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> ParsedExecution {
        guard let scriptName = args.first else {
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: pnpm [-r] [-F <filter>] run <script>\n"))
        }
        let extraArgs = Array(args.dropFirst())
        do {
            let discovered = try PnpmWorkspaceResolver.discoverWorkspaces(at: cwd, sandboxRoot: sandbox.resolvedRoot)
            var targets = discovered.packages
            if let filter, !filter.isEmpty {
                targets = PnpmWorkspaceResolver.filterWorkspaces(targets, filter: filter, rootPath: cwd)
            } else if recursive {
                targets = PnpmWorkspaceResolver.topologicalOrder(workspaces: targets)
            }
            var combinedSteps: [PackageScriptStep] = []
            var combinedWarnings: [String] = []
            for ws in targets {
                if case let .success(scripts) = PackageScriptParser.loadPackageScripts(at: ws.directoryURL.path),
                   scripts[scriptName] != nil
                {
                    switch PackageScriptParser.parseScript(
                        name: scriptName,
                        extraArgs: extraArgs,
                        cwd: ws.directoryURL.path,
                        env: env,
                        sandboxRoot: sandbox.resolvedRoot
                    ) {
                    case let .success(plan):
                        combinedSteps.append(contentsOf: plan.steps)
                        combinedWarnings.append(contentsOf: plan.warnings)
                    case let .failure(err):
                        return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
                    }
                }
            }
            let dotEnv = PackageScriptParser.loadDotEnv(rootPath: cwd, baseEnv: env)
            let plan = PackageScriptPlan(
                steps: combinedSteps,
                serverEnv: dotEnv.serverEnv,
                browserDefines: dotEnv.browserDefines,
                warnings: combinedWarnings
            )
            return .scriptPlan(plan, sandboxRoot: sandbox.resolvedRoot)
        } catch {
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(error.localizedDescription)\n"))
        }
    }

    private func parseExecCommand(
        toolLabel: String,
        args: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> ParsedExecution {
        var remaining = args
        if remaining.first == "--" {
            remaining.removeFirst()
        }
        guard let cmd = remaining.first, !cmd.isEmpty else {
            return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: \(toolLabel) <command> [args...]\n"))
        }
        let cmdArgs = Array(remaining.dropFirst())
        let baseCmd = URL(fileURLWithPath: cmd).lastPathComponent
        let lowerCmd = baseCmd.lowercased()

        // 0. Route built-in native/JSC linters & formatters directly so native wrappers (e.g. @biomejs/biome) don't fail
        if Self.lintAndFormatTools.contains(lowerCmd) {
            return parseCommand(argv: [lowerCmd] + cmdArgs, cwd: cwd, env: env, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        }

        // 1. Walk up from cwd to sandbox.resolvedRoot looking for node_modules/.bin/<cmd> or .vibearbor-bins.json
        if let localBinPath = resolveLocalBinScript(command: baseCmd, cwd: cwd, sandbox: sandbox) {
            return .syncResult(
                runFile(
                    path: localBinPath,
                    scriptArgs: cmdArgs,
                    preloads: [],
                    cwd: cwd,
                    env: env,
                    sandbox: sandbox,
                    invokedTool: "node",
                    stripTypesEnabled: true,
                    resolveConditions: nil,
                    cancelCheck: cancelCheck
                )
            )
        }

        // 2. Built-in VibeArbor tools
        switch lowerCmd {
        case "bun", "node", "npm", "pnpm", "pnpx", "tsc", "vite", "vitest",
             "jest", "eslint", "biome", "prettier", "rollup", "rolldown":
            return parseCommand(argv: [lowerCmd] + cmdArgs, cwd: cwd, env: env, cancelCheck: cancelCheck, onStreamOutput: onStreamOutput)
        case "remotion", "ffmpeg", "playwright", "docker":
            return .syncResult(JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "'\(baseCmd)' requires desktop native binaries, headless browsers, or containers and is outside the iPadOS sandbox runtime scope.\n"
            ))
        default:
            return .syncResult(JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "\(toolLabel): command '\(cmd)' not found in node_modules/.bin or built-in VibeArbor tools.\n"
            ))
        }
    }

    private func resolveLocalBinScript(
        command: String,
        cwd: String,
        sandbox: SandboxPolicy
    ) -> String? {
        guard !command.isEmpty, !command.contains("/"), !command.contains("\\"), !command.contains("..") else {
            return nil
        }
        let fm = FileManager.default
        let rootPath = sandbox.resolvedRoot
        var currentDir: String
        switch sandbox.resolvePath(cwd, relativeTo: cwd) {
        case let .success(safe):
            currentDir = safe
        case .failure:
            return nil
        }

        while true {
            let nmDir = (currentDir as NSString).appendingPathComponent("node_modules")
            let binCandidate = ((nmDir as NSString).appendingPathComponent(".bin") as NSString).appendingPathComponent(command)
            if fm.fileExists(atPath: binCandidate),
               case let .success(resolvedBin) = sandbox.resolvePath(binCandidate, relativeTo: currentDir)
            {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolvedBin, isDirectory: &isDir), !isDir.boolValue {
                    return resolvedBin
                }
            }

            let binsJSON = (nmDir as NSString).appendingPathComponent(".vibearbor-bins.json")
            if case let .success(safeBinsJSON) = sandbox.resolvePath(binsJSON, relativeTo: currentDir),
               let data = fm.contents(atPath: safeBinsJSON),
               let map = try? JSONDecoder().decode([String: String].self, from: data),
               let relTarget = map[command],
               case let .success(resolvedTarget) = sandbox.resolvePath(relTarget, relativeTo: currentDir)
            {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolvedTarget, isDirectory: &isDir), !isDir.boolValue {
                    return resolvedTarget
                }
            }

            if currentDir == rootPath || currentDir == "/" {
                break
            }
            let parent = (currentDir as NSString).deletingLastPathComponent
            if parent == currentDir || (parent != rootPath && !parent.hasPrefix(rootPath + "/")) {
                break
            }
            currentDir = parent
        }
        return nil
    }

    private func runNpmInit(args: [String], cwd: String, sandbox: SandboxPolicy) -> JSExecutionResult {
        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: invalid cwd\n")
        }
        let pkgURL = URL(fileURLWithPath: safeCwd, isDirectory: true).appendingPathComponent("package.json")
        if FileManager.default.fileExists(atPath: pkgURL.path) {
            return JSExecutionResult(exitCode: 0, stdout: "package.json already exists at \(pkgURL.path)\n", stderr: "")
        }
        let name = URL(fileURLWithPath: safeCwd).lastPathComponent.lowercased()
        let manifest: [String: Any] = [
            "name": name.isEmpty ? "app" : name,
            "version": "1.0.0",
            "description": "",
            "main": "index.js",
            "scripts": [
                "test": "echo \"Error: no test specified\" && exit 1",
            ],
            "keywords": [] as [String],
            "author": "",
            "license": "ISC",
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try (data + Data("\n".utf8)).write(to: pkgURL, options: .atomic)
            return JSExecutionResult(exitCode: 0, stdout: "Wrote to \(pkgURL.path)\n", stderr: "")
        } catch {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "npm init: \(error.localizedDescription)\n")
        }
    }

    private func runNpmPkg(args: [String], cwd: String, sandbox: SandboxPolicy) -> JSExecutionResult {
        guard args.first?.lowercased() == "get" else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: npm pkg get <key...>\n")
        }
        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: invalid cwd\n")
        }
        let pkgURL = URL(fileURLWithPath: safeCwd, isDirectory: true).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: pkgURL.path),
              let rootObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "npm pkg get: failed to read package.json\n")
        }

        let keys = Array(args.dropFirst())
        if keys.isEmpty {
            if let encoded = try? JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: encoded, encoding: .utf8)
            {
                return JSExecutionResult(exitCode: 0, stdout: text + "\n", stderr: "")
            }
            return JSExecutionResult(exitCode: 0, stdout: "{}\n", stderr: "")
        }

        func lookup(_ path: String) -> Any? {
            var cursor: Any = rootObj
            for part in path.split(separator: ".").map(String.init) {
                guard let dict = cursor as? [String: Any], let next = dict[part] else {
                    return nil
                }
                cursor = next
            }
            return cursor
        }

        if keys.count == 1, let val = lookup(keys[0]) {
            if let str = val as? String {
                return JSExecutionResult(exitCode: 0, stdout: "\"\(str)\"\n", stderr: "")
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: val, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: encoded, encoding: .utf8)
            {
                return JSExecutionResult(exitCode: 0, stdout: text + "\n", stderr: "")
            }
            return JSExecutionResult(exitCode: 0, stdout: "\(val)\n", stderr: "")
        }

        var resultDict: [String: Any] = [:]
        for key in keys {
            if let val = lookup(key) {
                resultDict[key] = val
            }
        }
        if let encoded = try? JSONSerialization.data(withJSONObject: resultDict, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: encoded, encoding: .utf8)
        {
            return JSExecutionResult(exitCode: 0, stdout: text + "\n", stderr: "")
        }
        return JSExecutionResult(exitCode: 0, stdout: "{}\n", stderr: "")
    }

    // MARK: - Node.js 26 CLI

    private struct PreloadModule: Sendable {
        let specifier: String
        let isRequireContext: Bool
    }

    private func parseNodeCommand(
        args rawArgs: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> ParsedExecution {
        var stripTypesEnabled = true
        var resolveConditions: [String] = []
        var preloads: [PreloadModule] = []
        var envFiles: [String] = []
        var inputType: String? = nil
        var evalCode: String? = nil
        var printResult = false
        var checkOnly = false
        var runTestRunner = false
        var testNamePattern: String? = nil
        var showVersion = false
        var targetFile: String? = nil
        var scriptArgs: [String] = []
        var testTargets: [String] = []

        var i = 0
        var stopFlagParsing = false
        while i < rawArgs.count {
            let tok = rawArgs[i]
            if !stopFlagParsing && tok == "--" {
                stopFlagParsing = true
                i += 1
                continue
            }

            if !stopFlagParsing && tok.hasPrefix("-") && tok.count > 1 {
                if tok == "-v" || tok == "--version" {
                    showVersion = true
                    i += 1
                    continue
                }
                if tok == "-e" || tok == "--eval" {
                    if i + 1 < rawArgs.count {
                        evalCode = rawArgs[i + 1]
                        i += 2
                        stopFlagParsing = true
                        continue
                    } else {
                        return .syncResult(JSExecutionResult(exitCode: 9, stdout: "", stderr: "node: \(tok) requires an argument\n"))
                    }
                }
                if tok.hasPrefix("--eval=") {
                    evalCode = String(tok.dropFirst("--eval=".count))
                    i += 1
                    stopFlagParsing = true
                    continue
                }
                if tok == "-p" || tok == "--print" {
                    printResult = true
                    if i + 1 < rawArgs.count {
                        evalCode = rawArgs[i + 1]
                        i += 2
                        stopFlagParsing = true
                        continue
                    } else {
                        return .syncResult(JSExecutionResult(exitCode: 9, stdout: "", stderr: "node: \(tok) requires an argument\n"))
                    }
                }
                if tok.hasPrefix("--print=") {
                    printResult = true
                    evalCode = String(tok.dropFirst("--print=".count))
                    i += 1
                    stopFlagParsing = true
                    continue
                }
                if tok == "-c" || tok == "--check" {
                    checkOnly = true
                    i += 1
                    continue
                }
                if tok == "--test" {
                    runTestRunner = true
                    i += 1
                    continue
                }
                if tok == "--test-name-pattern" && i + 1 < rawArgs.count {
                    testNamePattern = rawArgs[i + 1]
                    i += 2
                    continue
                }
                if tok.hasPrefix("--test-name-pattern=") {
                    testNamePattern = String(tok.dropFirst("--test-name-pattern=".count))
                    i += 1
                    continue
                }
                if tok == "--env-file" {
                    if i + 1 < rawArgs.count {
                        envFiles.append(rawArgs[i + 1])
                        i += 2
                        continue
                    } else {
                        return .syncResult(JSExecutionResult(exitCode: 9, stdout: "", stderr: "node: --env-file requires a path\n"))
                    }
                }
                if tok.hasPrefix("--env-file=") {
                    envFiles.append(String(tok.dropFirst("--env-file=".count)))
                    i += 1
                    continue
                }
                if tok == "--no-strip-types" {
                    stripTypesEnabled = false
                    i += 1
                    continue
                }
                if tok == "--experimental-strip-types" || tok == "--experimental-transform-types" {
                    stripTypesEnabled = true
                    i += 1
                    continue
                }
                if (tok == "--conditions" || tok == "-C") && i + 1 < rawArgs.count {
                    resolveConditions.append(rawArgs[i + 1])
                    i += 2
                    continue
                }
                if tok.hasPrefix("--conditions=") {
                    resolveConditions.append(String(tok.dropFirst("--conditions=".count)))
                    i += 1
                    continue
                }
                if (tok == "-r" || tok == "--require") && i + 1 < rawArgs.count {
                    preloads.append(PreloadModule(specifier: rawArgs[i + 1], isRequireContext: true))
                    i += 2
                    continue
                }
                if tok.hasPrefix("--require=") {
                    preloads.append(PreloadModule(specifier: String(tok.dropFirst("--require=".count)), isRequireContext: true))
                    i += 1
                    continue
                }
                if tok == "--import" && i + 1 < rawArgs.count {
                    preloads.append(PreloadModule(specifier: rawArgs[i + 1], isRequireContext: false))
                    i += 2
                    continue
                }
                if tok.hasPrefix("--import=") {
                    preloads.append(PreloadModule(specifier: String(tok.dropFirst("--import=".count)), isRequireContext: false))
                    i += 1
                    continue
                }
                if tok == "--input-type" && i + 1 < rawArgs.count {
                    inputType = rawArgs[i + 1].lowercased()
                    i += 2
                    continue
                }
                if tok.hasPrefix("--input-type=") {
                    inputType = String(tok.dropFirst("--input-type=".count)).lowercased()
                    i += 1
                    continue
                }
            }

            if runTestRunner {
                testTargets.append(tok)
            } else if targetFile == nil && evalCode == nil {
                targetFile = tok
                stopFlagParsing = true
            } else {
                scriptArgs.append(tok)
            }
            i += 1
        }

        if showVersion {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.nodeVersion)\n", stderr: ""))
        }

        var mergedEnv = env
        for envFile in envFiles {
            switch Self.loadEnvFile(path: envFile, cwd: cwd, sandbox: sandbox, into: &mergedEnv) {
            case .success:
                break
            case let .failure(err):
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n"))
            }
        }

        if runTestRunner {
            let preloadPaths = preloads.map(\.specifier)
            var opts = TestRunOptions()
            opts.targets = testTargets
            opts.testNamePattern = testNamePattern
            opts.preloadFiles = preloadPaths
            return .syncResult(
                TestRunner.runTests(
                    options: opts,
                    cwd: cwd,
                    env: mergedEnv,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    wasmEngine: wasmEngine,
                    invokedTool: "node",
                    stripTypesEnabled: stripTypesEnabled,
                    resolveConditions: resolveConditions.isEmpty ? nil : resolveConditions,
                    cancelCheck: cancelCheck
                )
            )
        }

        if checkOnly {
            guard let targetFile else {
                return .syncResult(JSExecutionResult(exitCode: 9, stdout: "", stderr: "usage: node -c <file>\n"))
            }
            return .syncResult(runCheck(path: targetFile, cwd: cwd, sandbox: sandbox))
        }

        if let evalCode {
            let isESMInput = (inputType == "module")
            let filename: String
            switch inputType {
            case "module":
                filename = (cwd as NSString).appendingPathComponent("<eval>.mjs")
            case "commonjs":
                filename = (cwd as NSString).appendingPathComponent("<eval>.cjs")
            default:
                filename = (cwd as NSString).appendingPathComponent(stripTypesEnabled ? "<eval>.ts" : "<eval>.js")
            }
            return .syncResult(
                runScript(
                    source: evalCode,
                    filename: filename,
                    processArgv: ["node", filename] + scriptArgs,
                    preloads: preloads,
                    cwd: cwd,
                    env: mergedEnv,
                    sandbox: sandbox,
                    invokedTool: "node",
                    stripTypesEnabled: stripTypesEnabled,
                    resolveConditions: resolveConditions.isEmpty ? nil : resolveConditions,
                    isESMInput: isESMInput,
                    printResult: printResult,
                    cancelCheck: cancelCheck
                )
            )
        }

        if let targetFile {
            return .syncResult(
                runFile(
                    path: targetFile,
                    scriptArgs: scriptArgs,
                    preloads: preloads,
                    cwd: cwd,
                    env: mergedEnv,
                    sandbox: sandbox,
                    invokedTool: "node",
                    stripTypesEnabled: stripTypesEnabled,
                    resolveConditions: resolveConditions.isEmpty ? nil : resolveConditions,
                    cancelCheck: cancelCheck
                )
            )
        }

        return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.nodeVersion)\n", stderr: ""))
    }

    private struct EnvFileError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func loadEnvFile(
        path: String,
        cwd: String,
        sandbox: SandboxPolicy,
        into env: inout [String: String]
    ) -> Result<Void, EnvFileError> {
        let resolved: String
        switch sandbox.resolvePath(path, relativeTo: cwd) {
        case let .success(safe):
            resolved = safe
        case let .failure(err):
            return .failure(EnvFileError(message: err.localizedDescription))
        }

        guard let content = try? String(contentsOfFile: resolved, encoding: .utf8) else {
            return .failure(EnvFileError(message: "node: --env-file '\(path)': no such file or directory"))
        }

        for rawLine in content.components(separatedBy: .newlines) {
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
            if key == "VIBEARBOR_SANDBOX_ROOT"
                || key == "VIBEARBOR_TOOLING_RUNTIME_DIR"
                || key == "VIBEARBOR_CHILD_DEPTH"
                || key == "VIBEARBOR_SHARED_PKG_STORE_DIR"
                || key == "VIBEARBOR_PNPM_STORE_DIR"
                || key == "VIBEARBOR_NPM_CACHE_DIR"
            {
                continue
            }

            var rawVal = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if rawVal.hasPrefix("\"") && rawVal.hasSuffix("\"") && rawVal.count >= 2 {
                rawVal = String(rawVal.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\r", with: "\r")
                    .replacingOccurrences(of: "\\t", with: "\t")
            } else if rawVal.hasPrefix("'") && rawVal.hasSuffix("'") && rawVal.count >= 2 {
                rawVal = String(rawVal.dropFirst().dropLast())
            } else if let hashRange = rawVal.range(of: #"\s+#"#, options: .regularExpression) {
                rawVal = String(rawVal[..<hashRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }

            if env[key] == nil {
                env[key] = rawVal
            }
        }

        return .success(())
    }

    // MARK: - Subcommands

    private func runFile(
        path: String,
        scriptArgs: [String],
        preloads: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> JSExecutionResult {
        runFile(
            path: path,
            scriptArgs: scriptArgs,
            preloads: preloads.map { PreloadModule(specifier: $0, isRequireContext: true) },
            cwd: cwd,
            env: env,
            sandbox: sandbox,
            invokedTool: "bun",
            stripTypesEnabled: true,
            resolveConditions: nil,
            cancelCheck: cancelCheck
        )
    }

    private func runFile(
        path: String,
        scriptArgs: [String],
        preloads: [PreloadModule],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        invokedTool: String,
        stripTypesEnabled: Bool,
        resolveConditions: [String]?,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> JSExecutionResult {
        let resolved: String
        switch sandbox.resolvePath(path, relativeTo: cwd) {
        case let .success(p):
            resolved = p
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        guard FileManager.default.fileExists(atPath: resolved) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: cannot read file '\(path)'\n")
        }

        let processArgv = [invokedTool, resolved] + scriptArgs
        return autoreleasepool {
            guard let session = JSSession(
                cwd: cwd,
                argv: processArgv,
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                wasmEngine: wasmEngine,
                invokedTool: invokedTool,
                stripTypesEnabled: stripTypesEnabled,
                resolveConditions: resolveConditions,
                onServeRequest: onServeRequest,
                onServeStop: onServeStop,
                onExternalCommand: onExternalCommand,
                onShellStep: onShellStep
            ) else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
            }
            defer { session.closeAll() }

            if let preloadErr = loadPreloads(preloads, on: session, cwd: cwd) {
                return preloadErr
            }

            _ = session.eventLoop.performSync {
                session.moduleLoader?.loadEntry(filePath: resolved)
            }

            return finalizeSession(session, cancelCheck: cancelCheck)
        }
    }

    private func runScript(
        source: String,
        filename: String,
        processArgv: [String],
        preloads: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> JSExecutionResult {
        runScript(
            source: source,
            filename: filename,
            processArgv: processArgv,
            preloads: preloads.map { PreloadModule(specifier: $0, isRequireContext: true) },
            cwd: cwd,
            env: env,
            sandbox: sandbox,
            invokedTool: "bun",
            stripTypesEnabled: true,
            resolveConditions: nil,
            isESMInput: false,
            printResult: false,
            cancelCheck: cancelCheck
        )
    }

    private func runScript(
        source: String,
        filename: String,
        processArgv: [String],
        preloads: [PreloadModule],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        invokedTool: String,
        stripTypesEnabled: Bool,
        resolveConditions: [String]?,
        isESMInput: Bool,
        printResult: Bool,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> JSExecutionResult {
        autoreleasepool {
            guard let session = JSSession(
                cwd: cwd,
                argv: processArgv,
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                wasmEngine: wasmEngine,
                invokedTool: invokedTool,
                stripTypesEnabled: stripTypesEnabled,
                resolveConditions: resolveConditions,
                onServeRequest: onServeRequest,
                onServeStop: onServeStop,
                onExternalCommand: onExternalCommand,
                onShellStep: onShellStep
            ) else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
            }
            defer { session.closeAll() }

            if let preloadErr = loadPreloads(preloads, on: session, cwd: cwd) {
                return preloadErr
            }

            _ = session.eventLoop.performSync {
                session.moduleLoader?.evalInlineScript(
                    source: source,
                    filename: filename,
                    isESMInput: isESMInput,
                    printResult: printResult
                )
            }

            return finalizeSession(session, cancelCheck: cancelCheck)
        }
    }

    private func loadPreloads(
        _ preloads: [PreloadModule],
        on session: JSSession,
        cwd: String
    ) -> JSExecutionResult? {
        let fromFile = (cwd as NSString).appendingPathComponent("index.js")
        for preload in preloads {
            let isExistingLocalFile: Bool = {
                if case let .success(safe) = session.sandbox.resolvePath(preload.specifier, relativeTo: cwd) {
                    var isDir: ObjCBool = false
                    return FileManager.default.fileExists(atPath: safe, isDirectory: &isDir) && !isDir.boolValue
                }
                return false
            }()

            _ = session.eventLoop.performSync {
                if isExistingLocalFile || preload.specifier.hasPrefix("./") || preload.specifier.hasPrefix("../") || preload.specifier.hasPrefix("/") {
                    session.moduleLoader?.loadEntry(filePath: preload.specifier)
                } else {
                    _ = session.moduleLoader?.require(
                        specifier: preload.specifier,
                        fromFile: fromFile,
                        isRequireContext: preload.isRequireContext
                    )
                }
            }
            if let code = session.exitCode {
                let snap = session.snapshotOutput()
                return JSExecutionResult(exitCode: code, stdout: snap.stdout, stderr: snap.stderr)
            }
            if let error = session.lastError {
                let snap = session.snapshotOutput()
                return JSExecutionResult(exitCode: 1, stdout: snap.stdout, stderr: "\(snap.stderr)\(error)\n")
            }
        }
        return nil
    }

    private func finalizeSession(
        _ session: JSSession,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> JSExecutionResult {
        if let code = session.exitCode {
            let snap = session.snapshotOutput()
            return JSExecutionResult(exitCode: code, stdout: snap.stdout, stderr: snap.stderr)
        }
        if let error = session.lastError {
            let snap = session.snapshotOutput()
            return JSExecutionResult(exitCode: 1, stdout: snap.stdout, stderr: "\(snap.stderr)\(error)\n")
        }

        let drainTimeout = session.hasActiveServeBridge ? TimeInterval.infinity : Self.defaultScriptTimeoutSeconds
        let outcome = session.drainUntilIdle(timeout: drainTimeout, cancelCheck: cancelCheck)
        let snap = session.snapshotOutput()

        if let code = session.exitCode {
            return JSExecutionResult(exitCode: code, stdout: snap.stdout, stderr: snap.stderr)
        }
        if let error = session.lastError {
            return JSExecutionResult(exitCode: 1, stdout: snap.stdout, stderr: "\(snap.stderr)\(error)\n")
        }

        switch outcome {
        case .idle:
            return JSExecutionResult(exitCode: 0, stdout: snap.stdout, stderr: snap.stderr)
        case let .exited(code):
            return JSExecutionResult(exitCode: code, stdout: snap.stdout, stderr: snap.stderr)
        case .timedOut:
            return JSExecutionResult(exitCode: 1, stdout: snap.stdout, stderr: "\(snap.stderr)error: event loop timed out\n")
        case .cancelled:
            return JSExecutionResult(exitCode: 130, stdout: snap.stdout, stderr: "\(snap.stderr)Command cancelled.\n")
        }
    }

    private func runCheck(path: String, cwd: String, sandbox: SandboxPolicy) -> JSExecutionResult {
        let resolved: String
        switch sandbox.resolvePath(path, relativeTo: cwd) {
        case let .success(p):
            resolved = p
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        guard let source = try? String(contentsOfFile: resolved, encoding: .utf8) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: cannot read file '\(path)'\n")
        }

        if !(moduleCompiler is NoOpJSModuleCompiler) {
            let checkOut = moduleCompiler.transform(source: source, filename: resolved, mode: .check)
            if checkOut.exitCode != 0 {
                let errMsg = checkOut.error ?? "syntax check failed"
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(path): \(errMsg)\n")
            }
            return JSExecutionResult(exitCode: 0, stdout: "check ok: \(path)\n", stderr: "")
        }

        let jsSource = FallbackScriptTransformer.transformToWorkerCJS(source: source, filename: resolved)
        var maybeCtx: JSContext? = JSContext()
        guard maybeCtx != nil else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
        }
        defer {
            JSSession.vmTeardownLock.withLock {
                maybeCtx = nil
            }
        }
        return autoreleasepool {
            guard let ctx = maybeCtx else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
            }
            var syntaxError: String?
            ctx.exceptionHandler = { _, exc in
                let line = exc?.objectForKeyedSubscript("line")?.toInt32() ?? 0
                let msg = exc?.toString() ?? "SyntaxError"
                syntaxError = line > 0 ? "\(path):\(line): \(msg)" : "\(path): \(msg)"
            }
            ctx.setObject(jsSource, forKeyedSubscript: "__vaCheckSource" as NSString)
            _ = ctx.evaluateScript("new Function('exports', 'require', 'module', '__filename', '__dirname', __vaCheckSource);")
            ctx.exceptionHandler = nil

            if let syntaxError {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(syntaxError)\n")
            }
            return JSExecutionResult(exitCode: 0, stdout: "check ok: \(path)\n", stderr: "")
        }
    }

    private func runTsc(args: [String], cwd: String, env: [String: String], sandbox: SandboxPolicy) -> JSExecutionResult {
        if TypeScriptCheckerRunner.findTypeScriptLibrary(from: cwd, sandbox: sandbox) != nil {
            return TypeScriptCheckerRunner.run(
                args: args,
                cwd: cwd,
                env: env,
                sandbox: sandbox
            )
        }
        if args.contains("--version") || args.contains("-v") {
            return JSExecutionResult(exitCode: 0, stdout: "Version 5.x (VibeArbor OXC Check)\n", stderr: "")
        }
        var targets: [String] = []
        var argIndex = 0
        while argIndex < args.count {
            let arg = args[argIndex]
            if arg == "-p" || arg == "--project" {
                argIndex += 2
                continue
            }
            if !arg.hasPrefix("-") {
                targets.append(arg)
            }
            argIndex += 1
        }
        var filesToCheck: [String] = []
        if !targets.isEmpty {
            filesToCheck = targets
        } else {
            guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: invalid cwd\n")
            }
            if let enumerator = FileManager.default.enumerator(atPath: safeCwd) {
                while let rel = enumerator.nextObject() as? String {
                    if rel.hasPrefix("node_modules/") || rel.contains("/node_modules/") || rel.hasPrefix(".git/") {
                        continue
                    }
                    if rel.hasSuffix(".ts") || rel.hasSuffix(".tsx") || rel.hasSuffix(".mts") {
                        filesToCheck.append(rel)
                    }
                }
            }
        }

        if filesToCheck.isEmpty {
            return JSExecutionResult(exitCode: 0, stdout: "tsc: 0 files checked\n", stderr: "")
        }

        var errors: [String] = []
        for file in filesToCheck.sorted() {
            let res = runCheck(path: file, cwd: cwd, sandbox: sandbox)
            if res.exitCode != 0 {
                errors.append(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        if errors.isEmpty {
            return JSExecutionResult(exitCode: 0, stdout: "tsc: \(filesToCheck.count) file(s) ok\n", stderr: "")
        }
        return JSExecutionResult(exitCode: 1, stdout: "", stderr: errors.joined(separator: "\n") + "\n")
    }

    private func runViteCommand(args: [String]) -> JSExecutionResult {
        if args.contains("--version") || args.contains("-v") {
            return JSExecutionResult(exitCode: 0, stdout: "vite/6.0.0-vibearbor\n", stderr: "")
        }
        return JSExecutionResult(
            exitCode: 0,
            stdout: "Use VibeArbor Dev Server (Preview pane) to run Vite dev/HMR server on iPadOS.\n",
            stderr: ""
        )
    }

    // MARK: - Offline Shim Install (M2 Fallback)

    private func runInstall(
        targetDir: String,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
        let projectDir: String
        switch sandbox.resolvePath(targetDir, relativeTo: cwd) {
        case let .success(p):
            projectDir = p
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        let fm = FileManager.default
        let packageJSONPath = (projectDir as NSString).appendingPathComponent("package.json")
        guard let data = fm.contents(atPath: packageJSONPath) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "error: package.json not found at '\(packageJSONPath)'\n"
            )
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "error: invalid JSON in package.json\n"
            )
        }

        var allDeps: [String: String] = [:]
        if let deps = json["dependencies"] as? [String: String] {
            for (k, v) in deps { allDeps[k] = v }
        }
        if let devDeps = json["devDependencies"] as? [String: String] {
            for (k, v) in devDeps { allDeps[k] = v }
        }

        for pkg in allDeps.keys.sorted() {
            if !BunShimResolver.isBlockedNativeAddon(filename: pkg) && !Self.isSafePackageName(pkg) {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: invalid or unsafe package name '\(pkg)' in package.json\n"
                )
            }
        }

        let nodeModulesDir = (projectDir as NSString).appendingPathComponent("node_modules")
        if fm.fileExists(atPath: nodeModulesDir), let enumerator = fm.enumerator(atPath: nodeModulesDir) {
            while let rel = enumerator.nextObject() as? String {
                if BunShimResolver.isBlockedNativeAddon(filename: rel) {
                    return JSExecutionResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "\(BunShimResolver.nativeAddonErrorMessage(for: rel))\n"
                    )
                }
            }
        }

        let resolution = BunShimResolver.resolveDependencies(allDeps)
        if !resolution.blockedNativePackages.isEmpty {
            let errText = resolution.blockedNativePackages
                .map { BunShimResolver.nativeAddonErrorMessage(for: $0) }
                .joined(separator: "\n")
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(errText)\n")
        }

        let shimsRoot = (nodeModulesDir as NSString).appendingPathComponent(".vibearbor-shims")
        try? fm.createDirectory(atPath: shimsRoot, withIntermediateDirectories: true)

        let prebundledDir = env["VIBEARBOR_PREBUNDLED_SHIMS_DIR"]
            ?? ((sandbox.resolvedRoot as NSString).appendingPathComponent("VibeArborInternal.noindex/bun/prebundled-shims"))

        for pkg in resolution.resolvedPackages.keys.sorted() {
            guard Self.isSafePackageName(pkg) else {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: invalid or unsafe resolved package name '\(pkg)'\n"
                )
            }
            let safeDirName = pkg
                .replacingOccurrences(of: "/", with: "__")
                .replacingOccurrences(of: ":", with: "__")
            let pkgShimDir = (shimsRoot as NSString).appendingPathComponent(safeDirName)
            guard case .success = sandbox.resolvePath(pkgShimDir, relativeTo: projectDir) else {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: shim directory for '\(pkg)' escapes sandbox\n"
                )
            }
            try? fm.createDirectory(atPath: pkgShimDir, withIntermediateDirectories: true)

            let prebundledSource = (prebundledDir as NSString).appendingPathComponent("\(safeDirName).tgz")
            let prebundledTarget = (pkgShimDir as NSString).appendingPathComponent("shim.tgz")
            if fm.fileExists(atPath: prebundledSource) {
                try? fm.removeItem(atPath: prebundledTarget)
                _ = Darwin.clonefile(prebundledSource, prebundledTarget, 0)
            }

            let pkgManifest: [String: Any] = [
                "name": pkg,
                "version": resolution.resolvedPackages[pkg] ?? "*",
                "vibearborShim": true,
            ]
            if let manifestData = try? JSONSerialization.data(withJSONObject: pkgManifest, options: [.prettyPrinted, .sortedKeys]) {
                try? manifestData.write(to: URL(fileURLWithPath: (pkgShimDir as NSString).appendingPathComponent("package.json")))
            }
            let encodedPkgLiteral = Self.jsonStringLiteral(pkg) ?? "\"unknown\""
            let indexJS = pkg == "bun:sqlite"
                ? "module.exports = require('bun:sqlite');\n"
                : "module.exports = { __vibearborShim: true, packageName: \(encodedPkgLiteral) };\n"
            try? indexJS.write(
                toFile: (pkgShimDir as NSString).appendingPathComponent("index.js"),
                atomically: true,
                encoding: .utf8
            )
        }

        let lockPath = (projectDir as NSString).appendingPathComponent("bun.lock")
        let lockStatusLine: String
        if fm.fileExists(atPath: lockPath),
           let existingData = fm.contents(atPath: lockPath),
           BunLockfileCodec.parseIfValid(data: existingData) != nil
        {
            lockStatusLine = "Using existing \(lockPath) (up to date)\n"
        } else {
            let rootWorkspace = BunLockfileWorkspace(
                name: json["name"] as? String,
                version: json["version"] as? String,
                dependencies: (json["dependencies"] as? [String: String]) ?? [:],
                devDependencies: (json["devDependencies"] as? [String: String]) ?? [:],
                optionalDependencies: (json["optionalDependencies"] as? [String: String]) ?? [:],
                peerDependencies: (json["peerDependencies"] as? [String: String]) ?? [:]
            )
            let doc = BunLockfileDocument(
                lockfileVersion: 1,
                configVersion: nil,
                workspaces: ["": rootWorkspace],
                packages: [:],
                hasWorkspacesSection: true
            )
            do {
                let lockData = try BunLockfileCodec.serialize(doc)
                try lockData.write(to: URL(fileURLWithPath: lockPath), options: .atomic)
                lockStatusLine = "Saved \(lockPath)\n"
            } catch {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: failed to write bun.lock: \(error.localizedDescription)\n"
                )
            }
        }

        var out = "vibearbor install (\(Self.runtimeVersion))\n"
        out += "Resolved \(resolution.resolvedPackages.count) package(s)\n"
        for rw in resolution.rewrites {
            let targetLabel = rw.usesWASIHost ? "\(rw.replacementPackage) [WASIHost]" : rw.replacementPackage
            out += "  rewrite: \(rw.originalPackage) -> \(targetLabel)\n"
        }
        out += lockStatusLine
        return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
    }

    private static func isSafePackageName(_ name: String) -> Bool {
        if name == "bun:sqlite" {
            return true
        }
        guard !name.isEmpty, name.count <= 214 else { return false }
        if name.contains("\0") || name.contains("\\") || name.contains("..") {
            return false
        }
        if name.hasPrefix("/") || name.hasSuffix("/") || name.hasPrefix(".") {
            return false
        }
        if name.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return false
        }
        let segments = name.split(separator: "/", omittingEmptySubsequences: false)
        if segments.count == 1 {
            let pkg = String(segments[0])
            return !pkg.isEmpty && !pkg.hasPrefix(".") && !pkg.hasPrefix("_")
                && pkg.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." }
        }
        if segments.count == 2 {
            let scope = String(segments[0])
            let pkg = String(segments[1])
            guard scope.hasPrefix("@"), scope.count > 1, !pkg.isEmpty, !pkg.hasPrefix(".") else {
                return false
            }
            let scopeBody = String(scope.dropFirst())
            let validChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            return scopeBody.unicodeScalars.allSatisfy { validChars.contains($0) }
                && pkg.unicodeScalars.allSatisfy { validChars.contains($0) }
        }
        return false
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard
            let data = try? JSONSerialization.data(withJSONObject: [value]),
            let arrayStr = String(data: data, encoding: .utf8),
            arrayStr.count >= 2
        else {
            return nil
        }
        return String(arrayStr.dropFirst().dropLast())
    }
}
