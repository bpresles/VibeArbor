import Foundation
import Observation
import VibeArborContracts

#if canImport(UserNotifications)
import UserNotifications
#endif

#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Abstracts `UIApplication` idle timer and background task APIs so `VibeArborCore` remains
/// safe for `APPLICATION_EXTENSION_API_ONLY` extension targets.
@MainActor
public protocol ApplicationLifecycleControlling: AnyObject {
    func setIdleTimerDisabled(_ disabled: Bool)
    func beginBackgroundTask(named name: String, expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UInt?
    func endBackgroundTask(_ identifier: UInt)
}

/// Default no-op lifecycle controller used in app extensions and headless tests.
@MainActor
public final class NoOpApplicationLifecycleController: ApplicationLifecycleControlling {
    private var nextTaskID: UInt = 1

    public init() {}

    public func setIdleTimerDisabled(_ disabled: Bool) {}

    public func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UInt? {
        let id = nextTaskID
        nextTaskID &+= 1
        if nextTaskID == 0 {
            nextTaskID = 1
        }
        return id
    }

    public func endBackgroundTask(_ identifier: UInt) {}
}

/// Abstracts local notification authorization and scheduling for background alerts.
public protocol LocalNotificationScheduling: Sendable {
    func requestAuthorization() async -> Bool
    func scheduleNotification(identifier: String, title: String, body: String, sound: Bool) async throws
}

/// `UNUserNotificationCenter`-backed scheduler that safely no-ops when running without an app bundle.
public struct UserNotificationsScheduler: LocalNotificationScheduling {
    public init() {}

    public func requestAuthorization() async -> Bool {
        #if canImport(UserNotifications)
        guard Self.hasAppBundle else {
            return false
        }
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    public func scheduleNotification(identifier: String, title: String, body: String, sound: Bool) async throws {
        #if canImport(UserNotifications)
        guard Self.hasAppBundle else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound {
            content.sound = .default
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
        #endif
    }

    private static var hasAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }
}

/// Abstracts Live Activity lifecycle updates so `BackgroundRunGuardian` can be unit-tested on macOS.
@MainActor
public protocol LiveActivityManaging: AnyObject {
    func startOrUpdate(_ snapshot: AgentActivitySnapshot) async
    func end(finalSnapshot: AgentActivitySnapshot) async
}

/// Default no-op Live Activity manager used on macOS and when Live Activities are unavailable.
@MainActor
public final class NoOpLiveActivityManager: LiveActivityManaging {
    public init() {}

    public func startOrUpdate(_ snapshot: AgentActivitySnapshot) async {}

    public func end(finalSnapshot: AgentActivitySnapshot) async {}
}

#if canImport(ActivityKit) && os(iOS)
/// `ActivityKit`-backed Live Activity manager driving `VibeArborAgentActivityAttributes` on iOS/iPadOS.
@MainActor
public final class ActivityKitLiveActivityManager: LiveActivityManaging {
    private var currentActivity: Activity<VibeArborAgentActivityAttributes>?
    private var currentRunID: UUID?

    public init() {}

    public func startOrUpdate(_ snapshot: AgentActivitySnapshot) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return
        }

        let contentState = Self.makeContentState(from: snapshot)
        let content = ActivityContent(state: contentState, staleDate: nil)

        if let existing = currentActivity,
           currentRunID == snapshot.runID,
           existing.activityState == .active {
            nonisolated(unsafe) let activity = existing
            await activity.update(content)
            return
        }

        if let previous = currentActivity {
            currentActivity = nil
            currentRunID = nil
            nonisolated(unsafe) let activity = previous
            await activity.end(nil, dismissalPolicy: .immediate)
        }

        let attributes = VibeArborAgentActivityAttributes(
            runID: snapshot.runID,
            workspaceName: snapshot.workspaceName,
            branchName: snapshot.branchName
        )

        do {
            let activity = try Activity<VibeArborAgentActivityAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentActivity = activity
            currentRunID = snapshot.runID
        } catch {
            // Gracefully absorb Simulator, entitlement, or active-activity limit failures.
            currentActivity = nil
            currentRunID = nil
        }
    }

    public func end(finalSnapshot: AgentActivitySnapshot) async {
        guard let existing = currentActivity else {
            currentRunID = nil
            return
        }

        currentActivity = nil
        currentRunID = nil

        let finalState = Self.makeContentState(from: finalSnapshot)
        let finalContent = ActivityContent(state: finalState, staleDate: nil)
        nonisolated(unsafe) let activity = existing
        await activity.end(finalContent, dismissalPolicy: .default)
    }

    private static func makeContentState(
        from snapshot: AgentActivitySnapshot
    ) -> VibeArborAgentActivityAttributes.ContentState {
        VibeArborAgentActivityAttributes.ContentState(
            phase: snapshot.phase,
            activeWorkerCount: snapshot.activeWorkerCount,
            queuedWorkerCount: snapshot.queuedWorkerCount,
            statusSummary: snapshot.statusSummary,
            pendingPermissionTitle: snapshot.pendingPermissionTitle,
            updatedAt: snapshot.updatedAt
        )
    }
}
#endif

/// Coordinates iPadOS screen-awake policy, background execution grace time, local notifications,
/// and Live Activity status updates during active agent runs.
@MainActor
@Observable
public final class BackgroundRunGuardian {
    private static let backgroundTaskName = "app.vibearbor.agent-run"
    private static let backgroundPausedNotificationID = "app.vibearbor.background-paused"

    public var keepAwakeDuringAgentRuns: Bool {
        didSet {
            reconcileIdleTimer()
        }
    }

    public private(set) var isIdleTimerCurrentlyDisabled: Bool = false
    public private(set) var activeAgentRunCount: Int = 0
    public private(set) var activeBackgroundTaskID: UInt?
    public private(set) var latestActivitySnapshot: AgentActivitySnapshot?
    public private(set) var isInBackground: Bool = false

    private let lifecycleController: any ApplicationLifecycleControlling
    private let notificationScheduler: any LocalNotificationScheduling
    private let liveActivityManager: any LiveActivityManaging
    @ObservationIgnored
    private var activeBackgroundTaskToken: UUID?

    public init(
        lifecycleController: (any ApplicationLifecycleControlling)? = nil,
        notificationScheduler: any LocalNotificationScheduling = UserNotificationsScheduler(),
        liveActivityManager: (any LiveActivityManaging)? = nil,
        keepAwakeDuringAgentRuns: Bool = true
    ) {
        self.lifecycleController = lifecycleController ?? NoOpApplicationLifecycleController()
        self.notificationScheduler = notificationScheduler
        self.liveActivityManager = liveActivityManager ?? Self.makeDefaultLiveActivityManager()
        self.keepAwakeDuringAgentRuns = keepAwakeDuringAgentRuns
    }

    /// Updates active/queued worker counts, reconciles the idle timer, and updates or ends the Live Activity.
    public func updateActiveRuns(
        runID: UUID = UUID(),
        count: Int,
        queuedCount: Int,
        workspaceName: String,
        branchName: String,
        phase: AgentActivityPhase,
        statusSummary: String,
        pendingPermissionTitle: String? = nil
    ) async {
        let sanitizedCount = max(0, count)
        let sanitizedQueued = max(0, queuedCount)
        activeAgentRunCount = sanitizedCount
        reconcileIdleTimer()

        if sanitizedCount == 0, let bgTaskID = activeBackgroundTaskID {
            lifecycleController.endBackgroundTask(bgTaskID)
            activeBackgroundTaskID = nil
            activeBackgroundTaskToken = nil
        }

        let snapshot = AgentActivitySnapshot(
            runID: runID,
            workspaceName: workspaceName,
            branchName: branchName,
            phase: phase,
            activeWorkerCount: sanitizedCount,
            queuedWorkerCount: sanitizedQueued,
            statusSummary: statusSummary,
            pendingPermissionTitle: pendingPermissionTitle
        )
        latestActivitySnapshot = snapshot

        if phase == .completed || phase == .failed || (sanitizedCount == 0 && sanitizedQueued == 0) {
            await liveActivityManager.end(finalSnapshot: snapshot)
        } else {
            await liveActivityManager.startOrUpdate(snapshot)
        }
    }

    /// Transitions the guardian into background mode, clears the idle timer, and requests a background task
    /// if any agent runs are currently active.
    public func handleSceneDidEnterBackground() {
        isInBackground = true
        reconcileIdleTimer()

        guard activeAgentRunCount > 0, activeBackgroundTaskID == nil else {
            return
        }

        let expirationToken = UUID()
        activeBackgroundTaskToken = expirationToken

        let taskID = lifecycleController.beginBackgroundTask(
            named: Self.backgroundTaskName
        ) { [weak self] in
            guard let self else { return }
            guard self.isInBackground,
                  let activeID = self.activeBackgroundTaskID,
                  self.activeBackgroundTaskToken == expirationToken else {
                return
            }
            self.lifecycleController.endBackgroundTask(activeID)
            self.activeBackgroundTaskID = nil
            self.activeBackgroundTaskToken = nil
            let scheduler = self.notificationScheduler
            Task {
                try? await scheduler.scheduleNotification(
                    identifier: Self.backgroundPausedNotificationID,
                    title: "VibeArbor background time paused",
                    body: "Open VibeArbor to resume your active agent run.",
                    sound: true
                )
            }
        }
        if let taskID {
            activeBackgroundTaskID = taskID
        } else {
            activeBackgroundTaskToken = nil
        }
    }

    /// Transitions the guardian back to foreground, ends any pending background task, and restores idle timer policy.
    public func handleSceneDidBecomeActive() {
        isInBackground = false

        if let activeID = activeBackgroundTaskID {
            lifecycleController.endBackgroundTask(activeID)
            activeBackgroundTaskID = nil
            activeBackgroundTaskToken = nil
        }

        reconcileIdleTimer()
    }

    /// Schedules a local notification announcing agent completion.
    public func notifyAgentCompleted(workspaceName: String, summary: String) async {
        let body = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        try? await notificationScheduler.scheduleNotification(
            identifier: "app.vibearbor.agent-completed.\(UUID().uuidString)",
            title: "Agent finished in \(workspaceName)",
            body: body.isEmpty ? "Agent run completed." : body,
            sound: true
        )
    }

    /// Schedules a local notification requesting user approval for a gated agent tool action.
    public func notifyPermissionRequired(workspaceName: String, actionTitle: String) async {
        try? await notificationScheduler.scheduleNotification(
            identifier: "app.vibearbor.permission-required.\(UUID().uuidString)",
            title: "Approval needed in \(workspaceName)",
            body: actionTitle,
            sound: true
        )
    }

    /// Requests user notification permission via the configured scheduler.
    public func requestNotificationPermission() async -> Bool {
        await notificationScheduler.requestAuthorization()
    }

    private func reconcileIdleTimer() {
        let shouldDisable = keepAwakeDuringAgentRuns && activeAgentRunCount > 0 && !isInBackground
        if shouldDisable != isIdleTimerCurrentlyDisabled {
            lifecycleController.setIdleTimerDisabled(shouldDisable)
            isIdleTimerCurrentlyDisabled = shouldDisable
        }
    }

    private static func makeDefaultLiveActivityManager() -> any LiveActivityManaging {
        #if canImport(ActivityKit) && os(iOS)
        return ActivityKitLiveActivityManager()
        #else
        return NoOpLiveActivityManager()
        #endif
    }
}
