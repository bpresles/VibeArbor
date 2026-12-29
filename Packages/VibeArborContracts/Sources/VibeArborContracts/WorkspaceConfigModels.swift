import Foundation

/// Policy decision returned by `ACPPermissionPolicy` for an agent tool or shell request.
public enum ACPPermissionDecision: Codable, Sendable, Equatable {
    case autoApprove
    case requireUserConfirmation(reason: String)
    case deny(reason: String)
}

/// Origin config format detected for a workspace repository.
public enum WorkspaceConfigSource: String, Codable, Sendable, CaseIterable {
    case vibearbor
    case paradev
    case superset
}

/// Port forwarding / preview configuration from `.vibearbor/config.toml` (or `.paradev`/`.superset`).
public struct PortConfig: Codable, Sendable, Equatable {
    public let defaultPort: UInt16
    public let label: String?
    public let preview: Bool

    public init(defaultPort: UInt16, label: String? = nil, preview: Bool = false) {
        self.defaultPort = defaultPort
        self.label = label
        self.preview = preview
    }
}

/// Lifecycle command section (`[install]`, `[setup]`, `[archive]`).
public struct CommandSectionConfig: Codable, Sendable, Equatable {
    public let run: [String]
    public let cwd: String?

    public init(run: [String], cwd: String? = nil) {
        self.run = run
        self.cwd = cwd
    }
}

/// Named terminal preset inside `[terminals.<name>]`.
public struct TerminalConfig: Codable, Sendable, Equatable {
    public let run: String
    public let cwd: String?
    public let isDefault: Bool

    public init(run: String, cwd: String? = nil, isDefault: Bool = false) {
        self.run = run
        self.cwd = cwd
        self.isDefault = isDefault
    }
}

/// Normalized workspace configuration parsed from `.vibearbor/`, `.paradev/`, or `.superset/`.
public struct WorkspaceConfig: Codable, Sendable, Equatable {
    public let source: WorkspaceConfigSource
    public let install: CommandSectionConfig?
    public let setup: CommandSectionConfig?
    public let archive: CommandSectionConfig?
    public let terminals: [String: TerminalConfig]
    public let ports: [String: PortConfig]

    public init(
        source: WorkspaceConfigSource,
        install: CommandSectionConfig? = nil,
        setup: CommandSectionConfig? = nil,
        archive: CommandSectionConfig? = nil,
        terminals: [String: TerminalConfig] = [:],
        ports: [String: PortConfig] = [:]
    ) {
        self.source = source
        self.install = install
        self.setup = setup
        self.archive = archive
        self.terminals = terminals
        self.ports = ports
    }
}

/// Discovered `package.json` script entry for quick-run menus.
public struct PackageScriptItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let command: String

    public init(name: String, command: String) {
        self.name = name
        self.command = command
    }
}
