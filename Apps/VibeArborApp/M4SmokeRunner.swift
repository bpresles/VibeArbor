#if DEBUG
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M4SmokeRunner` for automated `--auto-m4-smoke` verification.
@MainActor
struct M4SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let telemetryStore: MetricKitTelemetryStore
    let internalCLIRouter: InternalCLIRouter?
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let refreshOrchestrationUI: @MainActor () async -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M4 Simulator smoke verification suite (`--auto-m4-smoke`).
enum M4SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m4-smoke")
    private static let gibibyte: UInt64 = 1_073_741_824

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    @MainActor
    static func runIfRequested(context: M4SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m4-smoke") else {
            return
        }

        logger.notice("Starting --auto-m4-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            let governor = try await verify8GBMemoryGovernorOrchestration()
            try await verifyIdleDevServerSuspension(governor: governor)
            try await verifyTwoSceneSQLiteWALSync(layout: layout)
            try await verifyBackgroundRunGuardianLifecycle()
            try await verifyInternalCLIRouterM4Verbs(
                router: context.internalCLIRouter,
                layout: layout,
                entitlementGate: context.entitlementGate
            )
            try await verifyMetricKitTelemetryStore(store: context.telemetryStore)

            context.setSelectedSection(.orchestration)
            await context.refreshOrchestrationUI()
            context.setActiveSmokeStatus("M4_SMOKE_ALL_PASS")
            logger.notice("M4_SMOKE_ALL_PASS")
        } catch {
            let message = "M4_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - 1. 8 GB MemoryGovernor 3-Task `omp` Orchestration

    private static func verify8GBMemoryGovernorOrchestration() async throws -> MemoryGovernor {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )
        guard governor.tier == .standard8GB, governor.maxHeavyWorkers == 2 else {
            throw SmokeError.failed(
                "Expected 8 GB tier with maxHeavyWorkers=2, got tier=\(governor.tier.rawValue) max=\(governor.maxHeavyWorkers)"
            )
        }

        let gate = SmokeOrchestrationGate()
        let coordinator = AgentOrchestrationCoordinator(
            memoryGovernor: governor,
            agentRunner: { session in
                await gate.enter(sessionID: session.id)
                return OrchestratedAgentRunOutcome(
                    status: .completed,
                    outputSummary: "omp-completed-\(session.workspaceName)"
                )
            }
        )

        let projectID = UUID()
        let s1 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "m4-omp-1",
            branch: "feat/omp-1",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run omp task 1"
        )
        let s2 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "m4-omp-2",
            branch: "feat/omp-2",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run omp task 2"
        )
        let s3 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "m4-omp-3",
            branch: "feat/omp-3",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run omp task 3"
        )

        await gate.waitUntilRunningCount(equals: 2)
        try await waitUntil(description: "3rd omp task queued at position 1") {
            let third = await coordinator.readSession(id: s3.id)
            let queuedCount = await governor.queuedWorkerCount()
            return third?.status == .queued && third?.queuePosition == 1 && queuedCount == 1
        }

        let maxConcurrentMid = await gate.maxConcurrentObserved()
        guard maxConcurrentMid == 2 else {
            throw SmokeError.failed("Expected max concurrent == 2, observed \(maxConcurrentMid)")
        }

        // Release task 1 -> task 3 must auto-promote into the freed slot.
        await gate.release(sessionID: s1.id)
        let settled1 = try await coordinator.waitForSession(id: s1.id, timeoutSeconds: 5)
        guard settled1.status == .completed else {
            throw SmokeError.failed("Task 1 expected completed, got \(settled1.status.rawValue)")
        }

        await gate.waitUntilEntered(sessionID: s3.id)
        let maxConcurrentAfterPromote = await gate.maxConcurrentObserved()
        guard maxConcurrentAfterPromote == 2 else {
            throw SmokeError.failed("Expected max concurrent <= 2 after promotion, observed \(maxConcurrentAfterPromote)")
        }

        await gate.release(sessionID: s2.id)
        await gate.release(sessionID: s3.id)

        let settled2 = try await coordinator.waitForSession(id: s2.id, timeoutSeconds: 5)
        let settled3 = try await coordinator.waitForSession(id: s3.id, timeoutSeconds: 5)
        guard settled2.status == .completed, settled3.status == .completed else {
            throw SmokeError.failed("Expected tasks 2 and 3 completed")
        }

        let activeAtEnd = await governor.activeWorkerCount()
        let queuedAtEnd = await governor.queuedWorkerCount()
        guard activeAtEnd == 0, queuedAtEnd == 0 else {
            throw SmokeError.failed("Expected 0 active / 0 queued at end, got active=\(activeAtEnd) queued=\(queuedAtEnd)")
        }

        logger.notice("Check 1/6 OK: 8 GB MemoryGovernor 3-task omp orchestration verified")
        return governor
    }

    // MARK: - 2. Idle Dev-Server Suspension

    private static func verifyIdleDevServerSuspension(governor: MemoryGovernor) async throws {
        let serverID = "m4-smoke-dev-server"
        let acquired = await governor.acquireSlot(for: serverID)
        guard acquired else {
            throw SmokeError.failed("Failed to acquire MemoryGovernor slot for dev server")
        }

        let staleTime = Date().addingTimeInterval(-600)
        await governor.registerDevServer(id: serverID, port: 4321, now: staleTime)

        let suspendedIDs = await governor.suspendIdleDevServers(idleThresholdSeconds: 300, now: Date())
        guard suspendedIDs == [serverID] else {
            throw SmokeError.failed("Expected [\(serverID)] suspended, got \(suspendedIDs)")
        }
        guard await governor.isDevServerSuspended(id: serverID),
              await governor.suspendedDevServerCount() == 1
        else {
            throw SmokeError.failed("Dev server suspension state was not persisted in MemoryGovernor")
        }
        guard await governor.activeWorkerCount() == 0 else {
            throw SmokeError.failed("Suspending idle dev server did not release its heavy worker slot")
        }

        logger.notice("Check 2/6 OK: Idle dev-server suspension verified")
    }

    // MARK: - 3. Two-Scene MultiSceneSyncCoordinator SQLite WAL Sync

    @MainActor
    private static func verifyTwoSceneSQLiteWALSync(layout: AppGroupContainer.LayoutURLs) async throws {
        let fileManager = FileManager.default
        let dbURL = layout.db.appendingPathComponent("m4-smoke-sync-\(UUID().uuidString.prefix(8)).sqlite")
        let cleanupPaths = [
            dbURL,
            URL(fileURLWithPath: dbURL.path + "-wal"),
            URL(fileURLWithPath: dbURL.path + "-shm"),
        ]
        for url in cleanupPaths {
            try? fileManager.removeItem(at: url)
        }

        let db = try VibeArborDatabase(databaseURL: dbURL)
        var didClose = false
        defer {
            if !didClose {
                Task {
                    await db.close()
                    for url in cleanupPaths {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
        }

        let project = ProjectRecord(
            name: "m4-sync-project",
            rootPath: layout.repos.appendingPathComponent("m4-sync-project").path,
            forgeKind: "github"
        )
        try await db.upsertProject(project)

        let workspace = WorkspaceRecord(
            projectID: project.id,
            name: "m4-sync-wt",
            branch: "feat/m4-sync",
            worktreePath: layout.worktrees.appendingPathComponent("m4-sync-wt").path
        )
        try await db.upsertWorkspace(workspace)

        let center = NotificationCenter()
        let sceneA = MultiSceneSyncCoordinator(
            sceneID: "m4-smoke-scene-a",
            database: db,
            notificationCenter: center,
            postDarwinNotification: false
        )
        let sceneB = MultiSceneSyncCoordinator(
            sceneID: "m4-smoke-scene-b",
            database: db,
            notificationCenter: center,
            postDarwinNotification: false
        )
        sceneA.startObserving()
        sceneB.startObserving()
        defer {
            sceneA.stopObserving()
            sceneB.stopObserving()
        }

        let layoutA = SceneLayoutRecord(
            sceneID: sceneA.sceneID,
            activeWorkspaceID: workspace.id,
            mainTabsJSON: "[{\"title\":\"Editor\"}]",
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarTabsJSON: "[{\"title\":\"Browser\"}]",
            updatedAt: Date(timeIntervalSince1970: 1_760_200_000)
        )
        try await sceneA.saveAndBroadcastLayout(layoutA, kind: .layoutUpdated)

        for _ in 0..<10 {
            if sceneB.receivedEventCount >= 1 {
                break
            }
            await Task.yield()
        }

        guard sceneA.receivedEventCount == 0 else {
            throw SmokeError.failed("Scene A received \(sceneA.receivedEventCount) self-echo event(s)")
        }
        guard sceneB.receivedEventCount == 1,
              sceneB.lastReceivedEvent?.originSceneID == sceneA.sceneID,
              sceneB.lastReceivedEvent?.workspaceID == workspace.id
        else {
            throw SmokeError.failed("Scene B did not receive expected sync event from Scene A")
        }

        let fetchedFromB = try await sceneB.loadSceneLayout(sceneID: sceneA.sceneID)
        guard fetchedFromB == layoutA else {
            throw SmokeError.failed("Scene B failed to load persisted SceneLayoutRecord from SQLite WAL")
        }

        await db.close()
        didClose = true
        for url in cleanupPaths {
            try? fileManager.removeItem(at: url)
        }
        logger.notice("Check 3/6 OK: Two-scene MultiSceneSyncCoordinator SQLite WAL sync verified")
    }

    // MARK: - 4. BackgroundRunGuardian Lifecycle

    @MainActor
    private static func verifyBackgroundRunGuardianLifecycle() async throws {
        let lifecycle = MockSmokeLifecycleController()
        let notifications = MockSmokeNotificationScheduler()
        let liveActivity = MockSmokeLiveActivityManager()

        let guardian = BackgroundRunGuardian(
            lifecycleController: lifecycle,
            notificationScheduler: notifications,
            liveActivityManager: liveActivity,
            keepAwakeDuringAgentRuns: true
        )

        let runID = UUID()
        await guardian.updateActiveRuns(
            runID: runID,
            count: 2,
            queuedCount: 1,
            workspaceName: "m4-smoke",
            branchName: "feat/m4",
            phase: .running,
            statusSummary: "2 running · 1 queued"
        )
        guard guardian.isIdleTimerCurrentlyDisabled,
              lifecycle.idleTimerChanges.last == true,
              liveActivity.startedOrUpdated.count == 1
        else {
            throw SmokeError.failed("BackgroundRunGuardian did not enable idle timer or start Live Activity")
        }

        guardian.handleSceneDidEnterBackground()
        guard !guardian.isIdleTimerCurrentlyDisabled,
              guardian.activeBackgroundTaskID != nil,
              lifecycle.startedTaskNames == ["app.vibearbor.agent-run"]
        else {
            throw SmokeError.failed("BackgroundRunGuardian did not disable idle timer or begin background task")
        }

        lifecycle.triggerExpiration()
        for _ in 0..<10 {
            if notifications.recorded.contains(where: { $0.title == "VibeArbor background time paused" }) {
                break
            }
            await Task.yield()
        }
        guard guardian.activeBackgroundTaskID == nil,
              notifications.recorded.contains(where: { $0.title == "VibeArbor background time paused" })
        else {
            throw SmokeError.failed("Background task expiration did not end task or schedule pause notification")
        }

        guardian.handleSceneDidBecomeActive()
        guard guardian.isIdleTimerCurrentlyDisabled else {
            throw SmokeError.failed("BackgroundRunGuardian did not restore idle timer on foreground")
        }

        await guardian.updateActiveRuns(
            runID: runID,
            count: 1,
            queuedCount: 0,
            workspaceName: "m4-smoke",
            branchName: "feat/m4",
            phase: .waitingPermission,
            statusSummary: "Approval needed",
            pendingPermissionTitle: "git push origin main"
        )
        await guardian.notifyPermissionRequired(workspaceName: "m4-smoke", actionTitle: "git push origin main")
        await guardian.notifyAgentCompleted(workspaceName: "m4-smoke", summary: "All checks green")

        await guardian.updateActiveRuns(
            runID: runID,
            count: 0,
            queuedCount: 0,
            workspaceName: "m4-smoke",
            branchName: "feat/m4",
            phase: .completed,
            statusSummary: "Completed"
        )

        guard !guardian.isIdleTimerCurrentlyDisabled,
              liveActivity.ended.count == 1,
              notifications.recorded.contains(where: { $0.title == "Approval needed in m4-smoke" }),
              notifications.recorded.contains(where: { $0.title == "Agent finished in m4-smoke" })
        else {
            throw SmokeError.failed("BackgroundRunGuardian failed completion Live Activity end or notifications")
        }

        logger.notice("Check 4/6 OK: BackgroundRunGuardian lifecycle verified")
    }

    // MARK: - 5. InternalCLIRouter M4 Verbs + Read & Export Only Refusal

    @MainActor
    private static func verifyInternalCLIRouterM4Verbs(
        router: InternalCLIRouter?,
        layout: AppGroupContainer.LayoutURLs,
        entitlementGate: EntitlementGate
    ) async throws {
        guard let router else {
            throw SmokeError.failed("InternalCLIRouter was not initialized")
        }

        let cwd = layout.repos.path
        let allowedCommands: [[String]] = [
            ["varbor", "agents", "list"],
            ["paradev", "snapshot"],
            ["superset", "workspaces", "list"],
        ]

        for argv in allowedCommands {
            let result = await router.execute(argv: argv, cwd: cwd)
            guard result.exitCode == 0 else {
                throw SmokeError.failed(
                    "CLI command '\(argv.joined(separator: " "))' failed with exit \(result.exitCode): \(result.stderr)"
                )
            }
        }

        entitlementGate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
        let blocked = await router.execute(argv: ["varbor", "agents", "create", "blocked-wt"], cwd: cwd)
        entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)

        let combinedOutput = blocked.stderr + blocked.stdout
        guard blocked.exitCode != 0, combinedOutput.contains("Read & Export Only") else {
            throw SmokeError.failed(
                "Expected 'varbor agents create' to fail with Read & Export Only message, got exit=\(blocked.exitCode) output=\(combinedOutput)"
            )
        }

        logger.notice("Check 5/6 OK: InternalCLIRouter M4 verbs + Read & Export Only refusal verified")
    }

    // MARK: - 6. MetricKitTelemetryStore

    private static func verifyMetricKitTelemetryStore(store: MetricKitTelemetryStore) async throws {
        let recorded = await store.recordManualReport(
            cumulativeMemoryResourceLimitExitCount: 1,
            peakMemoryUsageBytes: 384 * 1_048_576,
            averageSuspendedMemoryBytes: 96 * 1_048_576,
            source: "m4-smoke"
        )

        let reports = await store.allReports()
        let latest = await store.latestReport()
        let exits = await store.totalJetsamExits()

        guard reports.contains(recorded), latest == recorded, exits >= 1 else {
            throw SmokeError.failed("MetricKitTelemetryStore failed retrieval or totalJetsamExits assertion")
        }

        logger.notice("Check 6/6 OK: MetricKitTelemetryStore verified (jetsamExits=\(exits))")
    }

    // MARK: - Helpers

    private static func waitUntil(
        timeoutSeconds: TimeInterval = 5,
        description: String,
        condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SmokeError.failed("Timed out waiting for: \(description)")
    }
}

private actor SmokeOrchestrationGate {
    private var activeIDs: Set<UUID> = []
    private var enteredIDs: Set<UUID> = []
    private var maxConcurrent: Int = 0
    private var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var preReleased: Set<UUID> = []

    func enter(sessionID: UUID) async {
        enteredIDs.insert(sessionID)
        activeIDs.insert(sessionID)
        if activeIDs.count > maxConcurrent {
            maxConcurrent = activeIDs.count
        }
        defer {
            activeIDs.remove(sessionID)
        }
        if preReleased.remove(sessionID) != nil {
            return
        }
        await withCheckedContinuation { continuation in
            continuations[sessionID] = continuation
        }
    }

    func release(sessionID: UUID) {
        if let continuation = continuations.removeValue(forKey: sessionID) {
            continuation.resume()
        } else {
            preReleased.insert(sessionID)
        }
    }

    func waitUntilRunningCount(equals target: Int) async {
        while activeIDs.count < target {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitUntilEntered(sessionID: UUID) async {
        while !enteredIDs.contains(sessionID) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func maxConcurrentObserved() -> Int {
        maxConcurrent
    }
}

@MainActor
private final class MockSmokeLifecycleController: ApplicationLifecycleControlling {
    private(set) var idleTimerChanges: [Bool] = []
    private(set) var startedTaskNames: [String] = []
    private(set) var endedTaskIDs: [UInt] = []
    private var nextTaskID: UInt = 1
    private var latestExpirationHandler: (@MainActor @Sendable () -> Void)?

    func setIdleTimerDisabled(_ disabled: Bool) {
        idleTimerChanges.append(disabled)
    }

    func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UInt? {
        startedTaskNames.append(name)
        latestExpirationHandler = expirationHandler
        let id = nextTaskID
        nextTaskID += 1
        return id
    }

    func endBackgroundTask(_ identifier: UInt) {
        endedTaskIDs.append(identifier)
    }

    func triggerExpiration() {
        let handler = latestExpirationHandler
        latestExpirationHandler = nil
        handler?()
    }
}

private struct SmokeRecordedNotification: Sendable {
    let identifier: String
    let title: String
    let body: String
    let sound: Bool
}

private final class MockSmokeNotificationScheduler: LocalNotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var _recorded: [SmokeRecordedNotification] = []

    var recorded: [SmokeRecordedNotification] {
        lock.withLock { _recorded }
    }

    func requestAuthorization() async -> Bool {
        true
    }

    func scheduleNotification(identifier: String, title: String, body: String, sound: Bool) async throws {
        lock.withLock {
            _recorded.append(
                SmokeRecordedNotification(
                    identifier: identifier,
                    title: title,
                    body: body,
                    sound: sound
                )
            )
        }
    }
}

@MainActor
private final class MockSmokeLiveActivityManager: LiveActivityManaging {
    private(set) var startedOrUpdated: [AgentActivitySnapshot] = []
    private(set) var ended: [AgentActivitySnapshot] = []

    func startOrUpdate(_ snapshot: AgentActivitySnapshot) async {
        startedOrUpdated.append(snapshot)
    }

    func end(finalSnapshot: AgentActivitySnapshot) async {
        ended.append(finalSnapshot)
    }
}
#endif
