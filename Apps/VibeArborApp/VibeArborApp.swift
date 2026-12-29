import ExtensionFoundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

extension AppExtensionPoint {
    @Definition
    static var bunWorker: AppExtensionPoint {
        Name("bun-worker")
        Scope(restriction: .application)
        UserInterface(false)
    }

    @Definition
    static var gitWorker: AppExtensionPoint {
        Name("git-worker")
        Scope(restriction: .application)
        UserInterface(false)
    }

    @Definition
    static var agentWorker: AppExtensionPoint {
        Name("agent-worker")
        Scope(restriction: .application)
        UserInterface(false)
    }
}

@main
struct VibeArborApp: App {
    private let telemetryStore: MetricKitTelemetryStore
    private let keychainStore = SecurityKeychainStore()
    #if canImport(MetricKit) && os(iOS)
    private let metricKitObserver: MetricKitTelemetryObserver
    #endif

    init() {
        NativeGitService.configureKnownHostsPathIfNeeded()
        let store = MetricKitTelemetryStore()
        self.telemetryStore = store
        #if canImport(MetricKit) && os(iOS)
        let observer = MetricKitTelemetryObserver(store: store)
        observer.startObserving()
        self.metricKitObserver = observer
        #endif
    }

    var body: some Scene {
        WindowGroup(id: "ide-main") {
            RootIDEView(telemetryStore: telemetryStore, keychainStore: keychainStore)
        }

        WindowGroup("External Preview", id: "external-preview", for: SceneWindowPayload.self) { $payload in
            ExternalPreviewWindowView(
                payload: payload ?? SceneWindowPayload(
                    sceneID: "preview-default",
                    workspaceID: nil,
                    workspacePath: nil,
                    role: .externalPreview,
                    initialPreviewURL: nil
                )
            )
        }
    }
}
