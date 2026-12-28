import Darwin
import ExtensionFoundation
import Foundation
import os
import VibeArborContracts
import VibeArborCore
import VibeArborRuntimeFFI

@main
struct BunRuntimeWorkerExtension: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "app.vibearbor.ios", name: "bun-worker")
    }

    private let service = BunWorkerXPCService()

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { [service] connection in
            connection.exportedInterface = makeBunWorkerXPCInterface()
            connection.exportedObject = service
            connection.remoteObjectInterface = makeBunWorkerClientXPCInterface()
            service.attachConnection(connection)
            connection.interruptionHandler = { [weak service, weak connection] in
                service?.detachConnection(connection)
            }
            connection.invalidationHandler = { [weak service, weak connection] in
                service?.detachConnection(connection)
            }
            connection.resume()
            return true
        }
    }
}

/// Out-of-process XPC service bridging `VABunWorkerXPCProtocol` calls to `VibeArborJSRuntime` and `VibeArborRuntimeFFI`.
final class BunWorkerXPCService: NSObject, BunWorkerXPCProtocol, @unchecked Sendable {
    private let ffiAdapter: RustRuntimeFFIAdapter
    private let jsRuntime: VibeArborJSRuntime

    private let serverLock = NSLock()
    private var devServerStatus = DevServerStatus(running: false)
    private var devServerWatcherPaused = false

    private let connectionLock = NSLock()
    private weak var activeConnection: NSXPCConnection?

    private let commandLock = NSLock()
    private var activeCommands: [String: ActiveCommandEntry] = [:]
    private let commandQueue = DispatchQueue(
        label: "app.vibearbor.ios.bun-worker.commands",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let memoryPressureSource: DispatchSourceMemoryPressure

    override init() {
        let adapter = RustRuntimeFFIAdapter()
        self.ffiAdapter = adapter
        self.jsRuntime = VibeArborJSRuntime(
            moduleCompiler: adapter,
            archiveExtractor: adapter
        )
        self.memoryPressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        super.init()

        memoryPressureSource.setEventHandler {
            RustRuntimeFFIAdapter.evictCaches()
        }
        memoryPressureSource.resume()
    }

    deinit {
        memoryPressureSource.cancel()
    }

    func attachConnection(_ connection: NSXPCConnection) {
        connectionLock.withLock {
            activeConnection = connection
        }
    }

    func detachConnection(_ connection: NSXPCConnection?) {
        connectionLock.withLock {
            if connection == nil || activeConnection === connection {
                activeConnection = nil
            }
        }
    }

    // MARK: - BunWorkerXPCProtocol

    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void) {
        let version = VibeArborJSRuntime.runtimeVersion
        let availableMemory = UInt64(os_proc_available_memory())
        let pid = getpid()
        reply(version, availableMemory, pid)
    }

    func startLoopbackServer(
        port: UInt16,
        rootPath: String,
        allowLAN: Bool,
        reply: @escaping @Sendable (Bool, UInt16, String?) -> Void
    ) {
        let outcome = startHTTPServerLocked(port: port, rootPath: rootPath, allowLAN: allowLAN)
        emitDevServerUpdate(outcome.status)

        if outcome.statusCode == 0 {
            reply(true, outcome.boundPort, nil)
        } else {
            reply(false, outcome.boundPort, outcome.status.lastError)
        }
    }

    func stopLoopbackServer(reply: @escaping @Sendable () -> Void) {
        let stoppedStatus: DevServerStatus = serverLock.withLock {
            vibearbor_runtime_stop_http_server()
            let updated = DevServerStatus(
                running: false,
                port: 0,
                allowLAN: false,
                rootPath: devServerStatus.rootPath,
                updatedAtMs: Self.nowMs()
            )
            devServerStatus = updated
            return updated
        }
        emitDevServerUpdate(stoppedStatus)
        reply()
    }

    func runCommand(
        argv: [String],
        cwd: String,
        env: [String: String],
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        commandQueue.async { [jsRuntime] in
            Task.detached(priority: .userInitiated) {
                let result = await jsRuntime.executeAsync(argv: argv, cwd: cwd, env: env)
                reply(result.exitCode, result.stdout, result.stderr)
            }
        }
    }

    func runCommandWithID(
        commandID: String,
        argv: [String],
        cwd: String,
        env: [String: String],
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        let token = UUID()
        let onceReply = OnceCommandReply(reply)

        let supersededEntry: ActiveCommandEntry? = commandLock.withLock {
            let previous = activeCommands[commandID]
            activeCommands[commandID] = ActiveCommandEntry(
                token: token,
                task: nil,
                cancelled: false,
                replyOnce: onceReply
            )
            return previous
        }

        if let supersededEntry {
            supersededEntry.task?.cancel()
            emitOutput(commandID: commandID, stream: "stderr", chunk: "Command superseded.\n")
            supersededEntry.replyOnce.complete(exitCode: 130, stdout: "", stderr: "Command superseded.\n")
        }

        commandQueue.async { [weak self, jsRuntime] in
            guard let self else { return }

            let cancelledBeforeStart: ActiveCommandEntry? = self.commandLock.withLock {
                guard var entry = self.activeCommands[commandID], entry.token == token else {
                    // Command was already cancelled (`activeCommands[commandID] == nil`) or superseded (different token).
                    return nil
                }
                if entry.cancelled {
                    self.activeCommands.removeValue(forKey: commandID)
                    return entry
                }

                let task = Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self,
                          !Task.isCancelled,
                          !self.isCommandCancelled(commandID: commandID, token: token)
                    else {
                        self?.finishCommand(
                            commandID: commandID,
                            token: token,
                            exitCode: 130,
                            stdout: "",
                            stderr: "Command cancelled.\n",
                            wasCancelled: true
                        )
                        return
                    }

                    guard !Task.isCancelled else {
                        self.finishCommand(
                            commandID: commandID,
                            token: token,
                            exitCode: 130,
                            stdout: "",
                            stderr: "Command cancelled.\n",
                            wasCancelled: true
                        )
                        return
                    }

                    let result = await jsRuntime.executeAsync(argv: argv, cwd: cwd, env: env)
                    let cancelled = Task.isCancelled || self.isCommandCancelled(commandID: commandID, token: token)

                    if cancelled {
                        self.finishCommand(
                            commandID: commandID,
                            token: token,
                            exitCode: 130,
                            stdout: "",
                            stderr: "Command cancelled.\n",
                            wasCancelled: true
                        )
                        return
                    }

                    self.finishCommand(
                        commandID: commandID,
                        token: token,
                        exitCode: result.exitCode,
                        stdout: result.stdout,
                        stderr: result.stderr,
                        wasCancelled: false
                    )
                }

                entry.task = task
                self.activeCommands[commandID] = entry
                return nil
            }

            if let cancelledBeforeStart {
                cancelledBeforeStart.task?.cancel()
                cancelledBeforeStart.replyOnce.complete(
                    exitCode: 130,
                    stdout: "",
                    stderr: "Command cancelled.\n"
                )
            }
        }
    }

    func cancelCommand(commandID: String) {
        let entry: ActiveCommandEntry? = commandLock.withLock {
            guard var existing = activeCommands[commandID] else {
                return nil
            }
            existing.cancelled = true
            activeCommands.removeValue(forKey: commandID)
            return existing
        }

        guard let entry else { return }
        entry.task?.cancel()
        emitOutput(commandID: commandID, stream: "stderr", chunk: "Command cancelled.\n")
        entry.replyOnce.complete(exitCode: 130, stdout: "", stderr: "Command cancelled.\n")
    }

    func startDevServer(configJSON: Data, reply: @escaping @Sendable (Data) -> Void) {
        let config: DevServerConfig
        do {
            config = try JSONDecoder().decode(DevServerConfig.self, from: configJSON)
        } catch {
            let errStatus = DevServerStatus(
                running: false,
                lastError: "Invalid DevServerConfig JSON: \(error.localizedDescription)",
                updatedAtMs: Self.nowMs()
            )
            serverLock.withLock {
                devServerStatus = errStatus
            }
            let data = Self.encodeStatus(errStatus)
            emitDevServerUpdate(errStatus)
            reply(data)
            return
        }

        let outcome = startHTTPServerLocked(
            port: config.port,
            rootPath: config.rootPath,
            allowLAN: config.allowLAN
        )
        let data = Self.encodeStatus(outcome.status)
        emitDevServerUpdate(outcome.status)
        reply(data)
    }

    func getDevServerStatus(reply: @escaping @Sendable (Data) -> Void) {
        let status = serverLock.withLock { devServerStatus }
        reply(Self.encodeStatus(status))
    }

    func notifyFilesChanged(paths: [String], reply: @escaping @Sendable (Int32) -> Void) {
        _ = paths
        // Placeholder until M8.3 wires DevServerCoordinator HMR broadcast.
        reply(0)
    }

    func setDevServerWatcherPaused(_ paused: Bool) {
        serverLock.withLock {
            devServerWatcherPaused = paused
        }
    }

#if DEBUG
    func triggerIntentionalExit(code: Int32) {
        Darwin.exit(code)
    }
#endif

    // MARK: - Private Helpers

    private func startHTTPServerLocked(
        port: UInt16,
        rootPath: String,
        allowLAN: Bool
    ) -> (statusCode: Int32, boundPort: UInt16, status: DevServerStatus) {
        serverLock.withLock {
            var boundPort: UInt16 = 0
            let rc: Int32 = rootPath.withCString { rootPtr in
                vibearbor_runtime_start_http_server(
                    port,
                    rootPtr,
                    allowLAN ? 1 : 0,
                    &boundPort
                )
            }
            let nextStatus: DevServerStatus
            if rc == 0 {
                nextStatus = DevServerStatus(
                    running: true,
                    port: boundPort,
                    allowLAN: allowLAN,
                    rootPath: rootPath,
                    urlString: "http://127.0.0.1:\(boundPort)",
                    lanURLString: allowLAN ? "http://0.0.0.0:\(boundPort)" : nil,
                    lastError: nil,
                    hmrClientCount: 0,
                    updatedAtMs: Self.nowMs()
                )
            } else {
                nextStatus = DevServerStatus(
                    running: false,
                    port: 0,
                    allowLAN: allowLAN,
                    rootPath: rootPath,
                    urlString: nil,
                    lanURLString: nil,
                    lastError: "vibearbor_runtime_start_http_server failed with code \(rc)",
                    hmrClientCount: 0,
                    updatedAtMs: Self.nowMs()
                )
            }
            devServerStatus = nextStatus
            return (rc, boundPort, nextStatus)
        }
    }

    private func isCommandCancelled(commandID: String, token: UUID) -> Bool {
        commandLock.withLock {
            guard let entry = activeCommands[commandID], entry.token == token else {
                return true
            }
            return entry.cancelled
        }
    }

    private func finishCommand(
        commandID: String,
        token: UUID,
        exitCode: Int32,
        stdout: String,
        stderr: String,
        wasCancelled: Bool
    ) {
        let replyOnce: OnceCommandReply? = commandLock.withLock {
            guard let entry = activeCommands[commandID], entry.token == token else {
                return nil
            }
            activeCommands.removeValue(forKey: commandID)
            return entry.replyOnce
        }

        guard let replyOnce else { return }

        if wasCancelled {
            emitOutput(commandID: commandID, stream: "stderr", chunk: stderr)
        } else {
            if !stdout.isEmpty {
                emitOutput(commandID: commandID, stream: "stdout", chunk: stdout)
            }
            if !stderr.isEmpty {
                emitOutput(commandID: commandID, stream: "stderr", chunk: stderr)
            }
        }
        replyOnce.complete(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    private func clientProxy() -> BunWorkerClientXPCProtocol? {
        let conn = connectionLock.withLock { activeConnection }
        return conn?.remoteObjectProxyWithErrorHandler { _ in } as? BunWorkerClientXPCProtocol
    }

    private func emitOutput(commandID: String, stream: String, chunk: String) {
        guard !chunk.isEmpty else { return }
        clientProxy()?.didEmitOutput(commandID: commandID, stream: stream, chunk: chunk)
    }

    private func emitDevServerUpdate(_ status: DevServerStatus) {
        let data = Self.encodeStatus(status)
        guard !data.isEmpty else { return }
        clientProxy()?.didUpdateDevServer(statusJSON: data)
    }

    private static func encodeStatus(_ status: DevServerStatus) -> Data {
        (try? JSONEncoder().encode(status)) ?? Data()
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

private struct ActiveCommandEntry: Sendable {
    let token: UUID
    var task: Task<Void, Never>?
    var cancelled: Bool
    let replyOnce: OnceCommandReply
}

private final class OnceCommandReply: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (@Sendable (Int32, String, String) -> Void)?

    init(_ reply: @escaping @Sendable (Int32, String, String) -> Void) {
        self.reply = reply
    }

    func complete(exitCode: Int32, stdout: String, stderr: String) {
        let handler: (@Sendable (Int32, String, String) -> Void)? = lock.withLock {
            let current = reply
            reply = nil
            return current
        }
        handler?(exitCode, stdout, stderr)
    }
}
