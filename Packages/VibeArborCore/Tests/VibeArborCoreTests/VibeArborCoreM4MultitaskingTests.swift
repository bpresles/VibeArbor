import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M4 Multi-Scene Sync & BackgroundRunGuardian")
struct VibeArborCoreM4MultitaskingTests {

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - MultiSceneSyncCoordinator

    @Test("MultiSceneSyncCoordinator persists layouts and broadcasts across scenes without self-echo")
    @MainActor
    func multiSceneSyncPersistsBroadcastsAndAvoidsEcho() async throws {
        let tempRoot = try makeTempDirectory(prefix: "vibearbor-multiscene-test")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        let db = try VibeArborDatabase(appGroupContainer: container)
        let center = NotificationCenter()

        let sceneA = MultiSceneSyncCoordinator(
            sceneID: "scene-a",
            database: db,
            notificationCenter: center,
            postDarwinNotification: false
        )
        let sceneB = MultiSceneSyncCoordinator(
            sceneID: "scene-b",
            database: db,
            notificationCenter: center,
            postDarwinNotification: false
        )

        var sceneACallbacks: [SceneSyncEvent] = []
        var sceneBCallbacks: [SceneSyncEvent] = []

        sceneA.onExternalSyncEvent = { event in
            sceneACallbacks.append(event)
        }
        sceneB.onExternalSyncEvent = { event in
            sceneBCallbacks.append(event)
        }

        // Calling startObserving() twice must remain idempotent.
        sceneA.startObserving()
        sceneB.startObserving()
        sceneB.startObserving()

        let projectID = UUID()
        let workspaceID = UUID()
        let now = Date()
        try await db.upsertProject(
            ProjectRecord(
                id: projectID,
                name: "demo",
                rootPath: tempRoot.appendingPathComponent("demo").path,
                forgeKind: "github",
                forgeBaseURL: nil,
                remoteURL: nil,
                defaultBranch: "main",
                createdAt: now
            )
        )
        try await db.upsertWorkspace(
            WorkspaceRecord(
                id: workspaceID,
                projectID: projectID,
                parentWorkspaceID: nil,
                name: "main-wt",
                branch: "main",
                prNumber: nil,
                worktreePath: tempRoot.appendingPathComponent("wt").path,
                tagsJSON: "[]",
                allowLANServer: false,
                setupStatus: "ready",
                createdAt: now
            )
        )
        let layoutA = SceneLayoutRecord(
            sceneID: "scene-a",
            activeWorkspaceID: workspaceID,
            mainTabsJSON: "[{\"kind\":\"editor\",\"path\":\"README.md\"}]",
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarTabsJSON: "[{\"kind\":\"chat\"}]",
            updatedAt: Date(timeIntervalSince1970: 1_760_100_000)
        )

        try await sceneA.saveAndBroadcastLayout(layoutA, kind: .layoutUpdated)

        // Yield so async Task handlers scheduled for onExternalSyncEvent complete.
        for _ in 0..<5 {
            await Task.yield()
        }

        // Scene A must ignore its own broadcast (no echo loop).
        #expect(sceneA.lastReceivedEvent == nil)
        #expect(sceneA.receivedEventCount == 0)
        #expect(sceneACallbacks.isEmpty)

        // Scene B must receive the external event and read the persisted layout from SQLite.
        #expect(sceneB.receivedEventCount == 1)
        #expect(sceneB.lastReceivedEvent?.originSceneID == "scene-a")
        #expect(sceneB.lastReceivedEvent?.workspaceID == workspaceID)
        #expect(sceneB.lastReceivedEvent?.kind == .layoutUpdated)
        #expect(sceneBCallbacks.count == 1)
        #expect(sceneBCallbacks.first == sceneB.lastReceivedEvent)

        let loadedFromB = try await sceneB.loadSceneLayout(sceneID: "scene-a")
        #expect(loadedFromB == layoutA)

        // Stopping observation prevents subsequent events from incrementing counts.
        sceneB.stopObserving()
        sceneA.broadcast(kind: .previewPortChanged, workspaceID: workspaceID)
        await Task.yield()

        #expect(sceneB.receivedEventCount == 1)
        #expect(sceneB.lastReceivedEvent?.kind == .layoutUpdated)

        await db.close()
    }

    // MARK: - BackgroundRunGuardian

    @Test("BackgroundRunGuardian manages idle timer, background task expiration, Live Activity, and notifications")
    @MainActor
    func backgroundRunGuardianLifecycleAndActivityManagement() async throws {
        let lifecycle = MockApplicationLifecycleController()
        let notifications = MockLocalNotificationScheduler(authorizationResult: true)
        let liveActivity = MockLiveActivityManager()

        let guardian = BackgroundRunGuardian(
            lifecycleController: lifecycle,
            notificationScheduler: notifications,
            liveActivityManager: liveActivity,
            keepAwakeDuringAgentRuns: true
        )

        #expect(guardian.isIdleTimerCurrentlyDisabled == false)
        #expect(guardian.activeAgentRunCount == 0)
        #expect(guardian.activeBackgroundTaskID == nil)

        // Entering background with 0 active runs must NOT start a background task.
        guardian.handleSceneDidEnterBackground()
        #expect(guardian.isInBackground == true)
        #expect(lifecycle.startedTaskNames.isEmpty)
        #expect(guardian.activeBackgroundTaskID == nil)

        guardian.handleSceneDidBecomeActive()
        #expect(guardian.isInBackground == false)
        #expect(guardian.isIdleTimerCurrentlyDisabled == false)

        // Active run enables idle timer and starts/updates Live Activity.
        let runID = UUID()
        await guardian.updateActiveRuns(
            runID: runID,
            count: 2,
            queuedCount: 1,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .running,
            statusSummary: "2 workers running"
        )

        #expect(guardian.activeAgentRunCount == 2)
        #expect(guardian.isIdleTimerCurrentlyDisabled == true)
        #expect(lifecycle.idleTimerChanges == [true])
        #expect(liveActivity.startedOrUpdated.count == 1)
        #expect(liveActivity.ended.isEmpty)

        // Toggling keepAwakeDuringAgentRuns updates idle timer immediately.
        guardian.keepAwakeDuringAgentRuns = false
        #expect(guardian.isIdleTimerCurrentlyDisabled == false)
        guardian.keepAwakeDuringAgentRuns = true
        #expect(guardian.isIdleTimerCurrentlyDisabled == true)
        #expect(lifecycle.idleTimerChanges == [true, false, true])

        // Backgrounding during an active run disables idle timer and starts a background task.
        guardian.handleSceneDidEnterBackground()
        #expect(guardian.isInBackground == true)
        #expect(guardian.isIdleTimerCurrentlyDisabled == false)
        #expect(guardian.activeBackgroundTaskID == 1)
        #expect(lifecycle.startedTaskNames == ["app.vibearbor.agent-run"])

        // Duplicate background notification while a task is active must not start a second task.
        guardian.handleSceneDidEnterBackground()
        #expect(lifecycle.startedTaskNames.count == 1)

        // Triggering system expiration handler ends task, clears ID, and schedules pause alert.
        lifecycle.triggerExpiration()
        for _ in 0..<5 {
            await Task.yield()
        }

        #expect(lifecycle.endedTaskIDs == [1])
        #expect(guardian.activeBackgroundTaskID == nil)
        let pauseNotifications = notifications.recordedNotifications
        #expect(pauseNotifications.contains {
            $0.title == "VibeArbor background time paused" &&
            $0.body == "Open VibeArbor to resume your active agent run."
        })

        // Becoming active ends any active background task and restores idle timer.
        guardian.handleSceneDidBecomeActive()
        #expect(guardian.isInBackground == false)
        #expect(guardian.isIdleTimerCurrentlyDisabled == true)

        guardian.handleSceneDidEnterBackground()
        #expect(guardian.activeBackgroundTaskID == 2)
        guardian.handleSceneDidBecomeActive()
        #expect(lifecycle.endedTaskIDs == [1, 2])
        #expect(guardian.activeBackgroundTaskID == nil)
        #expect(guardian.isIdleTimerCurrentlyDisabled == true)

        // Queued-only state (count == 0, queuedCount > 0) keeps Live Activity alive while turning off idle timer.
        await guardian.updateActiveRuns(
            runID: runID,
            count: 0,
            queuedCount: 2,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .queued,
            statusSummary: "2 queued"
        )
        #expect(guardian.isIdleTimerCurrentlyDisabled == false)
        #expect(liveActivity.startedOrUpdated.count == 2)
        #expect(liveActivity.ended.isEmpty)

        // Waiting permission updates Live Activity with pending title.
        await guardian.updateActiveRuns(
            runID: runID,
            count: 1,
            queuedCount: 0,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .waitingPermission,
            statusSummary: "Approval needed",
            pendingPermissionTitle: "git push origin main"
        )
        #expect(liveActivity.startedOrUpdated.last?.pendingPermissionTitle == "git push origin main")

        // Completing ends Live Activity and disables idle timer.
        await guardian.updateActiveRuns(
            runID: runID,
            count: 0,
            queuedCount: 0,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .completed,
            statusSummary: "Completed"
        )
        #expect(guardian.isIdleTimerCurrentlyDisabled == false)
        #expect(liveActivity.ended.count == 1)
        #expect(liveActivity.ended.last?.phase == .completed)

        // Failure phase also ends Live Activity even if worker count wasn't zeroed yet.
        await guardian.updateActiveRuns(
            runID: UUID(),
            count: 1,
            queuedCount: 0,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .failed,
            statusSummary: "Worker crashed"
        )
        #expect(liveActivity.ended.count == 2)
        #expect(liveActivity.ended.last?.phase == .failed)

        // Notification helpers & permission request.
        let granted = await guardian.requestNotificationPermission()
        #expect(granted == true)
        #expect(notifications.authorizationRequestCount == 1)

        await guardian.notifyAgentCompleted(workspaceName: "VibeArbor", summary: "All checks green")
        await guardian.notifyPermissionRequired(workspaceName: "VibeArbor", actionTitle: "Run npm publish")

        let allScheduled = notifications.recordedNotifications
        #expect(allScheduled.contains {
            $0.title == "Agent finished in VibeArbor" && $0.body == "All checks green"
        })
        #expect(allScheduled.contains {
            $0.title == "Approval needed in VibeArbor" && $0.body == "Run npm publish"
        })
    }

    @Test("BackgroundRunGuardian ignores expiration after foregrounding and ends task when active runs drop to zero")
    @MainActor
    func backgroundRunGuardianExpirationAfterForegroundAndZeroRunsCleanup() async {
        let lifecycle = MockApplicationLifecycleController()
        let notifications = MockLocalNotificationScheduler(authorizationResult: true)
        let liveActivity = MockLiveActivityManager()

        let guardian = BackgroundRunGuardian(
            lifecycleController: lifecycle,
            notificationScheduler: notifications,
            liveActivityManager: liveActivity,
            keepAwakeDuringAgentRuns: true
        )

        let runID = UUID()
        await guardian.updateActiveRuns(
            runID: runID,
            count: 1,
            queuedCount: 0,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .running,
            statusSummary: "1 worker running"
        )

        // Background, then return to foreground before expiration fires.
        guardian.handleSceneDidEnterBackground()
        #expect(guardian.activeBackgroundTaskID == 1)
        guardian.handleSceneDidBecomeActive()
        #expect(lifecycle.endedTaskIDs == [1])
        #expect(guardian.activeBackgroundTaskID == nil)

        // Stale expiration callback fired AFTER returning to foreground must NOT notify paused.
        lifecycle.triggerExpiration()
        for _ in 0..<5 {
            await Task.yield()
        }
        #expect(notifications.recordedNotifications.isEmpty)

        // Re-backgrounding starts task 2; dropping active runs to 0 ends task 2 automatically.
        guardian.handleSceneDidEnterBackground()
        #expect(guardian.activeBackgroundTaskID == 2)
        await guardian.updateActiveRuns(
            runID: runID,
            count: 0,
            queuedCount: 0,
            workspaceName: "VibeArbor",
            branchName: "feat/m4",
            phase: .completed,
            statusSummary: "Done"
        )
        #expect(lifecycle.endedTaskIDs == [1, 2])
        #expect(guardian.activeBackgroundTaskID == nil)
    }
}

// MARK: - Mocks

@MainActor
private final class MockApplicationLifecycleController: ApplicationLifecycleControlling {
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

private struct RecordedLocalNotification: Sendable, Equatable {
    let identifier: String
    let title: String
    let body: String
    let sound: Bool
}

private final class MockLocalNotificationScheduler: LocalNotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private let authorizationResult: Bool
    private var _authorizationRequestCount = 0
    private var _recordedNotifications: [RecordedLocalNotification] = []

    init(authorizationResult: Bool) {
        self.authorizationResult = authorizationResult
    }

    var authorizationRequestCount: Int {
        lock.withLock { _authorizationRequestCount }
    }

    var recordedNotifications: [RecordedLocalNotification] {
        lock.withLock { _recordedNotifications }
    }

    func requestAuthorization() async -> Bool {
        lock.withLock {
            _authorizationRequestCount += 1
        }
        return authorizationResult
    }

    func scheduleNotification(identifier: String, title: String, body: String, sound: Bool) async throws {
        lock.withLock {
            _recordedNotifications.append(
                RecordedLocalNotification(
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
private final class MockLiveActivityManager: LiveActivityManaging {
    private(set) var startedOrUpdated: [AgentActivitySnapshot] = []
    private(set) var ended: [AgentActivitySnapshot] = []

    func startOrUpdate(_ snapshot: AgentActivitySnapshot) async {
        startedOrUpdated.append(snapshot)
    }

    func end(finalSnapshot: AgentActivitySnapshot) async {
        ended.append(finalSnapshot)
    }
}
