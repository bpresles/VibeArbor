import Foundation

/// CLI runner for `biome` (`check`, `lint`, `format`, `ci`, `-v`/`--version`) backed by `BiomeEngineProviding`
/// with strict `SandboxPolicy` confinement.
public enum BiomeRunner: Sendable {
    public static let versionBanner = "2.6.12-vibearbor-native\n"

    public static func run(
        args: [String],
        cwd: String,
        sandbox: SandboxPolicy,
        engine: any BiomeEngineProviding,
        gitChangedFiles: (@Sendable (_ stagedOnly: Bool, _ cwd: String) -> [String])? = nil,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> JSExecutionResult {
        if args.isEmpty || args.first == "--version" || args.first == "-v" {
            return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
        }

        if args.first == "--help" || args.first == "-h" || args.first == "help" {
            return JSExecutionResult(exitCode: 0, stdout: helpText, stderr: "")
        }

        guard engine.isAvailable else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "biome: \(NoOpBiomeEngine.unavailableMessage)\n"
            )
        }

        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: cwd '\(cwd)' escapes sandbox root\n")
        }

        let subcommand = args[0].lowercased()
        guard ["check", "lint", "format", "ci"].contains(subcommand) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "biome: unsupported subcommand '\(args[0])'. Supported: check, lint, format, ci, --version\n"
            )
        }

        var write = false
        var unsafe = false
        var staged = false
        var changed = false
        var reporter = "default"
        var configPath: String?
        var diagnosticLevel: String?
        var rawPaths: [String] = []

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--version", "-v":
                return JSExecutionResult(exitCode: 0, stdout: versionBanner, stderr: "")
            case "--write":
                write = true
            case "--unsafe":
                unsafe = true
            case "--staged":
                staged = true
            case "--changed":
                changed = true
            case "--reporter":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "biome: --reporter requires a value (default|json|github)\n")
                }
                reporter = args[i + 1].lowercased()
                i += 1
            case _ where arg.hasPrefix("--reporter="):
                reporter = String(arg.dropFirst("--reporter=".count)).lowercased()
            case "--config-path":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "biome: --config-path requires a path\n")
                }
                configPath = args[i + 1]
                i += 1
            case _ where arg.hasPrefix("--config-path="):
                configPath = String(arg.dropFirst("--config-path=".count))
            case "--diagnostic-level":
                guard i + 1 < args.count else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "biome: --diagnostic-level requires a level (info|warn|error)\n")
                }
                diagnosticLevel = args[i + 1].lowercased()
                i += 1
            case _ where arg.hasPrefix("--diagnostic-level="):
                diagnosticLevel = String(arg.dropFirst("--diagnostic-level=".count)).lowercased()
            default:
                if arg.hasPrefix("-") {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "biome: unknown flag '\(arg)'\n")
                }
                rawPaths.append(arg)
            }
            i += 1
        }

        guard ["default", "json", "github"].contains(reporter) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "biome: unsupported reporter '\(reporter)'. Expected default, json, or github.\n"
            )
        }

        let resolvedConfigPath: String?
        if let configPath {
            switch resolveConfigPath(configPath, relativeTo: safeCwd, sandbox: sandbox) {
            case let .success(safeCfg):
                resolvedConfigPath = safeCfg
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        } else {
            resolvedConfigPath = discoverBiomeConfigPath(from: safeCwd, sandbox: sandbox)
        }

        var resolvedTargets: [String] = []
        for rawPath in rawPaths {
            switch sandbox.resolvePath(rawPath, relativeTo: safeCwd) {
            case let .success(safeTarget):
                resolvedTargets.append(safeTarget)
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        if staged || changed {
            let fm = FileManager.default
            let gitPaths = gitChangedFiles?(staged, safeCwd) ?? []
            for gitPath in gitPaths {
                if case let .success(safeGitPath) = sandbox.resolvePath(gitPath, relativeTo: safeCwd),
                   fm.fileExists(atPath: safeGitPath)
                {
                    resolvedTargets.append(safeGitPath)
                }
            }
            if resolvedTargets.isEmpty {
                let emptyResult = BiomeCheckProjectResult()
                let out = formatOutput(result: emptyResult, mode: subcommand, reporter: reporter, cwd: safeCwd, elapsedMs: 0, useColor: onStreamOutput != nil)
                if let onStreamOutput {
                    onStreamOutput(out)
                    return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
                }
                return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
            }
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let options = BiomeCheckProjectOptions(
            mode: subcommand,
            paths: resolvedTargets.isEmpty ? nil : resolvedTargets,
            write: write && subcommand != "ci",
            unsafe: unsafe,
            diagnosticLevel: diagnosticLevel,
            configPath: resolvedConfigPath
        )

        let projectResult = engine.checkProject(rootDir: safeCwd, options: options)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        if let error = projectResult.error, !error.isEmpty {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "biome: \(error)\n")
        }

        let useColor = (onStreamOutput != nil)
        let stdout = formatOutput(
            result: projectResult,
            mode: subcommand,
            reporter: reporter,
            cwd: safeCwd,
            elapsedMs: elapsedMs,
            useColor: useColor
        )
        let hasFailure: Bool = {
            if projectResult.errorCount > 0 {
                return true
            }
            if !write && (subcommand == "check" || subcommand == "format" || subcommand == "ci") && projectResult.changedFiles > 0 {
                return true
            }
            return false
        }()

        if let onStreamOutput {
            if !stdout.isEmpty {
                onStreamOutput(stdout)
            }
            return JSExecutionResult(exitCode: hasFailure ? 1 : 0, stdout: "", stderr: "")
        }
        return JSExecutionResult(exitCode: hasFailure ? 1 : 0, stdout: stdout, stderr: "")
    }

    /// Discovers `biome.json` or `biome.jsonc` walking upward from `startDir` within `sandbox.resolvedRoot`.
    public static func discoverBiomeConfigPath(from startDir: String, sandbox: SandboxPolicy) -> String? {
        guard case let .success(safeStart) = sandbox.resolvePath(startDir, relativeTo: startDir) else {
            return nil
        }
        let fm = FileManager.default
        var current = safeStart
        while true {
            for filename in ["biome.json", "biome.jsonc"] {
                let candidate = (current as NSString).appendingPathComponent(filename)
                if case let .success(safeCandidate) = sandbox.resolvePath(candidate, relativeTo: current) {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: safeCandidate, isDirectory: &isDir), !isDir.boolValue {
                        return safeCandidate
                    }
                }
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
        return nil
    }

    private static func resolveConfigPath(
        _ rawPath: String,
        relativeTo cwd: String,
        sandbox: SandboxPolicy
    ) -> Result<String, SandboxError> {
        switch sandbox.resolvePath(rawPath, relativeTo: cwd) {
        case let .success(resolved):
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
                for filename in ["biome.json", "biome.jsonc"] {
                    let candidate = (resolved as NSString).appendingPathComponent(filename)
                    if case let .success(safeFile) = sandbox.resolvePath(candidate, relativeTo: resolved),
                       FileManager.default.fileExists(atPath: safeFile)
                    {
                        return .success(safeFile)
                    }
                }
            }
            return .success(resolved)
        case let .failure(err):
            return .failure(err)
        }
    }

    private static func formatOutput(
        result: BiomeCheckProjectResult,
        mode: String,
        reporter: String,
        cwd: String = "",
        elapsedMs: Double = 0,
        useColor: Bool = false
    ) -> String {
        switch reporter {
        case "json":
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(result),
               let json = String(data: data, encoding: .utf8)
            {
                return json + "\n"
            }
            return "{}\n"
        case "github":
            var lines: [String] = []
            for diag in result.diagnostics {
                let level = diag.severity == "error" ? "error" : (diag.severity == "warning" ? "warning" : "notice")
                let file = diag.filePath ?? ""
                lines.append("::\(level) file=\(file),line=\(diag.line),col=\(diag.column),title=\(diag.rule)::\(diag.message)")
            }
            lines.append("Checked \(result.checkedFiles) file(s). Errors: \(result.errorCount), Warnings: \(result.warningCount).")
            return lines.joined(separator: "\n") + "\n"
        default:
            if useColor {
                var lines: [String] = []
                let cwdPrefix = cwd.hasSuffix("/") ? cwd : (cwd.isEmpty ? "" : cwd + "/")
                for diag in result.diagnostics {
                    let rawFile = diag.filePath ?? "<buffer>"
                    let relFile = !cwdPrefix.isEmpty && rawFile.hasPrefix(cwdPrefix)
                        ? String(rawFile.dropFirst(cwdPrefix.count))
                        : rawFile
                    let sevBadge: String
                    if diag.severity == "error" {
                        sevBadge = "\u{1B}[31m×\u{1B}[0m"
                    } else if diag.severity == "warning" {
                        sevBadge = "\u{1B}[33m!\u{1B}[0m"
                    } else {
                        sevBadge = "\u{1B}[34mi\u{1B}[0m"
                    }
                    lines.append("\u{1B}[1m\(relFile):\(diag.line):\(diag.column)\u{1B}[0m \u{1B}[36m\(diag.rule)\u{1B}[0m \(sevBadge) \(diag.message)")
                }
                if mode == "format" && result.changedFiles > 0 {
                    lines.append("\u{1B}[32mFormatted \(result.changedFiles) file\(result.changedFiles == 1 ? "" : "s"):\u{1B}[0m \(result.changedPaths.joined(separator: ", "))")
                }
                let elapsedInt = Int(max(0, elapsedMs.rounded()))
                lines.append("Checked \u{1B}[1m\(result.checkedFiles)\u{1B}[0m file\(result.checkedFiles == 1 ? "" : "s") in \(elapsedInt)ms. Fixed \u{1B}[1m\(result.changedFiles)\u{1B}[0m file\(result.changedFiles == 1 ? "" : "s").")
                if result.errorCount > 0 {
                    lines.append("\u{1B}[31mFound \(result.errorCount) error\(result.errorCount == 1 ? "" : "s").\u{1B}[0m")
                }
                if result.warningCount > 0 {
                    lines.append("\u{1B}[33mFound \(result.warningCount) warning\(result.warningCount == 1 ? "" : "s").\u{1B}[0m")
                }
                return lines.joined(separator: "\n") + "\n"
            }
            var lines: [String] = []
            for diag in result.diagnostics {
                let file = diag.filePath ?? "<buffer>"
                lines.append("\(file):\(diag.line):\(diag.column) \(diag.rule) [\(diag.severity)] \(diag.message)")
            }
            if mode == "format" && result.changedFiles > 0 {
                lines.append("Formatted/changed \(result.changedFiles) file(s): \(result.changedPaths.joined(separator: ", "))")
            }
            lines.append("Checked \(result.checkedFiles) file(s). Fixed/changed \(result.changedFiles) file(s). Errors: \(result.errorCount), Warnings: \(result.warningCount).")
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private static let helpText = """
    Biome v2.6.12 (vibearbor-native)
    Usage: biome <check|lint|format|ci> [OPTIONS] [PATH...]

    Options:
      --write                    Apply safe fixes and/or formatting to disk
      --unsafe                   Apply unsafe fixes alongside --write
      --staged                   Check staged Git files only
      --changed                  Check modified Git files only
      --reporter=<default|json|github>
      --config-path=<PATH>
      --diagnostic-level=<info|warn|error>
      -v, --version              Print Biome version
    """
}
