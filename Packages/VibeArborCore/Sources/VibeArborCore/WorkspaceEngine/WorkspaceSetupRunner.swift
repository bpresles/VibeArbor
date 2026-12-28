import Darwin
import Foundation
import VibeArborContracts

public typealias CommandExecutor = @Sendable (
    _ command: String,
    _ cwd: String,
    _ env: [String: String]
) async -> (exitCode: Int32, stdout: String, stderr: String)

public struct WorkspaceSetupContext: Sendable, Equatable {
    public let workspaceID: UUID
    public let workspaceName: String
    public let rootPath: String
    public let worktreePath: String

    public init(
        workspaceID: UUID,
        workspaceName: String,
        rootPath: String,
        worktreePath: String
    ) {
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.rootPath = rootPath
        self.worktreePath = worktreePath
    }
}

public struct WorkspaceSetupStepResult: Sendable, Equatable {
    public let phase: String
    public let command: String
    public let cwd: String
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let neutralized: Bool
    public let warning: String?

    public init(
        phase: String,
        command: String,
        cwd: String,
        exitCode: Int32,
        stdout: String = "",
        stderr: String = "",
        neutralized: Bool = false,
        warning: String? = nil
    ) {
        self.phase = phase
        self.command = command
        self.cwd = cwd
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.neutralized = neutralized
        self.warning = warning
    }
}

public struct WorkspaceSetupResult: Sendable, Equatable {
    public let source: WorkspaceConfigSource
    public let steps: [WorkspaceSetupStepResult]
    public let warnings: [String]
    public let succeeded: Bool

    public init(
        source: WorkspaceConfigSource,
        steps: [WorkspaceSetupStepResult],
        warnings: [String],
        succeeded: Bool
    ) {
        self.source = source
        self.steps = steps
        self.warnings = warnings
        self.succeeded = succeeded
    }
}

public enum WorkspaceSetupError: Error, LocalizedError, Sendable, Equatable {
    case invalidWorkingDirectory(cwd: String, worktreePath: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidWorkingDirectory(cwd, worktreePath):
            return "Working directory '\(cwd)' escapes workspace worktree '\(worktreePath)'."
        }
    }
}

/// Executes workspace `[install]` and `[setup]` lifecycle commands with sandboxed `cwd`,
/// dual `VIBEARBOR_*` / `SUPERSET_*` environment variables, and iPadOS Docker neutralization.
public struct WorkspaceSetupRunner: Sendable {
    public static let dockerNeutralizationWarning =
        "docker compose neutralized on iPadOS (use bun:sqlite, PGlite WASM, or a Cloud DB instead)"

    private let executor: CommandExecutor

    public init(executor: @escaping CommandExecutor) {
        self.executor = executor
    }

    public func run(
        config: WorkspaceConfig,
        context: WorkspaceSetupContext
    ) async throws -> WorkspaceSetupResult {
        let env = Self.environment(for: context)
        let phases: [(name: String, section: CommandSectionConfig?)] = [
            ("install", config.install),
            ("setup", config.setup),
        ]

        var stepResults: [WorkspaceSetupStepResult] = []
        var warnings: [String] = []

        for (phaseName, section) in phases {
            guard let section else { continue }

            let commands = section.run
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if commands.isEmpty {
                continue
            }

            let resolvedCwd = try Self.resolveSafeWorkingDirectory(
                section.cwd,
                worktreePath: context.worktreePath
            )

            for command in commands {
                if Self.containsDockerCommand(command) {
                    let warning = Self.dockerNeutralizationWarning
                    warnings.append(warning)
                    stepResults.append(
                        WorkspaceSetupStepResult(
                            phase: phaseName,
                            command: command,
                            cwd: resolvedCwd,
                            exitCode: 0,
                            stdout: "",
                            stderr: "",
                            neutralized: true,
                            warning: warning
                        )
                    )
                    continue
                }

                let output = await executor(command, resolvedCwd, env)
                let step = WorkspaceSetupStepResult(
                    phase: phaseName,
                    command: command,
                    cwd: resolvedCwd,
                    exitCode: output.exitCode,
                    stdout: output.stdout,
                    stderr: output.stderr,
                    neutralized: false,
                    warning: nil
                )
                stepResults.append(step)

                if output.exitCode != 0 {
                    return WorkspaceSetupResult(
                        source: config.source,
                        steps: stepResults,
                        warnings: warnings,
                        succeeded: false
                    )
                }
            }
        }

        return WorkspaceSetupResult(
            source: config.source,
            steps: stepResults,
            warnings: warnings,
            succeeded: true
        )
    }

    /// Builds the dual `VIBEARBOR_*` and `SUPERSET_*` environment dictionary.
    public static func environment(for context: WorkspaceSetupContext) -> [String: String] {
        [
            "VIBEARBOR_ENV": "local",
            "SUPERSET_ENV": "local",
            "VIBEARBOR_WORKSPACE_NAME": context.workspaceName,
            "SUPERSET_WORKSPACE_NAME": context.workspaceName,
            "VIBEARBOR_ROOT_PATH": context.rootPath,
            "SUPERSET_ROOT_PATH": context.rootPath,
            "VIBEARBOR_WORKSPACE_ID": context.workspaceID.uuidString,
            "SUPERSET_WORKSPACE_ID": context.workspaceID.uuidString,
        ]
    }

    /// Resolves `rawCwd` strictly inside `worktreePath`, rejecting `..` escapes or symlink escapes.
    public static func resolveSafeWorkingDirectory(
        _ rawCwd: String?,
        worktreePath: String
    ) throws -> String {
        let baseURL = URL(fileURLWithPath: worktreePath, isDirectory: true).standardizedFileURL
        guard let rawCwd else {
            return baseURL.path
        }

        let trimmed = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return baseURL.path
        }

        if trimmed.contains("\0") {
            throw WorkspaceSetupError.invalidWorkingDirectory(cwd: rawCwd, worktreePath: worktreePath)
        }

        let candidateURL: URL
        if trimmed.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
        } else {
            candidateURL = baseURL.appendingPathComponent(trimmed, isDirectory: true).standardizedFileURL
        }

        guard isPath(candidateURL.path, containedInside: baseURL.path) else {
            throw WorkspaceSetupError.invalidWorkingDirectory(cwd: rawCwd, worktreePath: worktreePath)
        }

        let canonicalBase = baseURL.resolvingSymlinksInPath().standardizedFileURL
        let relativeComponents = relativePathComponents(of: candidateURL, inside: baseURL)
        guard verifyComponentsContained(relativeComponents, inside: canonicalBase) != nil else {
            throw WorkspaceSetupError.invalidWorkingDirectory(cwd: rawCwd, worktreePath: worktreePath)
        }

        return candidateURL.path
    }

    /// Detects `docker` or `docker-compose` as the leading command token (including after
    /// wrapper prefixes `sudo`, `env`, `command`, `nohup`, `exec`, `eval`, shell `-c`, and subshells `(` / `$(`).
    public static func containsDockerCommand(_ command: String) -> Bool {
        containsDockerCommand(command, depth: 0)
    }

    private static func containsDockerCommand(_ command: String, depth: Int) -> Bool {
        guard depth < 8 else { return false }

        let segments = splitShellSegments(command)
        for segment in segments {
            let tokens = tokenizeSegment(segment)
            if segmentTokensContainDocker(tokens, depth: depth) {
                return true
            }
            for substitution in extractDoubleQuotedSubstitutions(from: segment) {
                if containsDockerCommand(substitution, depth: depth + 1) {
                    return true
                }
            }
        }
        return false
    }

    private static func segmentTokensContainDocker(_ tokens: [String], depth: Int) -> Bool {
        let shellNames: Set<String> = ["sh", "bash", "zsh", "dash", "ash", "ksh"]
        var idx = 0

        while idx < tokens.count {
            let token = tokens[idx]
            if isEnvAssignment(token) {
                idx += 1
                continue
            }

            let executable = URL(fileURLWithPath: token).lastPathComponent.lowercased()
            if executable == "docker" || executable == "docker-compose" {
                return true
            }

            switch executable {
            case "sudo", "env", "nohup", "exec":
                idx += 1
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    let flag = tokens[idx]
                    idx += 1
                    if flag == "--" { break }
                }
                continue

            case "command":
                idx += 1
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    let flag = tokens[idx]
                    if flag == "-v" || flag == "-V" {
                        return false
                    }
                    idx += 1
                    if flag == "--" { break }
                }
                continue

            case "eval":
                var argStart = idx + 1
                if argStart < tokens.count && tokens[argStart] == "--" {
                    argStart += 1
                }
                guard argStart < tokens.count else { return false }
                let evalScript = tokens[argStart...].joined(separator: " ")
                return containsDockerCommand(evalScript, depth: depth + 1)

            default:
                if shellNames.contains(executable) {
                    var argIdx = idx + 1
                    while argIdx < tokens.count {
                        let arg = tokens[argIdx]
                        if arg == "--" {
                            break
                        }
                        if arg.hasPrefix("-"), arg.dropFirst().contains("c") {
                            if argIdx + 1 < tokens.count {
                                return containsDockerCommand(tokens[argIdx + 1], depth: depth + 1)
                            }
                            return false
                        }
                        if !arg.hasPrefix("-") {
                            break
                        }
                        argIdx += 1
                    }
                }
                return false
            }
        }
        return false
    }

    private static func verifyComponentsContained(
        _ components: [String],
        inside canonicalBase: URL,
        depth: Int = 0
    ) -> URL? {
        guard depth < 32 else { return nil }
        var current = canonicalBase
        let basePath = canonicalBase.path

        for part in components {
            current = current.appendingPathComponent(part, isDirectory: false)

            var statInfo = stat()
            if lstat(current.path, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFLNK {
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else {
                    return nil
                }
                let nextURL: URL
                if target.hasPrefix("/") {
                    nextURL = URL(fileURLWithPath: target).resolvingSymlinksInPath().standardizedFileURL
                } else {
                    nextURL = current
                        .deletingLastPathComponent()
                        .appendingPathComponent(target)
                        .standardizedFileURL
                }

                guard isPath(nextURL.path, containedInside: basePath) else {
                    return nil
                }

                let targetComponents = relativePathComponents(of: nextURL, inside: canonicalBase)
                guard let resolvedTarget = verifyComponentsContained(
                    targetComponents,
                    inside: canonicalBase,
                    depth: depth + 1
                ) else {
                    return nil
                }
                current = resolvedTarget
            } else {
                current = current.standardizedFileURL
            }

            guard isPath(current.path, containedInside: basePath) else {
                return nil
            }
        }

        return current
    }

    private static func relativePathComponents(of candidate: URL, inside base: URL) -> [String] {
        let basePath = base.path
        let candidatePath = candidate.path
        if candidatePath == basePath {
            return []
        }
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard candidatePath.hasPrefix(prefix) else {
            return []
        }
        let remainder = String(candidatePath.dropFirst(prefix.count))
        return remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func isPath(_ candidate: String, containedInside base: String) -> Bool {
        if candidate == base {
            return true
        }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return candidate.hasPrefix(prefix)
    }

    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingleQuotes = false
        var inDoubleQuotes = false
        var escaping = false

        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaping {
                current.append(ch)
                escaping = false
                i += 1
                continue
            }
            if inSingleQuotes {
                if ch == "'" {
                    inSingleQuotes = false
                }
                current.append(ch)
                i += 1
                continue
            }
            if inDoubleQuotes {
                if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                }
                current.append(ch)
                i += 1
                continue
            }

            if ch == "\\" {
                escaping = true
                current.append(ch)
                i += 1
            } else if ch == "'" {
                inSingleQuotes = true
                current.append(ch)
                i += 1
            } else if ch == "\"" {
                inDoubleQuotes = true
                current.append(ch)
                i += 1
            } else if ch == ";" || ch == "\n" || ch == "(" || ch == ")" || ch == "{" || ch == "}" || ch == "`" {
                if !current.isEmpty {
                    segments.append(current)
                    current = ""
                }
                i += 1
            } else if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                if !current.isEmpty {
                    segments.append(current)
                    current = ""
                }
                i += 2
            } else if ch == "&" {
                let prevIsRedirect = i > 0 && chars[i - 1] == ">"
                let nextIsRedirect = i + 1 < chars.count && chars[i + 1] == ">"
                if prevIsRedirect || nextIsRedirect {
                    current.append(ch)
                    i += 1
                } else {
                    if !current.isEmpty {
                        segments.append(current)
                        current = ""
                    }
                    if i + 1 < chars.count && chars[i + 1] == "&" {
                        i += 2
                    } else {
                        i += 1
                    }
                }
            } else if ch == "|" {
                if !current.isEmpty {
                    segments.append(current)
                    current = ""
                }
                if i + 1 < chars.count && chars[i + 1] == "|" {
                    i += 2
                } else {
                    i += 1
                }
            } else {
                current.append(ch)
                i += 1
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func extractDoubleQuotedSubstitutions(from segment: String) -> [String] {
        var results: [String] = []
        let chars = Array(segment)
        let n = chars.count
        var i = 0
        var inSingle = false
        var inDouble = false
        var escaping = false

        while i < n {
            let ch = chars[i]
            if escaping {
                escaping = false
                i += 1
                continue
            }
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if ch == "\\" {
                escaping = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle = true
                i += 1
                continue
            }
            if ch == "\"" {
                inDouble.toggle()
                i += 1
                continue
            }
            if inDouble && ch == "$" && i + 1 < n && chars[i + 1] == "(" {
                i += 2
                var depth = 1
                let start = i
                while i < n && depth > 0 {
                    if chars[i] == "\\" {
                        i += 2
                        continue
                    }
                    if chars[i] == "(" { depth += 1 }
                    else if chars[i] == ")" { depth -= 1 }
                    if depth > 0 { i += 1 }
                }
                if depth == 0 {
                    results.append(String(chars[start..<i]))
                    i += 1
                }
                continue
            }
            if inDouble && ch == "`" {
                i += 1
                let start = i
                while i < n && chars[i] != "`" {
                    if chars[i] == "\\" {
                        i += 2
                        continue
                    }
                    i += 1
                }
                if i < n {
                    results.append(String(chars[start..<i]))
                    i += 1
                }
                continue
            }
            i += 1
        }
        return results
    }

    private static func tokenizeSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuotes = false
        var inDoubleQuotes = false
        var escaping = false

        for ch in segment {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if inSingleQuotes {
                if ch == "'" {
                    inSingleQuotes = false
                } else {
                    current.append(ch)
                }
                continue
            }
            if inDoubleQuotes {
                if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                } else {
                    current.append(ch)
                }
                continue
            }

            if ch == "\\" {
                escaping = true
            } else if ch == "'" {
                inSingleQuotes = true
            } else if ch == "\"" {
                inDoubleQuotes = true
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eqIndex = token.firstIndex(of: "=") else { return false }
        let name = token[..<eqIndex]
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90)
                || (v >= 97 && v <= 122)
                || (v >= 48 && v <= 57)
                || v == 95
        }
    }
}
