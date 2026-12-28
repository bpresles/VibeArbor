import Foundation

/// Coarse phase displayed in Live Activities and Dynamic Island for an orchestrated run.
public enum AgentActivityPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case queued
    case running
    case waitingPermission
    case completed
    case failed
}

/// Platform-agnostic Live Activity state snapshot shared between app, core, and widget extension.
public struct AgentActivitySnapshot: Codable, Sendable, Hashable, Equatable {
    public let runID: UUID
    public let workspaceName: String
    public let branchName: String
    public let phase: AgentActivityPhase
    public let activeWorkerCount: Int
    public let queuedWorkerCount: Int
    public let statusSummary: String
    public let pendingPermissionTitle: String?
    public let updatedAt: Date

    public init(
        runID: UUID,
        workspaceName: String,
        branchName: String,
        phase: AgentActivityPhase,
        activeWorkerCount: Int,
        queuedWorkerCount: Int,
        statusSummary: String,
        pendingPermissionTitle: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.runID = runID
        self.workspaceName = workspaceName
        self.branchName = branchName
        self.phase = phase
        self.activeWorkerCount = activeWorkerCount
        self.queuedWorkerCount = queuedWorkerCount
        self.statusSummary = statusSummary
        self.pendingPermissionTitle = pendingPermissionTitle
        self.updatedAt = updatedAt
    }
}

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// ActivityKit attributes driving VibeArbor's Lock Screen and Dynamic Island Live Activity.
public struct VibeArborAgentActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: AgentActivityPhase
        public var activeWorkerCount: Int
        public var queuedWorkerCount: Int
        public var statusSummary: String
        public var pendingPermissionTitle: String?
        public var updatedAt: Date

        public init(
            phase: AgentActivityPhase,
            activeWorkerCount: Int,
            queuedWorkerCount: Int,
            statusSummary: String,
            pendingPermissionTitle: String? = nil,
            updatedAt: Date = Date()
        ) {
            self.phase = phase
            self.activeWorkerCount = activeWorkerCount
            self.queuedWorkerCount = queuedWorkerCount
            self.statusSummary = statusSummary
            self.pendingPermissionTitle = pendingPermissionTitle
            self.updatedAt = updatedAt
        }
    }

    public var runID: UUID
    public var workspaceName: String
    public var branchName: String

    public init(
        runID: UUID,
        workspaceName: String,
        branchName: String
    ) {
        self.runID = runID
        self.workspaceName = workspaceName
        self.branchName = branchName
    }
}
#endif
