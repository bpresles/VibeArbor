import Foundation
import VibeArborContracts

/// Lightweight summary of an active terminal/shell session exposed to `varbor terminals list`.
public struct TerminalSessionSummary: Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let cwd: String

    public init(id: UUID, title: String, cwd: String) {
        self.id = id
        self.title = title
        self.cwd = cwd
    }
}

/// Routes `varbor` (and aliases `paradev`, `superset`) internal CLI commands inside the shell.
public struct InternalCLIRouter: Sendable {
    public static let supportedAliases: Set<String> = ["varbor", "paradev", "superset"]
    public static let cliVersionString = "VibeArbor CLI 0.1.0 (aliases: varbor, paradev, superset)"

    private let appGroupContainer: AppGroupContainer
    private let sshKeyManager: SSHKeyManager
    private let terminalSessionsProvider: @Sendable () async -> [TerminalSessionSummary]

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        terminalSessionsProvider: @escaping @Sendable () async -> [TerminalSessionSummary] = { [] }
    ) {
        self.appGroupContainer = appGroupContainer
        self.sshKeyManager = sshKeyManager
        self.terminalSessionsProvider = terminalSessionsProvider
    }

    public static func handlesCommand(_ commandName: String) -> Bool {
        supportedAliases.contains(commandName.lowercased())
    }

    public func execute(argv: [String], cwd: String) async -> ShellExecutionResult {
        guard let invokedName = argv.first else {
            return ShellExecutionResult(exitCode: 0, stdout: Self.helpText(command: "varbor"), stderr: "", updatedCwd: cwd)
        }
        guard Self.handlesCommand(invokedName) else {
            return ShellExecutionResult(
                exitCode: 127,
                stdout: "",
                stderr: "Unknown internal CLI command '\(invokedName)'\n",
                updatedCwd: cwd
            )
        }

        let subcommands = Array(argv.dropFirst())
        guard let first = subcommands.first?.lowercased() else {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: Self.helpText(command: invokedName),
                stderr: "",
                updatedCwd: cwd
            )
        }

        switch first {
        case "version", "--version", "-v":
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "\(Self.cliVersionString)\n",
                stderr: "",
                updatedCwd: cwd
            )

        case "help", "--help", "-h":
            return ShellExecutionResult(
                exitCode: 0,
                stdout: Self.helpText(command: invokedName),
                stderr: "",
                updatedCwd: cwd
            )

        case "workspaces":
            let action = subcommands.dropFirst().first?.lowercased() ?? "list"
            guard action == "list" else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: \(invokedName) workspaces list\n",
                    updatedCwd: cwd
                )
            }
            return listWorkspaces(cwd: cwd)

        case "terminals":
            let action = subcommands.dropFirst().first?.lowercased() ?? "list"
            guard action == "list" else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: \(invokedName) terminals list\n",
                    updatedCwd: cwd
                )
            }
            return await listTerminals(cwd: cwd)

        case "ssh":
            let action = subcommands.dropFirst().first?.lowercased() ?? "list"
            guard action == "list" else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: \(invokedName) ssh list\n",
                    updatedCwd: cwd
                )
            }
            return listSSHKeys(cwd: cwd)

        default:
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown subcommand '\(first)'. Run '\(invokedName) help'.\n",
                updatedCwd: cwd
            )
        }
    }

    private func listWorkspaces(cwd: String) -> ShellExecutionResult {
        let layout = appGroupContainer.layoutURLs()
        let fileManager = FileManager.default
        let repos = (try? fileManager.contentsOfDirectory(atPath: layout.repos.path))?.sorted() ?? []
        let worktrees = (try? fileManager.contentsOfDirectory(atPath: layout.worktrees.path))?.sorted() ?? []

        var lines: [String] = []
        lines.append("Repositories (\(repos.count)) at \(layout.repos.path):")
        if repos.isEmpty {
            lines.append("  (none)")
        } else {
            for repo in repos {
                lines.append("  - \(repo)")
            }
        }
        lines.append("Worktrees (\(worktrees.count)) at \(layout.worktrees.path):")
        if worktrees.isEmpty {
            lines.append("  (none)")
        } else {
            for worktree in worktrees {
                lines.append("  - \(worktree)")
            }
        }

        return ShellExecutionResult(
            exitCode: 0,
            stdout: lines.joined(separator: "\n") + "\n",
            stderr: "",
            updatedCwd: cwd
        )
    }

    private func listTerminals(cwd: String) async -> ShellExecutionResult {
        let sessions = await terminalSessionsProvider()
        if sessions.isEmpty {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "Active terminals: 0\n",
                stderr: "",
                updatedCwd: cwd
            )
        }
        let lines = sessions.map { session in
            "- \(session.id.uuidString.prefix(8)) | \(session.title) | cwd: \(session.cwd)"
        }
        return ShellExecutionResult(
            exitCode: 0,
            stdout: lines.joined(separator: "\n") + "\n",
            stderr: "",
            updatedCwd: cwd
        )
    }

    private func listSSHKeys(cwd: String) -> ShellExecutionResult {
        do {
            let keys = try sshKeyManager.listKeys()
            if keys.isEmpty {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: "SSH keys: (none)\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            let lines = keys.map { key in
                "- \(key.label) [\(key.algorithm.rawValue)] \(key.fingerprintSHA256)"
            }
            return ShellExecutionResult(
                exitCode: 0,
                stdout: lines.joined(separator: "\n") + "\n",
                stderr: "",
                updatedCwd: cwd
            )
        } catch {
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Failed to list SSH keys: \(error.localizedDescription)\n",
                updatedCwd: cwd
            )
        }
    }

    private static func helpText(command: String) -> String {
        """
        VibeArbor Workspace CLI (\(command))
        Usage:
          \(command) version
          \(command) help
          \(command) workspaces list
          \(command) terminals list
          \(command) ssh list
        """ + "\n"
    }
}
