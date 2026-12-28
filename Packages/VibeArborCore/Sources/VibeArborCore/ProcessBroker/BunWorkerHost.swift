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

    public enum WorkerState: Sendable, Equatable {
        case idle
        case discovering
        case noExtensionFound(String)
        case connecting
        case running(runtimeVersion: String, workerPID: Int32, availableMemoryBytes: UInt64)
        case terminated(exitDetected: Bool, message: String)
        case failed(String)
    }

    public let memoryGovernor: MemoryGovernor
    public private(set) var state: WorkerState = .idle
    public private(set) var discoveredBundleIDs: [String] = []
    public private(set) var boundServerPort: UInt16?
    public private(set) var allowLAN: Bool = false
    public private(set) var lastCommandOutput: String = ""
    public private(set) var eventLogs: [String] = []

    private var monitor: AppExtensionPoint.Monitor?
    private var selectedIdentity: AppExtensionIdentity?
    private var activeProcessBox: ProcessBox?
    private var xpcBox: XPCConnectionBox?
    private var activeSlotID: String?
    private var workerGeneration: UInt64 = 0
    private var terminatedGeneration: UInt64 = 0
    private var awaitingIntentionalExit = false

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
        state = .discovering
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
                    state = .idle
                }
            } else {
                selectedIdentity = nil
                let detail = "No BunRuntimeWorker extension found for \(Self.extensionPointIdentifier) " +
                    "(unapproved: \(snapshot.unapprovedCount), disabled: \(snapshot.disabledCount)). " +
                    "On Simulator or unsigned builds, ExtensionKit may not register embedded .appex extensions."
                state = .noExtensionFound(detail)
                appendLog(detail)
            }
        } catch {
            selectedIdentity = nil
            discoveredBundleIDs = []
            let message = "Extension discovery error: \(error.localizedDescription) [\(String(describing: error))]"
            state = .failed(message)
            appendLog(message)
        }
    }

    /// Launches `BunRuntimeWorker` out-of-process, connects via `NSXPCConnection`, and verifies via `ping()`.
    public func spawnWorker() async {
        if selectedIdentity == nil {
            await discoverWorkers()
        }

        guard let identity = selectedIdentity else {
            if case .idle = state {
                state = .noExtensionFound("No extension identity available to spawn.")
            }
            return
        }

        await tearDownActiveWorkerAsync(reason: "Replacing previous worker prior to spawn", clearLogs: false)
        state = .connecting
        awaitingIntentionalExit = false
        workerGeneration &+= 1
        let generation = workerGeneration
        let slotID = "\(identity.bundleIdentifier)#\(generation)"

        let acquired = await memoryGovernor.acquireSlot(for: slotID)
        guard generation == workerGeneration, terminatedGeneration != generation else {
            if acquired {
                await memoryGovernor.releaseSlot(for: slotID)
            }
            return
        }
        guard acquired else {
            let snapshot = await memoryGovernor.currentSnapshot()
            let message = "MemoryGovernor denied worker slot for \(identity.bundleIdentifier) " +
                "(limit: \(snapshot.recommendedMaxHeavyWorkers) for \(snapshot.tier.rawValue))."
            state = .failed(message)
            appendLog(message)
            return
        }
        activeSlotID = slotID

        appendLog("Spawning out-of-process worker \(identity.bundleIdentifier)…")

        do {
            let launched = try await Self.launchProcessAndConnection(
                identity: identity,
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

            guard generation == workerGeneration, terminatedGeneration != generation else {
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
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            tearDownActiveWorker(reason: "Spawn cleanup after error", clearLogs: false)
            let message = "Failed to spawn worker \(identity.bundleIdentifier): \(error.localizedDescription) [\(String(describing: error))]"
            state = .failed(message)
            appendLog(message)
        }
    }

    /// Queries the live worker's runtime version, Jetsam headroom, and PID over XPC.
    public func pingWorker() async {
        guard let box = xpcBox else {
            let message = "Cannot ping: no active worker XPC connection."
            state = .failed(message)
            appendLog(message)
            return
        }

        let generation = workerGeneration
        do {
            let response = try await box.ping()
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            state = .running(
                runtimeVersion: response.version,
                workerPID: response.pid,
                availableMemoryBytes: response.availableMemoryBytes
            )
            appendLog(
                "Ping OK — PID: \(response.pid), availableRAM: \(response.availableMemoryBytes) B, version: \(response.version)"
            )
        } catch {
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            let message = "Ping failed: \(error.localizedDescription)"
            state = .failed(message)
            appendLog(message)
        }
    }

    /// Starts the worker's in-process HTTP + WebSocket (`/hmr`) loopback server.
    public func startDevServer(rootPath: String, port: UInt16 = 0, allowLAN: Bool = false) async {
        guard let box = xpcBox else {
            let message = "Cannot start dev server: worker is not spawned."
            appendLog(message)
            state = .failed(message)
            return
        }

        let generation = workerGeneration
        self.allowLAN = allowLAN
        let hostAddress = allowLAN ? "0.0.0.0" : "127.0.0.1"
        appendLog("Starting loopback dev server on \(hostAddress):\(port) (root: \(rootPath.isEmpty ? "<built-in>" : rootPath))…")

        do {
            let result = try await box.startLoopbackServer(port: port, rootPath: rootPath, allowLAN: allowLAN)
            guard generation == workerGeneration, terminatedGeneration != generation else {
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
            guard generation == workerGeneration, terminatedGeneration != generation else {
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
            appendLog("Stop server ignored: no active worker connection.")
            return
        }

        let generation = workerGeneration
        do {
            try await box.stopLoopbackServer()
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            boundServerPort = nil
            appendLog("Loopback dev server stopped.")
        } catch {
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            appendLog("XPC stopLoopbackServer error: \(error.localizedDescription)")
        }
    }

    /// Executes a diagnostic command (e.g. `["--version"]`) inside the worker via `VibeArborRuntimeFFI`.
    public func runDiagnosticCommand(argv: [String], cwd: String) async {
        guard let box = xpcBox else {
            let message = "Cannot run command \(argv.joined(separator: " ")): worker is not spawned."
            lastCommandOutput = message
            appendLog(message)
            return
        }

        let generation = workerGeneration
        appendLog("Running worker command: \(argv.joined(separator: " "))")
        do {
            let result = try await box.runCommand(argv: argv, cwd: cwd, env: [:])
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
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
        } catch {
            guard generation == workerGeneration, terminatedGeneration != generation else {
                return
            }
            let message = "XPC runCommand error: \(error.localizedDescription)"
            lastCommandOutput = message
            appendLog(message)
        }
    }

    /// Instructs the worker to call `Darwin.exit(code)` to prove host process survival and interruption detection.
    public func triggerExitIsolationTest(code: Int32 = 1) {
        guard let box = xpcBox else {
            appendLog("Cannot trigger exit(\(code)) test: no active worker connection.")
            return
        }

        awaitingIntentionalExit = true
        appendLog("Triggering intentional worker Darwin.exit(\(code)) isolation test…")
        box.triggerIntentionalExit(code: code)
    }

    /// Tears down any previous worker and spawns a fresh `BunRuntimeWorker` process.
    public func respawnWorker() async {
        appendLog("Respawning worker…")
        await tearDownActiveWorkerAsync(reason: "Respawn requested", clearLogs: false)
        await spawnWorker()
    }

    /// Invalidates the active XPC connection and `AppExtensionProcess`.
    public func invalidate() {
        tearDownActiveWorker(reason: "Manual invalidation", clearLogs: false)
        state = .idle
        appendLog("Worker host invalidated.")
    }

    /// Clears the accumulated diagnostic event log.
    public func clearLogs() {
        eventLogs.removeAll()
    }

    private func handleWorkerTermination(generation: UInt64, source: String) {
        guard generation == workerGeneration, terminatedGeneration != generation else {
            return
        }
        terminatedGeneration = generation

        let wasIntentionalExit = awaitingIntentionalExit
        awaitingIntentionalExit = false
        boundServerPort = nil

        xpcBox?.invalidate()
        xpcBox = nil
        activeProcessBox?.invalidate()
        activeProcessBox = nil
        if let slotID = activeSlotID {
            activeSlotID = nil
            Task { [memoryGovernor] in
                await memoryGovernor.releaseSlot(for: slotID)
            }
        }

        let message = wasIntentionalExit
            ? "Isolated worker exit detected via \(source); host app survived intact."
            : "Worker process interrupted unexpectedly via \(source)."
        state = .terminated(exitDetected: true, message: message)
        appendLog(message)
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
        workerGeneration &+= 1
        terminatedGeneration = workerGeneration
        awaitingIntentionalExit = false
        boundServerPort = nil

        if let box = xpcBox {
            box.invalidate()
            xpcBox = nil
        }
        if let processBox = activeProcessBox {
            processBox.invalidate()
            activeProcessBox = nil
        }
        let slotToRelease = activeSlotID
        activeSlotID = nil

        if clearLogs {
            eventLogs.removeAll()
        }
        if !reason.isEmpty {
            appendLog("Worker teardown (\(reason)).")
        }
        return slotToRelease
    }

    private func releaseSlotIfMatching(_ slotID: String) async {
        if activeSlotID == slotID {
            activeSlotID = nil
        }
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
        connection.interruptionHandler = onXPCInterruption
        connection.invalidationHandler = onXPCInvalidation
        connection.resume()
        return (ProcessBox(process: process), XPCConnectionBox(connection: connection))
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

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    func invalidate() {
        lock.lock()
        let conn = connection
        connection = nil
        lock.unlock()
        conn?.interruptionHandler = nil
        conn?.invalidationHandler = nil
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

    func triggerIntentionalExit(code: Int32) {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let proxy = conn?.remoteObjectProxy as? BunWorkerXPCProtocol else {
            return
        }
        proxy.triggerIntentionalExit(code: code)
    }
}
#endif
