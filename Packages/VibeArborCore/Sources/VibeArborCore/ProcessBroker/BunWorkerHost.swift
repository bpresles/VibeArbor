#if os(iOS)
import ExtensionFoundation
import Foundation
import Observation
import VibeArborContracts

/// Manages discovery, lifecycle, XPC communication, and crash isolation for `BunRuntimeWorker`.
@MainActor
@Observable
public final class BunWorkerHost {
    public static let extensionPointIdentifier: StaticString = "app.vibearbor.ios.bun-worker"
    public static let expectedWorkerBundleIdentifier = "app.vibearbor.ios.bun-worker"

    public typealias WorkerState = WorkerLifecycleState

    public let memoryGovernor: MemoryGovernor
    public var state: WorkerState { stateMachine.state }
    public private(set) var discoveredBundleIDs: [String] = []
    public private(set) var boundServerPort: UInt16?
    public private(set) var allowLAN: Bool = false
    public private(set) var devServerStatus: DevServerStatus?
    public private(set) var lastCommandOutput: String = ""
    public private(set) var eventLogs: [String] = []

    private var stateMachine = WorkerLifecycleStateMachine()
    private var monitor: AppExtensionPoint.Monitor?
    private var selectedIdentity: AppExtensionIdentity?
    private var activeProcessBox: ProcessBox?
    private var xpcBox: XPCConnectionBox?
    private var activeSpawnTask: Task<Void, Never>?
    private var outputHandlers: [String: @MainActor @Sendable (String, String) -> Void] = [:]

    private let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    public init(memoryGovernor: MemoryGovernor = MemoryGovernor()) {
        self.memoryGovernor = memoryGovernor
    }

    /// Discovers `app.vibearbor.ios.bun-worker` extensions via `AppExtensionPoint.Monitor`.
    public func discoverWorkers() async {
        stateMachine.setState(.discovering)
        appendLog("Discovering extensions for \(Self.extensionPointIdentifier)…")

        do {
            let point = try AppExtensionPoint(identifier: Self.extensionPointIdentifier)
            let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: point)
            self.monitor = monitor

            let snapshot = monitor.state
            let identities = snapshot.identities
            discoveredBundleIDs = identities.map(\.bundleIdentifier)

            if let matched = identities.first(where: { $0.bundleIdentifier == Self.expectedWorkerBundleIdentifier })
                ?? identities.first
            {
                selectedIdentity = matched
                appendLog("Discovered \(identities.count) extension(s): \(discoveredBundleIDs.joined(separator: ", "))")
                if case .discovering = state {
                    stateMachine.setState(.idle)
                }
            } else {
                selectedIdentity = nil
                let detail = "No BunRuntimeWorker extension found for \(Self.extensionPointIdentifier) " +
                    "(unapproved: \(snapshot.unapprovedCount), disabled: \(snapshot.disabledCount)). " +
                    "On Simulator or unsigned builds, ExtensionKit may not register embedded .appex extensions."
                stateMachine.setState(.noExtensionFound(detail))
                appendLog(detail)
            }
        } catch {
            selectedIdentity = nil
            discoveredBundleIDs = []
            let message = "Extension discovery error: \(error.localizedDescription) [\(String(describing: error))]"
            stateMachine.setState(.failed(message))
            appendLog(message)
        }
    }

    /// Ensures `BunRuntimeWorker` is running without tearing down an active worker or loopback server.
    public func ensureWorkerRunning() async {
        if case .running = state, xpcBox != nil {
            return
        }
        await spawnWorker()
    }

    /// Launches `BunRuntimeWorker` out-of-process, connects via `NSXPCConnection`, and verifies via `ping()`.
    /// Concurrent callers share the same in-flight spawn task.
    public func spawnWorker() async {
        if let existingTask = activeSpawnTask {
            await existingTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeSpawnTask = nil }
            await self.performSpawnWorker()
        }
        activeSpawnTask = task
        await task.value
    }

    private func performSpawnWorker() async {
        if selectedIdentity == nil {
            await discoverWorkers()
        }

        guard let identity = selectedIdentity else {
            if case .idle = state {
                stateMachine.setState(.noExtensionFound("No extension identity available to spawn."))
            }
            return
        }

        await tearDownActiveWorkerAsync(reason: "Replacing previous worker prior to spawn", clearLogs: false)
        let prepared = stateMachine.prepareForSpawn()
        if let previousSlot = prepared.previousSlotID {
            await memoryGovernor.releaseSlot(for: previousSlot)
        }

        let generation = prepared.generation
        let slotID = "\(identity.bundleIdentifier)#\(generation)"

        let acquired = await memoryGovernor.acquireSlot(for: slotID)
        guard stateMachine.isActive(generation: generation) else {
            if acquired {
                await memoryGovernor.releaseSlot(for: slotID)
            }
            return
        }
        guard acquired else {
            let snapshot = await memoryGovernor.currentSnapshot()
            let message = "MemoryGovernor denied worker slot for \(identity.bundleIdentifier) " +
                "(limit: \(snapshot.recommendedMaxHeavyWorkers) for \(snapshot.tier.rawValue))."
            _ = stateMachine.markFailed(generation: generation, message: message)
            appendLog(message)
            return
        }
        _ = stateMachine.attachSlot(slotID, for: generation)

        appendLog("Spawning out-of-process worker \(identity.bundleIdentifier)…")

        do {
            let clientProxy = BunWorkerClientProxy(
                onEmitOutput: { [weak self] commandID, stream, chunk in
                    Task { @MainActor [weak self] in
                        self?.handleEmittedOutput(
                            generation: generation,
                            commandID: commandID,
                            stream: stream,
                            chunk: chunk
                        )
                    }
                },
                onUpdateDevServer: { [weak self] statusJSON in
                    Task { @MainActor [weak self] in
                        self?.handleDevServerUpdate(
                            generation: generation,
                            statusJSON: statusJSON
                        )
                    }
                }
            )
            let launched = try await Self.launchProcessAndConnection(
                identity: identity,
                clientProxy: clientProxy,
                onInterruption: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.handleWorkerTermination(
                            generation: generation,
                            source: "AppExtensionProcess.onInterruption"
                        )
                    }
                },
                onXPCInterruption: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.handleWorkerTermination(
                            generation: generation,
                            source: "NSXPCConnection.interruptionHandler"
                        )
                    }
                },
                onXPCInvalidation: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.handleWorkerTermination(
                            generation: generation,
                            source: "NSXPCConnection.invalidationHandler"
                        )
                    }
                }
            )

            guard stateMachine.isActive(generation: generation) else {
                launched.xpcBox.invalidate()
                launched.processBox.invalidate()
                await releaseSlotIfMatching(slotID)
                return
            }

            self.activeProcessBox = launched.processBox
            self.xpcBox = launched.xpcBox
            appendLog("XPC connection resumed for \(identity.bundleIdentifier). Sending initial ping…")
            await pingWorker()
        } catch {
            await releaseSlotIfMatching(slotID)
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            tearDownActiveWorker(reason: "Spawn cleanup after error", clearLogs: false)
            let message = "Failed to spawn worker \(identity.bundleIdentifier): \(error.localizedDescription) [\(String(describing: error))]"
            stateMachine.setState(.failed(message))
            appendLog(message)
        }
    }

    /// Queries the live worker's runtime version, Jetsam headroom, and PID over XPC.
    public func pingWorker() async {
        guard let box = xpcBox else {
            let message = "Cannot ping: no active worker XPC connection."
            stateMachine.setState(.failed(message))
            appendLog(message)
            return
        }

        let generation = stateMachine.currentGeneration
        do {
            let response = try await box.ping()
            guard stateMachine.markRunning(
                generation: generation,
                runtimeVersion: response.version,
                workerPID: response.pid,
                availableMemoryBytes: response.availableMemoryBytes
            ) else {
                return
            }
            appendLog(
                "Ping OK — PID: \(response.pid), availableRAM: \(response.availableMemoryBytes) B, version: \(response.version)"
            )
        } catch {
            let message = "Ping failed: \(error.localizedDescription)"
            guard stateMachine.markFailed(generation: generation, message: message) else {
                return
            }
            appendLog(message)
        }
    }

    /// Starts the worker's in-process HTTP + WebSocket (`/hmr`) loopback server.
    public func startDevServer(rootPath: String, port: UInt16 = 0, allowLAN: Bool = false) async {
        guard let box = xpcBox else {
            let message = "Cannot start dev server: worker is not spawned."
            appendLog(message)
            stateMachine.setState(.failed(message))
            return
        }

        let generation = stateMachine.currentGeneration
        self.allowLAN = allowLAN
        let hostAddress = allowLAN ? "0.0.0.0" : "127.0.0.1"
        appendLog("Starting loopback dev server on \(hostAddress):\(port) (root: \(rootPath.isEmpty ? "<built-in>" : rootPath))…")

        do {
            let result = try await box.startLoopbackServer(port: port, rootPath: rootPath, allowLAN: allowLAN)
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            if result.success {
                boundServerPort = result.boundPort
                appendLog("Loopback dev server listening on http://127.0.0.1:\(result.boundPort)")
            } else {
                boundServerPort = nil
                let errorDetail = result.errorMessage ?? "Unknown dev server startup error"
                appendLog("Dev server failed to start: \(errorDetail)")
            }
        } catch {
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            boundServerPort = nil
            appendLog("XPC startLoopbackServer error: \(error.localizedDescription)")
        }
    }

    /// Stops any active loopback dev server inside the worker.
    public func stopDevServer() async {
        guard let box = xpcBox else {
            boundServerPort = nil
            devServerStatus = nil
            appendLog("Stop server ignored: no active worker connection.")
            return
        }

        let generation = stateMachine.currentGeneration
        do {
            try await box.stopLoopbackServer()
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            boundServerPort = nil
            devServerStatus = nil
            appendLog("Loopback dev server stopped.")
        } catch {
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            appendLog("XPC stopLoopbackServer error: \(error.localizedDescription)")
        }
    }

    /// Starts the M8 Vite-compatible dev server with full `DevServerConfig` over XPC.
    @discardableResult
    public func startDevServer(config: DevServerConfig) async -> DevServerStatus? {
        guard let box = xpcBox else {
            let message = "Cannot start dev server: worker is not spawned."
            appendLog(message)
            stateMachine.setState(.failed(message))
            return nil
        }

        let generation = stateMachine.currentGeneration
        self.allowLAN = config.allowLAN
        let hostAddress = config.allowLAN ? "0.0.0.0" : "127.0.0.1"
        appendLog("Starting Vite-compatible dev server on \(hostAddress):\(config.port) (root: \(config.rootPath))…")

        do {
            let configData = try JSONEncoder().encode(config)
            let statusData = try await box.startDevServer(configJSON: configData)
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            if let status = applyDevServerStatusJSON(statusData) {
                if status.running {
                    appendLog("Dev server listening on \(status.urlString ?? "http://127.0.0.1:\(status.port)")")
                } else if let err = status.lastError {
                    appendLog("Dev server failed to start: \(err)")
                }
                return status
            }
            appendLog("Dev server returned invalid status payload.")
            return nil
        } catch {
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            boundServerPort = nil
            appendLog("XPC startDevServer error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Polls the live `DevServerStatus` from `BunRuntimeWorker` and synchronizes `boundServerPort`.
    @discardableResult
    public func refreshDevServerStatus() async -> DevServerStatus? {
        guard let box = xpcBox else {
            return nil
        }
        let generation = stateMachine.currentGeneration
        do {
            let data = try await box.getDevServerStatus()
            guard stateMachine.isActive(generation: generation), !data.isEmpty else {
                return nil
            }
            return applyDevServerStatusJSON(data, preserveLoopbackIfInactive: true)
        } catch {
            return nil
        }
    }

    /// Notifies the worker dev server watcher that files changed on disk and triggers HMR updates.
    @discardableResult
    public func notifyFilesChanged(paths: [String]) async -> Int32? {
        guard let box = xpcBox, !paths.isEmpty else {
            return nil
        }
        let generation = stateMachine.currentGeneration
        do {
            let count = try await box.notifyFilesChanged(paths: paths)
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            return count
        } catch {
            return nil
        }
    }

    /// Pauses or resumes the worker's APFS dev server file watcher (e.g., when backgrounded).
    public func setDevServerWatcherPaused(_ paused: Bool) {
        xpcBox?.setDevServerWatcherPaused(paused)
    }

    /// Executes a command inside the worker via `VibeArborRuntimeFFI`.
    public func runDiagnosticCommand(argv: [String], cwd: String, env: [String: String] = [:]) async -> (exitCode: Int32, stdout: String, stderr: String)? {
        guard let box = xpcBox else {
            let message = "Cannot run command \(argv.joined(separator: " ")): worker is not spawned."
            lastCommandOutput = message
            appendLog(message)
            return nil
        }

        let generation = stateMachine.currentGeneration
        appendLog("Running worker command: \(argv.joined(separator: " "))")
        do {
            let result = try await box.runCommand(argv: argv, cwd: cwd, env: env)
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            let formatted = [
                "exit_code=\(result.exitCode)",
                result.stdout.isEmpty ? nil : "stdout: \(result.stdout.trimmingCharacters(in: .newlines))",
                result.stderr.isEmpty ? nil : "stderr: \(result.stderr.trimmingCharacters(in: .newlines))",
            ]
            .compactMap { $0 }
            .joined(separator: " | ")

            lastCommandOutput = formatted
            appendLog("Command result: \(formatted)")
            // Polling fallback in case Simulator XPC misses a dev server status callback.
            _ = await refreshDevServerStatus()
            return result
        } catch {
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            let message = "XPC runCommand error: \(error.localizedDescription)"
            lastCommandOutput = message
            appendLog(message)
            return nil
        }
    }

    /// Executes a command with streaming stdout/stderr chunks routed via `BunWorkerClientXPCProtocol`.
    public func runCommandWithStreaming(
        commandID: String = UUID().uuidString,
        argv: [String],
        cwd: String,
        env: [String: String] = [:],
        onOutput: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> (exitCode: Int32, stdout: String, stderr: String)? {
        guard let box = xpcBox else {
            let message = "Cannot run command \(argv.joined(separator: " ")): worker is not spawned."
            lastCommandOutput = message
            appendLog(message)
            return nil
        }

        let generation = stateMachine.currentGeneration
        if let onOutput {
            outputHandlers[commandID] = onOutput
        }
        defer {
            outputHandlers.removeValue(forKey: commandID)
        }

        appendLog("Running streaming worker command [\(commandID)]: \(argv.joined(separator: " "))")
        do {
            let result = try await box.runCommandWithID(
                commandID: commandID,
                argv: argv,
                cwd: cwd,
                env: env
            )
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            let formatted = [
                "exit_code=\(result.exitCode)",
                result.stdout.isEmpty ? nil : "stdout: \(result.stdout.trimmingCharacters(in: .newlines))",
                result.stderr.isEmpty ? nil : "stderr: \(result.stderr.trimmingCharacters(in: .newlines))",
            ]
            .compactMap { $0 }
            .joined(separator: " | ")

            lastCommandOutput = formatted
            appendLog("Command [\(commandID)] result: \(formatted)")
            // Polling fallback in case Simulator XPC misses a dev server status callback.
            _ = await refreshDevServerStatus()
            return result
        } catch {
            guard stateMachine.isActive(generation: generation) else {
                return nil
            }
            let message = "XPC runCommandWithID error: \(error.localizedDescription)"
            lastCommandOutput = message
            appendLog(message)
            return nil
        }
    }

    /// Requests cancellation of an in-flight command started via `runCommandWithStreaming`.
    public func cancelCommand(commandID: String) {
        xpcBox?.cancelCommand(commandID: commandID)
        appendLog("Requested cancellation for worker command [\(commandID)].")
    }

    /// Fire-and-forget convenience overload preserving existing call sites.
    public func runDiagnosticCommand(argv: [String], cwd: String) async {
        _ = await runDiagnosticCommand(argv: argv, cwd: cwd, env: [:])
    }

#if DEBUG
    /// Instructs the worker to call `Darwin.exit(code)` to prove host process survival and interruption detection.
    public func triggerExitIsolationTest(code: Int32 = 1) {
        guard let box = xpcBox else {
            appendLog("Cannot trigger exit(\(code)) test: no active worker connection.")
            return
        }

        stateMachine.markAwaitingIntentionalExit()
        appendLog("Triggering intentional worker Darwin.exit(\(code)) isolation test…")
        box.triggerIntentionalExit(code: code)
    }
#endif

    /// Tears down any previous worker and spawns a fresh `BunRuntimeWorker` process.
    public func respawnWorker() async {
        appendLog("Respawning worker…")
        if let inFlight = activeSpawnTask {
            inFlight.cancel()
            await inFlight.value
        }
        await tearDownActiveWorkerAsync(reason: "Respawn requested", clearLogs: false)
        await spawnWorker()
    }

    /// Invalidates the active XPC connection and `AppExtensionProcess`.
    public func invalidate() {
        activeSpawnTask?.cancel()
        activeSpawnTask = nil
        tearDownActiveWorker(reason: "Manual invalidation", clearLogs: false)
        stateMachine.setState(.idle)
        appendLog("Worker host invalidated.")
    }

    /// Clears the accumulated diagnostic event log.
    public func clearLogs() {
        eventLogs.removeAll()
    }

    private func handleEmittedOutput(generation: UInt64, commandID: String, stream: String, chunk: String) {
        guard stateMachine.isActive(generation: generation) else {
            return
        }
        outputHandlers[commandID]?(stream, chunk)
    }

    private func handleDevServerUpdate(generation: UInt64, statusJSON: Data) {
        guard stateMachine.isActive(generation: generation) else {
            return
        }
        _ = applyDevServerStatusJSON(statusJSON)
    }

    @discardableResult
    private func applyDevServerStatusJSON(
        _ data: Data,
        preserveLoopbackIfInactive: Bool = false
    ) -> DevServerStatus? {
        guard let status = try? JSONDecoder().decode(DevServerStatus.self, from: data) else {
            return nil
        }
        let previousRunning = devServerStatus?.running ?? false
        devServerStatus = status
        if status.running && status.port > 0 {
            allowLAN = status.allowLAN
            boundServerPort = status.port
        } else if !preserveLoopbackIfInactive || previousRunning {
            boundServerPort = nil
        }
        return status
    }

    private func handleWorkerTermination(generation: UInt64, source: String) {
        guard let outcome = stateMachine.markTerminated(generation: generation, source: source) else {
            return
        }

        boundServerPort = nil
        devServerStatus = nil
        outputHandlers.removeAll()
        xpcBox?.invalidate()
        xpcBox = nil
        activeProcessBox?.invalidate()
        activeProcessBox = nil
        if let slotID = outcome.releasedSlotID {
            Task { [memoryGovernor] in
                await memoryGovernor.releaseSlot(for: slotID)
            }
        }
        appendLog(outcome.message)
    }

    private func tearDownActiveWorker(reason: String, clearLogs: Bool) {
        if let slotID = tearDownActiveWorkerReturningSlot(reason: reason, clearLogs: clearLogs) {
            Task { [memoryGovernor] in
                await memoryGovernor.releaseSlot(for: slotID)
            }
        }
    }

    private func tearDownActiveWorkerAsync(reason: String, clearLogs: Bool) async {
        if let slotID = tearDownActiveWorkerReturningSlot(reason: reason, clearLogs: clearLogs) {
            await memoryGovernor.releaseSlot(for: slotID)
        }
    }

    private func tearDownActiveWorkerReturningSlot(reason: String, clearLogs: Bool) -> String? {
        let slotToRelease = stateMachine.beginTeardown()
        boundServerPort = nil
        devServerStatus = nil
        outputHandlers.removeAll()

        if let box = xpcBox {
            box.invalidate()
            xpcBox = nil
        }
        if let processBox = activeProcessBox {
            processBox.invalidate()
            activeProcessBox = nil
        }
        if clearLogs {
            eventLogs.removeAll()
        }
        if !reason.isEmpty {
            appendLog("Worker teardown (\(reason)).")
        }
        return slotToRelease
    }

    private func releaseSlotIfMatching(_ slotID: String) async {
        stateMachine.clearSlotIfMatching(slotID)
        await memoryGovernor.releaseSlot(for: slotID)
    }

    private func appendLog(_ message: String) {
        let timestamp = logTimeFormatter.string(from: Date())
        eventLogs.append("[\(timestamp)] \(message)")
        if eventLogs.count > 250 {
            eventLogs.removeFirst(eventLogs.count - 250)
        }
    }

    private nonisolated static func launchProcessAndConnection(
        identity: AppExtensionIdentity,
        clientProxy: BunWorkerClientProxy,
        onInterruption: @escaping @Sendable () -> Void,
        onXPCInterruption: @escaping @Sendable () -> Void,
        onXPCInvalidation: @escaping @Sendable () -> Void
    ) async throws -> (processBox: ProcessBox, xpcBox: XPCConnectionBox) {
        let configuration = AppExtensionProcess.Configuration(
            appExtensionIdentity: identity,
            onInterruption: onInterruption
        )
        let process = try await AppExtensionProcess(configuration: configuration)
        let connection = try process.makeXPCConnection()
        connection.remoteObjectInterface = makeBunWorkerXPCInterface()
        connection.exportedInterface = makeBunWorkerClientXPCInterface()
        connection.exportedObject = clientProxy
        connection.interruptionHandler = onXPCInterruption
        connection.invalidationHandler = onXPCInvalidation
        connection.resume()
        return (ProcessBox(process: process), XPCConnectionBox(connection: connection, clientProxy: clientProxy))
    }
}

private final class BunWorkerClientProxy: NSObject, BunWorkerClientXPCProtocol, @unchecked Sendable {
    private let onEmitOutput: @Sendable (String, String, String) -> Void
    private let onUpdateDevServer: @Sendable (Data) -> Void

    init(
        onEmitOutput: @escaping @Sendable (String, String, String) -> Void,
        onUpdateDevServer: @escaping @Sendable (Data) -> Void
    ) {
        self.onEmitOutput = onEmitOutput
        self.onUpdateDevServer = onUpdateDevServer
    }

    func didEmitOutput(commandID: String, stream: String, chunk: String) {
        onEmitOutput(commandID, stream, chunk)
    }

    func didUpdateDevServer(statusJSON: Data) {
        onUpdateDevServer(statusJSON)
    }
}

private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: AppExtensionProcess?

    init(process: AppExtensionProcess) {
        self.process = process
    }

    func invalidate() {
        lock.lock()
        let proc = process
        process = nil
        lock.unlock()
        proc?.invalidate()
    }
}

// MARK: - Swift 6 XPC Async Bridge

private enum WorkerXPCError: LocalizedError {
    case invalidProxy
    case connectionInvalidated

    var errorDescription: String? {
        switch self {
        case .invalidProxy:
            return "Failed to acquire VABunWorkerXPCProtocol remote object proxy."
        case .connectionInvalidated:
            return "XPC connection was invalidated before completing the request."
        }
    }
}

private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

private final class XPCConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var clientProxy: BunWorkerClientProxy?

    init(connection: NSXPCConnection, clientProxy: BunWorkerClientProxy) {
        self.connection = connection
        self.clientProxy = clientProxy
    }

    func invalidate() {
        lock.lock()
        let conn = connection
        connection = nil
        clientProxy = nil
        lock.unlock()
        conn?.interruptionHandler = nil
        conn?.invalidationHandler = nil
        conn?.exportedObject = nil
        conn?.invalidate()
    }

    private func resolveProxy(
        errorHandler: @escaping @Sendable (Error) -> Void
    ) -> Result<BunWorkerXPCProtocol, WorkerXPCError> {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let conn else {
            return .failure(.connectionInvalidated)
        }
        guard let proxy = conn.remoteObjectProxyWithErrorHandler(errorHandler) as? BunWorkerXPCProtocol else {
            return .failure(.invalidProxy)
        }
        return .success(proxy)
    }

    func ping() async throws -> (version: String, availableMemoryBytes: UInt64, pid: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.ping { version, availableMemoryBytes, pid in
                    once.resume(returning: (version, availableMemoryBytes, pid))
                }
            }
        }
    }

    func startLoopbackServer(
        port: UInt16,
        rootPath: String,
        allowLAN: Bool
    ) async throws -> (success: Bool, boundPort: UInt16, errorMessage: String?) {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.startLoopbackServer(port: port, rootPath: rootPath, allowLAN: allowLAN) { success, boundPort, errorMessage in
                    once.resume(returning: (success, boundPort, errorMessage))
                }
            }
        }
    }

    func stopLoopbackServer() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceContinuation<Void>(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.stopLoopbackServer {
                    once.resume(returning: ())
                }
            }
        }
    }

    func runCommand(
        argv: [String],
        cwd: String,
        env: [String: String]
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.runCommand(argv: argv, cwd: cwd, env: env) { exitCode, stdout, stderr in
                    once.resume(returning: (exitCode, stdout, stderr))
                }
            }
        }
    }

    func runCommandWithID(
        commandID: String,
        argv: [String],
        cwd: String,
        env: [String: String]
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.runCommandWithID(commandID: commandID, argv: argv, cwd: cwd, env: env) { exitCode, stdout, stderr in
                    once.resume(returning: (exitCode, stdout, stderr))
                }
            }
        }
    }

    func cancelCommand(commandID: String) {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let proxy = conn?.remoteObjectProxy as? BunWorkerXPCProtocol else {
            return
        }
        proxy.cancelCommand(commandID: commandID)
    }

    func startDevServer(configJSON: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.startDevServer(configJSON: configJSON) { data in
                    once.resume(returning: data)
                }
            }
        }
    }

    func getDevServerStatus() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.getDevServerStatus { data in
                    once.resume(returning: data)
                }
            }
        }
    }

    func notifyFilesChanged(paths: [String]) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.notifyFilesChanged(paths: paths) { count in
                    once.resume(returning: count)
                }
            }
        }
    }

    func setDevServerWatcherPaused(_ paused: Bool) {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let proxy = conn?.remoteObjectProxy as? BunWorkerXPCProtocol else {
            return
        }
        proxy.setDevServerWatcherPaused(paused)
    }

#if DEBUG
    func triggerIntentionalExit(code: Int32) {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let proxy = conn?.remoteObjectProxy as? BunWorkerXPCProtocol else {
            return
        }
        proxy.triggerIntentionalExit(code: code)
    }
#endif
}
#endif
