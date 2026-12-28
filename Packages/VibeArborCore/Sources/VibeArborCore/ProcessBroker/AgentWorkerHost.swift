#if os(iOS)
import ExtensionFoundation
import Foundation
import Observation
import VibeArborContracts

/// Manages discovery, lifecycle, XPC communication, and crash isolation for `AgentRuntimeWorker` (`omp acp`).
@MainActor
@Observable
public final class AgentWorkerHost {
    public static let extensionPointIdentifier: StaticString = "app.vibearbor.ios.agent-worker"
    public static let expectedWorkerBundleIdentifier = "app.vibearbor.ios.agent-worker"

    public typealias WorkerState = WorkerLifecycleState

    public let memoryGovernor: MemoryGovernor
    public var state: WorkerState { stateMachine.state }
    public private(set) var discoveredBundleIDs: [String] = []
    public private(set) var lastCommandOutput: String = ""
    public private(set) var eventLogs: [String] = []

    private var stateMachine = WorkerLifecycleStateMachine()
    private var monitor: AppExtensionPoint.Monitor?
    private var selectedIdentity: AppExtensionIdentity?
    private var activeProcessBox: AgentProcessBox?
    private var xpcBox: AgentXPCConnectionBox?
    private var activeSpawnTask: Task<Void, Never>?

    private let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    public init(memoryGovernor: MemoryGovernor = MemoryGovernor()) {
        self.memoryGovernor = memoryGovernor
    }

    /// Discovers `app.vibearbor.ios.agent-worker` extensions via `AppExtensionPoint.Monitor`.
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
                appendLog("Discovered Agent worker(s): \(discoveredBundleIDs.joined(separator: ", "))")
                if case .discovering = state {
                    stateMachine.setState(.idle)
                }
            } else {
                selectedIdentity = nil
                let detail = "No AgentRuntimeWorker extension found for \(Self.extensionPointIdentifier) " +
                    "(unapproved: \(snapshot.unapprovedCount), disabled: \(snapshot.disabledCount))."
                stateMachine.setState(.noExtensionFound(detail))
                appendLog(detail)
            }
        } catch {
            selectedIdentity = nil
            discoveredBundleIDs = []
            let message = "Agent extension discovery error: \(error.localizedDescription)"
            stateMachine.setState(.failed(message))
            appendLog(message)
        }
    }

    /// Ensures `AgentRuntimeWorker` is running without tearing down an active worker.
    public func ensureWorkerRunning() async {
        if case .running = state, xpcBox != nil {
            return
        }
        await spawnWorker()
    }

    /// Launches `AgentRuntimeWorker` out-of-process, connects via `NSXPCConnection`, and verifies via `ping()`.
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
                stateMachine.setState(.noExtensionFound("No Agent extension identity available to spawn."))
            }
            return
        }

        await tearDownActiveWorkerAsync(reason: "Replacing previous Agent worker prior to spawn", clearLogs: false)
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
            let message = "MemoryGovernor denied slot for \(identity.bundleIdentifier) " +
                "(limit: \(snapshot.recommendedMaxHeavyWorkers) for \(snapshot.tier.rawValue))."
            _ = stateMachine.markFailed(generation: generation, message: message)
            appendLog(message)
            return
        }
        _ = stateMachine.attachSlot(slotID, for: generation)

        appendLog("Spawning out-of-process Agent worker \(identity.bundleIdentifier)…")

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

            guard stateMachine.isActive(generation: generation) else {
                launched.xpcBox.invalidate()
                launched.processBox.invalidate()
                await releaseSlotIfMatching(slotID)
                return
            }

            self.activeProcessBox = launched.processBox
            self.xpcBox = launched.xpcBox
            appendLog("Agent worker XPC connection resumed. Sending initial ping…")
            await pingWorker()
        } catch {
            await releaseSlotIfMatching(slotID)
            guard stateMachine.isActive(generation: generation) else {
                return
            }
            tearDownActiveWorker(reason: "Agent worker spawn cleanup after error", clearLogs: false)
            let message = "Failed to spawn Agent worker \(identity.bundleIdentifier): \(error.localizedDescription)"
            stateMachine.setState(.failed(message))
            appendLog(message)
        }
    }

    /// Queries the live Agent worker's version, Jetsam headroom, and PID over XPC.
    public func pingWorker() async {
        guard let box = xpcBox else {
            let message = "Cannot ping Agent worker: no active XPC connection."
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
                "Agent ping OK — PID: \(response.pid), availableRAM: \(response.availableMemoryBytes) B, version: \(response.version)"
            )
        } catch {
            let message = "Agent ping failed: \(error.localizedDescription)"
            guard stateMachine.markFailed(generation: generation, message: message) else {
                return
            }
            appendLog(message)
        }
    }

    public func startSession(
        sessionID: String,
        worktreePath: String,
        mode: AgentInteractionMode,
        providerConfigJSON: String,
        apiKey: String
    ) async throws -> (success: Bool, errorMessage: String?) {
        await ensureWorkerRunning()
        guard let box = xpcBox else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        let generation = stateMachine.currentGeneration
        let result = try await box.startSession(
            sessionID: sessionID,
            worktreePath: worktreePath,
            mode: mode.rawValue,
            providerConfigJSON: providerConfigJSON,
            apiKey: apiKey
        )
        guard stateMachine.isActive(generation: generation) else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        return result
    }

    public func sendACPFrame(sessionID: String, frameJSON: String) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        await ensureWorkerRunning()
        guard let box = xpcBox else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        let generation = stateMachine.currentGeneration
        let result = try await box.sendACPFrame(sessionID: sessionID, frameJSON: frameJSON)
        guard stateMachine.isActive(generation: generation) else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        return result
    }

    public func hashLineReadFile(
        worktreePath: String,
        relativePath: String
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        await ensureWorkerRunning()
        guard let box = xpcBox else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        let generation = stateMachine.currentGeneration
        let result = try await box.hashLineReadFile(worktreePath: worktreePath, relativePath: relativePath)
        guard stateMachine.isActive(generation: generation) else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        lastCommandOutput = "read exit=\(result.exitCode)\n\(result.stdout)\(result.stderr)"
        return result
    }

    public func hashLineApplyEdit(
        worktreePath: String,
        relativePath: String,
        editsJSON: String
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        await ensureWorkerRunning()
        guard let box = xpcBox else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        let generation = stateMachine.currentGeneration
        let result = try await box.hashLineApplyEdit(
            worktreePath: worktreePath,
            relativePath: relativePath,
            editsJSON: editsJSON
        )
        guard stateMachine.isActive(generation: generation) else {
            throw AgentWorkerXPCError.connectionInvalidated
        }
        lastCommandOutput = "edit exit=\(result.exitCode)\n\(result.stdout)\(result.stderr)"
        return result
    }

    public func cancelSession(sessionID: String) async {
        guard let box = xpcBox else { return }
        let generation = stateMachine.currentGeneration
        try? await box.cancelSession(sessionID: sessionID)
        guard stateMachine.isActive(generation: generation) else { return }
        appendLog("Cancelled agent session \(sessionID).")
    }

    public func respawnWorker() async {
        appendLog("Respawning Agent worker…")
        if let inFlight = activeSpawnTask {
            inFlight.cancel()
            await inFlight.value
        }
        await tearDownActiveWorkerAsync(reason: "Agent worker respawn requested", clearLogs: false)
        await spawnWorker()
    }

    public func invalidate() {
        activeSpawnTask?.cancel()
        activeSpawnTask = nil
        tearDownActiveWorker(reason: "Manual invalidation", clearLogs: false)
        stateMachine.setState(.idle)
        appendLog("Agent worker host invalidated.")
    }

    private func handleWorkerTermination(generation: UInt64, source: String) {
        guard let outcome = stateMachine.markTerminated(generation: generation, source: source) else {
            return
        }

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
            appendLog("Agent worker teardown (\(reason)).")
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
        onInterruption: @escaping @Sendable () -> Void,
        onXPCInterruption: @escaping @Sendable () -> Void,
        onXPCInvalidation: @escaping @Sendable () -> Void
    ) async throws -> (processBox: AgentProcessBox, xpcBox: AgentXPCConnectionBox) {
        let configuration = AppExtensionProcess.Configuration(
            appExtensionIdentity: identity,
            onInterruption: onInterruption
        )
        let process = try await AppExtensionProcess(configuration: configuration)
        let connection = try process.makeXPCConnection()
        connection.remoteObjectInterface = makeAgentWorkerXPCInterface()
        connection.interruptionHandler = onXPCInterruption
        connection.invalidationHandler = onXPCInvalidation
        connection.resume()
        return (AgentProcessBox(process: process), AgentXPCConnectionBox(connection: connection))
    }
}

private final class AgentProcessBox: @unchecked Sendable {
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

private enum AgentWorkerXPCError: LocalizedError {
    case invalidProxy
    case connectionInvalidated

    var errorDescription: String? {
        switch self {
        case .invalidProxy:
            return "Failed to acquire VAAgentWorkerXPCProtocol remote object proxy."
        case .connectionInvalidated:
            return "Agent worker XPC connection was invalidated before completing the request."
        }
    }
}

private final class AgentOnceContinuation<T: Sendable>: @unchecked Sendable {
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

private final class AgentXPCConnectionBox: @unchecked Sendable {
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
    ) -> Result<AgentWorkerXPCProtocol, AgentWorkerXPCError> {
        lock.lock()
        let conn = connection
        lock.unlock()
        guard let conn else {
            return .failure(.connectionInvalidated)
        }
        guard let proxy = conn.remoteObjectProxyWithErrorHandler(errorHandler) as? AgentWorkerXPCProtocol else {
            return .failure(.invalidProxy)
        }
        return .success(proxy)
    }

    func ping() async throws -> (version: String, availableMemoryBytes: UInt64, pid: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            let once = AgentOnceContinuation(continuation)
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

    func startSession(
        sessionID: String,
        worktreePath: String,
        mode: String,
        providerConfigJSON: String,
        apiKey: String
    ) async throws -> (success: Bool, errorMessage: String?) {
        try await withCheckedThrowingContinuation { continuation in
            let once = AgentOnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.startSession(
                    sessionID: sessionID,
                    worktreePath: worktreePath,
                    mode: mode,
                    providerConfigJSON: providerConfigJSON,
                    apiKey: apiKey
                ) { success, errorMessage in
                    once.resume(returning: (success, errorMessage))
                }
            }
        }
    }

    func sendACPFrame(sessionID: String, frameJSON: String) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let once = AgentOnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.sendACPFrame(sessionID: sessionID, frameJSON: frameJSON) { code, stdout, stderr in
                    once.resume(returning: (code, stdout, stderr))
                }
            }
        }
    }

    func hashLineReadFile(worktreePath: String, relativePath: String) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let once = AgentOnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.hashLineReadFile(worktreePath: worktreePath, relativePath: relativePath) { code, stdout, stderr in
                    once.resume(returning: (code, stdout, stderr))
                }
            }
        }
    }

    func hashLineApplyEdit(
        worktreePath: String,
        relativePath: String,
        editsJSON: String
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let once = AgentOnceContinuation(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.hashLineApplyEdit(
                    worktreePath: worktreePath,
                    relativePath: relativePath,
                    editsJSON: editsJSON
                ) { code, stdout, stderr in
                    once.resume(returning: (code, stdout, stderr))
                }
            }
        }
    }

    func cancelSession(sessionID: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = AgentOnceContinuation<Void>(continuation)
            switch resolveProxy(errorHandler: { error in
                once.resume(throwing: error)
            }) {
            case let .failure(error):
                once.resume(throwing: error)
            case let .success(proxy):
                proxy.cancelSession(sessionID: sessionID) {
                    once.resume(returning: ())
                }
            }
        }
    }
}
#endif
