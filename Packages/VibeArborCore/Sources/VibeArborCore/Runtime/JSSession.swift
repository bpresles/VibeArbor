import Darwin
import Foundation
import JavaScriptCore
import SQLite3
import VibeArborContracts

// MARK: - Sandbox Policy

public enum SandboxError: Error, LocalizedError, Sendable, Equatable {
    case protectedDatabasePath(String)
    case protectedGitPath(String)
    case outsideSandbox(String)

    public var errorDescription: String? {
        switch self {
        case let .protectedDatabasePath(path):
            return "sandbox error: access to protected database path '\(path)' is denied"
        case let .protectedGitPath(path):
            return "sandbox error: access to protected .git path '\(path)' is denied"
        case let .outsideSandbox(path):
            return "sandbox error: path '\(path)' escapes sandbox root"
        }
    }
}

public struct SandboxPolicy: Sendable {
    public let resolvedRoot: String

    public init(sandboxRoot: String) {
        self.resolvedRoot = (try? Self.normalize(sandboxRoot)) ?? "/"
    }

    public func resolvePath(_ path: String, relativeTo cwd: String) -> Result<String, SandboxError> {
        let candidate: String
        if (path as NSString).isAbsolutePath {
            candidate = path
        } else {
            candidate = (cwd as NSString).appendingPathComponent(path)
        }
        guard let normalized = try? Self.normalize(candidate) else {
            return .failure(.outsideSandbox(path))
        }

        let lowercased = normalized.lowercased()
        if lowercased == "/vibearborinternal.noindex/db"
            || lowercased.contains("/vibearborinternal.noindex/db/")
            || lowercased.hasSuffix("/vibearborinternal.noindex/db")
        {
            return .failure(.protectedDatabasePath(path))
        }

        if normalized != resolvedRoot && !normalized.hasPrefix(resolvedRoot + "/") {
            return .failure(.outsideSandbox(path))
        }

        return .success(normalized)
    }

    /// Resolves a write target path inside the sandbox and rejects any `.git` metadata path
    /// (`.git` directory or worktree file, `.git/*` descendants, and nested `subrepo/.git/*`).
    public func resolveWritePath(_ path: String, relativeTo cwd: String) -> Result<String, SandboxError> {
        switch resolvePath(path, relativeTo: cwd) {
        case let .failure(error):
            return .failure(error)
        case let .success(normalized):
            let relativeSuffix: String
            if normalized == resolvedRoot {
                relativeSuffix = ""
            } else if resolvedRoot == "/" {
                relativeSuffix = String(normalized.dropFirst())
            } else if normalized.hasPrefix(resolvedRoot + "/") {
                relativeSuffix = String(normalized.dropFirst(resolvedRoot.count + 1))
            } else {
                relativeSuffix = normalized
            }
            let components = relativeSuffix.split(separator: "/", omittingEmptySubsequences: true)
            if components.contains(where: { $0.lowercased() == ".git" }) {
                return .failure(.protectedGitPath(path))
            }
            return .success(normalized)
        }
    }

    /// Resolves a Vercel-style `/api/...` route strictly inside `<rootPath>/api`, enforcing
    /// symlink containment via `SandboxPolicy`, rejecting dotfile segments on both raw/decoded
    /// and canonicalized paths, and rejecting `.env`, `.env.*`, `.git`, and `VibeArborInternal.noindex/db/`.
    public static func resolveConfinedAPIFile(for urlPath: String, rootPath: String) -> String? {
        guard !urlPath.isEmpty,
              !urlPath.contains("\0"),
              !urlPath.contains("\\"),
              !TailwindCompilerHost.containsDeniedPathPattern(urlPath)
        else {
            return nil
        }
        if let decodedURL = urlPath.removingPercentEncoding {
            guard !decodedURL.contains("\0"),
                  !decodedURL.contains("\\"),
                  !TailwindCompilerHost.containsDeniedPathPattern(decodedURL)
            else {
                return nil
            }
        }

        let rootPolicy = SandboxPolicy(sandboxRoot: rootPath)
        guard case let .success(apiRoot) = rootPolicy.resolvePath("api", relativeTo: rootPath),
              !TailwindCompilerHost.containsDeniedPathPattern(apiRoot)
        else {
            return nil
        }

        var isAPIDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: apiRoot, isDirectory: &isAPIDir), isAPIDir.boolValue else {
            return nil
        }

        var trimmed = urlPath
        if trimmed == "/api" {
            trimmed = "index"
        } else if trimmed.hasPrefix("/api/") {
            trimmed = String(trimmed.dropFirst("/api/".count))
        } else {
            return nil
        }

        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        if trimmed.isEmpty {
            trimmed = "index"
        }

        let rawSegments = trimmed.split(separator: "/").map(String.init)
        guard !rawSegments.isEmpty,
              !rawSegments.contains(where: { $0.hasPrefix(".") })
        else {
            return nil
        }
        if let decodedTrimmed = trimmed.removingPercentEncoding {
            let decodedSegments = decodedTrimmed.split(separator: "/").map(String.init)
            guard !decodedSegments.contains(where: { $0.hasPrefix(".") }) else {
                return nil
            }
        }

        let baseRel = rawSegments.joined(separator: "/")
        let extensions = ["ts", "js", "mts", "mjs", "cjs"]
        var candidates: [String] = []
        let lastSeg = rawSegments.last ?? ""
        if lastSeg.contains(".") {
            candidates.append(baseRel)
        } else {
            for ext in extensions {
                candidates.append("\(baseRel).\(ext)")
            }
            for ext in extensions {
                candidates.append("\(baseRel)/index.\(ext)")
            }
        }

        let apiPolicy = SandboxPolicy(sandboxRoot: apiRoot)
        for rel in candidates {
            guard !TailwindCompilerHost.containsDeniedPathPattern(rel),
                  case let .success(canonical) = apiPolicy.resolvePath(rel, relativeTo: apiRoot),
                  !TailwindCompilerHost.containsDeniedPathPattern(canonical)
            else {
                continue
            }

            let canonicalRel: String
            if canonical == apiRoot {
                canonicalRel = ""
            } else if canonical.hasPrefix(apiRoot + "/") {
                canonicalRel = String(canonical.dropFirst(apiRoot.count + 1))
            } else {
                continue
            }
            let canonicalSegments = canonicalRel.split(separator: "/").map(String.init)
            guard !canonicalSegments.isEmpty,
                  !canonicalSegments.contains(where: { $0.hasPrefix(".") })
            else {
                continue
            }

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), !isDir.boolValue {
                return canonical
            }
        }
        return nil
    }

    /// Walks path components left-to-right from root, resolving every existing symlink prefix
    /// before interpreting `..` or appending non-existent leaf components.
    public static func normalize(_ rawPath: String) throws -> String {
        var queue = rawPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var resolvedPrefix: [String] = []
        var missingTail: [String] = []
        var symlinkHops = 0

        while !queue.isEmpty {
            let component = queue.removeFirst()
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !missingTail.isEmpty {
                    missingTail.removeLast()
                } else if !resolvedPrefix.isEmpty {
                    resolvedPrefix.removeLast()
                }
                continue
            }

            if !missingTail.isEmpty {
                missingTail.append(component)
                continue
            }

            let candidate = "/" + (resolvedPrefix + [component]).joined(separator: "/")
            var st = stat()
            if lstat(candidate, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    symlinkHops += 1
                    if symlinkHops > 40 {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    guard let linkTarget = readSymlinkTarget(at: candidate) else {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    let targetComponents = linkTarget
                        .split(separator: "/", omittingEmptySubsequences: true)
                        .map(String.init)
                    if linkTarget.hasPrefix("/") {
                        resolvedPrefix.removeAll()
                    }
                    queue = targetComponents + queue
                } else {
                    resolvedPrefix.append(component)
                }
            } else if errno == ENOENT {
                missingTail.append(component)
            } else {
                throw SandboxError.outsideSandbox(rawPath)
            }
        }

        let allComponents = resolvedPrefix + missingTail
        return allComponents.isEmpty ? "/" : "/" + allComponents.joined(separator: "/")
    }

    private static func readSymlinkTarget(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = readlink(path, &buffer, Int(PATH_MAX))
        guard len >= 0 else { return nil }
        buffer[len] = 0
        let bytes = buffer.prefix(len).map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}

// MARK: - SQLite3 Handle

final class SQLiteHandle {
    var db: OpaquePointer?

    init(db: OpaquePointer?) {
        self.db = db
    }

    func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    deinit {
        close()
    }
}

// MARK: - Bun.serve Hook Contract

/// HTTP request payload dispatched into an active `Bun.serve` `fetch(Request)` handler.
public struct BunServeRequestPayload: Sendable, Equatable {
    public let method: String
    public let path: String
    public let query: String
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        path: String,
        query: String = "",
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

/// HTTP response payload returned from a `Bun.serve` `fetch(Request)` handler.
public struct BunServeResponsePayload: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(
        status: Int = 200,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Registration descriptor passed to `JSSession.onServeRequest` when JS calls `Bun.serve(options)`.
public struct BunServeRegistration: Sendable {
    public let serverID: Int
    public let port: UInt16
    public let hostname: String
    public let cwd: String
    public let dispatchRequest: @Sendable (BunServeRequestPayload) -> BunServeResponsePayload?
    public let stopSession: @Sendable () -> Void
    public let setBoundPort: @Sendable (UInt16) -> Void

    public init(
        serverID: Int = 0,
        port: UInt16,
        hostname: String,
        cwd: String = "",
        dispatchRequest: @escaping @Sendable (BunServeRequestPayload) -> BunServeResponsePayload? = { _ in nil },
        stopSession: @escaping @Sendable () -> Void = {},
        setBoundPort: @escaping @Sendable (UInt16) -> Void = { _ in }
    ) {
        self.serverID = serverID
        self.port = port
        self.hostname = hostname
        self.cwd = cwd
        self.dispatchRequest = dispatchRequest
        self.stopSession = stopSession
        self.setBoundPort = setBoundPort
    }
}

private final class ServeDispatchWaiter: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var response: BunServeResponsePayload?

    func complete(with response: BunServeResponsePayload?) {
        lock.withLock {
            self.response = response
        }
        semaphore.signal()
    }

    func takeResponse() -> BunServeResponsePayload? {
        lock.withLock { response }
    }
}

// MARK: - JS Session

final class JSSession: @unchecked Sendable {
    static let processExitSentinelPrefix = "__VA_PROCESS_EXIT__:"
    private static let serveRequestTimeoutSeconds: TimeInterval = 30.0
    static let vmTeardownLock = NSLock()

    let eventLoop: JSEventLoop
    private(set) var context: JSContext!
    var cwd: String
    let argv: [String]
    var env: [String: String]
    let sandbox: SandboxPolicy
    let urlSession: URLSession
    let moduleCompiler: any JSModuleCompiling
    let wasmEngine: any WebAssemblyEngineProviding
    let invokedTool: String
    let stripTypesEnabled: Bool
    let resolveConditions: [String]?
    let childDepth: Int
    let threadId: Int
    var isMainThread: Bool { threadId == 0 }
    let workerDataJSON: String?
    var workerPortSendHandler: (@Sendable (String) -> Void)?
    let onServeRequest: (@Sendable (BunServeRegistration) -> String?)?
    let onServeStop: (@Sendable (Int) -> Void)?
    let onExternalCommand: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)?
    let onShellStep: (@Sendable (String, String, [String: String]) async -> JSExecutionResult)?

    private var _stdout: String = ""
    private var _stderr: String = ""
    private var _lastError: String?
    private var _exitCode: Int32?

    var lastError: String? {
        get { outputLock.withLock { _lastError } }
        set { outputLock.withLock { _lastError = newValue } }
    }

    var exitCode: Int32? {
        get { outputLock.withLock { _exitCode } }
        set { outputLock.withLock { _exitCode = newValue } }
    }

    var databases: [Int: SQLiteHandle] = [:]
    var nextDBID: Int = 1
    var serveHandlers: [Int: JSValue] = [:]
    var serveEndpoints: [Int: (hostname: String, port: UInt16)] = [:]
    var nextServeID: Int = 1

    var moduleLoader: ModuleLoader?
    var testRunnerBridge: TestRunner?
    var workerPool: WorkerThreadPool?
    var wasmBridge: WebAssemblyBridge?
    var testAliases: [String: String] = [:]
    var isDOMEnvironmentActive: Bool = false
    var activeDOMKind: String? = nil
    private var cleanupHooks: [() -> Void] = []

    private let outputLock = NSLock()
    private let serveDispatchLock = NSLock()
    private var serveDispatchWaiters: [Int: ServeDispatchWaiter] = [:]
    private var nextServeDispatchID: Int = 1
    private var closed = false

    var isClosed: Bool {
        outputLock.withLock { closed }
    }

    var hasActiveServeBridge: Bool {
        guard onServeRequest != nil else { return false }
        return eventLoop.performSync {
            !self.serveHandlers.isEmpty
        } ?? false
    }

    init?(
        cwd: String,
        argv: [String] = ["bun"],
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        wasmEngine: any WebAssemblyEngineProviding = NoOpWebAssemblyEngine(),
        cancelFlag: JSCancelFlag = JSCancelFlag(),
        virtualMachine: JSVirtualMachine? = nil,
        invokedTool: String = "bun",
        stripTypesEnabled: Bool = true,
        resolveConditions: [String]? = nil,
        threadId: Int = 0,
        workerDataJSON: String? = nil,
        workerPortSendHandler: (@Sendable (String) -> Void)? = nil,
        onServeRequest: (@Sendable (BunServeRegistration) -> String?)? = nil,
        onServeStop: (@Sendable (Int) -> Void)? = nil,
        onExternalCommand: (@Sendable (_ argv: [String], _ cwd: String, _ env: [String: String], _ stdin: String?) async -> JSExecutionResult)? = nil,
        onShellStep: (@Sendable (String, String, [String: String]) async -> JSExecutionResult)? = nil
    ) {
        self.cwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
        self.argv = argv
        self.env = env
        self.sandbox = sandbox
        self.urlSession = urlSession
        self.moduleCompiler = moduleCompiler
        self.wasmEngine = wasmEngine
        self.invokedTool = invokedTool
        self.stripTypesEnabled = stripTypesEnabled
        self.resolveConditions = resolveConditions
        self.childDepth = max(0, Int(env["VIBEARBOR_CHILD_DEPTH"] ?? "0") ?? 0)
        self.threadId = threadId
        self.workerDataJSON = workerDataJSON
        self.workerPortSendHandler = workerPortSendHandler
        self.onServeRequest = onServeRequest
        self.onServeStop = onServeStop
        self.onExternalCommand = onExternalCommand
        self.onShellStep = onShellStep
        self.eventLoop = JSEventLoop(urlSession: urlSession, cancelFlag: cancelFlag)

        let created: Bool = eventLoop.performSync {
            autoreleasepool {
                let maybeCtx = virtualMachine.map { JSContext(virtualMachine: $0) } ?? JSContext()
                guard let ctx = maybeCtx else {
                    return false
                }
                if ProcessInfo.processInfo.environment["VIBEARBOR_IOS_STRICT_JSC"] == "1" {
                    _ = ctx.evaluateScript("try { if (!delete globalThis.WebAssembly) globalThis.WebAssembly = undefined; } catch (_) { globalThis.WebAssembly = undefined; }")
                }
                self.context = ctx
                self.installCoreBindings()
                self.eventLoop.installGlobals(on: ctx, session: self)
                if self.wasmEngine.isAvailable {
                    let bridge = WebAssemblyBridge(session: self, engine: self.wasmEngine)
                    bridge.install(on: ctx)
                    self.wasmBridge = bridge
                }
                if let polyfills = ToolingAssetsLocator.shared.loadScript(
                    named: "node26-polyfills.js",
                    environment: ProcessInfo.processInfo.environment
                ) {
                    _ = ctx.evaluateScript(polyfills)
                } else {
                    _ = ctx.evaluateScript(ToolingAssetsLocator.minimalPolyfillFallbackJS)
                }
                NodeBuiltins.install(on: ctx, session: self)
                return true
            }
        } ?? false

        if !created {
            outputLock.withLock {
                closed = true
            }
            eventLoop.stop()
            return nil
        }

        eventLoop.performSync {
            autoreleasepool {
                let loader = ModuleLoader(session: self, compiler: self.moduleCompiler)
                self.moduleLoader = loader
                loader.installRequireGlobal(on: self.context)
            }
        }
    }

    deinit {
        closeAll()
    }

    func appendStdout(_ line: String) {
        outputLock.withLock {
            _stdout += line
        }
    }

    func appendStderr(_ line: String) {
        outputLock.withLock {
            _stderr += line
        }
    }

    func snapshotOutput() -> (stdout: String, stderr: String) {
        outputLock.withLock { (_stdout, _stderr) }
    }

    func evaluateScript(_ source: String, sourceURL: URL? = nil) -> JSValue? {
        eventLoop.performSync {
            autoreleasepool {
                guard let ctx = self.context else { return nil }
                if let sourceURL {
                    return ctx.evaluateScript(source, withSourceURL: sourceURL)
                }
                return ctx.evaluateScript(source)
            }
        } ?? nil
    }

    func drainUntilIdle(
        timeout: TimeInterval,
        cancelCheck: (@Sendable () -> Bool)? = nil
    ) -> JSEventLoopDrainOutcome {
        eventLoop.drainUntilIdle(timeout: timeout, cancelCheck: cancelCheck)
    }

    func throwJS(_ message: String) {
        guard let ctx = context else { return }
        ctx.exception = JSValue(newErrorFromMessage: message, in: ctx)
    }

    func throwJSError(_ message: String, code: String) {
        guard let ctx = context else { return }
        if let err = JSValue(newErrorFromMessage: message, in: ctx) {
            err.setObject(code, forKeyedSubscript: "code" as NSString)
            ctx.exception = err
        } else {
            ctx.exception = JSValue(newErrorFromMessage: message, in: ctx)
        }
    }

    func registerCleanup(_ hook: @escaping () -> Void) {
        outputLock.withLock {
            if !closed {
                cleanupHooks.append(hook)
            }
        }
    }

    func closeAll() {
        let shouldClose: Bool = outputLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }

        failAllPendingServeRequests()
        workerPool?.terminateAll()
        workerPool = nil

        let hooks = outputLock.withLock { () -> [() -> Void] in
            let copy = cleanupHooks
            cleanupHooks.removeAll()
            return copy
        }
        for hook in hooks {
            hook()
        }

        let remainingServeIDs: [Int] = eventLoop.performSync {
            autoreleasepool {
                let ids = Array(self.serveHandlers.keys)
                for handle in self.databases.values {
                    handle.close()
                }
                self.databases.removeAll()
                self.serveHandlers.removeAll()
                self.serveEndpoints.removeAll()
                self.eventLoop.setActiveServeCountOnWorkerThread(0)
                self.moduleLoader?.clearCache()
                self.moduleLoader = nil
                self.wasmBridge?.dispose()
                self.wasmBridge = nil
                self.testRunnerBridge = nil
                self.workerPortSendHandler = nil
                self.context?.exceptionHandler = nil
                Self.vmTeardownLock.withLock {
                    self.context = nil
                }
                return ids
            }
        } ?? []
        eventLoop.stop()
        for id in remainingServeIDs {
            onServeStop?(id)
        }
    }

    func dispatchServeRequest(serverID: Int, request: BunServeRequestPayload) -> BunServeResponsePayload? {
        if outputLock.withLock({ closed }) {
            return nil
        }

        let waiter = ServeDispatchWaiter()
        let reqID: Int = serveDispatchLock.withLock {
            let id = nextServeDispatchID
            nextServeDispatchID += 1
            serveDispatchWaiters[id] = waiter
            return id
        }

        let enqueued = eventLoop.enqueueAsync { [weak self] in
            self?.performServeDispatchOnWorkerThread(serverID: serverID, reqID: reqID, request: request)
        }
        if !enqueued || outputLock.withLock({ closed }) {
            _ = serveDispatchLock.withLock {
                serveDispatchWaiters.removeValue(forKey: reqID)
            }
            return nil
        }

        let waitResult = waiter.semaphore.wait(timeout: .now() + Self.serveRequestTimeoutSeconds)
        if waitResult == .timedOut {
            let removed = serveDispatchLock.withLock {
                serveDispatchWaiters.removeValue(forKey: reqID)
            }
            _ = removed
            return BunServeResponsePayload(
                status: 504,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: Data(#"{"error":"Bun.serve handler timed out"}"#.utf8)
            )
        }

        return waiter.takeResponse()
    }

    func completeServeRequest(
        reqID: Int,
        status: Int,
        headersJSON: String,
        textBody: String?,
        bodyBytes: Data?
    ) {
        let waiter = serveDispatchLock.withLock {
            serveDispatchWaiters.removeValue(forKey: reqID)
        }
        guard let waiter else { return }

        var headers: [String: String] = [:]
        if let hdrData = headersJSON.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: hdrData) as? [String: Any]
        {
            for (k, v) in decoded {
                headers[k] = String(describing: v)
            }
        }

        let data: Data
        if let bodyBytes {
            data = bodyBytes
        } else if let textBody {
            data = Data(textBody.utf8)
        } else {
            data = Data()
        }

        waiter.complete(with: BunServeResponsePayload(status: status, headers: headers, body: data))
    }

    func stopServeServer(serverID: Int) {
        failAllPendingServeRequests()
        eventLoop.enqueueAsync { [weak self] in
            guard let self else { return }
            self.serveHandlers.removeValue(forKey: serverID)
            self.serveEndpoints.removeValue(forKey: serverID)
            self.eventLoop.setActiveServeCountOnWorkerThread(self.serveHandlers.count)
        }
    }

    private func failAllPendingServeRequests() {
        let pending: [ServeDispatchWaiter] = serveDispatchLock.withLock {
            let items = Array(serveDispatchWaiters.values)
            serveDispatchWaiters.removeAll()
            return items
        }
        for waiter in pending {
            waiter.complete(with: nil)
        }
    }

    private func performServeDispatchOnWorkerThread(
        serverID: Int,
        reqID: Int,
        request: BunServeRequestPayload
    ) {
        guard !outputLock.withLock({ closed }),
              let ctx = context,
              let handler = serveHandlers[serverID]
        else {
            let waiter = serveDispatchLock.withLock {
                serveDispatchWaiters.removeValue(forKey: reqID)
            }
            waiter?.complete(with: nil)
            return
        }

        let endpoint = serveEndpoints[serverID] ?? (hostname: "127.0.0.1", port: 3000)
        let hostHeader = request.headers.first(where: { $0.key.lowercased() == "host" })?.value
            ?? "\(endpoint.hostname):\(endpoint.port)"
        let normalizedPath = request.path.hasPrefix("/") ? request.path : "/\(request.path)"
        let fullURL = request.query.isEmpty
            ? "http://\(hostHeader)\(normalizedPath)"
            : "http://\(hostHeader)\(normalizedPath)?\(request.query)"

        let headerPairs = request.headers.map { [$0.key, $0.value] }
        let bodyVal = JSEventLoop.makeUint8Array(from: request.body, in: ctx)

        if let invokeFn = ctx.objectForKeyedSubscript("__vaInvokeServeHandler"),
           !invokeFn.isUndefined
        {
            _ = invokeFn.call(withArguments: [
                handler,
                reqID,
                request.method,
                fullURL,
                headerPairs,
                bodyVal,
            ])
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
        } else {
            let waiter = serveDispatchLock.withLock {
                serveDispatchWaiters.removeValue(forKey: reqID)
            }
            waiter?.complete(with: nil)
        }
    }

    private func installCoreBindings() {
        context.exceptionHandler = { [weak self] _, exception in
            guard let self else { return }
            let msg = exception?.toString() ?? "Unknown JavaScript exception"
            if msg.contains(Self.processExitSentinelPrefix) {
                self.outputLock.withLock {
                    if self._exitCode == nil,
                       let range = msg.range(of: Self.processExitSentinelPrefix),
                       let code = Int32(msg[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
                    {
                        self._exitCode = code
                    }
                }
                return
            }
            if let stack = exception?.objectForKeyedSubscript("stack")?.toString(),
               !stack.isEmpty,
               stack != "undefined"
            {
                let line = exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0
                if line > 0 && !msg.contains("line \(line)") {
                    self.lastError = "\(msg) (line \(line))\n\(stack)"
                } else {
                    self.lastError = msg
                }
            } else {
                let line = exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0
                self.lastError = line > 0 ? "\(msg) (line \(line))" : msg
            }
        }

        let logStdout: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStdout(text + "\n")
        }
        let logStderr: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStderr(text + "\n")
        }
        let rawWriteStdout: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStdout(text)
        }
        let rawWriteStderr: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStderr(text)
        }

        context.setObject(logStdout, forKeyedSubscript: "__vaStdout" as NSString)
        context.setObject(logStderr, forKeyedSubscript: "__vaStderr" as NSString)
        context.setObject(rawWriteStdout, forKeyedSubscript: "__vaRawStdout" as NSString)
        context.setObject(rawWriteStderr, forKeyedSubscript: "__vaRawStderr" as NSString)
        context.setObject(env, forKeyedSubscript: "__vaEnv" as NSString)
        context.setObject(cwd, forKeyedSubscript: "__vaCwd" as NSString)
        context.setObject(argv, forKeyedSubscript: "__vaArgv" as NSString)
        context.setObject(VibeArborJSRuntime.runtimeVersion, forKeyedSubscript: "__vaVersion" as NSString)
        context.setObject(sandbox.resolvedRoot, forKeyedSubscript: "__vaSandboxRoot" as NSString)
        context.setObject(Int(getpid()), forKeyedSubscript: "__vaPid" as NSString)
    }
}
