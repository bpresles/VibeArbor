import Darwin
import Foundation
import JavaScriptCore
import SQLite3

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

/// Real Apple `JavaScriptCore` + `SQLite3` runtime powering `bun` / `node` commands on iPadOS without JIT.
public final class VibeArborJSRuntime: @unchecked Sendable {
    public static let runtimeVersion = "1.5.0-vibearbor-jsc (Apple JavaScriptCore + SQLite3)"

    public let moduleCompiler: any JSModuleCompiling
    public let archiveExtractor: any PackageArchiveExtracting
    public let urlSession: URLSession

    public init(
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        archiveExtractor: any PackageArchiveExtracting = NoOpPackageArchiveExtractor(),
        urlSession: URLSession = NpmInstaller.makeDefaultURLSession()
    ) {
        self.moduleCompiler = moduleCompiler
        self.archiveExtractor = archiveExtractor
        self.urlSession = urlSession
    }

    public func execute(argv: [String], cwd: String, env: [String: String]) -> JSExecutionResult {
        let parsed = parseCommand(argv: argv, cwd: cwd, env: env)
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
        let parsed = parseCommand(argv: argv, cwd: cwd, env: env)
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

    private func parseCommand(argv: [String], cwd: String, env: [String: String]) -> ParsedExecution {
        let effectiveCwd = cwd.isEmpty ? FileManager.default.currentDirectoryPath : cwd
        let sandboxRoot = env["VIBEARBOR_SANDBOX_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? effectiveCwd
        let sandbox = SandboxPolicy(sandboxRoot: sandboxRoot)

        var args = argv
        var invokedAsNode = false
        if let first = args.first {
            let cmdName = URL(fileURLWithPath: first).lastPathComponent
            if cmdName == "bun" || cmdName == "node" || cmdName == "bunx" || cmdName == "npx" {
                invokedAsNode = (cmdName == "node" || cmdName == "npx")
                args.removeFirst()
            }
        }

        guard let sub = args.first else {
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.runtimeVersion)\n", stderr: ""))
        }

        switch sub {
        case "--version", "-v":
            return .syncResult(JSExecutionResult(exitCode: 0, stdout: "\(Self.runtimeVersion)\n", stderr: ""))
        case "eval", "-e":
            let code = args.dropFirst().joined(separator: " ")
            return .syncResult(runScript(source: code, filename: "<eval>", cwd: effectiveCwd, env: env, sandbox: sandbox))
        case "run":
            guard let target = args.dropFirst().first else {
                return .syncResult(JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun run <file.ts|js>\n"))
            }
            return .syncResult(runFile(path: target, cwd: effectiveCwd, env: env, sandbox: sandbox))
        case "test":
            return .syncResult(runTests(targets: Array(args.dropFirst()), cwd: effectiveCwd, env: env, sandbox: sandbox))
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
        default:
            if invokedAsNode || sub.hasSuffix(".ts") || sub.hasSuffix(".js") || sub.hasSuffix(".mts") || sub.hasSuffix(".mjs") {
                return .syncResult(runFile(path: sub, cwd: effectiveCwd, env: env, sandbox: sandbox))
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
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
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
        return runScript(source: source, filename: resolved, cwd: cwd, env: env, sandbox: sandbox)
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

        let jsSource = TypeScriptStripper.strip(source)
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
        _ = ctx.evaluateScript("new Function(__vaCheckSource);")

        if let syntaxError {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(syntaxError)\n")
        }
        return JSExecutionResult(exitCode: 0, stdout: "check ok: \(path)\n", stderr: "")
    }

    private func runScript(
        source: String,
        filename: String,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
        guard let session = JSSession(cwd: cwd, env: env, sandbox: sandbox) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create JSContext\n")
        }
        defer { session.closeAll() }

        let jsSource = TypeScriptStripper.strip(source)
        _ = session.context.evaluateScript(jsSource, withSourceURL: URL(fileURLWithPath: filename))

        if let error = session.lastError {
            return JSExecutionResult(exitCode: 1, stdout: session.stdout, stderr: "\(session.stderr)\(error)\n")
        }
        return JSExecutionResult(exitCode: 0, stdout: session.stdout, stderr: session.stderr)
    }

    private func runTests(
        targets: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
        let files: [String]
        switch discoverTestFiles(targets: targets, cwd: cwd, sandbox: sandbox) {
        case let .success(found):
            files = found
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        if files.isEmpty {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: no test files found\n")
        }

        var totalPass = 0
        var totalFail = 0
        var stdout = ""
        var stderr = ""

        for file in files {
            guard let rawSource = try? String(contentsOfFile: file, encoding: .utf8) else {
                totalFail += 1
                stderr += "error: unable to read test file '\(file)'\n"
                continue
            }

            guard let session = JSSession(cwd: cwd, env: env, sandbox: sandbox) else {
                totalFail += 1
                stderr += "error: failed to create JSContext for '\(file)'\n"
                continue
            }
            defer { session.closeAll() }

            _ = session.context.evaluateScript(Self.testHarnessJS)
            let stripped = TypeScriptStripper.strip(rawSource)
            _ = session.context.evaluateScript(stripped, withSourceURL: URL(fileURLWithPath: file))

            if let loadError = session.lastError {
                totalFail += 1
                stderr += "✗ \(file): \(loadError)\n"
                continue
            }

            let summaryVal = session.context.evaluateScript("__vaRunCollectedTests()")
            let passCount = Int(summaryVal?.objectForKeyedSubscript("passed")?.toInt32() ?? 0)
            let failCount = Int(summaryVal?.objectForKeyedSubscript("failed")?.toInt32() ?? 0)
            totalPass += passCount
            totalFail += failCount

            stdout += session.stdout
            stderr += session.stderr
        }

        stdout += "\n \(totalPass) pass\n \(totalFail) fail\n"
        return JSExecutionResult(exitCode: totalFail > 0 ? 1 : 0, stdout: stdout, stderr: stderr)
    }

    private func discoverTestFiles(
        targets: [String],
        cwd: String,
        sandbox: SandboxPolicy
    ) -> Result<[String], SandboxError> {
        let fm = FileManager.default
        let searchRoots: [String]
        if targets.isEmpty {
            searchRoots = [cwd]
        } else {
            var resolvedRoots: [String] = []
            for target in targets {
                switch sandbox.resolvePath(target, relativeTo: cwd) {
                case let .success(p):
                    resolvedRoots.append(p)
                case let .failure(err):
                    return .failure(err)
                }
            }
            searchRoots = resolvedRoots
        }

        var collected: [String] = []
        for root in searchRoots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                collected.append(root)
                continue
            }
            guard let enumerator = fm.enumerator(atPath: root) else { continue }
            while let rel = enumerator.nextObject() as? String {
                if rel.hasPrefix("node_modules/") || rel.hasPrefix(".git/") || rel.contains("/node_modules/") {
                    continue
                }
                let name = (rel as NSString).lastPathComponent
                if name.hasSuffix(".test.ts") || name.hasSuffix(".test.js")
                    || name.hasSuffix(".spec.ts") || name.hasSuffix(".spec.js")
                {
                    let full = (root as NSString).appendingPathComponent(rel)
                    if case let .success(safePath) = sandbox.resolvePath(full, relativeTo: cwd) {
                        collected.append(safePath)
                    }
                }
            }
        }
        return .success(collected.sorted())
    }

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

        // Validate dependency package names before any filesystem or shim operations.
        for pkg in allDeps.keys.sorted() {
            if !BunShimResolver.isBlockedNativeAddon(filename: pkg) && !Self.isSafePackageName(pkg) {
                return JSExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "error: invalid or unsafe package name '\(pkg)' in package.json\n"
                )
            }
        }

        // Also scan existing node_modules for forbidden native addons (.node/.dylib/.so/.dll).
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

// MARK: - Sandbox Policy

private enum SandboxError: Error, LocalizedError {
    case protectedDatabasePath(String)
    case outsideSandbox(String)

    var errorDescription: String? {
        switch self {
        case let .protectedDatabasePath(path):
            return "sandbox error: access to protected database path '\(path)' is denied"
        case let .outsideSandbox(path):
            return "sandbox error: path '\(path)' escapes sandbox root"
        }
    }
}

private struct SandboxPolicy {
    let resolvedRoot: String

    init(sandboxRoot: String) {
        self.resolvedRoot = (try? Self.normalize(sandboxRoot)) ?? "/"
    }

    func resolvePath(_ path: String, relativeTo cwd: String) -> Result<String, SandboxError> {
        let candidate: String
        if (path as NSString).isAbsolutePath {
            candidate = path
        } else {
            candidate = (cwd as NSString).appendingPathComponent(path)
        }
        guard let normalized = try? Self.normalize(candidate) else {
            return .failure(.outsideSandbox(path))
        }

        if normalized == "/VibeArborInternal.noindex/db"
            || normalized.contains("/VibeArborInternal.noindex/db/")
            || normalized.hasSuffix("/VibeArborInternal.noindex/db")
        {
            return .failure(.protectedDatabasePath(path))
        }

        if normalized != resolvedRoot && !normalized.hasPrefix(resolvedRoot + "/") {
            return .failure(.outsideSandbox(path))
        }

        return .success(normalized)
    }

    /// Walks path components left-to-right from root, resolving every existing symlink prefix
    /// before interpreting `..` or appending non-existent leaf components.
    private static func normalize(_ rawPath: String) throws -> String {
        var queue = rawPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var resolvedPrefix: [String] = []
        var missingTail: [String] = []
        var symlinkHops = 0

        while !queue.isEmpty {
            let component = queue.removeFirst()
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !missingTail.isEmpty {
                    missingTail.removeLast()
                } else if !resolvedPrefix.isEmpty {
                    resolvedPrefix.removeLast()
                }
                continue
            }

            if !missingTail.isEmpty {
                missingTail.append(component)
                continue
            }

            let candidate = "/" + (resolvedPrefix + [component]).joined(separator: "/")
            var st = stat()
            if lstat(candidate, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    symlinkHops += 1
                    if symlinkHops > 40 {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    guard let linkTarget = readSymlinkTarget(at: candidate) else {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    let targetComponents = linkTarget
                        .split(separator: "/", omittingEmptySubsequences: true)
                        .map(String.init)
                    if linkTarget.hasPrefix("/") {
                        resolvedPrefix.removeAll()
                    }
                    queue = targetComponents + queue
                } else {
                    resolvedPrefix.append(component)
                }
            } else if errno == ENOENT {
                missingTail.append(component)
            } else {
                throw SandboxError.outsideSandbox(rawPath)
            }
        }

        let allComponents = resolvedPrefix + missingTail
        return allComponents.isEmpty ? "/" : "/" + allComponents.joined(separator: "/")
    }

    private static func readSymlinkTarget(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = readlink(path, &buffer, Int(PATH_MAX))
        guard len >= 0 else { return nil }
        buffer[len] = 0
        let bytes = buffer.prefix(len).map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}

// MARK: - SQLite3 Bridge + JSContext Session

private final class SQLiteHandle {
    var db: OpaquePointer?

    init(db: OpaquePointer?) {
        self.db = db
    }

    func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    deinit {
        close()
    }
}

private final class JSSession {
    let context: JSContext
    let cwd: String
    let sandbox: SandboxPolicy
    var stdout: String = ""
    var stderr: String = ""
    var lastError: String?
    private var databases: [Int: SQLiteHandle] = [:]
    private var nextDBID: Int = 1

    init?(cwd: String, env: [String: String], sandbox: SandboxPolicy) {
        guard let ctx = JSContext() else {
            return nil
        }
        self.context = ctx
        self.cwd = cwd
        self.sandbox = sandbox
        installBindings(env: env)
    }

    func closeAll() {
        for handle in databases.values {
            handle.close()
        }
        databases.removeAll()
    }

    private func installBindings(env: [String: String]) {
        context.exceptionHandler = { [weak self] _, exception in
            self?.lastError = exception?.toString() ?? "Unknown JavaScript exception"
        }

        let logStdout: @convention(block) (String) -> Void = { [weak self] text in
            self?.stdout += text + "\n"
        }
        let logStderr: @convention(block) (String) -> Void = { [weak self] text in
            self?.stderr += text + "\n"
        }
        context.setObject(logStdout, forKeyedSubscript: "__vaStdout" as NSString)
        context.setObject(logStderr, forKeyedSubscript: "__vaStderr" as NSString)

        let readFileBlock: @convention(block) (String) -> Any = { [weak self] path in
            guard let self else { return NSNull() }
            switch self.sandbox.resolvePath(path, relativeTo: self.cwd) {
            case let .success(safe):
                return (try? String(contentsOfFile: safe, encoding: .utf8)) as Any
            case let .failure(err):
                self.throwJS(err.localizedDescription)
                return NSNull()
            }
        }
        let fileExistsBlock: @convention(block) (String) -> Bool = { [weak self] path in
            guard let self else { return false }
            guard case let .success(safe) = self.sandbox.resolvePath(path, relativeTo: self.cwd) else {
                return false
            }
            return FileManager.default.fileExists(atPath: safe)
        }
        let writeFileBlock: @convention(block) (String, String) -> Bool = { [weak self] path, content in
            guard let self else { return false }
            switch self.sandbox.resolvePath(path, relativeTo: self.cwd) {
            case let .success(safe):
                let parent = (safe as NSString).deletingLastPathComponent
                try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                do {
                    try content.write(toFile: safe, atomically: true, encoding: .utf8)
                    return true
                } catch {
                    self.throwJS("write failed: \(error.localizedDescription)")
                    return false
                }
            case let .failure(err):
                self.throwJS(err.localizedDescription)
                return false
            }
        }

        context.setObject(readFileBlock, forKeyedSubscript: "__vaReadFile" as NSString)
        context.setObject(fileExistsBlock, forKeyedSubscript: "__vaFileExists" as NSString)
        context.setObject(writeFileBlock, forKeyedSubscript: "__vaWriteFile" as NSString)

        let sqliteOpenBlock: @convention(block) (String) -> Int = { [weak self] path in
            guard let self else { return -1 }
            let targetPath: String
            if path == ":memory:" || path.isEmpty {
                targetPath = ":memory:"
            } else {
                switch self.sandbox.resolvePath(path, relativeTo: self.cwd) {
                case let .success(safe):
                    let parent = (safe as NSString).deletingLastPathComponent
                    try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                    targetPath = safe
                case let .failure(err):
                    self.throwJS(err.localizedDescription)
                    return -1
                }
            }
            var dbPtr: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let rc = sqlite3_open_v2(targetPath, &dbPtr, flags, nil)
            if rc != SQLITE_OK {
                let msg = dbPtr.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open failed (\(rc))"
                if let dbPtr { sqlite3_close_v2(dbPtr) }
                self.throwJS(msg)
                return -1
            }
            let id = self.nextDBID
            self.nextDBID += 1
            self.databases[id] = SQLiteHandle(db: dbPtr)
            return id
        }

        let sqliteExecBlock: @convention(block) (Int, String) -> Bool = { [weak self] dbId, sql in
            guard let self else { return false }
            guard let db = self.databases[dbId]?.db else {
                self.throwJS("SQLite database is closed")
                return false
            }
            var errMsgPtr: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsgPtr)
            if rc != SQLITE_OK {
                let msg = errMsgPtr.map { String(cString: $0) } ?? "sqlite3_exec failed (\(rc))"
                if let errMsgPtr { sqlite3_free(errMsgPtr) }
                self.throwJS(msg)
                return false
            }
            return true
        }

        let sqliteQueryBlock: @convention(block) (Int, String, JSValue) -> Any = { [weak self] dbId, sql, paramsVal in
            guard let self else { return NSNull() }
            guard let db = self.databases[dbId]?.db else {
                self.throwJS("SQLite database is closed")
                return NSNull()
            }
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                let msg = String(cString: sqlite3_errmsg(db))
                self.throwJS(msg)
                return NSNull()
            }
            defer { sqlite3_finalize(stmt) }

            let params = (paramsVal.toArray() ?? [])
            if let bindErr = Self.bindParameters(stmt: stmt, params: params) {
                self.throwJS(bindErr)
                return NSNull()
            }

            let colCount = Int(sqlite3_column_count(stmt))
            var rows: [[String: Any]] = []

            while true {
                let stepRC = sqlite3_step(stmt)
                if stepRC == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    for col in 0..<colCount {
                        let colIndex = Int32(col)
                        let colName = sqlite3_column_name(stmt, colIndex).map { String(cString: $0) } ?? "col\(col)"
                        switch sqlite3_column_type(stmt, colIndex) {
                        case SQLITE_INTEGER:
                            row[colName] = sqlite3_column_int64(stmt, colIndex)
                        case SQLITE_FLOAT:
                            row[colName] = sqlite3_column_double(stmt, colIndex)
                        case SQLITE_TEXT:
                            if let ptr = sqlite3_column_text(stmt, colIndex) {
                                row[colName] = String(cString: ptr)
                            } else {
                                row[colName] = ""
                            }
                        case SQLITE_BLOB:
                            let bytesLen = Int(sqlite3_column_bytes(stmt, colIndex))
                            if let ptr = sqlite3_column_blob(stmt, colIndex), bytesLen > 0 {
                                let data = Data(bytes: ptr, count: bytesLen)
                                row[colName] = [UInt8](data)
                            } else {
                                row[colName] = [UInt8]()
                            }
                        default:
                            row[colName] = NSNull()
                        }
                    }
                    rows.append(row)
                } else if stepRC == SQLITE_DONE {
                    break
                } else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    self.throwJS(msg)
                    return NSNull()
                }
            }
            return rows
        }

        let sqliteRunBlock: @convention(block) (Int, String, JSValue) -> Any = { [weak self] dbId, sql, paramsVal in
            guard let self else { return NSNull() }
            guard let db = self.databases[dbId]?.db else {
                self.throwJS("SQLite database is closed")
                return NSNull()
            }
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                let msg = String(cString: sqlite3_errmsg(db))
                self.throwJS(msg)
                return NSNull()
            }
            defer { sqlite3_finalize(stmt) }

            let params = (paramsVal.toArray() ?? [])
            if let bindErr = Self.bindParameters(stmt: stmt, params: params) {
                self.throwJS(bindErr)
                return NSNull()
            }

            while true {
                let stepRC = sqlite3_step(stmt)
                if stepRC == SQLITE_ROW {
                    continue
                } else if stepRC == SQLITE_DONE {
                    break
                } else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    self.throwJS(msg)
                    return NSNull()
                }
            }
            return [
                "changes": Int(sqlite3_changes(db)),
                "lastInsertRowid": sqlite3_last_insert_rowid(db),
            ]
        }

        let sqliteCloseBlock: @convention(block) (Int) -> Void = { [weak self] dbId in
            self?.databases.removeValue(forKey: dbId)?.close()
        }

        context.setObject(sqliteOpenBlock, forKeyedSubscript: "__vaSQLiteOpen" as NSString)
        context.setObject(sqliteExecBlock, forKeyedSubscript: "__vaSQLiteExec" as NSString)
        context.setObject(sqliteQueryBlock, forKeyedSubscript: "__vaSQLiteQuery" as NSString)
        context.setObject(sqliteRunBlock, forKeyedSubscript: "__vaSQLiteRun" as NSString)
        context.setObject(sqliteCloseBlock, forKeyedSubscript: "__vaSQLiteClose" as NSString)

        context.setObject(env, forKeyedSubscript: "__vaEnv" as NSString)
        context.setObject(cwd, forKeyedSubscript: "__vaCwd" as NSString)
        context.setObject(VibeArborJSRuntime.runtimeVersion, forKeyedSubscript: "__vaVersion" as NSString)

        _ = context.evaluateScript(Self.bootstrapJS)
    }

    private func throwJS(_ message: String) {
        context.exception = JSValue(newErrorFromMessage: message, in: context)
    }

    private static func bindParameters(stmt: OpaquePointer, params: [Any]) -> String? {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, val) in params.enumerated() {
            let bindIdx = Int32(idx + 1)
            let rc: Int32
            if val is NSNull {
                rc = sqlite3_bind_null(stmt, bindIdx)
            } else if let num = val as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    rc = sqlite3_bind_int64(stmt, bindIdx, num.boolValue ? 1 : 0)
                } else if CFNumberIsFloatType(num) {
                    rc = sqlite3_bind_double(stmt, bindIdx, num.doubleValue)
                } else {
                    rc = sqlite3_bind_int64(stmt, bindIdx, num.int64Value)
                }
            } else if let str = val as? String {
                rc = sqlite3_bind_text(stmt, bindIdx, str, -1, transient)
            } else {
                let desc = String(describing: val)
                rc = sqlite3_bind_text(stmt, bindIdx, desc, -1, transient)
            }
            if rc != SQLITE_OK {
                return "sqlite3_bind failed at index \(bindIdx) (code \(rc))"
            }
        }
        return nil
    }

    private static let bootstrapJS = """
    var globalThis = this;
    function __vaFormatArg(v) {
        if (v === null) return "null";
        if (v === undefined) return "undefined";
        if (typeof v === "string") return v;
        if (typeof v === "object") {
            try { return JSON.stringify(v); } catch (_) { return String(v); }
        }
        return String(v);
    }
    var console = {
        log: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStdout(parts.join(" "));
        },
        warn: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStderr(parts.join(" "));
        },
        error: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStderr(parts.join(" "));
        }
    };
    var process = {
        env: __vaEnv,
        cwd: function() { return __vaCwd; },
        platform: "ios",
        arch: "arm64",
        version: "v22.0.0"
    };
    function SQLiteStatement(dbId, sql) {
        this._dbId = dbId;
        this._sql = sql;
    }
    SQLiteStatement.prototype.all = function() {
        var params = Array.prototype.slice.call(arguments);
        if (params.length === 1 && Array.isArray(params[0])) params = params[0];
        return __vaSQLiteQuery(this._dbId, this._sql, params);
    };
    SQLiteStatement.prototype.get = function() {
        var rows = this.all.apply(this, arguments);
        return (rows && rows.length > 0) ? rows[0] : null;
    };
    SQLiteStatement.prototype.run = function() {
        var params = Array.prototype.slice.call(arguments);
        if (params.length === 1 && Array.isArray(params[0])) params = params[0];
        return __vaSQLiteRun(this._dbId, this._sql, params);
    };
    function SQLiteDatabase(path) {
        this._id = __vaSQLiteOpen(path || ":memory:");
    }
    SQLiteDatabase.prototype.exec = function(sql) {
        __vaSQLiteExec(this._id, sql);
        return this;
    };
    SQLiteDatabase.prototype.run = function(sql) {
        var params = Array.prototype.slice.call(arguments, 1);
        if (params.length === 1 && Array.isArray(params[0])) params = params[0];
        return __vaSQLiteRun(this._id, sql, params);
    };
    SQLiteDatabase.prototype.query = function(sql) {
        return new SQLiteStatement(this._id, sql);
    };
    SQLiteDatabase.prototype.prepare = function(sql) {
        return new SQLiteStatement(this._id, sql);
    };
    SQLiteDatabase.prototype.close = function() {
        if (this._id >= 0) {
            __vaSQLiteClose(this._id);
            this._id = -1;
        }
    };
    var Bun = {
        version: __vaVersion,
        env: __vaEnv,
        Database: SQLiteDatabase,
        file: function(path) {
            return {
                text: function() { return Promise.resolve(__vaReadFile(path)); },
                json: function() { return Promise.resolve(JSON.parse(__vaReadFile(path))); },
                exists: function() { return Promise.resolve(__vaFileExists(path)); }
            };
        },
        write: function(path, text) {
            __vaWriteFile(path, String(text));
            return Promise.resolve(String(text).length);
        }
    };
    function require(specifier) {
        if (specifier === "bun:sqlite" || specifier === "better-sqlite3" || specifier === "sqlite3") {
            return { Database: SQLiteDatabase, default: SQLiteDatabase };
        }
        if (specifier === "bun:test") {
            return {
                describe: typeof describe === "function" ? describe : undefined,
                test: typeof test === "function" ? test : undefined,
                it: typeof it === "function" ? it : undefined,
                expect: typeof expect === "function" ? expect : undefined,
                beforeEach: typeof beforeEach === "function" ? beforeEach : undefined,
                afterEach: typeof afterEach === "function" ? afterEach : undefined,
            };
        }
        throw new Error("Module not found in VibeArbor JSC runtime: " + specifier);
    }
    """
}

// MARK: - Built-in `bun test` Runner

private extension VibeArborJSRuntime {
    static let testHarnessJS = """
    var __vaSuites = [];
    var __vaCurrentSuite = { name: "", beforeEach: [], afterEach: [], tests: [] };
    __vaSuites.push(__vaCurrentSuite);

    function describe(name, fn) {
        var prev = __vaCurrentSuite;
        var suite = { name: name, beforeEach: prev.beforeEach.slice(), afterEach: prev.afterEach.slice(), tests: [] };
        __vaSuites.push(suite);
        __vaCurrentSuite = suite;
        try { fn(); } finally { __vaCurrentSuite = prev; }
    }
    function beforeEach(fn) { __vaCurrentSuite.beforeEach.push(fn); }
    function afterEach(fn) { __vaCurrentSuite.afterEach.push(fn); }
    function test(name, fn) { __vaCurrentSuite.tests.push({ name: name, fn: fn }); }
    var it = test;

    function __vaDeepEqual(a, b) {
        if (a === b) return true;
        if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false;
        if (Array.isArray(a) !== Array.isArray(b)) return false;
        var keysA = Object.keys(a);
        var keysB = Object.keys(b);
        if (keysA.length !== keysB.length) return false;
        for (var i = 0; i < keysA.length; i++) {
            var k = keysA[i];
            if (!Object.prototype.hasOwnProperty.call(b, k) || !__vaDeepEqual(a[k], b[k])) return false;
        }
        return true;
    }

    function expect(actual) {
        function makeMatchers(negated) {
            function check(cond, msg) {
                var ok = negated ? !cond : cond;
                if (!ok) throw new Error(msg);
            }
            return {
                toBe: function(expected) {
                    check(actual === expected, "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to be " + __vaFormatArg(expected));
                },
                toEqual: function(expected) {
                    check(__vaDeepEqual(actual, expected), "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to equal " + __vaFormatArg(expected));
                },
                toStrictEqual: function(expected) {
                    check(__vaDeepEqual(actual, expected), "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to strictly equal " + __vaFormatArg(expected));
                },
                toContain: function(item) {
                    var found = false;
                    if (typeof actual === "string") found = actual.indexOf(item) !== -1;
                    else if (Array.isArray(actual)) found = actual.indexOf(item) !== -1;
                    check(found, "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to contain " + __vaFormatArg(item));
                },
                toBeTruthy: function() {
                    check(Boolean(actual), "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to be truthy");
                },
                toBeFalsy: function() {
                    check(!Boolean(actual), "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to be falsy");
                },
                toBeNull: function() {
                    check(actual === null, "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to be null");
                },
                toBeUndefined: function() {
                    check(actual === undefined, "Expected " + __vaFormatArg(actual) + (negated ? " not" : "") + " to be undefined");
                },
                toBeDefined: function() {
                    check(actual !== undefined, "Expected value to be defined");
                },
                toBeGreaterThan: function(n) {
                    check(actual > n, "Expected " + actual + " > " + n);
                },
                toBeLessThan: function(n) {
                    check(actual < n, "Expected " + actual + " < " + n);
                },
                toHaveLength: function(n) {
                    check(actual && actual.length === n, "Expected length " + n + " but got " + (actual ? actual.length : "none"));
                },
                toThrow: function() {
                    var threw = false;
                    try { actual(); } catch (_) { threw = true; }
                    check(threw, negated ? "Expected function not to throw" : "Expected function to throw");
                }
            };
        }
        var m = makeMatchers(false);
        m.not = makeMatchers(true);
        return m;
    }

    function __vaRunCollectedTests() {
        var passed = 0;
        var failed = 0;
        for (var s = 0; s < __vaSuites.length; s++) {
            var suite = __vaSuites[s];
            for (var t = 0; t < suite.tests.length; t++) {
                var tc = suite.tests[t];
                var label = suite.name ? (suite.name + " > " + tc.name) : tc.name;
                try {
                    for (var b = 0; b < suite.beforeEach.length; b++) suite.beforeEach[b]();
                    tc.fn();
                    for (var a = 0; a < suite.afterEach.length; a++) suite.afterEach[a]();
                    passed++;
                    __vaStdout("✓ " + label);
                } catch (err) {
                    failed++;
                    __vaStderr("✗ " + label + ": " + (err && err.message ? err.message : String(err)));
                }
            }
        }
        return { passed: passed, failed: failed };
    }
    """
}

// MARK: - Lightweight TypeScript Stripper

enum TypeScriptStripper {
    /// Strips common TypeScript syntax (`import` of `bun:sqlite`, `interface`, `type`, parameter/return/var annotations, `as Type`)
    /// while preserving string literals, template literals, and comments.
    static func strip(_ source: String) -> String {
        var result = rewriteModuleImports(source)
        result = stripInterfaceAndTypeBlocks(result)
        result = stripInlineTypeAnnotations(result)
        return result
    }

    private static func rewriteModuleImports(_ source: String) -> String {
        var outLines: [String] = []
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            var text = String(line)
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("import ") && (trimmed.contains("\"bun:sqlite\"") || trimmed.contains("'bun:sqlite'")) {
                if trimmed.range(of: #"^import\s+\{([^}]+)\}\s+from\s+["']bun:sqlite["']\s*;?$"#, options: .regularExpression) != nil {
                    let inner = trimmed
                        .replacingOccurrences(of: #"^import\s+\{"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\}\s+from\s+["']bun:sqlite["']\s*;?$"#, with: "", options: .regularExpression)
                    text = "var {\(inner)} = require(\"bun:sqlite\");"
                } else if trimmed.range(of: #"^import\s+([A-Za-z_$][A-Za-z0-9_$]*)\s+from\s+["']bun:sqlite["']\s*;?$"#, options: .regularExpression) != nil {
                    let ident = trimmed
                        .replacingOccurrences(of: #"^import\s+"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\s+from\s+["']bun:sqlite["']\s*;?$"#, with: "", options: .regularExpression)
                    text = "var \(ident) = require(\"bun:sqlite\").Database;"
                } else if trimmed.range(of: #"^import\s+\*\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)\s+from\s+["']bun:sqlite["']\s*;?$"#, options: .regularExpression) != nil {
                    let ident = trimmed
                        .replacingOccurrences(of: #"^import\s+\*\s+as\s+"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\s+from\s+["']bun:sqlite["']\s*;?$"#, with: "", options: .regularExpression)
                    text = "var \(ident) = require(\"bun:sqlite\");"
                }
            } else if trimmed.hasPrefix("import ") && (trimmed.contains("\"bun:test\"") || trimmed.contains("'bun:test'")) {
                if trimmed.range(of: #"^import\s+\{([^}]+)\}\s+from\s+["']bun:test["']\s*;?$"#, options: .regularExpression) != nil {
                    let inner = trimmed
                        .replacingOccurrences(of: #"^import\s+\{"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\}\s+from\s+["']bun:test["']\s*;?$"#, with: "", options: .regularExpression)
                    text = "var {\(inner)} = require(\"bun:test\");"
                } else {
                    text = ""
                }
            } else if trimmed.hasPrefix("import type ") {
                text = ""
            } else if trimmed.hasPrefix("export ") {
                if trimmed.hasPrefix("export default ") {
                    text = text.replacingOccurrences(of: #"^\s*export\s+default\s+"#, with: "", options: .regularExpression)
                } else if !trimmed.hasPrefix("export type ") && !trimmed.hasPrefix("export interface ") {
                    text = text.replacingOccurrences(of: #"^\s*export\s+"#, with: "", options: .regularExpression)
                }
            }
            outLines.append(text)
        }
        return outLines.joined(separator: "\n")
    }

    private static func stripInterfaceAndTypeBlocks(_ source: String) -> String {
        let chars = Array(source)
        var out: [Character] = []
        var i = 0
        let n = chars.count

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            let atStatementStart = i == 0 || chars[i - 1] == "\n" || chars[i - 1] == ";" || chars[i - 1] == " " || chars[i - 1] == "\t"
            if atStatementStart {
                if matchesKeyword(chars, at: i, keyword: "export") {
                    var j = skipWhitespace(chars, from: i + 6)
                    if matchesKeyword(chars, at: j, keyword: "interface") {
                        j = skipBalancedBlock(chars, from: j)
                        i = j
                        continue
                    }
                    if matchesKeyword(chars, at: j, keyword: "type") {
                        j = skipTypeAlias(chars, from: j)
                        i = j
                        continue
                    }
                } else if matchesKeyword(chars, at: i, keyword: "interface") {
                    i = skipBalancedBlock(chars, from: i)
                    continue
                } else if matchesKeyword(chars, at: i, keyword: "type") {
                    let afterType = skipWhitespace(chars, from: i + 4)
                    if afterType < n && isIdentStart(chars[afterType]) {
                        i = skipTypeAlias(chars, from: i)
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }

        return String(out)
    }

    private static func stripInlineTypeAnnotations(_ source: String) -> String {
        var result = source
        // Strip variable declaration types: `(const|let|var) ident: Type =`
        let varPattern = #"\b(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*[^=;{}()\n]+(?==)"#
        result = replaceOutsideLiterals(in: result, pattern: varPattern) { match, ns in
            let full = ns.substring(with: match.range)
            if let colonIdx = full.firstIndex(of: ":") {
                return String(full[..<colonIdx])
            }
            return full
        }

        // Strip function return types: `): ReturnType {` or `): ReturnType =>`
        let retPattern = #"\)\s*:\s*[A-Za-z_$][A-Za-z0-9_$<>\[\]|&\s,\.?]*(?=\s*(?:\{|=>))"#
        result = replaceOutsideLiterals(in: result, pattern: retPattern) { _, _ in ")" }

        // Strip parameter type annotations inside `(...)` when followed by `,` or `)` or `=`
        let paramPattern = #"([\(,]\s*[A-Za-z_$][A-Za-z0-9_$]*)\??\s*:\s*[A-Za-z_$][A-Za-z0-9_$<>\[\]|&\s\.]*(?=\s*(?:[,)=]))"#
        result = replaceOutsideLiterals(in: result, pattern: paramPattern) { match, ns in
            ns.substring(with: match.range(at: 1))
        }

        // Strip `as Type` assertions (including `as { name: string }`, `as Foo<Bar>`, `as const`)
        result = stripAsAssertions(result)

        return result
    }

    private static func stripAsAssertions(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            if matchesKeyword(chars, at: i, keyword: "as"),
               i > 0,
               chars[i - 1].isWhitespace || chars[i - 1] == ")" || chars[i - 1] == "]" || chars[i - 1] == "}"
            {
                let afterAs = i + 2
                if afterAs < n, chars[afterAs].isWhitespace {
                    let typeStart = skipWhitespace(chars, from: afterAs)
                    if let typeEnd = skipTypeExpression(chars, from: typeStart) {
                        // Trim trailing horizontal spaces before `as`
                        while let last = out.last, last == " " || last == "\t" {
                            out.removeLast()
                        }
                        i = typeEnd
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func skipTypeExpression(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        var i = start
        guard i < n else { return nil }

        var matchedAny = false
        while i < n {
            let c = chars[i]
            if c == "{" || c == "(" || c == "[" {
                guard let end = skipBalancedPair(chars, from: i, open: c) else { break }
                i = end
                matchedAny = true
            } else if isIdentStart(c) {
                i += 1
                while i < n && (isIdentCont(chars[i]) || chars[i] == ".") {
                    i += 1
                }
                if i < n && chars[i] == "<" {
                    if let end = skipBalancedPair(chars, from: i, open: "<") {
                        i = end
                    }
                }
                matchedAny = true
            } else {
                break
            }

            while i + 1 < n && chars[i] == "[" && chars[i + 1] == "]" {
                i += 2
            }

            let next = skipWhitespace(chars, from: i)
            if next < n && (chars[next] == "|" || chars[next] == "&") {
                i = skipWhitespace(chars, from: next + 1)
                continue
            }
            break
        }

        return matchedAny ? i : nil
    }

    private static func skipBalancedPair(_ chars: [Character], from start: Int, open: Character) -> Int? {
        let close: Character = switch open {
        case "{": "}"
        case "(": ")"
        case "[": "]"
        case "<": ">"
        default: "}"
        }
        var i = start
        let n = chars.count
        guard i < n, chars[i] == open else { return nil }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == open {
                depth += 1
            } else if chars[i] == close {
                depth -= 1
                if depth == 0 {
                    return i + 1
                }
            }
            i += 1
        }
        return nil
    }

    private static func replaceOutsideLiterals(
        in source: String,
        pattern: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let literalRanges = computeLiteralAndCommentRanges(source)
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return source }

        let mutable = NSMutableString(string: source)
        for match in matches.reversed() {
            let overlapsLiteral = literalRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            if overlapsLiteral { continue }
            let replacement = transform(match, ns)
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private static func computeLiteralAndCommentRanges(_ source: String) -> [NSRange] {
        let utf16 = Array(source.utf16)
        let n = utf16.count
        var ranges: [NSRange] = []
        var i = 0

        while i < n {
            let ch = utf16[i]
            if ch == 0x22 || ch == 0x27 || ch == 0x60 { // ", ', `
                let quote = ch
                let start = i
                i += 1
                while i < n {
                    if utf16[i] == 0x5C { // backslash
                        i += 2
                        continue
                    }
                    if utf16[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2F { // //
                let start = i
                i += 2
                while i < n && utf16[i] != 0x0A { i += 1 }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2A { // /*
                let start = i
                i += 2
                while i + 1 < n && !(utf16[i] == 0x2A && utf16[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            i += 1
        }
        return ranges
    }

    private static func skipLiteralOrComment(_ chars: [Character], at i: Int) -> Int? {
        let n = chars.count
        let c = chars[i]
        if c == "\"" || c == "'" || c == "`" {
            var j = i + 1
            while j < n {
                if chars[j] == "\\" {
                    j += 2
                    continue
                }
                if chars[j] == c {
                    return j + 1
                }
                j += 1
            }
            return n
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "/" {
            var j = i + 2
            while j < n && chars[j] != "\n" { j += 1 }
            return j
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "*" {
            var j = i + 2
            while j + 1 < n && !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
            return min(n, j + 2)
        }
        return nil
    }

    private static func matchesKeyword(_ chars: [Character], at i: Int, keyword: String) -> Bool {
        let k = Array(keyword)
        guard i + k.count <= chars.count else { return false }
        for idx in 0..<k.count where chars[i + idx] != k[idx] { return false }
        if i + k.count < chars.count && isIdentCont(chars[i + k.count]) { return false }
        return true
    }

    private static func skipWhitespace(_ chars: [Character], from start: Int) -> Int {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        return i
    }

    private static func skipBalancedBlock(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        while i < n && chars[i] != "{" {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
            } else {
                i += 1
            }
        }
        if i >= n { return n }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == "{" { depth += 1 }
            else if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return n
    }

    private static func skipTypeAlias(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        var braceDepth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let c = chars[i]
            if c == "{" { braceDepth += 1 }
            else if c == "}" {
                braceDepth = max(0, braceDepth - 1)
                if braceDepth == 0 {
                    // Check if semicolon follows immediately
                    let next = skipWhitespace(chars, from: i + 1)
                    if next < n && chars[next] == ";" { return next + 1 }
                    return i + 1
                }
            } else if c == ";" && braceDepth == 0 {
                return i + 1
            } else if c == "\n" && braceDepth == 0 {
                // Only stop at newline if we already saw `=` on this line and next non-ws isn't `|` / `&`
                let slice = String(chars[start..<i])
                if slice.contains("=") {
                    let next = skipWhitespace(chars, from: i + 1)
                    if next >= n || (chars[next] != "|" && chars[next] != "&") {
                        return i
                    }
                }
            }
            i += 1
        }
        return n
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    private static func isIdentCont(_ c: Character) -> Bool {
        isIdentStart(c) || c.isNumber
    }
}
