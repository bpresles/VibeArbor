import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Secondary `UIScene` window view for Stage Manager and external displays, hosting a full
/// IDE-framed `EnhancedBrowserPaneView` with Mini-DevTools and live cross-scene sync status.
struct ExternalPreviewWindowView: View {
    let payload: SceneWindowPayload

    private let workspaceID: UUID
    private let previewPaneID = UUID()
    private let detectedPorts: [PortConfig]

    @State private var syncCoordinator: MultiSceneSyncCoordinator
    @State private var browserBridge = BrowserBridge()

    init(payload: SceneWindowPayload) {
        self.payload = payload
        self.workspaceID = payload.workspaceID ?? UUID()
        self._syncCoordinator = State(initialValue: MultiSceneSyncCoordinator(sceneID: payload.sceneID))

        if let workspacePath = payload.workspacePath, !workspacePath.isEmpty {
            let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
            if let config = try? ConfigTomlParser.load(from: rootURL) {
                self.detectedPorts = config.ports.values.sorted { $0.defaultPort < $1.defaultPort }
            } else {
                self.detectedPorts = []
            }
        } else {
            self.detectedPorts = []
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            statusStrip
            Divider()
            EnhancedBrowserPaneView(
                paneID: previewPaneID,
                workspaceID: workspaceID,
                title: "External Preview",
                initialURLString: resolvedInitialURLString,
                detectedPorts: detectedPorts,
                browserBridge: browserBridge
            )
        }
        .task {
            syncCoordinator.startObserving()
        }
        .onDisappear {
            syncCoordinator.stopObserving()
        }
    }

    private var statusStrip: some View {
        HStack(spacing: 10) {
            Label("External Preview Window", systemImage: "rectangle.on.rectangle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)

            Text(String(payload.sceneID.prefix(8)))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.14), in: Capsule())

            if let workspacePath = payload.workspacePath, !workspacePath.isEmpty {
                let folderName = URL(fileURLWithPath: workspacePath).lastPathComponent
                if !folderName.isEmpty {
                    Text(folderName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Circle()
                    .fill(syncCoordinator.receivedEventCount > 0 ? Color.green : Color.blue)
                    .frame(width: 7, height: 7)

                Text("Sync \(syncCoordinator.receivedEventCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())

                if let lastEvent = syncCoordinator.lastReceivedEvent {
                    Text("· \(lastEvent.kind.rawValue)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private var resolvedInitialURLString: String {
        if let initial = payload.initialPreviewURL, !initial.isEmpty {
            return initial
        }
        if let port = detectedPorts.first(where: \.preview)?.defaultPort ?? detectedPorts.first?.defaultPort {
            return "http://127.0.0.1:\(port)"
        }
        return "http://127.0.0.1:3000"
    }
}
