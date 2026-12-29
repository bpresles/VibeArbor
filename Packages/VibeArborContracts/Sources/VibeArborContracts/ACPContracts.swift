import Foundation

/// User interaction mode for an Oh My Pi (`omp`) agent session (exclusively Terminal TUI).
public enum AgentInteractionMode: String, Codable, Sendable, CaseIterable {
    case terminalTUI
}

/// Lifecycle state of a managed `omp` agent session.
public enum AgentSessionState: String, Codable, Sendable, CaseIterable {
    case queued
    case idle
    case running
    case waitingPermission
    case failed
    case cancelled
}

/// Tool capability category requested by an ACP agent turn.
public enum ACPToolKind: String, Codable, Sendable, CaseIterable {
    case readFile
    case editFileHashline
    case writeFile
    case searchFiles
    case runShell
    case gitCommand
    case bunCommand
    case browserAction
    case webFetch
    case webSearch = "web_search"
    case spawnSubAgent
}

/// Interactive permission prompt surfaced to the user via `ACPOrchestrator` / Oh My Pi TUI or Live Activity.
public struct ACPPermissionRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sessionID: String
    public let toolKind: ACPToolKind
    public let summary: String
    public let detail: String
    public let targetPath: String?
    public let isDestructive: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        sessionID: String,
        toolKind: ACPToolKind,
        summary: String,
        detail: String,
        targetPath: String? = nil,
        isDestructive: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sessionID = sessionID
        self.toolKind = toolKind
        self.summary = summary
        self.detail = detail
        self.targetPath = targetPath
        self.isDestructive = isDestructive
        self.createdAt = createdAt
    }
}

/// User decision returned for a pending `ACPPermissionRequest`.
public enum ACPPermissionResponse: String, Codable, Sendable, CaseIterable {
    case approveOnce
    case approveForWorktree
    case deny
}

/// Author role for a chat message in an ACP conversation.
public enum ACPMessageRole: String, Codable, Sendable, CaseIterable {
    case user
    case assistant
    case tool
    case system
}

/// Structured tool invocation attached to an assistant/tool `ACPChatMessage`.
public struct ACPToolCallRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let toolKind: ACPToolKind
    public let title: String
    public let inputSummary: String
    public let outputSummary: String?
    public let diffPatch: String?
    public let status: String

    public init(
        id: String,
        toolKind: ACPToolKind,
        title: String,
        inputSummary: String,
        outputSummary: String? = nil,
        diffPatch: String? = nil,
        status: String
    ) {
        self.id = id
        self.toolKind = toolKind
        self.title = title
        self.inputSummary = inputSummary
        self.outputSummary = outputSummary
        self.diffPatch = diffPatch
        self.status = status
    }
}

/// Chat timeline entry recorded by `ACPOrchestrator`.
public struct ACPChatMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let role: ACPMessageRole
    public let content: String
    public let toolCalls: [ACPToolCallRecord]
    public let timestamp: Date
    public let isStreaming: Bool

    public init(
        id: UUID = UUID(),
        role: ACPMessageRole,
        content: String,
        toolCalls: [ACPToolCallRecord] = [],
        timestamp: Date = Date(),
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.timestamp = timestamp
        self.isStreaming = isStreaming
    }
}

/// Wire frame for Agent Client Protocol (JSON-RPC 2.0).
public struct ACPJSONRPCFrame: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let id: String?
    public let method: String?
    public let paramsJSON: String?
    public let resultJSON: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        jsonrpc: String = "2.0",
        id: String? = nil,
        method: String? = nil,
        paramsJSON: String? = nil,
        resultJSON: String? = nil,
        errorCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.paramsJSON = paramsJSON
        self.resultJSON = resultJSON
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }
}

/// XPC interface exported by `AgentRuntimeWorker` and consumed by the host `ProcessBroker`.
@objc(VAAgentWorkerXPCProtocol)
public protocol AgentWorkerXPCProtocol {
    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void)
    func startSession(
        sessionID: String,
        worktreePath: String,
        mode: String,
        providerConfigJSON: String,
        apiKey: String,
        reply: @escaping @Sendable (Bool, String?) -> Void
    )
    func sendACPFrame(
        sessionID: String,
        frameJSON: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    )
    func hashLineReadFile(
        worktreePath: String,
        relativePath: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    )
    func hashLineApplyEdit(
        worktreePath: String,
        relativePath: String,
        editsJSON: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    )
    func cancelSession(sessionID: String, reply: @escaping @Sendable () -> Void)
}

/// Builds a configured `NSXPCInterface` for `AgentWorkerXPCProtocol`.
public func makeAgentWorkerXPCInterface() -> NSXPCInterface {
    NSXPCInterface(with: AgentWorkerXPCProtocol.self)
}
