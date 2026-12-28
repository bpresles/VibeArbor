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
    public typealias CommandHandler = @Sendable (_ args: [String], _ cwd: String) async -> ShellExecutionResult

    public static let supportedAliases: Set<String> = ["varbor", "paradev", "superset"]
    public static let cliVersionString = "VibeArbor CLI 0.1.0 (aliases: varbor, paradev, superset)"

    private static let panesSubcommands: Set<String> = [
        "list", "split", "new-tab", "resize", "equalize", "swap", "close", "open", "sidebar",
    ]
    private static let browserSubcommands: Set<String> = [
        "list", "open", "navigate", "console", "network", "eval", "screenshot",
    ]
    private static let pagesSubcommands: Set<String> = [
        "list", "publish",
    ]
    private static let tasksSubcommands: Set<String> = [
        "list", "create", "update",
    ]

    private let appGroupContainer: AppGroupContainer
    private let sshKeyManager: SSHKeyManager
    private let terminalSessionsProvider: @Sendable () async -> [TerminalSessionSummary]
    private let panesHandler: CommandHandler
    private let browserHandler: CommandHandler
    private let pagesHandler: CommandHandler
    private let tasksHandler: CommandHandler

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        sshKeyManager: SSHKeyManager = SSHKeyManager(),
        terminalSessionsProvider: @escaping @Sendable () async -> [TerminalSessionSummary] = { [] },
        panesHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "panes", args: args, cwd: cwd)
        },
        browserHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "browser", args: args, cwd: cwd)
        },
        pagesHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "pages", args: args, cwd: cwd)
        },
        tasksHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "tasks", args: args, cwd: cwd)
        }
    ) {
        self.appGroupContainer = appGroupContainer
        self.sshKeyManager = sshKeyManager
        self.terminalSessionsProvider = terminalSessionsProvider
        self.panesHandler = panesHandler
        self.browserHandler = browserHandler
        self.pagesHandler = pagesHandler
        self.tasksHandler = tasksHandler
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

        let remainingArgs = Array(subcommands.dropFirst())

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
            let action = remainingArgs.first?.lowercased() ?? "list"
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
            let action = remainingArgs.first?.lowercased() ?? "list"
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
            let action = remainingArgs.first?.lowercased() ?? "list"
            guard action == "list" else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: \(invokedName) ssh list\n",
                    updatedCwd: cwd
                )
            }
            return listSSHKeys(cwd: cwd)

        case "panes":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "panes",
                allowedActions: Self.panesSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: panesHandler
            )

        case "browser":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "browser",
                allowedActions: Self.browserSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: browserHandler
            )

        case "pages":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "pages",
                allowedActions: Self.pagesSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: pagesHandler
            )

        case "tasks":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "tasks",
                allowedActions: Self.tasksSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: tasksHandler
            )

        default:
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown subcommand '\(first)'. Run '\(invokedName) help'.\n",
                updatedCwd: cwd
            )
        }
    }

    private func dispatchSubcommand(
        invokedName: String,
        domain: String,
        allowedActions: Set<String>,
        args: [String],
        cwd: String,
        handler: CommandHandler
    ) async -> ShellExecutionResult {
        let normalizedArgs = args.isEmpty ? ["list"] : args
        let action = normalizedArgs[0].lowercased()
        guard allowedActions.contains(action) else {
            let sortedActions = allowedActions.sorted().joined(separator: "|")
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown \(domain) subcommand '\(action)'. Usage: \(invokedName) \(domain) <\(sortedActions)> [args...]\n",
                updatedCwd: cwd
            )
        }
        var forwarded = normalizedArgs
        forwarded[0] = action
        return await handler(forwarded, cwd)
    }

    public static func defaultUnconfiguredResult(domain: String, args: [String], cwd: String) -> ShellExecutionResult {
        let action = args.first?.lowercased() ?? "list"
        if action == "list" {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: "No \(domain) coordinator attached (0 items).\n",
                stderr: "",
                updatedCwd: cwd
            )
        }
        return ShellExecutionResult(
            exitCode: 1,
            stdout: "",
            stderr: "No \(domain) handler attached for '\(action)'.\n",
            updatedCwd: cwd
        )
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
          \(command) panes <list|split|new-tab|resize|equalize|swap|close|open|sidebar>
          \(command) browser <list|open|navigate|console|network|eval|screenshot>
          \(command) pages <list|publish>
          \(command) tasks <list|create|update>
        """ + "\n"
    }
}
