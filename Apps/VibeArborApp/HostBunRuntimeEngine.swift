import Foundation
import Observation
import VibeArborContracts
import VibeArborCore

private final class ExternalCommandHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)?

    func set(_ handler: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)?) {
        lock.withLock {
            self.handler = handler
        }
    }

    func get() -> (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)? {
        lock.withLock { handler }
    }
}

/// In-process high-memory Bun/JS/Vite runtime engine hosted directly inside `VibeArborApp`
/// (leveraging the host app's extended memory limit while keeping `BunRuntimeWorker` intact for diagnostics/smoke).
@MainActor
@Observable
final class HostBunRuntimeEngine {
    private static let maxLogLines = 400

    private let ffiAdapter: RustRuntimeFFIAdapter
    private let coordinator: DevServerCoordinator
    private let jsRuntime: VibeArborJSRuntime
    private let externalCommandBox = ExternalCommandHandlerBox()
    private let memoryPressureSource: DispatchSourceMemoryPressure

    private(set) var boundServerPort: UInt16?
    private(set) var allowLAN: Bool = false
    private(set) var devServerStatus: DevServerStatus?
    private(set) var devServerStatusesByRoot: [String: DevServerStatus] = [:]
    private(set) var lastCommandOutput: String = ""
    private(set) var eventLogs: [String] = []

    private let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    init() {
        let adapter = RustRuntimeFFIAdapter()
        let biomeAdapter = RustBiomeFFIAdapter()
        let devCoordinator = DevServerCoordinator(
            ffiAdapter: adapter,
            assetsDirectoryURL: Bundle.main.url(forResource: "BunRuntime", withExtension: nil)
        )
        self.ffiAdapter = adapter
        self.coordinator = devCoordinator
        let cmdBox = self.externalCommandBox
        self.jsRuntime = VibeArborJSRuntime(
            moduleCompiler: adapter,
            archiveExtractor: adapter,
            productionBundler: adapter,
            candidateScanner: adapter,
            biomeEngine: biomeAdapter,
            wasmEngine: adapter,
            tailwindAssetsURL: Bundle.main.url(forResource: "BunRuntime", withExtension: nil),
            onServeRequest: { registration in
                devCoordinator.startBunServe(registration: registration)
            },
            onServeStop: { serverID in
                devCoordinator.stopBunServeIfMatching(serverID: serverID)
            },
            onStartDevServer: { request in
                await devCoordinator.start(request: request)
            },
            onExternalCommand: { argv, cwd, env, stdin in
                if let handler = cmdBox.get() {
                    return await handler(argv, cwd, env, stdin)
                }
                let head = argv.first.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() } ?? ""
                return JSExecutionResult(exitCode: 127, stdout: "", stderr: "spawn \(head) ENOENT\n")
            }
        )
        self.memoryPressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )

        devCoordinator.onStatusChanged = { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = self?.refreshDevServerStatus()
            }
        }
        devCoordinator.onStatusesChanged = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.devServerStatusesByRoot = snapshot
                _ = self.refreshDevServerStatus()
            }
        }
        memoryPressureSource.setEventHandler {
            devCoordinator.evictCaches()
            ESLintRunner.shared.evictCaches()
            PrettierRunner.shared.evictCaches()
        }
        memoryPressureSource.resume()
    }

    deinit {
        externalCommandBox.set(nil)
        memoryPressureSource.cancel()
        coordinator.stop()
    }

    func setExternalCommandHandler(
        _ handler: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)?
    ) {
        externalCommandBox.set(handler)
    }

    func runCommand(
        argv: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        appendLog("Running host Bun command: \(argv.joined(separator: " "))")
        let runtime = jsRuntime
        let result = await Task.detached(priority: .userInitiated) {
            await runtime.executeAsync(argv: argv, cwd: cwd, env: env, onStreamOutput: onStreamOutput)
        }.value

        _ = refreshDevServerStatus()
        let formatted = [
            "exit_code=\(result.exitCode)",
            result.stdout.isEmpty ? nil : "stdout: \(result.stdout.trimmingCharacters(in: .newlines))",
            result.stderr.isEmpty ? nil : "stderr: \(result.stderr.trimmingCharacters(in: .newlines))",
        ]
        .compactMap { $0 }
        .joined(separator: " | ")

        lastCommandOutput = formatted
        appendLog("Command result: \(formatted)")
        return (result.exitCode, result.stdout, result.stderr)
    }

    @discardableResult
    func startDevServer(config: DevServerConfig) async -> DevServerStatus {
        let devCoordinator = coordinator
        let status = await Task.detached(priority: .userInitiated) {
            devCoordinator.start(config: config)
        }.value
        _ = refreshDevServerStatus()
        if !status.running {
            applyDevServerStatus(status)
        }
        return status
    }

    func stopDevServer() async {
        let devCoordinator = coordinator
        await Task.detached(priority: .userInitiated) {
            devCoordinator.stop()
        }.value
        boundServerPort = nil
        devServerStatusesByRoot = [:]
        _ = refreshDevServerStatus()
    }

    func stopDevServer(forRootPath rootPath: String) async {
        let devCoordinator = coordinator
        await Task.detached(priority: .userInitiated) {
            devCoordinator.stop(rootPath: rootPath)
        }.value
        _ = refreshDevServerStatus()
    }

    func devServerStatus(forRootPath rootPath: String) -> DevServerStatus? {
        let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canon = Self.canonicalizePath(trimmed)
        if let cached = devServerStatusesByRoot[canon] {
            return cached
        }
        return coordinator.status(forRootPath: canon)
    }

    func runningDevServers() -> [DevServerStatus] {
        var seenRoots: Set<String> = []
        var result: [DevServerStatus] = []
        for status in coordinator.allStatuses() where status.running && status.port > 0 {
            let canon = Self.canonicalizePath(status.rootPath)
            if seenRoots.insert(canon).inserted {
                result.append(status)
            }
        }
        for (root, status) in devServerStatusesByRoot where status.running && status.port > 0 {
            let canon = Self.canonicalizePath(root)
            if seenRoots.insert(canon).inserted {
                result.append(status)
            }
        }
        return result
    }

    @discardableResult
    func refreshDevServerStatus() -> DevServerStatus {
        let all = coordinator.allStatuses()
        var updatedMap: [String: DevServerStatus] = [:]
        for entry in all {
            let canon = Self.canonicalizePath(entry.rootPath)
            updatedMap[canon] = entry
        }
        devServerStatusesByRoot = updatedMap
        let status = coordinator.status()
        applyDevServerStatus(status)
        return status
    }

    func notifyFilesChanged(paths: [String], rootPath: String? = nil) async -> Int32 {
        let devCoordinator = coordinator
        return await Task.detached(priority: .userInitiated) {
            devCoordinator.handleFilesChanged(paths: paths, rootPath: rootPath)
        }.value
    }

    func setDevServerWatcherPaused(_ paused: Bool) {
        coordinator.setWatcherPaused(paused)
    }

    func clearLogs() {
        eventLogs.removeAll()
    }

    private func applyDevServerStatus(_ status: DevServerStatus) {
        let previousRunning = devServerStatus?.running ?? false
        let previousPort = boundServerPort
        devServerStatus = status
        if status.running && status.port > 0 {
            allowLAN = status.allowLAN
            boundServerPort = status.port
            if !previousRunning || previousPort != status.port {
                appendLog("Host dev server running on \(status.urlString ?? "http://127.0.0.1:\(status.port)")")
            }
        } else {
            boundServerPort = nil
            if previousRunning {
                appendLog("Host dev server stopped.")
            }
        }
        if let err = status.lastError, !err.isEmpty {
            appendLog("Host dev server error: \(err)")
        }
    }

    private static func canonicalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func appendLog(_ message: String) {
        let timestamp = logTimeFormatter.string(from: Date())
        eventLogs.append("[\(timestamp)] \(message)")
        if eventLogs.count > Self.maxLogLines {
            eventLogs.removeFirst(eventLogs.count - Self.maxLogLines)
        }
    }
}
