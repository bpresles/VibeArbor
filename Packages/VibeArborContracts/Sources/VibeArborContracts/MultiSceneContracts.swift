import Foundation

/// Role assigned to an iPadOS `UIWindowScene` / SwiftUI scene window.
public enum SceneWindowRole: String, Codable, Sendable, Hashable, CaseIterable {
    case primaryIDE
    case externalPreview
    case workspaceWindow
}

/// Launch and state restoration payload for a VibeArbor multi-scene window.
public struct SceneWindowPayload: Codable, Sendable, Hashable, Equatable {
    public let sceneID: String
    public let workspaceID: UUID?
    public let workspacePath: String?
    public let role: SceneWindowRole
    public let initialPreviewURL: String?

    public init(
        sceneID: String,
        workspaceID: UUID? = nil,
        workspacePath: String? = nil,
        role: SceneWindowRole,
        initialPreviewURL: String? = nil
    ) {
        self.sceneID = sceneID
        self.workspaceID = workspaceID
        self.workspacePath = workspacePath
        self.role = role
        self.initialPreviewURL = initialPreviewURL
    }
}

/// Category of cross-scene state synchronization event broadcast across active windows.
public enum SceneSyncEventKind: String, Codable, Sendable, CaseIterable {
    case workspaceUpdated
    case layoutUpdated
    case agentSessionUpdated
    case previewPortChanged
}

/// Event emitted when one scene mutates shared workspace, layout, agent, or preview state.
public struct SceneSyncEvent: Codable, Sendable, Equatable {
    public let originSceneID: String
    public let workspaceID: UUID?
    public let kind: SceneSyncEventKind
    public let timestamp: Date

    public init(
        originSceneID: String,
        workspaceID: UUID? = nil,
        kind: SceneSyncEventKind,
        timestamp: Date = Date()
    ) {
        self.originSceneID = originSceneID
        self.workspaceID = workspaceID
        self.kind = kind
        self.timestamp = timestamp
    }
}
