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
    public static let defaultScriptTimeoutSeconds: TimeInterval = 60.0

    public let moduleCompiler: any JSModuleCompiling
    public let archiveExtractor: any PackageArchiveExtracting
    public let urlSession: URLSession
    public let onServeRequest: (@Sendable (BunServeRegistration) -> String?)?

    public init(
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        archiveExtractor: any PackageArchiveExtracting = NoOpPackageArchiveExtractor(),
        urlSession: URLSession = NpmInstaller.makeDefaultURLSession(),
        onServeRequest: (@Sendable (BunServeRegistration) -> String?)? = nil
    ) {
        self.moduleCompiler = moduleCompiler
        self.archiveExtractor = archiveExtractor
        self.urlSession = urlSession
        self.onServeRequest = onServeRequest
    }

    public func execute(argv: [String], cwd: String, env: [String: String]) -> JSExecutionResult {
        let parsed = parseCommand(argv: argv, cwd: cwd, env: env, cancelCheck: nil)
        switch parsed {
        case let .syncResult(result):
            return result
        case let .packageCommand(subcommand, args, effectiveCwd):
            if env["VIBEARBOR_OFFLINE_SHIM_ONLY"] == "1" && (subcommand == "install" || subcommand == "i") {
                let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
                let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)
                let targetDir = args.first(where: { !$0.hasPrefix("-") }) ?? effectiveCwd
                return runInstall(targetDir: targetDir, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            return runPackageCommandSync(subcommand: subcommand, args: args, cwd: effectiveCwd, env: env)
        }
    }

    public func executeAsync(argv: [String], cwd: String, env: [String: String]) async -> JSExecutionResult {
        if Task.isCancelled {
            return JSExecutionResult(exitCode: 130, stdout: "", stderr: "Command cancelled.\n")
        }

        let cancelFlag = JSCancelFlag()
        let parsed = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                self.parseCommand(
                    argv: argv,
                    cwd: cwd,
                    env: env,
                    cancelCheck: { cancelFlag.isCancelled }
                )
            }.value
        } onCancel: {
            cancelFlag.cancel()
        }

        switch parsed {
        case let .syncResult(result):
            return result
        case let .packageCommand(subcommand, args, effectiveCwd):
            if env["VIBEARBOR_OFFLINE_SHIM_ONLY"] == "1" && (subcommand == "install" || subcommand == "i") {
                let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
                let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)
                let targetDir = args.first(where: { !$0.hasPrefix("-") }) ?? effectiveCwd
                return runInstall(targetDir: targetDir, cwd: effectiveCwd, env: env, sandbox: sandbox)
            }
            return await runPackageCommandAsync(subcommand: subcommand, args: args, cwd: effectiveCwd, env: env)
        }
    }

    private enum ParsedExecution {
        case syncResult(JSExecutionResult)
        case packageCommand(subcommand: String, args: [String], cwd: String)
    }

    private func parseCommand(
        argv: [String],
        cwd: String,
        env: [String: String],
        cancelCheck: (@Sendable () -> Bool)?
    ) -> ParsedExecution {
        let effectiveCwd = cwd.isEmpty ? FileManager.default.currentDirectoryPath : cwd
        let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
        let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)

        var args = argv
        var invokedAsNode = false
        var invokedTool: String = "bun"
        if let first = args.first {
            let cmdName = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            if cmdName == "bun" || cmdName == "node" || cmdName == "bunx" || cmdName == "npx" {
                invokedTool = cmdName
                invokedAsNode = (cmdName == "node" || cmdName == "npx")
                args.removeFirst()
            }
        }

        // Parse global runtime flags (`--bun`, `--preload <file>`, `-r <file>`)
        var preloads: [String] = []
        while let flag = args.first {
            if flag == "--bun" {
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

        guard let sub = args.first else {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.runtimeVersion)\n", stderr: ""))
        }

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
            guard let target = rest.first else {
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun run <file.ts|js>\n"))
            }
            return .syncResult(
                runFile(
                    path: target,
                    scriptArgs: Array(rest.dropFirst()),
                    preloads: preloads,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    cancelCheck: cancelCheck
                )
            )
        case "test", "vitest":
            let opts = TestRunner.parseOptions(from: Array(args.dropFirst()), preloads: preloads)
            return .syncResult(
                TestRunner.runTests(
                    options: opts,
                    cwd: effectiveCwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    cancelCheck: cancelCheck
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
        case "tsc":
            return .syncResult(runTsc(args: Array(args.dropFirst()), cwd: effectiveCwd, sandbox: sandbox))
        case "vite":
            return .syncResult(runViteCommand(args: Array(args.dropFirst())))
        default:
            let hasScriptExt = sub.hasSuffix(".ts") || sub.hasSuffix(".tsx") || sub.hasSuffix(".mts")
                || sub.hasSuffix(".js") || sub.hasSuffix(".jsx") || sub.hasSuffix(".mjs") || sub.hasSuffix(".cjs")
            if invokedAsNode || hasScriptExt {
                return .syncResult(
                    runFile(
                        path: sub,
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
                stderr: "bun: unsupported subcommand '\(sub)'\n"
            ))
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
        env: [String: String]
    ) async -> JSExecutionResult {
        let installer = NpmInstaller(urlSession: urlSession, archiveExtractor: archiveExtractor)
        return await installer.executeCLI(subcommand: subcommand, args: args, cwd: cwd, env: env)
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

        let processArgv = ["bun", resolved] + scriptArgs
        return autoreleasepool {
            guard let session = JSSession(
                cwd: cwd,
                argv: processArgv,
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                onServeRequest: onServeRequest
            ) else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
            }
            defer { session.closeAll() }

            for preload in preloads {
                _ = session.eventLoop.performSync {
                    session.moduleLoader?.loadEntry(filePath: preload)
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
        autoreleasepool {
            guard let session = JSSession(
                cwd: cwd,
                argv: processArgv,
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                onServeRequest: onServeRequest
            ) else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
            }
            defer { session.closeAll() }

            for preload in preloads {
                _ = session.eventLoop.performSync {
                    session.moduleLoader?.loadEntry(filePath: preload)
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

            _ = session.eventLoop.performSync {
                session.moduleLoader?.evalInlineScript(source: source, filename: filename)
            }

            return finalizeSession(session, cancelCheck: cancelCheck)
        }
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

        let outcome = session.drainUntilIdle(timeout: Self.defaultScriptTimeoutSeconds, cancelCheck: cancelCheck)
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
        return autoreleasepool {
            guard let ctx = JSContext() else {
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

            if let syntaxError {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(syntaxError)\n")
            }
            return JSExecutionResult(exitCode: 0, stdout: "check ok: \(path)\n", stderr: "")
        }
    }

    private func runTsc(args: [String], cwd: String, sandbox: SandboxPolicy) -> JSExecutionResult {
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

        let lockPayload = LockfilePayload(
            lockfileVersion: 1,
            runtime: Self.runtimeVersion,
            resolvedPackages: resolution.resolvedPackages,
            rewrites: resolution.rewrites.map {
                LockfileRewrite(
                    from: $0.originalPackage,
                    to: $0.replacementPackage,
                    usesWASIHost: $0.usesWASIHost,
                    reason: $0.reason
                )
            },
            warnings: resolution.warnings
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let lockPath = (projectDir as NSString).appendingPathComponent("vibearbor.lock.json")
        if let lockData = try? encoder.encode(lockPayload) {
            do {
                try lockData.write(to: URL(fileURLWithPath: lockPath))
            } catch {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: failed to write vibearbor.lock.json: \(error.localizedDescription)\n"
                )
            }
        }

        var out = "vibearbor install (\(Self.runtimeVersion))\n"
        out += "Resolved \(resolution.resolvedPackages.count) package(s)\n"
        for rw in resolution.rewrites {
            let targetLabel = rw.usesWASIHost ? "\(rw.replacementPackage) [WASIHost]" : rw.replacementPackage
            out += "  rewrite: \(rw.originalPackage) -> \(targetLabel)\n"
        }
        out += "Wrote \(lockPath)\n"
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

// MARK: - Lockfile Serialization

private struct LockfilePayload: Codable {
    let lockfileVersion: Int
    let runtime: String
    let resolvedPackages: [String: String]
    let rewrites: [LockfileRewrite]
    let warnings: [String]
}

private struct LockfileRewrite: Codable {
    let from: String
    let to: String
    let usesWASIHost: Bool
    let reason: String
}
