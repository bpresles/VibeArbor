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
    private let appGroupContainer: AppGroupContainer
    private let keychainStore: any KeychainStoring
    private let preferencesStore: AppPreferencesStore?
    private let llmHTTPTransport: (any HTTPTransport)?
    private let inlineAIHTTPTransport: (any HTTPTransport)?
    #if canImport(MetricKit) && os(iOS)
    private let metricKitObserver: MetricKitTelemetryObserver
    #endif

    init() {
        #if DEBUG && os(iOS)
        if let uiTestContext = UITestBootstrap.prepareIfRequested() {
            self.appGroupContainer = uiTestContext.appGroupContainer
            self.keychainStore = uiTestContext.keychainStore
            self.preferencesStore = uiTestContext.preferencesStore
            self.llmHTTPTransport = uiTestContext.llmHTTPTransport
            self.inlineAIHTTPTransport = uiTestContext.inlineAIHTTPTransport
        } else {
            NativeGitService.configureKnownHostsPathIfNeeded()
            self.appGroupContainer = AppGroupContainer()
            self.keychainStore = SecurityKeychainStore()
            self.preferencesStore = nil
            self.llmHTTPTransport = nil
            self.inlineAIHTTPTransport = nil
        }
        #else
        NativeGitService.configureKnownHostsPathIfNeeded()
        self.appGroupContainer = AppGroupContainer()
        self.keychainStore = SecurityKeychainStore()
        self.preferencesStore = nil
        self.llmHTTPTransport = nil
        self.inlineAIHTTPTransport = nil
        #endif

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
            RootIDEView(
                telemetryStore: telemetryStore,
                appGroupContainer: appGroupContainer,
                keychainStore: keychainStore,
                preferencesStore: preferencesStore,
                llmHTTPTransport: llmHTTPTransport,
                inlineAIHTTPTransport: inlineAIHTTPTransport
            )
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
