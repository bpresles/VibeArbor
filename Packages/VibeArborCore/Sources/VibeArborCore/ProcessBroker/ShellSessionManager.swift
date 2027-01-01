import Foundation
import VibeArborContracts

/// TTY metadata passed to external commands invoked from an interactive terminal session.
public struct ExternalCommandContext: Sendable, Equatable {
    public let stdoutIsTTY: Bool
    public let noColor: Bool
    public let termCols: UInt16
    public let pagerPolicy: UInt8

    public init(
        stdoutIsTTY: Bool = false,
        noColor: Bool = false,
        termCols: UInt16 = 80,
        pagerPolicy: UInt8 = 0
    ) {
        self.stdoutIsTTY = stdoutIsTTY
        self.noColor = noColor
        self.termCols = termCols
        self.pagerPolicy = pagerPolicy
    }
}

/// Outcome of an external command execution, including optional pager hint.
public struct ExternalCommandExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let wantsPager: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, wantsPager: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.wantsPager = wantsPager
    }
}

/// Bridge implemented by `NativeShellRuntimeBridge` (using `VibeArborShellFFI`) or mocked in unit tests.
public protocol ShellRuntimeBridge: Sendable {
    func eval(_ commandLine: String) async -> ShellExecutionResult
    func eval(_ commandLine: String, onStreamOutput: (@Sendable (String) -> Void)?) async -> ShellExecutionResult
    func eval(
        _ commandLine: String,
        interactiveTTY: TerminalSize?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult
    func interrupt() async
    func version() async -> String
}

public extension ShellRuntimeBridge {
    func eval(_ commandLine: String, onStreamOutput: (@Sendable (String) -> Void)?) async -> ShellExecutionResult {
        await eval(commandLine)
    }

    func eval(
        _ commandLine: String,
        interactiveTTY: TerminalSize?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult {
        await eval(commandLine, onStreamOutput: onStreamOutput)
    }
}

/// Routes external shell invocations (`git`, `bun`, `varbor`/`paradev`/`superset`, `ssh-keygen`, `ssh`)
/// out of the embedded Rust shell into their respective handlers.
public protocol ExternalCommandRouting: Sendable {
    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String)

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String)

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        context: ExternalCommandContext,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ExternalCommandExecutionResult
}

public extension ExternalCommandRouting {
    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        await executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin)
    }

    func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        context: ExternalCommandContext,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ExternalCommandExecutionResult {
        let res = await executeExternalCommand(
            argv: argv,
            cwd: cwd,
            stdin: stdin,
            onStreamOutput: onStreamOutput
        )
        return ExternalCommandExecutionResult(
            exitCode: res.exitCode,
            stdout: res.stdout,
            stderr: res.stderr,
            wantsPager: false
        )
    }
}

/// Per-tab shell session state tracked by `ShellSessionManager`.
public struct ShellSessionState: Sendable, Equatable, Identifiable {
    public static let maxOutputLines = 500

    public let id: UUID
    public var title: String
    public var cwd: String
    public var env: [String: String]
    public var history: [String]
    public var outputLines: [String]

    public init(
        id: UUID = UUID(),
        title: String,
        cwd: String,
        env: [String: String] = [:],
        history: [String] = [],
        outputLines: [String] = []
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.env = env
        self.history = history
        self.outputLines = outputLines
    }
}

/// Coordinates multi-session terminal state (`cwd`, `env`, command history, output lines) and external command routing.
public actor ShellSessionManager {
    private var sessions: [UUID: ShellSessionState] = [:]
    private var sessionOrder: [UUID] = []
    private var bridges: [UUID: ShellRuntimeBridge] = [:]

    public init() {}

    @discardableResult
    public func createSession(
        id: UUID = UUID(),
        title: String,
        initialCwd: String,
        env: [String: String] = [:],
        bridge: ShellRuntimeBridge? = nil
    ) -> ShellSessionState {
        registerSession(
            id: id,
            title: title,
            initialCwd: initialCwd,
            env: env,
            bridge: bridge
        )
    }

    @discardableResult
    public func registerSession(
        id: UUID,
        title: String,
        initialCwd: String,
        env: [String: String] = [:],
        bridge: ShellRuntimeBridge? = nil
    ) -> ShellSessionState {
        if var existing = sessions[id] {
            existing.title = title
            existing.cwd = initialCwd
            sessions[id] = existing
            if let bridge {
                bridges[id] = bridge
            }
            return existing
        }
        let session = ShellSessionState(id: id, title: title, cwd: initialCwd, env: env)
        sessions[id] = session
        sessionOrder.append(id)
        if let bridge {
            bridges[id] = bridge
        }
        return session
    }

    public func attachBridge(_ bridge: ShellRuntimeBridge, for sessionID: UUID) {
        bridges[sessionID] = bridge
    }

    public func session(for id: UUID) -> ShellSessionState? {
        sessions[id]
    }

    public func listSessions() -> [TerminalSessionSummary] {
        sessionOrder.compactMap { id in
            guard let session = sessions[id] else { return nil }
            return TerminalSessionSummary(id: session.id, title: session.title, cwd: session.cwd)
        }
    }

    @discardableResult
    public func closeSession(id: UUID) -> Bool {
        let removed = sessions.removeValue(forKey: id) != nil
        bridges.removeValue(forKey: id)
        sessionOrder.removeAll { $0 == id }
        return removed
    }

    /// Atomically removes all sessions and bridges whose IDs are not in `activeIDs` in a single actor hop.
    public func pruneSessions(keeping activeIDs: Set<UUID>) {
        let staleSessionIDs = sessions.keys.filter { !activeIDs.contains($0) }
        for id in staleSessionIDs {
            sessions.removeValue(forKey: id)
            bridges.removeValue(forKey: id)
        }
        for id in bridges.keys where !activeIDs.contains(id) {
            bridges.removeValue(forKey: id)
        }
        sessionOrder.removeAll { !activeIDs.contains($0) }
    }

    public func updateEnvironment(_ env: [String: String], for sessionID: UUID) {
        sessions[sessionID]?.env = env
    }

    public func recordOutput(
        command: String?,
        stdout: String,
        stderr: String,
        cwd: String? = nil,
        for sessionID: UUID
    ) {
        guard var session = sessions[sessionID] else {
            return
        }

        if let command {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                session.history.append(command)
                session.outputLines.append("$ \(trimmed)")
            }
        }

        for line in Self.splitOutputLines(stdout) {
            session.outputLines.append(line)
        }
        for line in Self.splitOutputLines(stderr) {
            session.outputLines.append(line)
        }

        if session.outputLines.count > ShellSessionState.maxOutputLines {
            session.outputLines.removeFirst(session.outputLines.count - ShellSessionState.maxOutputLines)
        }

        if let cwd, !cwd.isEmpty {
            session.cwd = cwd
        }

        sessions[sessionID] = session
    }

    /// Evaluates `commandLine` inside the session's `ShellRuntimeBridge`, updating `cwd`, output lines, and command history.
    public func evaluate(commandLine: String, in sessionID: UUID) async -> ShellExecutionResult {
        guard let session = sessions[sessionID] else {
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Unknown shell session \(sessionID.uuidString)\n",
                updatedCwd: "/"
            )
        }

        guard let bridge = bridges[sessionID] else {
            let err = "No shell runtime bridge attached for session '\(session.title)'.\n"
            recordOutput(command: commandLine, stdout: "", stderr: err, cwd: session.cwd, for: sessionID)
            return ShellExecutionResult(
                exitCode: 127,
                stdout: "",
                stderr: err,
                updatedCwd: session.cwd
            )
        }

        let result = await bridge.eval(commandLine)
        recordOutput(
            command: commandLine,
            stdout: result.stdout,
            stderr: result.stderr,
            cwd: result.updatedCwd,
            for: sessionID
        )
        return result
    }

    public func interrupt(sessionID: UUID) async {
        await bridges[sessionID]?.interrupt()
    }

    private static func splitOutputLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
}

/// Reusable Swift router connecting external shell commands (`varbor`/`paradev`/`superset`, `git`, `bun`, `curl`, `ssh-keygen`, `ssh`)
/// to their iPadOS native/worker implementations.
public struct CompositeExternalCommandRouter: ExternalCommandRouting {
    public typealias CommandHandler = @Sendable (_ argv: [String], _ cwd: String, _ stdin: String?) async -> (exitCode: Int32, stdout: String, stderr: String)
    public typealias TTYCommandHandler = @Sendable (
        _ argv: [String],
        _ cwd: String,
        _ stdin: String?,
        _ context: ExternalCommandContext
    ) async -> ExternalCommandExecutionResult
    public typealias StreamingCommandHandler = @Sendable (
        _ argv: [String],
        _ cwd: String,
        _ stdin: String?,
        _ onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String)

    private let internalCLIRouter: InternalCLIRouter
    private let gitHandler: CommandHandler
    private let ttyGitHandler: TTYCommandHandler?
    private let bunHandler: CommandHandler
    private let streamingBunHandler: StreamingCommandHandler?
    private let curlHandler: CommandHandler
    private let sshKeygenHandler: CommandHandler

    public init(
        internalCLIRouter: InternalCLIRouter = InternalCLIRouter(),
        gitHandler: @escaping CommandHandler = { argv, _, _ in
            (127, "", "git worker unavailable for command: git \(argv.joined(separator: " "))\n")
        },
        ttyGitHandler: TTYCommandHandler? = nil,
        bunHandler: @escaping CommandHandler = { argv, _, _ in
            (127, "", "bun worker unavailable for command: bun \(argv.joined(separator: " "))\n")
        },
        streamingBunHandler: StreamingCommandHandler? = nil,
        curlHandler: @escaping CommandHandler = { argv, _, _ in
            (127, "", "curl handler unavailable for command: curl \(argv.joined(separator: " "))\n")
        },
        sshKeygenHandler: @escaping CommandHandler = { _, _, _ in
            (0, "Use VibeArbor Settings > SSH Keys to generate and manage Keychain-backed SSH keys.\n", "")
        }
    ) {
        self.internalCLIRouter = internalCLIRouter
        self.gitHandler = gitHandler
        self.ttyGitHandler = ttyGitHandler
        self.bunHandler = bunHandler
        self.streamingBunHandler = streamingBunHandler
        self.curlHandler = curlHandler
        self.sshKeygenHandler = sshKeygenHandler
    }

    public func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        await executeExternalCommand(argv: argv, cwd: cwd, stdin: stdin, onStreamOutput: nil)
    }

    public func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        context: ExternalCommandContext,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ExternalCommandExecutionResult {
        if let first = argv.first,
           !first.isEmpty,
           URL(fileURLWithPath: first).lastPathComponent.lowercased() == "git",
           let ttyGitHandler
        {
            return await ttyGitHandler(Array(argv.dropFirst()), cwd, stdin, context)
        }
        let res = await executeExternalCommand(
            argv: argv,
            cwd: cwd,
            stdin: stdin,
            onStreamOutput: onStreamOutput
        )
        return ExternalCommandExecutionResult(
            exitCode: res.exitCode,
            stdout: res.stdout,
            stderr: res.stderr,
            wantsPager: false
        )
    }

    public func executeExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        guard let first = argv.first, !first.isEmpty else {
            return (127, "", "Empty external command.\n")
        }
        let command = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        guard !command.isEmpty else {
            return (127, "", "Empty external command.\n")
        }

        if InternalCLIRouter.handlesCommand(command) {
            let result = await internalCLIRouter.execute(argv: argv, cwd: cwd)
            return (result.exitCode, result.stdout, result.stderr)
        }

        switch command {
        case "git":
            return await gitHandler(Array(argv.dropFirst()), cwd, stdin)
        case "bun", "bunx":
            if let streamingBunHandler {
                return await streamingBunHandler(Array(argv.dropFirst()), cwd, stdin, onStreamOutput)
            }
            return await bunHandler(Array(argv.dropFirst()), cwd, stdin)
        case "node", "npx", "vite", "vitest", "tsc",
             "npm", "pnpm", "pnpx", "jest", "eslint", "biome", "prettier", "rollup", "rolldown":
            if let streamingBunHandler {
                return await streamingBunHandler(argv, cwd, stdin, onStreamOutput)
            }
            return await bunHandler(argv, cwd, stdin)
        case "curl":
            return await curlHandler(Array(argv.dropFirst()), cwd, stdin)
        case "ssh-keygen":
            return await sshKeygenHandler(Array(argv.dropFirst()), cwd, stdin)
        case "ssh":
            return (
                1,
                "",
                "Interactive remote SSH login is unsupported in embedded shell; use `git` with Keychain SSH keys or Settings > SSH Keys.\n"
            )
        default:
            return (
                127,
                "",
                "\(command): command not available in sandboxed iPadOS shell (supported external tools: git, bun, bunx, node, npx, npm, pnpm, pnpx, vite, vitest, jest, eslint, biome, prettier, tsc, rollup, rolldown, curl, varbor, paradev, superset, ssh-keygen).\n"
            )
        }
    }
}
