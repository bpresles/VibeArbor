import Foundation
import JavaScriptCore

/// Thread-safe pool managing isolated `JSVirtualMachine` + `JSSession` instances for `node:worker_threads` and `child_process.fork`.
final class WorkerThreadPool: @unchecked Sendable {
    static let maxConcurrentWorkers = 4

    final class WorkerHandle: @unchecked Sendable {
        let workerID: Int
        let threadId: Int
        private let lock = NSLock()
        private weak var workerSession: JSSession?
        private var pendingMessages: [String] = []
        private var terminated = false
        private var refed = true
        private var parentPendingReleased = false
        private weak var parentSession: JSSession?
        private let cancelFlag = JSCancelFlag()

        init(workerID: Int, threadId: Int, parentSession: JSSession) {
            self.workerID = workerID
            self.threadId = threadId
            self.parentSession = parentSession
        }

        var isTerminated: Bool {
            lock.withLock { terminated }
        }

        var cancellationFlag: JSCancelFlag {
            cancelFlag
        }

        func attachSession(_ session: JSSession) {
            let queued: [String] = lock.withLock {
                if terminated {
                    return []
                }
                workerSession = session
                let items = pendingMessages
                pendingMessages.removeAll()
                return items
            }
            for msg in queued {
                deliverToWorkerSession(session, payloadJSON: msg)
            }
        }

        func postMessageToWorker(_ payloadJSON: String) {
            let session: JSSession? = lock.withLock {
                if terminated { return nil }
                if let workerSession {
                    return workerSession
                }
                pendingMessages.append(payloadJSON)
                return nil
            }
            if let session {
                deliverToWorkerSession(session, payloadJSON: payloadJSON)
            }
        }

        private func deliverToWorkerSession(_ session: JSSession, payloadJSON: String) {
            session.eventLoop.enqueueAsync {
                guard let ctx = session.context else { return }
                if let fn = ctx.objectForKeyedSubscript("__vaOnWorkerParentPortMessage") {
                    _ = fn.call(withArguments: [payloadJSON])
                    _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                }
            }
        }

        func setRef(_ isRef: Bool) {
            lock.withLock {
                if refed == isRef || parentPendingReleased { return }
                refed = isRef
                if isRef {
                    parentSession?.eventLoop.incrementPendingAsync()
                } else {
                    parentSession?.eventLoop.decrementPendingAsync()
                }
            }
        }

        func releaseParentPendingOnce() {
            let shouldDec: Bool = lock.withLock {
                if parentPendingReleased { return false }
                parentPendingReleased = true
                return refed
            }
            if shouldDec {
                parentSession?.eventLoop.decrementPendingAsync()
            }
        }

        func terminate() {
            let session: JSSession? = lock.withLock {
                if terminated { return nil }
                terminated = true
                pendingMessages.removeAll()
                return workerSession
            }
            cancelFlag.cancel()
            session?.eventLoop.signalWakeup()
        }
    }

    private weak var parentSession: JSSession?
    private let lock = NSLock()
    private var workers: [Int: WorkerHandle] = [:]
    private var nextThreadID = 1
    private var poolClosed = false

    init(parentSession: JSSession) {
        self.parentSession = parentSession
    }

    func spawnWorker(
        workerID: Int,
        scriptOrPath: String,
        isEval: Bool,
        isFork: Bool,
        args: [String],
        workerDataJSON: String?,
        envOverrides: [String: String]?
    ) -> String? {
        guard let parentSession else {
            return "Parent session is no longer active"
        }

        let resolvedTarget: String
        if isEval {
            resolvedTarget = (parentSession.cwd as NSString).appendingPathComponent("<worker-eval-\(workerID)>.ts")
        } else {
            switch parentSession.sandbox.resolvePath(scriptOrPath, relativeTo: parentSession.cwd) {
            case let .success(safe):
                guard FileManager.default.fileExists(atPath: safe) else {
                    return "Error: Cannot find worker module '\(scriptOrPath)'"
                }
                resolvedTarget = safe
            case let .failure(err):
                return err.localizedDescription
            }
        }

        let currentDepth = parentSession.childDepth
        guard currentDepth < NodeBuiltins.maxChildProcessDepth else {
            return "EAGAIN: Maximum child process recursion depth (\(NodeBuiltins.maxChildProcessDepth)) exceeded"
        }

        let handle: WorkerHandle? = lock.withLock {
            if poolClosed { return nil }
            if workers.count >= Self.maxConcurrentWorkers {
                return nil
            }
            let tid = nextThreadID
            nextThreadID += 1
            let h = WorkerHandle(workerID: workerID, threadId: tid, parentSession: parentSession)
            workers[workerID] = h
            return h
        }

        guard let handle else {
            let closedNow = lock.withLock { poolClosed }
            if closedNow {
                return "Worker pool is shutting down"
            }
            return "ERR_WORKER_MAX_CONCURRENCY: Maximum number of concurrent worker threads (\(Self.maxConcurrentWorkers)) exceeded"
        }

        parentSession.eventLoop.incrementPendingAsync()

        var childEnv = parentSession.env
        let blockedKeys: Set<String> = [
            "VIBEARBOR_SANDBOX_ROOT",
            "VIBEARBOR_TOOLING_RUNTIME_DIR",
            "VIBEARBOR_CHILD_DEPTH",
            "VIBEARBOR_SHARED_PKG_STORE_DIR",
            "VIBEARBOR_PNPM_STORE_DIR",
            "VIBEARBOR_NPM_CACHE_DIR",
        ]
        if let envOverrides {
            for (k, v) in envOverrides where !blockedKeys.contains(k) {
                childEnv[k] = v
            }
        }
        childEnv.removeValue(forKey: "VIBEARBOR_TOOLING_RUNTIME_DIR")
        childEnv["VIBEARBOR_SANDBOX_ROOT"] = parentSession.sandbox.resolvedRoot
        childEnv["VIBEARBOR_CHILD_DEPTH"] = String(currentDepth + 1)

        let finalChildEnv = childEnv
        let childArgv = [parentSession.invokedTool, resolvedTarget] + args
        let cwd = parentSession.cwd
        let sandbox = parentSession.sandbox
        let urlSession = parentSession.urlSession
        let moduleCompiler = parentSession.moduleCompiler
        let wasmEngine = parentSession.wasmEngine
        let invokedTool = parentSession.invokedTool
        let stripTypesEnabled = parentSession.stripTypesEnabled
        let resolveConditions = parentSession.resolveConditions
        let onExternalCommand = parentSession.onExternalCommand
        let onShellStep = parentSession.onShellStep

        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak parentSession, handle] in
            var exitCode: Int32 = 0
            var errorText: String?

            var vm: JSVirtualMachine? = nil
            defer {
                JSSession.vmTeardownLock.withLock {
                    vm = nil
                }
            }
            autoreleasepool {
                vm = JSVirtualMachine()
                guard let activeVM = vm,
                      let workerSession = JSSession(
                    cwd: cwd,
                    argv: childArgv,
                    env: finalChildEnv,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    wasmEngine: wasmEngine,
                    cancelFlag: handle.cancellationFlag,
                    virtualMachine: activeVM,
                    invokedTool: invokedTool,
                    stripTypesEnabled: stripTypesEnabled,
                    resolveConditions: resolveConditions,
                    threadId: handle.threadId,
                    workerDataJSON: workerDataJSON,
                    workerPortSendHandler: { [weak parentSession] payloadJSON in
                        let ps = parentSession
                        ps?.eventLoop.enqueueAsync {
                            guard let ctx = ps?.context else { return }
                            if let fn = ctx.objectForKeyedSubscript("__vaOnWorkerMessageFromChild") {
                                _ = fn.call(withArguments: [workerID, payloadJSON])
                                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                            }
                        }
                    },
                    onExternalCommand: onExternalCommand,
                    onShellStep: onShellStep
                ) else {
                    exitCode = 1
                    errorText = "Failed to initialize worker runtime session"
                    return
                }
                defer { workerSession.closeAll() }

                let psOnline = parentSession
                psOnline?.eventLoop.enqueueAsync {
                    guard let ctx = psOnline?.context else { return }
                    if let fn = ctx.objectForKeyedSubscript("__vaOnWorkerOnline") {
                        _ = fn.call(withArguments: [workerID, handle.threadId])
                        _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                    }
                }

                _ = workerSession.eventLoop.performSync {
                    if isEval {
                        _ = workerSession.moduleLoader?.evalInlineScript(source: scriptOrPath, filename: resolvedTarget)
                    } else {
                        _ = workerSession.moduleLoader?.loadEntry(filePath: resolvedTarget)
                    }
                }

                handle.attachSession(workerSession)

                if let code = workerSession.exitCode {
                    exitCode = code
                } else if let err = workerSession.lastError {
                    exitCode = 1
                    errorText = err
                } else {
                    let weakHandle = handle
                    let weakParent = parentSession
                    let outcome = workerSession.drainUntilIdle(
                        timeout: isFork ? 60.0 : 60.0,
                        cancelCheck: {
                            weakHandle.isTerminated || (weakParent?.isClosed ?? true)
                        }
                    )
                    if let code = workerSession.exitCode {
                        exitCode = code
                    } else if let err = workerSession.lastError {
                        exitCode = 1
                        errorText = err
                    } else if case .cancelled = outcome {
                        exitCode = 1
                    } else if case let .exited(code) = outcome {
                        exitCode = code
                    }
                }

                let workerOut = workerSession.snapshotOutput()
                if !workerOut.stdout.isEmpty {
                    parentSession?.appendStdout(workerOut.stdout)
                }
                if !workerOut.stderr.isEmpty {
                    parentSession?.appendStderr(workerOut.stderr)
                }
            }

            self?.removeWorker(workerID: workerID)

            let finalExitCode = exitCode
            let finalErrorText = errorText
            let psExit = parentSession
            let enqueued = psExit?.eventLoop.enqueueAsync {
                defer { handle.releaseParentPendingOnce() }
                guard let ctx = psExit?.context else { return }
                if let finalErrorText, !handle.isTerminated {
                    if let errFn = ctx.objectForKeyedSubscript("__vaOnWorkerError") {
                        _ = errFn.call(withArguments: [workerID, finalErrorText])
                    }
                }
                if let exitFn = ctx.objectForKeyedSubscript("__vaOnWorkerExit") {
                    _ = exitFn.call(withArguments: [workerID, Int(finalExitCode)])
                }
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            } ?? false
            if !enqueued {
                handle.releaseParentPendingOnce()
            }
        }

        return nil
    }

    func postMessage(workerID: Int, payloadJSON: String) {
        let handle = lock.withLock { workers[workerID] }
        handle?.postMessageToWorker(payloadJSON)
    }

    func setRef(workerID: Int, isRef: Bool) {
        let handle = lock.withLock { workers[workerID] }
        handle?.setRef(isRef)
    }

    func terminate(workerID: Int) {
        let handle = lock.withLock { workers[workerID] }
        handle?.terminate()
    }

    private func removeWorker(workerID: Int) {
        _ = lock.withLock {
            workers.removeValue(forKey: workerID)
        }
    }

    func terminateAll() {
        let all: [WorkerHandle] = lock.withLock {
            poolClosed = true
            let list = Array(workers.values)
            workers.removeAll()
            return list
        }
        for handle in all {
            handle.terminate()
            handle.releaseParentPendingOnce()
        }
    }
}
