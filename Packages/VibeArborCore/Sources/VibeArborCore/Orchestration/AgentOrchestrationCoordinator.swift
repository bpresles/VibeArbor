import Foundation
import os
import VibeArborContracts

/// Outcome produced when an orchestrated agent runner completes execution.
public struct OrchestratedAgentRunOutcome: Sendable, Equatable {
    public let status: OrchestratedAgentStatus
    public let outputSummary: String

    public init(status: OrchestratedAgentStatus, outputSummary: String) {
        self.status = status
        self.outputSummary = outputSummary
    }
}

/// Errors raised by `AgentOrchestrationCoordinator`.
public enum OrchestrationError: Error, LocalizedError, Sendable, Equatable {
    case invalidInput(String)
    case sessionNotFound(UUID)
    case worktreeCreationFailed(String)
    case waitTimeout(UUID)

    public var errorDescription: String? {
        switch self {
        case let .invalidInput(reason):
            return "Invalid orchestration input: \(reason)"
        case let .sessionNotFound(id):
            return "Orchestrated session '\(id.uuidString)' was not found."
        case let .worktreeCreationFailed(reason):
            return "Failed to create workspace worktree: \(reason)"
        case let .waitTimeout(id):
            return "Timed out waiting for orchestrated session '\(id.uuidString)'."
        }
    }
}

/// Actor coordinating multi-workspace agent lifecycles, FIFO MemoryGovernor slots,
/// steer/queue message delivery, and persistence snapshots.
public actor AgentOrchestrationCoordinator {
    private typealias SessionWaiter = (
        waiterID: UUID,
        continuation: CheckedContinuation<OrchestratedSessionSummary, Error>
    )

    private enum FieldUpdate<Value> {
        case keep
        case set(Value)
    }

    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "orchestration")
    private static let maxWaitTimeoutSeconds: TimeInterval = 86_400

    private let memoryGovernor: MemoryGovernor
    private let database: VibeArborDatabase?
    private let worktreeCreator: (@Sendable (_ name: String, _ branch: String) async throws -> String)?
    private let agentRunner: @Sendable (OrchestratedSessionSummary) async -> OrchestratedAgentRunOutcome

    private var sessions: [UUID: OrchestratedSessionSummary] = [:]
    private var sessionOrder: [UUID] = []
    private var waitingSessionOrder: [UUID] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var pendingMessagesBySession: [UUID: [(prompt: String, mode: OrchestrationSendMode)]] = [:]
    private var waitContinuations: [UUID: [SessionWaiter]] = [:]
    private var onSessionStateChanged: (@Sendable (OrchestratedSessionSummary) async -> Void)?

    public init(
        memoryGovernor: MemoryGovernor,
        database: VibeArborDatabase? = nil,
        worktreeCreator: (@Sendable (_ name: String, _ branch: String) async throws -> String)? = nil,
        agentRunner: @escaping @Sendable (OrchestratedSessionSummary) async -> OrchestratedAgentRunOutcome
    ) {
        self.memoryGovernor = memoryGovernor
        self.database = database
        self.worktreeCreator = worktreeCreator
        self.agentRunner = agentRunner
    }

    /// Sets an optional async observer invoked whenever a session transitions state.
    public func setOnSessionStateChanged(
        _ callback: (@Sendable (OrchestratedSessionSummary) async -> Void)?
    ) {
        onSessionStateChanged = callback
    }

    /// Validates inputs, optionally creates a worktree and persists records, and spawns an orchestrated worker task.
    public func createWorkspaceAndAgent(
        projectID: UUID,
        name: String,
        branch: String,
        tags: [String] = [],
        agentPresetID: String,
        kind: OrchestrationWorkerKind = .chat,
        prompt: String,
        worktreePath: String? = nil
    ) async throws -> OrchestratedSessionSummary {
        let cleanName = try Self.validateWorkspaceName(name)
        let cleanBranch = try Self.validateBranchName(branch)
        let cleanPreset = try Self.validateNonEmptyComponent(agentPresetID, fieldName: "agentPresetID")
        let cleanPrompt = try Self.validatePrompt(prompt)

        let resolvedWorktreePath: String
        if let worktreePath {
            resolvedWorktreePath = try Self.validateNonEmptyComponent(worktreePath, fieldName: "worktreePath")
        } else if let worktreeCreator {
            do {
                resolvedWorktreePath = try await worktreeCreator(cleanName, cleanBranch)
            } catch {
                throw OrchestrationError.worktreeCreationFailed(error.localizedDescription)
            }
        } else {
            resolvedWorktreePath = "/tmp/vibearbor-worktrees/\(cleanName)"
        }

        let workspaceID = UUID()
        let sessionID = UUID()
        let now = Date()

        if let database {
            let tagsData = (try? JSONEncoder().encode(tags)) ?? Data("[]".utf8)
            let tagsJSON = String(data: tagsData, encoding: .utf8) ?? "[]"
            let workspaceRecord = WorkspaceRecord(
                id: workspaceID,
                projectID: projectID,
                name: cleanName,
                branch: cleanBranch,
                worktreePath: resolvedWorktreePath,
                tagsJSON: tagsJSON,
                setupStatus: "ready",
                createdAt: now
            )
            let sessionRecord = AgentSessionRecord(
                id: sessionID,
                workspaceID: workspaceID,
                mode: kind.rawValue,
                modelID: cleanPreset,
                state: OrchestratedAgentStatus.queued.rawValue,
                updatedAt: now
            )
            try await database.upsertWorkspace(workspaceRecord)
            try await database.upsertAgentSession(sessionRecord)
        }

        let initialSummary = OrchestratedSessionSummary(
            id: sessionID,
            workspaceID: workspaceID,
            workspaceName: cleanName,
            branch: cleanBranch,
            agentPresetID: cleanPreset,
            kind: kind,
            status: .queued,
            tags: tags,
            prompt: cleanPrompt,
            lastOutputSummary: "",
            queuePosition: nil,
            startedAt: nil,
            updatedAt: now
        )

        sessions[sessionID] = initialSummary
        sessionOrder.append(sessionID)

        await emitStateChanged(initialSummary)

        guard sessions[sessionID]?.status != .cancelled else {
            return sessions[sessionID] ?? initialSummary
        }

        let workerTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runSessionTask(sessionID: sessionID)
        }
        tasks[sessionID] = workerTask

        return sessions[sessionID] ?? initialSummary
    }

    /// Suspends until `id` reaches a settled terminal/idle state or throws `OrchestrationError.waitTimeout`.
    public func waitForSession(
        id: UUID,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> OrchestratedSessionSummary {
        guard let existing = sessions[id] else {
            throw OrchestrationError.sessionNotFound(id)
        }
        if Self.isSettledStatus(existing.status) {
            return existing
        }
        if timeoutSeconds <= 0 {
            throw OrchestrationError.waitTimeout(id)
        }

        let waiterID = UUID()
        let safeTimeout = timeoutSeconds.isFinite
            ? min(max(0, timeoutSeconds), Self.maxWaitTimeoutSeconds)
            : Self.maxWaitTimeoutSeconds
        let timeoutTask = Task { [weak self] in
            let nanoseconds = UInt64(safeTimeout * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanoseconds)
            await self?.timeoutWaiter(sessionID: id, waiterID: waiterID)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let latest = sessions[id] else {
                    continuation.resume(throwing: OrchestrationError.sessionNotFound(id))
                    return
                }
                if Self.isSettledStatus(latest.status) {
                    continuation.resume(returning: latest)
                    return
                }
                waitContinuations[id, default: []].append((waiterID: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(sessionID: id, waiterID: waiterID)
            }
        }
    }

    /// Dispatches a follow-up prompt to a session using `.queue` or `.steer` delivery mode.
    public func sendToSession(
        id: UUID,
        prompt: String,
        mode: OrchestrationSendMode
    ) async throws -> (queued: Bool, steered: Bool, summary: OrchestratedSessionSummary) {
        guard let existing = sessions[id] else {
            throw OrchestrationError.sessionNotFound(id)
        }
        guard !Self.isSettledStatus(existing.status) else {
            throw OrchestrationError.invalidInput("Cannot send messages to a settled session (\(existing.status.rawValue)).")
        }
        let cleanPrompt = try Self.validatePrompt(prompt)
        pendingMessagesBySession[id, default: []].append((prompt: cleanPrompt, mode: mode))

        let updated = makeUpdatedSummary(existing)
        sessions[id] = updated
        await emitStateChanged(updated)

        switch mode {
        case .queue:
            return (queued: true, steered: false, summary: updated)
        case .steer:
            return (queued: false, steered: true, summary: updated)
        }
    }

    /// Returns all queued/steered follow-up messages recorded for `sessionID`.
    public func pendingMessages(for sessionID: UUID) -> [(prompt: String, mode: OrchestrationSendMode)] {
        pendingMessagesBySession[sessionID] ?? []
    }

    /// Returns and clears all queued/steered follow-up messages recorded for `sessionID`.
    public func drainPendingMessages(for sessionID: UUID) -> [(prompt: String, mode: OrchestrationSendMode)] {
        pendingMessagesBySession.removeValue(forKey: sessionID) ?? []
    }

    /// Returns the latest summary for `id`, if known.
    public func readSession(id: UUID) -> OrchestratedSessionSummary? {
        sessions[id]
    }

    /// Cancels a running or queued session, releases any MemoryGovernor slot, and marks it `.cancelled`.
    public func closeSession(id: UUID) async -> OrchestratedSessionSummary? {
        guard let existing = sessions[id] else {
            return nil
        }

        tasks.removeValue(forKey: id)?.cancel()
        removeFromWaitingOrder(id)

        let cancelled = makeUpdatedSummary(
            existing,
            status: .cancelled,
            queuePosition: .set(nil)
        )
        sessions[id] = cancelled
        resumeWaitersIfSettled(for: cancelled)

        await persistAgentSession(cancelled)
        await emitStateChanged(cancelled)
        await memoryGovernor.releaseSlot(for: Self.workerID(for: id))
        await refreshQueuePositionsAndNotify()
        return sessions[id] ?? cancelled
    }

    /// Lists orchestrated sessions in creation order, optionally filtered by `workspaceID` and/or `tag`.
    public func listSessions(
        workspaceID: UUID? = nil,
        tag: String? = nil
    ) -> [OrchestratedSessionSummary] {
        sessionOrder.compactMap { id in
            guard let summary = sessions[id] else {
                return nil
            }
            if let workspaceID, summary.workspaceID != workspaceID {
                return nil
            }
            if let tag, !summary.tags.contains(tag) {
                return nil
            }
            return summary
        }
    }

    /// Produces a concise diagnostic explanation of `id`'s current orchestration state.
    public func explainSession(id: UUID) async -> String {
        guard let summary = sessions[id] else {
            return "Session \(id.uuidString) not found."
        }
        let workerID = Self.workerID(for: id)
        let governorQueuePos = await memoryGovernor.queuePosition(for: workerID)
        let effectiveQueuePos = governorQueuePos ?? summary.queuePosition
        let activeWorkers = await memoryGovernor.activeWorkerCount()
        let pendingCount = pendingMessagesBySession[id]?.count ?? 0

        var parts = [
            "Session \(summary.id.uuidString)",
            "workspace=\(summary.workspaceName)",
            "branch=\(summary.branch)",
            "preset=\(summary.agentPresetID)",
            "kind=\(summary.kind.rawValue)",
            "status=\(summary.status.rawValue)",
            "activeHeavyWorkers=\(activeWorkers)/\(memoryGovernor.maxHeavyWorkers)",
            "pendingMessages=\(pendingCount)",
        ]
        if let effectiveQueuePos {
            parts.append("queuePosition=\(effectiveQueuePos)")
        }
        if !summary.lastOutputSummary.isEmpty {
            parts.append("output=\"\(summary.lastOutputSummary)\"")
        }
        return parts.joined(separator: " | ")
    }

    /// Captures a combined snapshot of MemoryGovernor telemetry and all orchestrated sessions.
    public func snapshot() async -> OrchestrationSnapshot {
        let activeHeavyWorkers = await memoryGovernor.activeWorkerCount()
        let queuedCount = await memoryGovernor.queuedWorkerCount()
        let suspendedDevServerCount = await memoryGovernor.suspendedDevServerCount()
        let orderedSessions = sessionOrder.compactMap { sessions[$0] }

        return OrchestrationSnapshot(
            memoryTier: memoryGovernor.tier,
            maxHeavyWorkers: memoryGovernor.maxHeavyWorkers,
            activeHeavyWorkers: activeHeavyWorkers,
            queuedCount: queuedCount,
            suspendedDevServerCount: suspendedDevServerCount,
            sessions: orderedSessions
        )
    }

    // MARK: - Execution & State Management

    private func runSessionTask(sessionID: UUID) async {
        let workerID = Self.workerID(for: sessionID)
        var holdsSlot = false
        defer {
            tasks.removeValue(forKey: sessionID)
        }

        do {
            guard sessions[sessionID]?.status != .cancelled else {
                removeFromWaitingOrder(sessionID)
                await refreshQueuePositionsAndNotify()
                return
            }

            if await memoryGovernor.acquireSlot(for: workerID) {
                holdsSlot = true
            } else {
                if !waitingSessionOrder.contains(sessionID) {
                    waitingSessionOrder.append(sessionID)
                }
                await refreshQueuePositionsAndNotify()
                try Task.checkCancellation()
                guard sessions[sessionID]?.status != .cancelled else {
                    removeFromWaitingOrder(sessionID)
                    await refreshQueuePositionsAndNotify()
                    return
                }
                holdsSlot = try await memoryGovernor.acquireSlotOrWait(for: workerID)
                removeFromWaitingOrder(sessionID)
                await refreshQueuePositionsAndNotify()
            }

            try Task.checkCancellation()
            guard let current = sessions[sessionID], current.status != .cancelled else {
                if holdsSlot {
                    await memoryGovernor.releaseSlot(for: workerID)
                    holdsSlot = false
                }
                removeFromWaitingOrder(sessionID)
                await refreshQueuePositionsAndNotify()
                return
            }

            let runningSummary = makeUpdatedSummary(
                current,
                status: .running,
                queuePosition: .set(nil),
                startedAt: current.startedAt ?? Date()
            )
            sessions[sessionID] = runningSummary
            await persistAgentSession(runningSummary)
            await emitStateChanged(runningSummary)

            let outcome = await agentRunner(runningSummary)

            if holdsSlot {
                await memoryGovernor.releaseSlot(for: workerID)
                holdsSlot = false
            }

            guard let latest = sessions[sessionID], latest.status != .cancelled else {
                removeFromWaitingOrder(sessionID)
                await refreshQueuePositionsAndNotify()
                return
            }

            let deliveredMessages = drainPendingMessages(for: sessionID)
            let finalOutputSummary: String
            if deliveredMessages.isEmpty {
                finalOutputSummary = outcome.outputSummary
            } else if outcome.outputSummary.isEmpty {
                finalOutputSummary = "Delivered \(deliveredMessages.count) follow-up message(s)."
            } else {
                finalOutputSummary = "\(outcome.outputSummary) (delivered \(deliveredMessages.count) follow-up message(s))"
            }

            let finalSummary = makeUpdatedSummary(
                latest,
                status: outcome.status,
                lastOutputSummary: finalOutputSummary,
                queuePosition: .set(nil)
            )
            sessions[sessionID] = finalSummary
            await persistAgentSession(finalSummary)
            await refreshQueuePositionsAndNotify()
            await emitStateChanged(finalSummary)
            resumeWaitersIfSettled(for: finalSummary)
        } catch is CancellationError {
            if holdsSlot {
                await memoryGovernor.releaseSlot(for: workerID)
                holdsSlot = false
            }
            removeFromWaitingOrder(sessionID)
            await markCancelledIfNeeded(sessionID: sessionID)
            await refreshQueuePositionsAndNotify()
        } catch {
            if holdsSlot {
                await memoryGovernor.releaseSlot(for: workerID)
                holdsSlot = false
            }
            removeFromWaitingOrder(sessionID)
            if let latest = sessions[sessionID], latest.status != .cancelled {
                let failedSummary = makeUpdatedSummary(
                    latest,
                    status: .failed,
                    lastOutputSummary: error.localizedDescription,
                    queuePosition: .set(nil)
                )
                sessions[sessionID] = failedSummary
                await persistAgentSession(failedSummary)
                await refreshQueuePositionsAndNotify()
                await emitStateChanged(failedSummary)
                resumeWaitersIfSettled(for: failedSummary)
            }
        }
    }

    private func markCancelledIfNeeded(sessionID: UUID) async {
        guard let existing = sessions[sessionID], existing.status != .cancelled else {
            return
        }
        let cancelled = makeUpdatedSummary(existing, status: .cancelled, queuePosition: .set(nil))
        sessions[sessionID] = cancelled
        await persistAgentSession(cancelled)
        await emitStateChanged(cancelled)
        resumeWaitersIfSettled(for: cancelled)
    }

    private func removeFromWaitingOrder(_ sessionID: UUID) {
        waitingSessionOrder.removeAll { $0 == sessionID }
    }

    private func refreshQueuePositionsAndNotify() async {
        for (index, queuedID) in waitingSessionOrder.enumerated() {
            guard let existing = sessions[queuedID], existing.status == .queued else {
                continue
            }
            let expectedPosition = index + 1
            if existing.queuePosition != expectedPosition {
                let updated = makeUpdatedSummary(existing, queuePosition: .set(expectedPosition))
                sessions[queuedID] = updated
                await emitStateChanged(updated)
            }
        }
    }

    private func persistAgentSession(_ summary: OrchestratedSessionSummary) async {
        guard let database else {
            return
        }
        let record = AgentSessionRecord(
            id: summary.id,
            workspaceID: summary.workspaceID,
            mode: summary.kind.rawValue,
            modelID: summary.agentPresetID,
            state: summary.status.rawValue,
            updatedAt: summary.updatedAt
        )
        do {
            try await database.upsertAgentSession(record)
        } catch {
            Self.logger.error(
                "Failed to persist agent session \(summary.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    private func emitStateChanged(_ summary: OrchestratedSessionSummary) async {
        guard let onSessionStateChanged else {
            return
        }
        await onSessionStateChanged(summary)
    }

    private func resumeWaitersIfSettled(for summary: OrchestratedSessionSummary) {
        guard Self.isSettledStatus(summary.status),
              let waiters = waitContinuations.removeValue(forKey: summary.id) else {
            return
        }
        for waiter in waiters {
            waiter.continuation.resume(returning: summary)
        }
    }

    private func cancelWaiter(sessionID: UUID, waiterID: UUID) {
        guard var waiters = waitContinuations[sessionID],
              let index = waiters.firstIndex(where: { $0.waiterID == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            waitContinuations.removeValue(forKey: sessionID)
        } else {
            waitContinuations[sessionID] = waiters
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func timeoutWaiter(sessionID: UUID, waiterID: UUID) {
        guard var waiters = waitContinuations[sessionID],
              let index = waiters.firstIndex(where: { $0.waiterID == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            waitContinuations.removeValue(forKey: sessionID)
        } else {
            waitContinuations[sessionID] = waiters
        }
        waiter.continuation.resume(throwing: OrchestrationError.waitTimeout(sessionID))
    }

    private func makeUpdatedSummary(
        _ base: OrchestratedSessionSummary,
        status: OrchestratedAgentStatus? = nil,
        lastOutputSummary: String? = nil,
        queuePosition: FieldUpdate<Int?> = .keep,
        startedAt: Date? = nil
    ) -> OrchestratedSessionSummary {
        let resolvedQueuePosition: Int?
        switch queuePosition {
        case .keep:
            resolvedQueuePosition = base.queuePosition
        case let .set(value):
            resolvedQueuePosition = value
        }

        return OrchestratedSessionSummary(
            id: base.id,
            workspaceID: base.workspaceID,
            workspaceName: base.workspaceName,
            branch: base.branch,
            agentPresetID: base.agentPresetID,
            kind: base.kind,
            status: status ?? base.status,
            tags: base.tags,
            prompt: base.prompt,
            lastOutputSummary: lastOutputSummary ?? base.lastOutputSummary,
            queuePosition: resolvedQueuePosition,
            startedAt: startedAt ?? base.startedAt,
            updatedAt: Date()
        )
    }

    // MARK: - Validation & Helpers

    private static func workerID(for sessionID: UUID) -> String {
        "agent-\(sessionID.uuidString)"
    }

    private static func isSettledStatus(_ status: OrchestratedAgentStatus) -> Bool {
        switch status {
        case .idle, .completed, .blocked, .failed, .cancelled:
            return true
        case .queued, .running, .waitingPermission:
            return false
        }
    }

    private static func validateWorkspaceName(_ raw: String) throws -> String {
        let validated: String
        do {
            validated = try WorkspacePathValidator.validateDirectoryComponent(raw, kind: "workspace name")
        } catch {
            throw OrchestrationError.invalidInput(error.localizedDescription)
        }
        if validated.contains("..") {
            throw OrchestrationError.invalidInput("Workspace name '\(validated)' must not contain '..'.")
        }
        return validated
    }

    private static func validateBranchName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OrchestrationError.invalidInput("Branch name cannot be empty.")
        }
        if trimmed.contains("..") || trimmed.contains("\\") || trimmed.contains("\0") {
            throw OrchestrationError.invalidInput("Branch name '\(trimmed)' contains forbidden characters.")
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw OrchestrationError.invalidInput("Branch name contains control characters.")
        }
        if trimmed.hasPrefix("/") || trimmed.hasSuffix("/") || trimmed.hasPrefix(".") || trimmed.hasPrefix("-") {
            throw OrchestrationError.invalidInput("Branch name '\(trimmed)' has an invalid prefix or suffix.")
        }
        return trimmed
    }

    private static func validateNonEmptyComponent(_ raw: String, fieldName: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OrchestrationError.invalidInput("\(fieldName) cannot be empty.")
        }
        if trimmed.contains("\0") || trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw OrchestrationError.invalidInput("\(fieldName) contains forbidden control characters.")
        }
        return trimmed
    }

    private static func validatePrompt(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OrchestrationError.invalidInput("prompt cannot be empty.")
        }
        let disallowedControlCharacters = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
        if trimmed.contains("\0") || trimmed.unicodeScalars.contains(where: { disallowedControlCharacters.contains($0) }) {
            throw OrchestrationError.invalidInput("prompt contains forbidden control characters.")
        }
        return trimmed
    }
}
