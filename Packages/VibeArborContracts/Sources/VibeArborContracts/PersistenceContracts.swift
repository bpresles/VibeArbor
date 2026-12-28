import Foundation

/// Persisted repository project record stored in SQLite.
public struct ProjectRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let name: String
    public let rootPath: String
    public let forgeKind: String
    public let forgeBaseURL: String?
    public let remoteURL: String?
    public let defaultBranch: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        rootPath: String,
        forgeKind: String,
        forgeBaseURL: String? = nil,
        remoteURL: String? = nil,
        defaultBranch: String = "main",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.forgeKind = forgeKind
        self.forgeBaseURL = forgeBaseURL
        self.remoteURL = remoteURL
        self.defaultBranch = defaultBranch
        self.createdAt = createdAt
    }
}

/// Persisted Git worktree workspace record stored in SQLite.
public struct WorkspaceRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let projectID: UUID
    public let parentWorkspaceID: UUID?
    public let name: String
    public let branch: String
    public let prNumber: Int?
    public let worktreePath: String
    public let tagsJSON: String
    public let allowLANServer: Bool
    public let setupStatus: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        parentWorkspaceID: UUID? = nil,
        name: String,
        branch: String,
        prNumber: Int? = nil,
        worktreePath: String,
        tagsJSON: String = "[]",
        allowLANServer: Bool = false,
        setupStatus: String = "pending",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.parentWorkspaceID = parentWorkspaceID
        self.name = name
        self.branch = branch
        self.prNumber = prNumber
        self.worktreePath = worktreePath
        self.tagsJSON = tagsJSON
        self.allowLANServer = allowLANServer
        self.setupStatus = setupStatus
        self.createdAt = createdAt
    }
}

/// Persisted layout snapshot for an iPadOS `UIWindowScene` / SwiftUI scene.
public struct SceneLayoutRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: String { sceneID }
    public let sceneID: String
    public let activeWorkspaceID: UUID?
    public let mainTabsJSON: String
    public let sidebarOpen: Bool
    public let sidebarFullScreen: Bool
    public let sidebarTabsJSON: String
    public let updatedAt: Date

    public init(
        sceneID: String,
        activeWorkspaceID: UUID? = nil,
        mainTabsJSON: String = "[]",
        sidebarOpen: Bool = false,
        sidebarFullScreen: Bool = false,
        sidebarTabsJSON: String = "[]",
        updatedAt: Date = Date()
    ) {
        self.sceneID = sceneID
        self.activeWorkspaceID = activeWorkspaceID
        self.mainTabsJSON = mainTabsJSON
        self.sidebarOpen = sidebarOpen
        self.sidebarFullScreen = sidebarFullScreen
        self.sidebarTabsJSON = sidebarTabsJSON
        self.updatedAt = updatedAt
    }
}

/// Persisted coding agent session metadata stored in SQLite.
public struct AgentSessionRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let workspaceID: UUID
    public let mode: String
    public let providerID: UUID?
    public let modelID: String?
    public let state: String
    public let transcriptPath: String?
    public let updatedAt: Date

    public init(
        id: UUID = UUID(),
        workspaceID: UUID,
        mode: String,
        providerID: UUID? = nil,
        modelID: String? = nil,
        state: String,
        transcriptPath: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.mode = mode
        self.providerID = providerID
        self.modelID = modelID
        self.state = state
        self.transcriptPath = transcriptPath
        self.updatedAt = updatedAt
    }
}

/// Persisted terminal instance metadata stored in SQLite.
public struct TerminalRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let workspaceID: UUID
    public let title: String
    public let cwd: String
    public let workerUUID: String?
    public let listeningPortsJSON: String
    public let scrollbackPath: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        workspaceID: UUID,
        title: String,
        cwd: String,
        workerUUID: String? = nil,
        listeningPortsJSON: String = "[]",
        scrollbackPath: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.cwd = cwd
        self.workerUUID = workerUUID
        self.listeningPortsJSON = listeningPortsJSON
        self.scrollbackPath = scrollbackPath
        self.createdAt = createdAt
    }
}

/// Execution state for a local Kanban / workspace task.
public enum TaskStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case todo
    case inProgress
    case done
    case blocked
}

/// Persisted task item linked to a project and optionally a workspace.
public struct TaskRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let projectID: UUID
    public let workspaceID: UUID?
    public let title: String
    public let description: String
    public let status: TaskStatus
    public let dependenciesJSON: String
    public let updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        workspaceID: UUID? = nil,
        title: String,
        description: String = "",
        status: TaskStatus = .todo,
        dependenciesJSON: String = "[]",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.workspaceID = workspaceID
        self.title = title
        self.description = description
        self.status = status
        self.dependenciesJSON = dependenciesJSON
        self.updatedAt = updatedAt
    }
}

/// Persisted locally served HTML/JS page bundle metadata.
public struct LocalPageRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let slug: String
    public let workspaceID: UUID?
    public let title: String
    public let directoryPath: String
    public let entryFile: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        slug: String,
        workspaceID: UUID? = nil,
        title: String,
        directoryPath: String,
        entryFile: String = "index.html",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.slug = slug
        self.workspaceID = workspaceID
        self.title = title
        self.directoryPath = directoryPath
        self.entryFile = entryFile
        self.createdAt = createdAt
    }
}
