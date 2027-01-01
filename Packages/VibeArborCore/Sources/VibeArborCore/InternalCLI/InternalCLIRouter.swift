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

    private static let workspacesSubcommands: Set<String> = [
        "list", "create", "get", "delete", "remove", "sleep",
    ]
    private static let terminalsSubcommands: Set<String> = [
        "list", "read", "send", "close",
    ]
    private static let agentsSubcommands: Set<String> = [
        "list", "create", "wait", "explain",
    ]
    private static let sessionsSubcommands: Set<String> = [
        "list", "read", "send", "close",
    ]
    private static let notificationsSubcommands: Set<String> = [
        "send", "show",
    ]
    private static let panesSubcommands: Set<String> = [
        "list", "split", "new-tab", "resize", "equalize", "swap", "close", "open", "sidebar",
    ]
    private static let browserSubcommands: Set<String> = [
        "list", "open", "navigate", "console", "network", "eval", "screenshot",
    ]
    private static let tasksSubcommands: Set<String> = [
        "list", "create", "update", "delete", "remove",
    ]
    private static let devServerSubcommands: Set<String> = [
        "status", "start", "stop", "logs",
    ]
    private static let sshSubcommands: Set<String> = [
        "list",
    ]
    private static let supportedDomains: Set<String> = [
        "workspaces", "terminals", "ssh", "agents", "sessions",
        "snapshot", "notifications", "panes", "browser", "tasks", "dev-server",
    ]

    private let appGroupContainer: AppGroupContainer
    private let sshKeyManager: SSHKeyManager
    private let terminalSessionsProvider: @Sendable () async -> [TerminalSessionSummary]
    private let panesHandler: CommandHandler
    private let browserHandler: CommandHandler
    private let tasksHandler: CommandHandler
    private let workspacesHandler: CommandHandler?
    private let terminalsActionHandler: CommandHandler?
    private let agentsHandler: CommandHandler
    private let sessionsHandler: CommandHandler
    private let snapshotHandler: CommandHandler
    private let notificationsHandler: CommandHandler
    private let devServerHandler: CommandHandler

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
        tasksHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "tasks", args: args, cwd: cwd)
        },
        workspacesHandler: CommandHandler? = nil,
        terminalsActionHandler: CommandHandler? = nil,
        agentsHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "agents", args: args, cwd: cwd)
        },
        sessionsHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "sessions", args: args, cwd: cwd)
        },
        snapshotHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "snapshot", args: args, cwd: cwd)
        },
        notificationsHandler: @escaping CommandHandler = { args, cwd in
            InternalCLIRouter.defaultUnconfiguredResult(domain: "notifications", args: args, cwd: cwd)
        },
        devServerHandler: @escaping CommandHandler = { args, cwd in
            let action = args.first?.lowercased() ?? "status"
            return ShellExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Dev server coordinator unavailable for '\(action)'.\n",
                updatedCwd: cwd
            )
        }
    ) {
        self.appGroupContainer = appGroupContainer
        self.sshKeyManager = sshKeyManager
        self.terminalSessionsProvider = terminalSessionsProvider
        self.panesHandler = panesHandler
        self.browserHandler = browserHandler
        self.tasksHandler = tasksHandler
        self.workspacesHandler = workspacesHandler
        self.terminalsActionHandler = terminalsActionHandler
        self.agentsHandler = agentsHandler
        self.sessionsHandler = sessionsHandler
        self.snapshotHandler = snapshotHandler
        self.notificationsHandler = notificationsHandler
        self.devServerHandler = devServerHandler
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
            return Self.handleHelpInvocation(command: invokedName, args: remainingArgs, cwd: cwd)

        case "workspaces":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "workspaces",
                allowedActions: Self.workspacesSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: { forwarded, currentCwd in
                    if let workspacesHandler {
                        return await workspacesHandler(forwarded, currentCwd)
                    }
                    if forwarded.first == "list" {
                        return listWorkspaces(cwd: currentCwd)
                    }
                    return Self.defaultUnconfiguredResult(domain: "workspaces", args: forwarded, cwd: currentCwd)
                }
            )

        case "terminals":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "terminals",
                allowedActions: Self.terminalsSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: { forwarded, currentCwd in
                    if let terminalsActionHandler {
                        return await terminalsActionHandler(forwarded, currentCwd)
                    }
                    if forwarded.first == "list" {
                        return await listTerminals(cwd: currentCwd)
                    }
                    return Self.defaultUnconfiguredResult(domain: "terminals", args: forwarded, cwd: currentCwd)
                }
            )

        case "ssh":
            if let firstArg = remainingArgs.first?.lowercased(),
               firstArg == "--help" || firstArg == "-h" || firstArg == "help"
            {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.domainHelpText(command: invokedName, domain: "ssh"),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            let action = remainingArgs.first?.lowercased() ?? "list"
            guard action == "list" else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Usage: \(invokedName) ssh list [--json]\n",
                    updatedCwd: cwd
                )
            }
            let trailing = Array(remainingArgs.dropFirst())
            if trailing.prefix(while: { $0 != "--" }).contains(where: { $0 == "--help" || $0 == "-h" }) {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.actionHelpText(command: invokedName, domain: "ssh", action: "list"),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            var asJSON = false
            for arg in trailing {
                if arg == "--json" {
                    asJSON = true
                } else if arg.hasPrefix("-") {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Unknown option '\(arg)'. Usage: \(invokedName) ssh list [--json]\n",
                        updatedCwd: cwd
                    )
                } else {
                    return ShellExecutionResult(
                        exitCode: 2,
                        stdout: "",
                        stderr: "Unexpected argument '\(arg)'. Usage: \(invokedName) ssh list [--json]\n",
                        updatedCwd: cwd
                    )
                }
            }
            return listSSHKeys(cwd: cwd, asJSON: asJSON)

        case "agents":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "agents",
                allowedActions: Self.agentsSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: agentsHandler
            )

        case "sessions":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "sessions",
                allowedActions: Self.sessionsSubcommands,
                args: remainingArgs,
                cwd: cwd,
                defaultAction: "list",
                handler: sessionsHandler
            )

        case "snapshot":
            if let firstArg = remainingArgs.first?.lowercased(),
               firstArg == "--help" || firstArg == "-h" || firstArg == "help"
            {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.domainHelpText(command: invokedName, domain: "snapshot"),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            if remainingArgs.prefix(while: { $0 != "--" }).contains(where: { $0 == "--help" || $0 == "-h" }) {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.domainHelpText(command: invokedName, domain: "snapshot"),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
            return await snapshotHandler(remainingArgs, cwd)

        case "notifications":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "notifications",
                allowedActions: Self.notificationsSubcommands,
                args: remainingArgs,
                cwd: cwd,
                defaultAction: "send",
                handler: notificationsHandler
            )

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

        case "tasks":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "tasks",
                allowedActions: Self.tasksSubcommands,
                args: remainingArgs,
                cwd: cwd,
                handler: tasksHandler
            )

        case "dev-server":
            return await dispatchSubcommand(
                invokedName: invokedName,
                domain: "dev-server",
                allowedActions: Self.devServerSubcommands,
                args: remainingArgs,
                cwd: cwd,
                defaultAction: "status",
                handler: devServerHandler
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
        defaultAction: String? = "list",
        handler: CommandHandler
    ) async -> ShellExecutionResult {
        if let firstArg = args.first?.lowercased(),
           firstArg == "--help" || firstArg == "-h" || firstArg == "help"
        {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: Self.domainHelpText(command: invokedName, domain: domain),
                stderr: "",
                updatedCwd: cwd
            )
        }

        let sortedActions = allowedActions.sorted().joined(separator: "|")
        let normalizedArgs: [String]
        if args.isEmpty {
            guard let defaultAction else {
                return ShellExecutionResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: "Missing \(domain) subcommand. Usage: \(invokedName) \(domain) <\(sortedActions)> [args...]\n",
                    updatedCwd: cwd
                )
            }
            normalizedArgs = [defaultAction]
        } else {
            normalizedArgs = args
        }

        let rawAction = normalizedArgs[0].lowercased()
        guard allowedActions.contains(rawAction) else {
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown \(domain) subcommand '\(rawAction)'. Usage: \(invokedName) \(domain) <\(sortedActions)> [args...]\n",
                updatedCwd: cwd
            )
        }

        let forwardedAction = Self.normalizeForwardedAction(domain: domain, action: rawAction)
        let helpAction = Self.normalizeHelpAction(domain: domain, action: forwardedAction)

        let trailingArgs = normalizedArgs.dropFirst()
        if (domain == "terminals" && forwardedAction == "send")
            || (domain == "browser" && forwardedAction == "eval")
        {
            if let firstAfterAction = trailingArgs.first,
               firstAfterAction == "--help" || firstAfterAction == "-h"
            {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.actionHelpText(command: invokedName, domain: domain, action: helpAction),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
        } else {
            let beforeDoubleDash = trailingArgs.prefix(while: { $0 != "--" })
            if beforeDoubleDash.contains(where: { $0 == "--help" || $0 == "-h" }) {
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: Self.actionHelpText(command: invokedName, domain: domain, action: helpAction),
                    stderr: "",
                    updatedCwd: cwd
                )
            }
        }

        var forwarded = normalizedArgs
        forwarded[0] = forwardedAction
        return await handler(forwarded, cwd)
    }

    private static func normalizeForwardedAction(domain: String, action: String) -> String {
        if (domain == "workspaces" || domain == "tasks") && action == "remove" {
            return "delete"
        }
        return action
    }

    private static func normalizeHelpAction(domain: String, action: String) -> String {
        if domain == "workspaces" || domain == "tasks", action == "remove" {
            return "delete"
        }
        if domain == "notifications", action == "show" {
            return "send"
        }
        return action
    }

    private static func allowedActions(for domain: String) -> Set<String>? {
        switch domain {
        case "workspaces": return workspacesSubcommands
        case "terminals": return terminalsSubcommands
        case "ssh": return sshSubcommands
        case "agents": return agentsSubcommands
        case "sessions": return sessionsSubcommands
        case "snapshot": return []
        case "notifications": return notificationsSubcommands
        case "panes": return panesSubcommands
        case "browser": return browserSubcommands
        case "tasks": return tasksSubcommands
        case "dev-server": return devServerSubcommands
        default: return nil
        }
    }

    private static func handleHelpInvocation(
        command: String,
        args: [String],
        cwd: String
    ) -> ShellExecutionResult {
        guard let rawTopic = args.first else {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: helpText(command: command),
                stderr: "",
                updatedCwd: cwd
            )
        }

        let topic = rawTopic.lowercased()
        guard supportedDomains.contains(topic) else {
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown help topic '\(topic)'. Run '\(command) help'.\n",
                updatedCwd: cwd
            )
        }

        guard let rawAction = args.dropFirst().first else {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: domainHelpText(command: command, domain: topic),
                stderr: "",
                updatedCwd: cwd
            )
        }

        let action = rawAction.lowercased()
        if action == "--help" || action == "-h" {
            return ShellExecutionResult(
                exitCode: 0,
                stdout: domainHelpText(command: command, domain: topic),
                stderr: "",
                updatedCwd: cwd
            )
        }

        let allowed = allowedActions(for: topic) ?? []
        guard allowed.contains(action) else {
            return ShellExecutionResult(
                exitCode: 2,
                stdout: "",
                stderr: "Unknown \(topic) subcommand '\(action)'. Run '\(command) help \(topic)'.\n",
                updatedCwd: cwd
            )
        }

        let normalized = normalizeHelpAction(domain: topic, action: action)
        return ShellExecutionResult(
            exitCode: 0,
            stdout: actionHelpText(command: command, domain: topic, action: normalized),
            stderr: "",
            updatedCwd: cwd
        )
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

    private struct SSHKeyJSONEntry: Encodable {
        let label: String
        let algorithm: String
        let fingerprintSHA256: String
        let publicKeyOpenSSH: String
    }

    private func listSSHKeys(cwd: String, asJSON: Bool = false) -> ShellExecutionResult {
        do {
            let keys = try sshKeyManager.listKeys()
            if asJSON {
                let items = keys.map { key in
                    SSHKeyJSONEntry(
                        label: key.label,
                        algorithm: key.algorithm.rawValue,
                        fingerprintSHA256: key.fingerprintSHA256,
                        publicKeyOpenSSH: key.publicKeyOpenSSH
                    )
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = (try? encoder.encode(items)) ?? Data("[]".utf8)
                let json = String(data: data, encoding: .utf8) ?? "[]"
                return ShellExecutionResult(
                    exitCode: 0,
                    stdout: json + "\n",
                    stderr: "",
                    updatedCwd: cwd
                )
            }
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
          \(command) help [command [subcommand]]
          \(command) workspaces <list|create|get|delete|sleep>
          \(command) terminals <list|read|send|close>
          \(command) ssh list
          \(command) agents <list|create|wait|explain>
          \(command) sessions <list|read|send|close>
          \(command) snapshot
          \(command) notifications <send|show>
          \(command) panes <list|split|new-tab|resize|equalize|swap|close|open|sidebar>
          \(command) browser <list|open|navigate|console|network|eval|screenshot>
          \(command) tasks <list|create|update|delete>
          \(command) dev-server <status|start|stop|logs>

        Run '\(command) help <command>' or '\(command) <command> --help' for details.
        """ + "\n"
    }

    private static func domainHelpText(command: String, domain: String) -> String {
        switch domain {
        case "workspaces":
            return """
            Usage: \(command) workspaces <subcommand> [options]
            Subcommands:
              list [--json]                                  List repositories and worktrees
              create <name> [branch] [--json]                Create a workspace worktree
              get <id|name> [--json]                         Inspect a workspace
              delete <id|name> [--force] [--delete-branch]   Delete a workspace (alias: remove)
              sleep [id|name]                                Suspend idle dev servers
            """ + "\n"
        case "terminals":
            return """
            Usage: \(command) terminals <subcommand> [options]
            Subcommands:
              list [--json]                                  List active terminal sessions
              read [sessionID] [--lines N] [--tail N] [--json] Read recent terminal output
              send [sessionID] [--] <command...>             Send a command to a terminal
              close <sessionID> [--force]                    Close a terminal session
            """ + "\n"
        case "ssh":
            return """
            Usage: \(command) ssh list [--json]
            Subcommands:
              list [--json]                                  List configured SSH key fingerprints
            """ + "\n"
        case "agents":
            return """
            Usage: \(command) agents <subcommand> [options]
            Subcommands:
              list [--status S] [--json]                     List orchestrated agent sessions
              create <workspace> [branch] [preset] [prompt...] [--no-wait] [--json]
                                                             Create workspace and start agent
              wait <sessionID> [--timeout seconds] [--json]  Wait for agent session completion
              explain <sessionID> [--json]                   Show agent session diagnostics
            """ + "\n"
        case "sessions":
            return """
            Usage: \(command) sessions <subcommand> [options]
            Subcommands:
              list [--status S] [--json]                     List active agent sessions (default)
              read <sessionID> [--lines N] [--tail N] [--json] Read session status and output
              send <sessionID> <message...> [--queue|--steer] Send follow-up prompt to session
              close <sessionID> [--force]                    Cancel and close a session
            """ + "\n"
        case "snapshot":
            return """
            Usage: \(command) snapshot [--json]
            Capture a summary of workspace memory, sessions, terminals, and browser panes.
            """ + "\n"
        case "notifications":
            return """
            Usage: \(command) notifications <subcommand> [options]
            Subcommands:
              send [title] [body...] [--level info|warn|error] [--kind K]
                                                             Send a workspace notification (default)
              show [title] [body...] [--level info|warn|error] [--kind K]
                                                             Alias for 'send'
            """ + "\n"
        case "panes":
            return """
            Usage: \(command) panes <subcommand> [options]
            Subcommands:
              list [--focused] [--json]                      List open workspace panes
              split [left|right|up|down] [kind] [--focused]  Split a pane
              new-tab [kind] [--sidebar]                     Open a new tab
              resize [paneID] <ratio> [--focused]            Resize a split pane
              equalize                                       Equalize split ratios
              swap <paneA-uuid> <paneB-uuid>                 Swap two panes
              close <paneID|--focused> [--force]             Close a pane
              open <changes|editor|browser|terminal|agent> [target]
                                                             Open a pane in the sidebar
              sidebar <show|hide|fullscreen|normal|toggle>   Control the sidebar
            """ + "\n"
        case "browser":
            return """
            Usage: \(command) browser <subcommand> [options]
            Subcommands:
              list [--json]                                  List open browser panes
              open <url> [--lan]                             Open a new browser pane
              navigate [paneID] <url> [--no-wait] [--timeout seconds]
                                                             Navigate a browser pane
              console [paneID] [--lines N] [--tail N] [--level log|warn|error] [--clear] [--json]
                                                             Read or clear console logs
              network [paneID] [--lines N] [--tail N] [--kind fetch|xhr|websocket] [--status S] [--clear] [--json]
                                                             Read or clear network logs
              eval [paneID] [--] <expression>                Evaluate a read-only expression
              screenshot [paneID] [--json]                   Capture a PNG screenshot
            """ + "\n"
        case "tasks":
            return """
            Usage: \(command) tasks <subcommand> [options]
            Subcommands:
              list [--status S] [--json]                     List workspace tasks
              create <title> [--status S] [--json]           Create a new task
              update <taskID> <status|title> [--status S]    Update a task
              delete <taskID> [--force]                      Delete a task (alias: remove)
            """ + "\n"
        case "dev-server":
            return """
            Usage: \(command) dev-server <subcommand> [options]
            Subcommands:
              status [--all] [--json]                        Show dev server status (default)
              start [--port N] [--lan|--local] [--root PATH] [--restart]
                                                             Start the workspace dev server
              stop [--all] [--force]                         Stop running dev server(s)
              logs [--lines N] [--tail N] [--clear] [--json] Read or clear dev server logs
            """ + "\n"
        default:
            return helpText(command: command)
        }
    }

    private static func actionHelpText(command: String, domain: String, action: String) -> String {
        switch (domain, action) {
        case ("workspaces", "list"):
            return "Usage: \(command) workspaces list [--json]\nList repositories and worktrees in the workspace container.\n"
        case ("workspaces", "create"):
            return "Usage: \(command) workspaces create <name> [branch] [--json]\nCreate a new workspace worktree and branch.\n"
        case ("workspaces", "get"):
            return "Usage: \(command) workspaces get <id|name> [--json]\nDisplay metadata and status for a workspace.\n"
        case ("workspaces", "delete"):
            return "Usage: \(command) workspaces delete <id|name> [--force] [--delete-branch]\nDelete a workspace worktree (alias: remove).\n"
        case ("workspaces", "sleep"):
            return "Usage: \(command) workspaces sleep [id|name]\nSuspend idle dev servers for the target or active workspace.\n"

        case ("terminals", "list"):
            return "Usage: \(command) terminals list [--json]\nList active terminal sessions.\n"
        case ("terminals", "read"):
            return "Usage: \(command) terminals read [sessionID] [--lines N] [--tail N] [--json]\nRead recent terminal output and history.\n"
        case ("terminals", "send"):
            return "Usage: \(command) terminals send [sessionID] [--] <command...>\nSend a command line to the target or active terminal session.\n"
        case ("terminals", "close"):
            return "Usage: \(command) terminals close <sessionID> [--force]\nClose a terminal session.\n"

        case ("ssh", "list"):
            return "Usage: \(command) ssh list [--json]\nList configured SSH key labels, algorithms, and SHA-256 fingerprints.\n"

        case ("agents", "list"):
            return "Usage: \(command) agents list [--status S] [--json]\nList orchestrated agent sessions, optionally filtered by status.\n"
        case ("agents", "create"):
            return "Usage: \(command) agents create <workspaceName> [branch] [preset] [prompt...] [--no-wait] [--json]\nCreate a workspace and launch an orchestrated agent session.\n"
        case ("agents", "wait"):
            return "Usage: \(command) agents wait <sessionID> [--timeout seconds] [--json]\nWait until an orchestrated agent session reaches a terminal state.\n"
        case ("agents", "explain"):
            return "Usage: \(command) agents explain <sessionID> [--json]\nPrint diagnostic details for an orchestrated agent session.\n"

        case ("sessions", "list"):
            return "Usage: \(command) sessions list [--status S] [--json]\nList agent sessions, optionally filtered by status.\n"
        case ("sessions", "read"):
            return "Usage: \(command) sessions read <sessionID> [--lines N] [--tail N] [--json]\nRead status and recent output for a session.\n"
        case ("sessions", "send"):
            return "Usage: \(command) sessions send <sessionID> <message...> [--queue|--steer]\nSend a follow-up prompt to a running session.\n"
        case ("sessions", "close"):
            return "Usage: \(command) sessions close <sessionID> [--force]\nCancel and close an active session.\n"

        case ("notifications", "send"):
            return "Usage: \(command) notifications send [title] [body...] [--level info|warn|error] [--kind K]\nSend a notification (alias: show).\n"

        case ("panes", "list"):
            return "Usage: \(command) panes list [--focused] [--json]\nList open panes in the active workspace layout.\n"
        case ("panes", "split"):
            return "Usage: \(command) panes split [left|right|up|down] [terminal|editor|browser|changes|agent] [--focused]\nSplit the focused or specified pane.\n"
        case ("panes", "new-tab"):
            return "Usage: \(command) panes new-tab [terminal|editor|browser|changes|agent] [--sidebar]\nCreate a new tab in the workspace or sidebar.\n"
        case ("panes", "resize"):
            return "Usage: \(command) panes resize [paneID] <ratio> [--focused]\nResize a split pane to the given ratio.\n"
        case ("panes", "equalize"):
            return "Usage: \(command) panes equalize\nEqualize all split ratios in the active workspace.\n"
        case ("panes", "swap"):
            return "Usage: \(command) panes swap <paneA-uuid> <paneB-uuid>\nSwap the positions of two panes.\n"
        case ("panes", "close"):
            return "Usage: \(command) panes close <paneID|--focused> [--force]\nClose the specified or focused pane.\n"
        case ("panes", "open"):
            return "Usage: \(command) panes open <changes|editor|browser|terminal|agent> [target]\nOpen a pane in the sidebar.\n"
        case ("panes", "sidebar"):
            return "Usage: \(command) panes sidebar <show|hide|fullscreen|normal|toggle>\nControl sidebar visibility and fullscreen state.\n"

        case ("browser", "list"):
            return "Usage: \(command) browser list [--json]\nList open browser panes in the active workspace.\n"
        case ("browser", "open"):
            return "Usage: \(command) browser open <url> [--lan]\nOpen a new browser pane navigated to the given URL.\n"
        case ("browser", "navigate"):
            return "Usage: \(command) browser navigate [paneID] <url> [--no-wait] [--timeout seconds]\nNavigate an existing browser pane to a URL.\n"
        case ("browser", "console"):
            return "Usage: \(command) browser console [paneID] [--lines N] [--tail N] [--level log|warn|error] [--clear] [--json]\nInspect or clear browser console logs.\n"
        case ("browser", "network"):
            return "Usage: \(command) browser network [paneID] [--lines N] [--tail N] [--kind fetch|xhr|websocket] [--status S] [--clear] [--json]\nInspect or clear captured browser network entries.\n"
        case ("browser", "eval"):
            return "Usage: \(command) browser eval [paneID] [--] <expression>\nEvaluate a read-only DOM or viewport expression.\n"
        case ("browser", "screenshot"):
            return "Usage: \(command) browser screenshot [paneID] [--json]\nCapture a PNG screenshot of a browser pane.\n"

        case ("tasks", "list"):
            return "Usage: \(command) tasks list [--status S] [--json]\nList workspace tasks, optionally filtered by status.\n"
        case ("tasks", "create"):
            return "Usage: \(command) tasks create <title> [--status S] [--json]\nCreate a new task in the workspace.\n"
        case ("tasks", "update"):
            return "Usage: \(command) tasks update <taskID> <status|title> [--status S]\nUpdate a task's status or title.\n"
        case ("tasks", "delete"):
            return "Usage: \(command) tasks delete <taskID> [--force]\nDelete a task (alias: remove).\n"

        case ("dev-server", "status"):
            return "Usage: \(command) dev-server status [--all] [--json]\nShow status for the current or all workspace dev servers.\n"
        case ("dev-server", "start"):
            return "Usage: \(command) dev-server start [--port N] [--lan|--local] [--root PATH] [--restart]\nStart or restart the workspace dev server.\n"
        case ("dev-server", "stop"):
            return "Usage: \(command) dev-server stop [--all] [--force]\nStop the active or all running dev servers.\n"
        case ("dev-server", "logs"):
            return "Usage: \(command) dev-server logs [--lines N] [--tail N] [--clear] [--json]\nRead or clear dev server output logs.\n"

        default:
            return domainHelpText(command: command, domain: domain)
        }
    }
}
