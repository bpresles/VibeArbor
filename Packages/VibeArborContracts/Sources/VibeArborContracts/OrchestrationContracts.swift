import Foundation

/// Lifecycle status of an orchestrated agent session across workspaces.
public enum OrchestratedAgentStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case running
    case waitingPermission
    case idle
    case completed
    case blocked
    case failed
    case cancelled
}

/// Execution surface kind for an orchestrated worker session.
public enum OrchestrationWorkerKind: String, Codable, Sendable, CaseIterable {
    case chat
    case terminal
}

/// Delivery mode when dispatching a prompt to an active or queued worker session.
public enum OrchestrationSendMode: String, Codable, Sendable, CaseIterable {
    case queue
    case steer
}

/// Summary of an individual orchestrated agent or terminal worker session.
public struct OrchestratedSessionSummary: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let workspaceID: UUID
    public let workspaceName: String
    public let branch: String
    public let agentPresetID: String
    public let kind: OrchestrationWorkerKind
    public let status: OrchestratedAgentStatus
    public let tags: [String]
    public let prompt: String
    public let lastOutputSummary: String
    public let queuePosition: Int?
    public let startedAt: Date?
    public let updatedAt: Date

    public init(
        id: UUID = UUID(),
        workspaceID: UUID,
        workspaceName: String,
        branch: String,
        agentPresetID: String,
        kind: OrchestrationWorkerKind,
        status: OrchestratedAgentStatus,
        tags: [String] = [],
        prompt: String,
        lastOutputSummary: String = "",
        queuePosition: Int? = nil,
        startedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.branch = branch
        self.agentPresetID = agentPresetID
        self.kind = kind
        self.status = status
        self.tags = tags
        self.prompt = prompt
        self.lastOutputSummary = lastOutputSummary
        self.queuePosition = queuePosition
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }
}

/// Aggregate snapshot of the multi-agent orchestrator and memory governor state.
public struct OrchestrationSnapshot: Codable, Sendable, Equatable {
    public let memoryTier: MemoryTier
    public let maxHeavyWorkers: Int
    public let activeHeavyWorkers: Int
    public let queuedCount: Int
    public let suspendedDevServerCount: Int
    public let sessions: [OrchestratedSessionSummary]

    public init(
        memoryTier: MemoryTier,
        maxHeavyWorkers: Int,
        activeHeavyWorkers: Int,
        queuedCount: Int,
        suspendedDevServerCount: Int,
        sessions: [OrchestratedSessionSummary]
    ) {
        self.memoryTier = memoryTier
        self.maxHeavyWorkers = maxHeavyWorkers
        self.activeHeavyWorkers = activeHeavyWorkers
        self.queuedCount = queuedCount
        self.suspendedDevServerCount = suspendedDevServerCount
        self.sessions = sessions
    }
}

/// Memory resource exit and usage telemetry report emitted via MetricKit or runtime monitors.
public struct TelemetryMemoryReport: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let cumulativeMemoryResourceLimitExitCount: Int
    public let peakMemoryUsageBytes: UInt64
    public let averageSuspendedMemoryBytes: UInt64
    public let source: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        cumulativeMemoryResourceLimitExitCount: Int,
        peakMemoryUsageBytes: UInt64,
        averageSuspendedMemoryBytes: UInt64,
        source: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.cumulativeMemoryResourceLimitExitCount = cumulativeMemoryResourceLimitExitCount
        self.peakMemoryUsageBytes = peakMemoryUsageBytes
        self.averageSuspendedMemoryBytes = averageSuspendedMemoryBytes
        self.source = source
    }
}
