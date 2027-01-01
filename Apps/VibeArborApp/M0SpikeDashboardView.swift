#if DEBUG
import Foundation
import OSLog
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Native iPadOS SwiftUI Spike Dashboard verifying ExtensionKit isolation, APFS CoW, and WKWebView loopback.
struct M0SpikeDashboardView: View {
    private enum ClonefileProbeStatus: Equatable {
        case probing
        case supported
        case failed(String)
    }

    private enum WebViewConnectionStatus: Equatable {
        case idle
        case loading
        case connected
        case error(String)

        var label: String {
            switch self {
            case .idle: return "Stopped"
            case .loading: return "Connecting"
            case .connected: return "Connected"
            case .error: return "Error"
            }
        }

        var tint: Color {
            switch self {
            case .idle: return .secondary
            case .loading: return .orange
            case .connected: return .green
            case .error: return .red
            }
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var workerHost = BunWorkerHost()
    @State private var hostSnapshot: MemorySnapshot?
    @State private var activeSlots: Int = 0
    @State private var appGroupContainer = AppGroupContainer()
    @State private var layoutURLs: AppGroupContainer.LayoutURLs?
    @State private var layoutError: String?
    @State private var clonefileStatus: ClonefileProbeStatus = .probing
    @State private var allowLAN: Bool = false
    @State private var reloadToken: Int = 0
    @State private var webViewStatus: WebViewConnectionStatus = .idle
    @State private var consoleEntries: [ConsoleLogEntry] = []
    @State private var isConsoleExpanded: Bool = true
    @State private var isRunningAction: Bool = false
    @State private var loggedEventCount: Int = 0

    private static let smokeLogger = Logger(subsystem: "app.vibearbor.ios", category: "m0-smoke")

    private static let consoleTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            Group {
                if horizontalSizeClass == .regular {
                    HStack(spacing: 0) {
                        controlSidebar
                            .frame(width: 430)
                        Divider()
                        previewWorkspace
                    }
                } else {
                    TabView {
                        controlSidebar
                            .tabItem {
                                Label("Spike Controls", systemImage: "cpu")
                            }
                        previewWorkspace
                            .tabItem {
                                Label("Loopback Preview", systemImage: "globe")
                            }
                    }
                }
            }
            .navigationTitle("VibeArbor M0 Spike")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task {
            await initializeHostTelemetry()
            #if DEBUG
            await runAutoSmokeIfRequested()
            #endif
        }
        .onChange(of: workerHost.boundServerPort) { _, newPort in
            if newPort == nil {
                webViewStatus = .idle
            } else {
                webViewStatus = .loading
            }
        }
        .onChange(of: workerHost.state) { _, _ in
            Task {
                await refreshHostTelemetrySnapshot()
            }
        }
        .onChange(of: workerHost.eventLogs) { _, newLogs in
            emitNewEventLogs(newLogs)
        }
    }

    // MARK: - Left Panel (Host Hardware, Worker State, Controls, Event Logs)

    private var controlSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                hostHardwareCard
                workerStatusCard
                controlsCard
                eventLogCard
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
    }

    private var hostHardwareCard: some View {
        SpikeSectionCard(title: "App Host & Hardware", systemImage: "ipad") {
            VStack(alignment: .leading, spacing: 8) {
                KeyValueRow(
                    label: "Host PID",
                    value: "\(ProcessInfo.processInfo.processIdentifier)"
                )
                KeyValueRow(
                    label: "Physical RAM",
                    value: hostSnapshot.map { formatMemory($0.physicalMemoryBytes) } ?? "Reading…"
                )
                KeyValueRow(
                    label: "Available RAM",
                    value: hostSnapshot.map { formatMemory($0.availableMemoryBytes) } ?? "Reading…"
                )
                KeyValueRow(
                    label: "Memory Tier",
                    value: hostSnapshot?.tier.rawValue ?? "—"
                )
                KeyValueRow(
                    label: "Max Heavy Workers",
                    value: hostSnapshot.map { "\(activeSlots) / \($0.recommendedMaxHeavyWorkers)" } ?? "—"
                )

                HStack {
                    Text("APFS clonefile()")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    clonefileBadge
                }

                HStack {
                    Text("Storage Root")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    StatusBadge(
                        text: appGroupContainer.isUsingFallback ? "Library Fallback" : "App Group",
                        tint: appGroupContainer.isUsingFallback ? .orange : .green
                    )
                }

                Text(appGroupContainer.rootURL.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)

                if let layoutError {
                    Text("Layout error: \(layoutError)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private var clonefileBadge: some View {
        switch clonefileStatus {
        case .probing:
            StatusBadge(text: "Probing…", tint: .secondary)
        case .supported:
            StatusBadge(text: "CoW Supported", tint: .green)
        case let .failed(reason):
            StatusBadge(text: "Failed: \(reason)", tint: .red)
        }
    }

    private var workerStatusCard: some View {
        SpikeSectionCard(title: "ExtensionFoundation Worker", systemImage: "puzzlepiece.extension") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Lifecycle State")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    StatusBadge(text: stateLabel, tint: stateTint)
                }

                KeyValueRow(
                    label: "Discovered IDs",
                    value: workerHost.discoveredBundleIDs.isEmpty
                        ? "None"
                        : workerHost.discoveredBundleIDs.joined(separator: ", ")
                )
                KeyValueRow(
                    label: "Worker PID",
                    value: activeWorkerPID.map(String.init) ?? "—"
                )
                KeyValueRow(
                    label: "Worker Available RAM",
                    value: activeWorkerMemory.map(formatMemory) ?? "—"
                )
                KeyValueRow(
                    label: "Runtime Version",
                    value: activeRuntimeVersion ?? "—"
                )

                if let detail = stateDetailMessage {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(stateTint == .red ? .red : .secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var controlsCard: some View {
        SpikeSectionCard(title: "Controls", systemImage: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Allow LAN Bind (0.0.0.0)", isOn: $allowLAN)
                    .font(.subheadline)

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8),
                    ],
                    spacing: 8
                ) {
                    ActionButton(title: "Discover", systemImage: "magnifyingglass", isDisabled: isRunningAction) {
                        await runHostAction {
                            await workerHost.discoverWorkers()
                        }
                    }

                    ActionButton(title: "Spawn Worker", systemImage: "play.fill", isDisabled: isRunningAction) {
                        await runHostAction {
                            await workerHost.spawnWorker()
                        }
                    }

                    ActionButton(title: "Ping", systemImage: "waveform.path.ecg", isDisabled: isRunningAction) {
                        await runHostAction {
                            await workerHost.pingWorker()
                        }
                    }

                    ActionButton(
                        title: "Start Dev Server (127.0.0.1)",
                        systemImage: "server.rack",
                        isDisabled: isRunningAction
                    ) {
                        await runHostAction {
                            let rootPath = layoutURLs?.run.path ?? ""
                            await workerHost.startDevServer(rootPath: rootPath, port: 0, allowLAN: allowLAN)
                        }
                    }

                    ActionButton(title: "Stop Server", systemImage: "stop.circle", isDisabled: isRunningAction) {
                        await runHostAction {
                            await workerHost.stopDevServer()
                        }
                    }

                    ActionButton(title: "Run --version", systemImage: "terminal", isDisabled: isRunningAction) {
                        await runHostAction {
                            let cwd = layoutURLs?.repos.path ?? appGroupContainer.rootURL.path
                            await workerHost.runDiagnosticCommand(argv: ["--version"], cwd: cwd)
                        }
                    }

                    #if DEBUG
                    ActionButton(
                        title: "Trigger exit(1) Isolation Test",
                        systemImage: "bolt.slash.fill",
                        role: .destructive,
                        isDisabled: isRunningAction
                    ) {
                        workerHost.triggerExitIsolationTest(code: 1)
                        await refreshHostTelemetrySnapshot()
                    }
                    #endif

                    ActionButton(title: "Respawn Worker", systemImage: "arrow.clockwise", isDisabled: isRunningAction) {
                        await runHostAction {
                            await workerHost.respawnWorker()
                        }
                    }
                }

                if !workerHost.lastCommandOutput.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Last Command Output")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(workerHost.lastCommandOutput)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private var eventLogCard: some View {
        SpikeSectionCard(
            title: "Event Log",
            systemImage: "list.bullet.rectangle",
            trailing: {
                Button("Clear") {
                    workerHost.clearLogs()
                }
                .font(.caption)
                .disabled(workerHost.eventLogs.isEmpty)
            }
        ) {
            if workerHost.eventLogs.isEmpty {
                Text("No events recorded yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(workerHost.eventLogs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(minHeight: 120, maxHeight: 220)
            }
        }
    }

    // MARK: - Right Panel (URL Bar, WKWebView, JS Console Drawer)

    private var previewWorkspace: some View {
        VStack(spacing: 0) {
            previewToolbar
            Divider()

            if let serverURL = currentLoopbackURL {
                LoopbackWebView(
                    url: serverURL,
                    reloadToken: reloadToken,
                    onConsoleMessage: { entry in
                        consoleEntries.append(entry)
                        if consoleEntries.count > 200 {
                            consoleEntries.removeFirst(consoleEntries.count - 200)
                        }
                    },
                    onNavigationFinished: { _ in
                        webViewStatus = .connected
                    },
                    onNavigationError: { errorMessage in
                        webViewStatus = .error(errorMessage)
                    }
                )
            } else {
                ContentUnavailableView(
                    "Loopback Dev Server Stopped",
                    systemImage: "network.slash",
                    description: Text("Spawn the BunRuntimeWorker extension and tap \"Start Dev Server (127.0.0.1)\" to test WKWebView HTTP + /hmr WebSocket loopback.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))
            }

            Divider()
            consoleDrawer
        }
    }

    private var previewToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "lock.open.laptopcomputer")
                    .foregroundStyle(.secondary)
                Text(currentLoopbackURL?.absoluteString ?? "http://127.0.0.1:<stopped>")
                    .font(.subheadline.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

            StatusBadge(text: webViewStatus.label, tint: webViewStatus.tint)

            Button {
                reloadToken &+= 1
                webViewStatus = .loading
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(currentLoopbackURL == nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    private var consoleDrawer: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isConsoleExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isConsoleExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                        Text("JS Console (\(consoleEntries.count))")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if case let .error(message) = webViewStatus {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }

                Button("Clear") {
                    consoleEntries.removeAll()
                }
                .font(.caption)
                .disabled(consoleEntries.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            if isConsoleExpanded {
                Divider()
                if consoleEntries.isEmpty {
                    Text("Waiting for console.log / /hmr WebSocket heartbeat messages…")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        .frame(height: 150)
                        .background(Color(.systemBackground))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(consoleEntries) { entry in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(Self.consoleTimeFormatter.string(from: entry.timestamp))
                                            .foregroundStyle(.secondary)
                                        Text(entry.level.badgeText)
                                            .fontWeight(.bold)
                                            .foregroundStyle(color(for: entry.level))
                                        Text(entry.message)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .textSelection(.enabled)
                                    }
                                    .font(.caption2.monospaced())
                                    .id(entry.id)
                                }
                            }
                            .padding(10)
                        }
                        .frame(height: 170)
                        .background(Color(.systemBackground))
                        .onChange(of: consoleEntries.last?.id) { _, newID in
                            if let newID {
                                proxy.scrollTo(newID, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var currentLoopbackURL: URL? {
        guard let port = workerHost.boundServerPort else {
            return nil
        }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    private var activeWorkerPID: Int32? {
        if case let .running(_, pid, _) = workerHost.state {
            return pid
        }
        return nil
    }

    private var activeWorkerMemory: UInt64? {
        if case let .running(_, _, availableMemoryBytes) = workerHost.state {
            return availableMemoryBytes
        }
        return nil
    }

    private var activeRuntimeVersion: String? {
        if case let .running(version, _, _) = workerHost.state {
            return version
        }
        return nil
    }

    private var stateLabel: String {
        switch workerHost.state {
        case .idle: return "Idle"
        case .discovering: return "Discovering"
        case .noExtensionFound: return "No Extension"
        case .connecting: return "Connecting"
        case .running: return "Running"
        case .terminated: return "Terminated"
        case .failed: return "Failed"
        }
    }

    private var stateTint: Color {
        switch workerHost.state {
        case .idle: return .secondary
        case .discovering, .connecting: return .orange
        case .noExtensionFound: return .yellow
        case .running: return .green
        case .terminated: return .purple
        case .failed: return .red
        }
    }

    private var stateDetailMessage: String? {
        switch workerHost.state {
        case let .noExtensionFound(message),
             let .terminated(_, message),
             let .failed(message):
            return message
        default:
            return nil
        }
    }

    private func initializeHostTelemetry() async {
        do {
            layoutURLs = try appGroupContainer.prepareDirectoryLayout()
            layoutError = nil
        } catch {
            layoutError = error.localizedDescription
        }

        switch appGroupContainer.testAPFSClonefile() {
        case .success:
            clonefileStatus = .supported
        case let .failure(error):
            clonefileStatus = .failed(error.localizedDescription)
        }

        await refreshHostTelemetrySnapshot()
    }

    private func emitNewEventLogs(_ logs: [String]) {
        if logs.count < loggedEventCount {
            loggedEventCount = 0
        }
        guard logs.count > loggedEventCount else { return }
        for line in logs[loggedEventCount...] {
            Self.smokeLogger.notice("\(line, privacy: .public)")
        }
        loggedEventCount = logs.count
    }

    #if DEBUG
    private func runAutoSmokeIfRequested() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--auto-m0-smoke") else {
            return
        }

        try? await Task.sleep(for: .milliseconds(200))
        let storageRootPath = layoutURLs?.run.path

        await runHostAction {
            await workerHost.discoverWorkers()
            await workerHost.spawnWorker()
            await workerHost.startDevServer(rootPath: storageRootPath ?? "", port: 0, allowLAN: false)
        }

        if arguments.contains("--auto-m0-crash") {
            try? await Task.sleep(for: .seconds(2))
            workerHost.triggerExitIsolationTest(code: 1)
            await refreshHostTelemetrySnapshot()
            try? await Task.sleep(for: .seconds(1))
            await runHostAction {
                await workerHost.respawnWorker()
            }
        }
    }
    #endif

    private func refreshHostTelemetrySnapshot() async {
        hostSnapshot = await workerHost.memoryGovernor.currentSnapshot()
        activeSlots = await workerHost.memoryGovernor.activeWorkerCount()
    }

    private func runHostAction(_ operation: () async -> Void) async {
        isRunningAction = true
        defer { isRunningAction = false }
        await operation()
        await refreshHostTelemetrySnapshot()
    }

    private func formatMemory(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    private func color(for level: ConsoleLogEntry.Level) -> Color {
        switch level {
        case .log: return .blue
        case .warn: return .orange
        case .error, .exception: return .red
        }
    }
}

// MARK: - Reusable Dashboard Subviews

private struct SpikeSectionCard<Content: View, Trailing: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                trailing()
            }
            content()
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct KeyValueRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

private struct StatusBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.15), in: Capsule())
    }
}

private struct ActionButton: View {
    let title: String
    let systemImage: String
    var role: ButtonRole?
    let isDisabled: Bool
    let action: () async -> Void

    var body: some View {
        Button(role: role) {
            Task {
                await action()
            }
        } label: {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .disabled(isDisabled)
    }
}
#endif
