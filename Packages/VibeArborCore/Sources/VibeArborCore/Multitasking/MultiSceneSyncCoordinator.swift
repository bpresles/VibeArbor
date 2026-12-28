import CoreFoundation
import Foundation
import Observation
import VibeArborContracts

private final class DarwinObserverBox: @unchecked Sendable {
    weak var coordinator: MultiSceneSyncCoordinator?

    init(coordinator: MultiSceneSyncCoordinator) {
        self.coordinator = coordinator
    }
}

/// Synchronizes workspace, layout, agent, and preview mutations across multiple iPadOS `UIScene` windows
/// via `NotificationCenter` (in-process), Darwin notifications (cross-process), and SQLite `scene_layouts`.
@MainActor
@Observable
public final class MultiSceneSyncCoordinator {
    public static let sceneSyncNotification = Notification.Name("app.vibearbor.ios.scene-sync")
    public nonisolated static let darwinNotificationName = "app.vibearbor.ios.scene-sync"
    private nonisolated static let payloadUserInfoKey = "payload"
    private static let darwinSelfPostSuppressionWindow: TimeInterval = 0.5

    public let sceneID: String
    public private(set) var lastReceivedEvent: SceneSyncEvent?
    public private(set) var receivedEventCount: Int = 0
    public var onExternalSyncEvent: (@MainActor (SceneSyncEvent) async -> Void)?

    private let database: VibeArborDatabase?
    private nonisolated let notificationCenter: NotificationCenter
    private let postDarwinNotification: Bool
    private let observeDarwinNotification: Bool
    @ObservationIgnored
    private nonisolated(unsafe) var observerToken: NSObjectProtocol?
    @ObservationIgnored
    private nonisolated(unsafe) var darwinObserverBox: DarwinObserverBox?
    @ObservationIgnored
    private nonisolated(unsafe) var darwinObserverPointer: UnsafeMutableRawPointer?
    @ObservationIgnored
    private var pendingSelfDarwinPostCount: Int = 0
    @ObservationIgnored
    private var suppressDarwinSelfPostUntil: Date?

    public init(
        sceneID: String = UUID().uuidString,
        database: VibeArborDatabase? = nil,
        notificationCenter: NotificationCenter = .default,
        postDarwinNotification: Bool = true,
        observeDarwinNotification: Bool? = nil
    ) {
        self.sceneID = sceneID
        self.database = database
        self.notificationCenter = notificationCenter
        self.postDarwinNotification = postDarwinNotification
        self.observeDarwinNotification = observeDarwinNotification ?? postDarwinNotification
    }

    deinit {
        if let observerToken {
            notificationCenter.removeObserver(observerToken)
        }
        removeDarwinObserver()
    }

    /// Starts observing `sceneSyncNotification` (and Darwin notifications when enabled) idempotently.
    public func startObserving() {
        if observerToken == nil {
            let currentSceneID = sceneID
            observerToken = notificationCenter.addObserver(
                forName: Self.sceneSyncNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let payloadData = notification.userInfo?[Self.payloadUserInfoKey] as? Data,
                      let event = try? JSONDecoder().decode(SceneSyncEvent.self, from: payloadData),
                      event.originSceneID != currentSceneID else {
                    return
                }

                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.deliverExternalEvent(event)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.deliverExternalEvent(event)
                    }
                }
            }
        }

        if observeDarwinNotification, darwinObserverPointer == nil {
            let box = DarwinObserverBox(coordinator: self)
            let observerPtr = Unmanaged.passUnretained(box).toOpaque()
            darwinObserverBox = box
            darwinObserverPointer = observerPtr

            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                observerPtr,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let box = Unmanaged<DarwinObserverBox>.fromOpaque(observer).takeUnretainedValue()
                    Task { @MainActor in
                        box.coordinator?.handleDarwinNotification()
                    }
                },
                Self.darwinNotificationName as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    /// Stops observing `sceneSyncNotification` and Darwin notifications.
    public func stopObserving() {
        if let observerToken {
            notificationCenter.removeObserver(observerToken)
            self.observerToken = nil
        }
        removeDarwinObserver()
        pendingSelfDarwinPostCount = 0
        suppressDarwinSelfPostUntil = nil
    }

    /// Persists `record` to SQLite (if configured) and broadcasts a cross-scene sync event.
    public func saveAndBroadcastLayout(
        _ record: SceneLayoutRecord,
        kind: SceneSyncEventKind = .layoutUpdated
    ) async throws {
        if let database {
            try await database.upsertSceneLayout(record)
        }
        broadcast(kind: kind, workspaceID: record.activeWorkspaceID)
    }

    /// Loads the persisted `SceneLayoutRecord` for `sceneID` (defaulting to this coordinator's `sceneID`).
    public func loadSceneLayout(sceneID: String? = nil) async throws -> SceneLayoutRecord? {
        guard let database else {
            return nil
        }
        return try await database.fetchSceneLayout(sceneID: sceneID ?? self.sceneID)
    }

    /// Broadcasts a `SceneSyncEvent` in-process and optionally posts a Darwin notification.
    public func broadcast(kind: SceneSyncEventKind, workspaceID: UUID?) {
        let event = SceneSyncEvent(
            originSceneID: sceneID,
            workspaceID: workspaceID,
            kind: kind
        )

        guard let encodedPayload = try? JSONEncoder().encode(event) else {
            return
        }

        notificationCenter.post(
            name: Self.sceneSyncNotification,
            object: nil,
            userInfo: [Self.payloadUserInfoKey: encodedPayload]
        )

        if postDarwinNotification {
            if darwinObserverPointer != nil {
                pendingSelfDarwinPostCount += 1
                suppressDarwinSelfPostUntil = Date().addingTimeInterval(Self.darwinSelfPostSuppressionWindow)
            }
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterPostNotification(
                center,
                CFNotificationName(Self.darwinNotificationName as CFString),
                nil,
                nil,
                true
            )
        }
    }

    private func handleDarwinNotification() {
        guard darwinObserverPointer != nil else {
            return
        }
        let now = Date()
        if pendingSelfDarwinPostCount > 0,
           let deadline = suppressDarwinSelfPostUntil,
           now <= deadline {
            pendingSelfDarwinPostCount -= 1
            if pendingSelfDarwinPostCount == 0 {
                suppressDarwinSelfPostUntil = nil
            }
            return
        }
        pendingSelfDarwinPostCount = 0
        suppressDarwinSelfPostUntil = nil

        let event = SceneSyncEvent(
            originSceneID: "darwin-external",
            workspaceID: nil,
            kind: .workspaceUpdated,
            timestamp: now
        )
        deliverExternalEvent(event)
    }

    private func deliverExternalEvent(_ event: SceneSyncEvent) {
        recordReceivedEvent(event)
        if let handler = onExternalSyncEvent {
            Task { @MainActor in
                await handler(event)
            }
        }
    }

    private nonisolated func removeDarwinObserver() {
        if let darwinObserverPointer {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                darwinObserverPointer,
                CFNotificationName(Self.darwinNotificationName as CFString),
                nil
            )
            self.darwinObserverPointer = nil
        }
        darwinObserverBox = nil
    }

    private func recordReceivedEvent(_ event: SceneSyncEvent) {
        lastReceivedEvent = event
        receivedEventCount += 1
    }
}
