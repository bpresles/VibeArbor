import Darwin
import Foundation
import VibeArborContracts
import VibeArborCore
#if VIBEARBOR_RUNTIME_FULL
import VibeArborRuntimeFullFFI
#else
import VibeArborRuntimeLiteFFI
#endif

/// Incoming dynamic HTTP request forwarded from the Rust dev server via `VibeArborDynamicRequestCallback`.
struct DynamicHTTPRequest: Sendable {
    let method: String
    let path: String
    let query: String
    let headers: [String: String]
    let body: Data
}

/// Outgoing dynamic HTTP response returned back to the Rust dev server.
struct DynamicHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func text(_ text: String, status: Int = 200, contentType: String = "text/plain; charset=utf-8") -> DynamicHTTPResponse {
        DynamicHTTPResponse(
            status: status,
            headers: ["Content-Type": contentType],
            body: Data(text.utf8)
        )
    }

    static func json(_ object: Any, status: Int = 200) -> DynamicHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]))
            ?? Data("{}".utf8)
        return DynamicHTTPResponse(
            status: status,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: data
        )
    }
}

/// Thread-safe coordinator owning the active Vite/loopback dev server, log ring buffer,
/// `TailwindCompilerHost`, prebundled dependency build, and HMR file-change pipeline.
final class DevServerCoordinator: @unchecked Sendable {
    private static let maxLogLines = 300
    private static let maxConcurrentServers = 6
    private static let proxyTimeoutSeconds: TimeInterval = 15.0
    private static let hopByHopHeaders: Set<String> = [
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailers",
        "transfer-encoding",
        "upgrade",
        "content-length",
    ]
    private static let codeOrAssetExtensions: Set<String> = [
        "ts", "tsx", "mts", "cts",
        "js", "jsx", "mjs", "cjs",
        "html", "htm", "json", "svg",
    ]

    private struct ManagedServer: @unchecked Sendable {
        let rootPath: String
        let workspaceRoots: [String]
        let proxyRules: [DevServerProxyRule]
        let serverEnv: [String: String]
        let allowLAN: Bool
        var port: UInt16
        var trackedCSSURLs: [String: String] // canonical fsPath -> urlPath
        var retainedCallbackBox: Unmanaged<CallbackContextBox>?
        var status: DevServerStatus
        var lastActiveAt: UInt64
        var bunServeHandler: (@Sendable (DynamicHTTPRequest) -> DynamicHTTPResponse?)?
        var bunServeServerID: Int?
        var bunServeStop: (@Sendable () -> Void)?
    }

    private final class CallbackContextBox: @unchecked Sendable {
        weak var coordinator: DevServerCoordinator?
        let rootPath: String

        init(coordinator: DevServerCoordinator, rootPath: String) {
            self.coordinator = coordinator
            self.rootPath = rootPath
        }
    }

    private let ffiAdapter: RustRuntimeFFIAdapter
    private let tailwindHost: TailwindCompilerHost
    private let assetsDirectoryURL: URL?

    // Serializes start/stop/FFI server lifecycle operations; NEVER acquired inside `dynamic_cb`.
    private let lifecycleLock = NSLock()

    // Short-lived state lock; NEVER held across FFI calls, Tailwind compilation, or network I/O.
    private let stateLock = NSLock()
    private var serversByRoot: [String: ManagedServer] = [:]
    private var lastKnownStatus = DevServerStatus(running: false)
    private var watcherPaused = false
    private var cachedViteClientJS: String?
    private var _onStatusChanged: (@Sendable (DevServerStatus) -> Void)?
    private var _onStatusesChanged: (@Sendable ([String: DevServerStatus]) -> Void)?

    private let logLock = NSLock()
    private var logRingBuffer: [String] = []

    private let watcherDispatchQueue = DispatchQueue(
        label: "app.vibearbor.ios.dev-server.watcher-hmr",
        qos: .userInitiated
    )

    private lazy var proxySession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.proxyTimeoutSeconds
        configuration.timeoutIntervalForResource = Self.proxyTimeoutSeconds * 2
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(
            configuration: configuration,
            delegate: ProxyRedirectValidatorDelegate(),
            delegateQueue: nil
        )
    }()

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    var onStatusChanged: (@Sendable (DevServerStatus) -> Void)? {
        get { stateLock.withLock { _onStatusChanged } }
        set { stateLock.withLock { _onStatusChanged = newValue } }
    }

    var onStatusesChanged: (@Sendable ([String: DevServerStatus]) -> Void)? {
        get { stateLock.withLock { _onStatusesChanged } }
        set { stateLock.withLock { _onStatusesChanged = newValue } }
    }

    init(
        ffiAdapter: RustRuntimeFFIAdapter = RustRuntimeFFIAdapter(),
        assetsDirectoryURL: URL? = Bundle.main.url(forResource: "BunRuntime", withExtension: nil)
    ) {
        self.ffiAdapter = ffiAdapter
        self.assetsDirectoryURL = assetsDirectoryURL
        self.tailwindHost = TailwindCompilerHost(
            assetsDirectoryURL: assetsDirectoryURL,
            moduleCompiler: ffiAdapter,
            candidateScanner: ffiAdapter
        )
    }

    deinit {
        stop()
        proxySession.invalidateAndCancel()
    }

    // MARK: - Server Lifecycle

    @discardableResult
    func start(config: DevServerConfig, extraEnv: [String: String] = [:]) -> DevServerStatus {
        let outcome: (status: DevServerStatus, snapshot: [String: DevServerStatus]) = lifecycleLock.withLock {
            let rawRoot = config.rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawRoot.isEmpty else {
                let errStatus = makeErrorStatus(
                    allowLAN: config.allowLAN,
                    rootPath: config.rootPath,
                    message: "DevServerConfig.rootPath must not be empty."
                )
                setLastKnownStatus(errStatus)
                appendLog("Start failed: empty rootPath")
                return (errStatus, snapshotStatusesLocked())
            }

            let normalizedRoot = Self.canonicalizePath(rawRoot)
            _ = stopServerLocked(forRootPath: normalizedRoot, emitUpdate: false)

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: normalizedRoot, isDirectory: &isDir), isDir.boolValue else {
                let errStatus = makeErrorStatus(
                    allowLAN: config.allowLAN,
                    rootPath: normalizedRoot,
                    message: "Workspace directory does not exist at '\(normalizedRoot)'."
                )
                setLastKnownStatus(errStatus)
                appendLog("Start failed: missing root directory \(normalizedRoot)")
                return (errStatus, snapshotStatusesLocked())
            }

            evictOldestServerIfNeededLocked(excludingRoot: normalizedRoot)

            let workspaceRoots = Self.normalizeWorkspaceRoots(
                config.workspaceRoots,
                primaryRoot: normalizedRoot
            )
            let tsconfigPath = Self.findTsconfigPath(in: normalizedRoot)
            let dotEnv = PackageScriptParser.loadDotEnv(rootPath: normalizedRoot, baseEnv: extraEnv)

            var mergedDefines: [String: String] = [
                "process.env.NODE_ENV": "\"development\"",
            ]
            for (key, value) in dotEnv.browserDefines {
                mergedDefines[key] = value
            }
            for (key, value) in config.defines {
                mergedDefines[key] = value
            }

            let prebundleOutDir = ((normalizedRoot as NSString)
                .appendingPathComponent("node_modules") as NSString)
                .appendingPathComponent(".vibearbor/deps")

            let pkgJSONPath = (normalizedRoot as NSString).appendingPathComponent("package.json")
            let hasPkgJSON = FileManager.default.fileExists(atPath: pkgJSONPath)
            if hasPkgJSON {
                let prebundleOpts = PrebundleOptions(
                    entryPoints: [],
                    projectRoot: normalizedRoot,
                    outDir: prebundleOutDir,
                    defines: mergedDefines
                )
                let report = ffiAdapter.prebundleDeps(
                    options: prebundleOpts,
                    workspaceRoots: workspaceRoots,
                    tsconfigPath: tsconfigPath,
                    force: nil
                )
                for warning in report.warnings {
                    appendLog("prebundle warning: \(warning)")
                }
                if report.exitCode != 0 {
                    appendLog("prebundle warning (non-fatal): \(report.error ?? "code \(report.exitCode)")")
                } else {
                    appendLog("prebundle ready (\(report.bundledFiles.count) file(s), hash: \(report.depHash ?? "-"))")
                }
            } else {
                appendLog("prebundle warning: no package.json at \(normalizedRoot); continuing without npm dependency prebundling")
            }

            let resolvedPublicDir = Self.resolvePublicDir(config.publicDir, rootPath: normalizedRoot)
            let isPaused = stateLock.withLock { watcherPaused }

            var rustConfig: [String: Any] = [
                "mode": "vite",
                "port": Int(config.port),
                "allowLan": config.allowLAN,
                "rootDir": normalizedRoot,
                "publicDir": resolvedPublicDir,
                "outDir": prebundleOutDir,
                "workspaceRoots": workspaceRoots,
                "proxyRules": config.proxyRules.map { ["prefix": $0.prefix] },
                "defines": mergedDefines,
                "watch": true,
                "watchIntervalMs": 600,
                "watcherPaused": isPaused,
                "replaceExisting": false,
                "autoIncrementPort": true,
            ]
            if let tsconfigPath {
                rustConfig["tsconfigPath"] = tsconfigPath
            }

            guard let cfgData = try? JSONSerialization.data(withJSONObject: rustConfig, options: [.withoutEscapingSlashes]),
                  let cfgJSON = String(data: cfgData, encoding: .utf8)
            else {
                let errStatus = makeErrorStatus(
                    allowLAN: config.allowLAN,
                    rootPath: normalizedRoot,
                    message: "Failed to serialize dev server configuration JSON."
                )
                setLastKnownStatus(errStatus)
                return (errStatus, snapshotStatusesLocked())
            }

            let ctxBox = CallbackContextBox(coordinator: self, rootPath: normalizedRoot)
            let retained = Unmanaged.passRetained(ctxBox)
            let initialStatus = makeErrorStatus(
                allowLAN: config.allowLAN,
                rootPath: normalizedRoot,
                message: "Starting..."
            )
            let managed = ManagedServer(
                rootPath: normalizedRoot,
                workspaceRoots: workspaceRoots,
                proxyRules: config.proxyRules,
                serverEnv: dotEnv.serverEnv,
                allowLAN: config.allowLAN,
                port: 0,
                trackedCSSURLs: [:],
                retainedCallbackBox: retained,
                status: initialStatus,
                lastActiveAt: Self.nowUptimeNanos(),
                bunServeHandler: nil,
                bunServeServerID: nil,
                bunServeStop: nil
            )
            stateLock.withLock {
                serversByRoot[normalizedRoot] = managed
            }

            let startOutcome = ffiAdapter.startDevServer(
                configJSON: cfgJSON,
                dynamicCallback: Self.devServerDynamicCallback,
                contextPointer: retained.toOpaque()
            )

            guard startOutcome.error == nil, startOutcome.boundPort > 0 else {
                let removed = stateLock.withLock {
                    serversByRoot.removeValue(forKey: normalizedRoot)
                }
                removed?.retainedCallbackBox?.release()
                let message = startOutcome.error ?? "Failed to start dev server."
                let errStatus = makeErrorStatus(
                    allowLAN: config.allowLAN,
                    rootPath: normalizedRoot,
                    message: message
                )
                setLastKnownStatus(errStatus)
                appendLog("Dev server failed: \(message)")
                return (errStatus, snapshotStatusesLocked())
            }

            let boundPort = startOutcome.boundPort
            let runningStatus = makeRunningStatus(
                port: boundPort,
                allowLAN: config.allowLAN,
                rootPath: normalizedRoot
            )
            stateLock.withLock {
                if var entry = serversByRoot[normalizedRoot] {
                    entry.port = boundPort
                    entry.status = runningStatus
                    entry.lastActiveAt = Self.nowUptimeNanos()
                    serversByRoot[normalizedRoot] = entry
                }
                lastKnownStatus = runningStatus
            }

            appendLog("Vite dev server started on \(runningStatus.urlString ?? "http://127.0.0.1:\(boundPort)") (root: \(normalizedRoot))")
            return (runningStatus, snapshotStatusesLocked())
        }

        emitStatus(outcome.status)
        emitStatuses(outcome.snapshot)
        return outcome.status
    }

    func start(request: DevServerLaunchRequest) async -> DevServerLaunchResult {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let effectiveRoot: String = {
            if request.mode == .preview {
                let distDir = (request.rootPath as NSString).appendingPathComponent("dist")
                let distIndex = (distDir as NSString).appendingPathComponent("index.html")
                if FileManager.default.fileExists(atPath: distIndex) {
                    return distDir
                }
            }
            return request.rootPath
        }()

        let config = DevServerConfig(
            rootPath: effectiveRoot,
            port: request.port,
            allowLAN: request.allowLAN,
            publicDir: request.publicDir,
            workspaceRoots: request.workspaceRoots,
            defines: request.defines,
            proxyRules: request.proxyRules
        )

        let status = await Task.detached(priority: .userInitiated) {
            self.start(config: config, extraEnv: request.extraEnv)
        }.value

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        return DevServerLaunchResult(
            started: status.running,
            port: status.port,
            urlString: status.urlString,
            lanURLString: status.lanURLString,
            durationMs: elapsedMs,
            errorMessage: status.lastError
        )
    }

    /// Starts the Rust HTTP server in `"bun_serve"` mode forwarding every HTTP request to `Bun.serve`'s JS `fetch(Request)`.
    func startBunServe(registration: BunServeRegistration) -> String? {
        let outcome: (status: DevServerStatus, snapshot: [String: DevServerStatus], error: String?) = lifecycleLock.withLock {
            let rawRoot = registration.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateRoot = rawRoot.isEmpty ? FileManager.default.temporaryDirectory.path : rawRoot
            let normalizedRoot = Self.canonicalizePath(candidateRoot)
            var isDir: ObjCBool = false
            let effectiveRoot: String
            if FileManager.default.fileExists(atPath: normalizedRoot, isDirectory: &isDir), isDir.boolValue {
                effectiveRoot = normalizedRoot
            } else {
                effectiveRoot = Self.canonicalizePath(FileManager.default.temporaryDirectory.path)
            }

            _ = stopServerLocked(forRootPath: effectiveRoot, emitUpdate: false)
            evictOldestServerIfNeededLocked(excludingRoot: effectiveRoot)

            let trimmedHost = registration.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowLAN = (trimmedHost == "0.0.0.0" || trimmedHost == "::" || trimmedHost == "[::]")

            let rustConfig: [String: Any] = [
                "mode": "bun_serve",
                "port": Int(registration.port),
                "allowLan": allowLAN,
                "rootDir": effectiveRoot,
                "publicDir": (effectiveRoot as NSString).appendingPathComponent("public"),
                "outDir": ((effectiveRoot as NSString).appendingPathComponent("node_modules") as NSString)
                    .appendingPathComponent(".vibearbor/deps"),
                "workspaceRoots": [effectiveRoot],
                "watch": false,
                "replaceExisting": false,
                "autoIncrementPort": true,
            ]

            guard let cfgData = try? JSONSerialization.data(withJSONObject: rustConfig, options: [.withoutEscapingSlashes]),
                  let cfgJSON = String(data: cfgData, encoding: .utf8)
            else {
                let errMsg = "Failed to serialize bun_serve configuration JSON."
                let errStatus = makeErrorStatus(allowLAN: allowLAN, rootPath: effectiveRoot, message: errMsg)
                setLastKnownStatus(errStatus)
                return (errStatus, snapshotStatusesLocked(), errMsg)
            }

            let ctxBox = CallbackContextBox(coordinator: self, rootPath: effectiveRoot)
            let retained = Unmanaged.passRetained(ctxBox)
            let initialStatus = makeErrorStatus(
                allowLAN: allowLAN,
                rootPath: effectiveRoot,
                message: "Starting..."
            )
            let serveHandler: @Sendable (DynamicHTTPRequest) -> DynamicHTTPResponse? = { request in
                let payload = BunServeRequestPayload(
                    method: request.method,
                    path: request.path,
                    query: request.query,
                    headers: request.headers,
                    body: request.body
                )
                guard let resp = registration.dispatchRequest(payload) else {
                    return DynamicHTTPResponse.json(["error": "Bun.serve handler is not active"], status: 503)
                }
                return DynamicHTTPResponse(
                    status: resp.status,
                    headers: resp.headers,
                    body: resp.body
                )
            }
            let managed = ManagedServer(
                rootPath: effectiveRoot,
                workspaceRoots: [effectiveRoot],
                proxyRules: [],
                serverEnv: [:],
                allowLAN: allowLAN,
                port: 0,
                trackedCSSURLs: [:],
                retainedCallbackBox: retained,
                status: initialStatus,
                lastActiveAt: Self.nowUptimeNanos(),
                bunServeHandler: serveHandler,
                bunServeServerID: registration.serverID,
                bunServeStop: registration.stopSession
            )
            stateLock.withLock {
                serversByRoot[effectiveRoot] = managed
            }

            let startOutcome = ffiAdapter.startDevServer(
                configJSON: cfgJSON,
                dynamicCallback: Self.devServerDynamicCallback,
                contextPointer: retained.toOpaque()
            )

            guard startOutcome.error == nil, startOutcome.boundPort > 0 else {
                let removed = stateLock.withLock {
                    serversByRoot.removeValue(forKey: effectiveRoot)
                }
                removed?.retainedCallbackBox?.release()
                let message = startOutcome.error ?? "Failed to start Bun.serve HTTP server."
                let errStatus = makeErrorStatus(allowLAN: allowLAN, rootPath: effectiveRoot, message: message)
                setLastKnownStatus(errStatus)
                appendLog("Bun.serve failed: \(message)")
                return (errStatus, snapshotStatusesLocked(), message)
            }

            let boundPort = startOutcome.boundPort
            registration.setBoundPort(boundPort)
            let runningStatus = makeRunningStatus(
                port: boundPort,
                allowLAN: allowLAN,
                rootPath: effectiveRoot
            )
            stateLock.withLock {
                if var entry = serversByRoot[effectiveRoot] {
                    entry.port = boundPort
                    entry.status = runningStatus
                    entry.lastActiveAt = Self.nowUptimeNanos()
                    serversByRoot[effectiveRoot] = entry
                }
                lastKnownStatus = runningStatus
            }

            appendLog("Bun.serve listening on \(runningStatus.urlString ?? "http://127.0.0.1:\(boundPort)") (root: \(effectiveRoot))")
            return (runningStatus, snapshotStatusesLocked(), nil)
        }

        emitStatus(outcome.status)
        emitStatuses(outcome.snapshot)
        return outcome.error
    }

    func stopBunServeIfMatching(serverID: Int) {
        let matchingRoot: String? = stateLock.withLock {
            serversByRoot.first(where: { $0.value.bunServeServerID == serverID })?.key
        }
        guard let matchingRoot else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.stop(rootPath: matchingRoot)
        }
    }

    /// Preserves the M0 lightweight loopback server for `M0SpikeDashboardView` when running outside a Vite project.
    @discardableResult
    func startLoopbackServer(
        port: UInt16,
        rootPath: String,
        allowLAN: Bool
    ) -> (statusCode: Int32, boundPort: UInt16, status: DevServerStatus) {
        let outcome: (statusCode: Int32, boundPort: UInt16, status: DevServerStatus, snapshot: [String: DevServerStatus]) = lifecycleLock.withLock {
            _ = stopAllServersLocked()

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
                nextStatus = makeRunningStatus(
                    port: boundPort,
                    allowLAN: allowLAN,
                    rootPath: rootPath
                )
                let canonRoot = rootPath.isEmpty ? rootPath : Self.canonicalizePath(rootPath)
                if !canonRoot.isEmpty {
                    let managed = ManagedServer(
                        rootPath: canonRoot,
                        workspaceRoots: [canonRoot],
                        proxyRules: [],
                        serverEnv: [:],
                        allowLAN: allowLAN,
                        port: boundPort,
                        trackedCSSURLs: [:],
                        retainedCallbackBox: nil,
                        status: nextStatus,
                        lastActiveAt: Self.nowUptimeNanos(),
                        bunServeHandler: nil,
                        bunServeServerID: nil,
                        bunServeStop: nil
                    )
                    stateLock.withLock {
                        serversByRoot[canonRoot] = managed
                    }
                }
                appendLog("Loopback HTTP server started on http://127.0.0.1:\(boundPort)")
            } else {
                nextStatus = makeErrorStatus(
                    allowLAN: allowLAN,
                    rootPath: rootPath,
                    message: "vibearbor_runtime_start_http_server failed with code \(rc)"
                )
                appendLog("Loopback HTTP server failed with code \(rc)")
            }
            setLastKnownStatus(nextStatus)
            return (rc, boundPort, nextStatus, snapshotStatusesLocked())
        }

        emitStatus(outcome.status)
        emitStatuses(outcome.snapshot)
        return (outcome.statusCode, outcome.boundPort, outcome.status)
    }

    func stop() {
        let outcome = lifecycleLock.withLock {
            (status: stopAllServersLocked(), snapshot: snapshotStatusesLocked())
        }
        emitStatus(outcome.status)
        emitStatuses(outcome.snapshot)
    }

    func stop(rootPath: String) {
        let normalizedRoot = Self.canonicalizePath(rootPath)
        let outcome = lifecycleLock.withLock { () -> (status: DevServerStatus?, snapshot: [String: DevServerStatus]) in
            let stopped = stopServerLocked(forRootPath: normalizedRoot, emitUpdate: false)
            return (stopped, snapshotStatusesLocked())
        }
        if let stopped = outcome.status {
            emitStatus(stopped)
        }
        emitStatuses(outcome.snapshot)
    }

    func stop(port: UInt16) {
        let outcome = lifecycleLock.withLock { () -> (status: DevServerStatus?, snapshot: [String: DevServerStatus]) in
            let matchingRoot = stateLock.withLock {
                serversByRoot.first(where: { $0.value.port == port })?.key
            }
            if let matchingRoot {
                let stopped = stopServerLocked(forRootPath: matchingRoot, emitUpdate: false)
                return (stopped, snapshotStatusesLocked())
            }
            ffiAdapter.stopHTTPServer(onPort: port)
            return (nil, snapshotStatusesLocked())
        }
        if let stopped = outcome.status {
            emitStatus(stopped)
        }
        emitStatuses(outcome.snapshot)
    }

    private func evictOldestServerIfNeededLocked(excludingRoot normalizedRoot: String) {
        while true {
            let victimRoot: String? = stateLock.withLock {
                guard serversByRoot.count >= Self.maxConcurrentServers else { return nil }
                return serversByRoot
                    .filter { $0.key != normalizedRoot }
                    .min(by: { $0.value.lastActiveAt < $1.value.lastActiveAt })?
                    .key
            }
            guard let victimRoot else { break }
            appendLog("Evicting oldest dev server (root: \(victimRoot)) at capacity \(Self.maxConcurrentServers).")
            _ = stopServerLocked(forRootPath: victimRoot, emitUpdate: false)
        }
    }

    @discardableResult
    private func stopAllServersLocked() -> DevServerStatus {
        let roots = stateLock.withLock { Array(serversByRoot.keys) }
        var lastStopped: DevServerStatus?
        for root in roots {
            if let stopped = stopServerLocked(forRootPath: root, emitUpdate: false) {
                lastStopped = stopped
            }
        }
        // Ensure any unmanaged M0 loopback listener is also stopped.
        ffiAdapter.stopHTTPServer()
        if let lastStopped {
            return lastStopped
        }
        let prevRoot = stateLock.withLock { lastKnownStatus.rootPath }
        let stoppedStatus = DevServerStatus(
            running: false,
            port: 0,
            allowLAN: false,
            rootPath: prevRoot,
            urlString: nil,
            lanURLString: nil,
            lastError: nil,
            hmrClientCount: 0,
            updatedAtMs: Self.nowMs()
        )
        setLastKnownStatus(stoppedStatus)
        return stoppedStatus
    }

    @discardableResult
    private func stopServerLocked(forRootPath rootPath: String, emitUpdate: Bool) -> DevServerStatus? {
        guard let removed = stateLock.withLock({ serversByRoot.removeValue(forKey: rootPath) }) else {
            return nil
        }

        // Wake any in-flight `Bun.serve` request waiters before joining Rust HTTP worker threads.
        removed.bunServeStop?()

        if removed.port > 0 {
            ffiAdapter.stopHTTPServer(onPort: removed.port)
        }
        // All Rust HTTP worker and stat-poll watcher threads for this port have been joined before releasing `cb_ctx`.
        removed.retainedCallbackBox?.release()

        let stoppedStatus = DevServerStatus(
            running: false,
            port: 0,
            allowLAN: false,
            rootPath: removed.rootPath,
            urlString: nil,
            lanURLString: nil,
            lastError: nil,
            hmrClientCount: 0,
            updatedAtMs: Self.nowMs()
        )
        setLastKnownStatus(stoppedStatus)
        appendLog("Dev server stopped (root: \(removed.rootPath)).")
        if emitUpdate {
            emitStatus(stoppedStatus)
            emitStatuses(snapshotStatusesLocked())
        }
        return stoppedStatus
    }

    func status() -> DevServerStatus {
        let candidate = stateLock.withLock { () -> DevServerStatus in
            if let mostRecent = serversByRoot.values
                .filter({ $0.status.running && $0.port > 0 })
                .max(by: { $0.lastActiveAt < $1.lastActiveAt })
            {
                return mostRecent.status
            }
            return lastKnownStatus
        }
        guard candidate.running, candidate.port > 0 else {
            return candidate
        }
        let clientCount = ffiAdapter.hmrClientCount(onPort: candidate.port)
        let canonRoot = Self.canonicalizePath(candidate.rootPath)
        return stateLock.withLock {
            guard var entry = serversByRoot[canonRoot],
                  entry.status.running,
                  entry.port == candidate.port,
                  entry.status.updatedAtMs == candidate.updatedAtMs
            else {
                return candidate
            }
            let updated = DevServerStatus(
                running: entry.status.running,
                port: entry.status.port,
                allowLAN: entry.status.allowLAN,
                rootPath: entry.status.rootPath,
                urlString: entry.status.urlString,
                lanURLString: entry.status.lanURLString,
                lastError: entry.status.lastError,
                hmrClientCount: clientCount,
                updatedAtMs: entry.status.updatedAtMs
            )
            entry.status = updated
            serversByRoot[canonRoot] = entry
            lastKnownStatus = updated
            return updated
        }
    }

    func status(forRootPath rootPath: String) -> DevServerStatus? {
        let canonRoot = Self.canonicalizePath(rootPath)
        let snapshot = stateLock.withLock { serversByRoot[canonRoot]?.status }
        guard let snapshot else { return nil }
        guard snapshot.running, snapshot.port > 0 else { return snapshot }
        let clientCount = ffiAdapter.hmrClientCount(onPort: snapshot.port)
        return stateLock.withLock {
            guard var entry = serversByRoot[canonRoot],
                  entry.status.running,
                  entry.port == snapshot.port,
                  entry.status.updatedAtMs == snapshot.updatedAtMs
            else {
                return snapshot
            }
            let updated = DevServerStatus(
                running: entry.status.running,
                port: entry.status.port,
                allowLAN: entry.status.allowLAN,
                rootPath: entry.status.rootPath,
                urlString: entry.status.urlString,
                lanURLString: entry.status.lanURLString,
                lastError: entry.status.lastError,
                hmrClientCount: clientCount,
                updatedAtMs: entry.status.updatedAtMs
            )
            entry.status = updated
            serversByRoot[canonRoot] = entry
            return updated
        }
    }

    func allStatuses() -> [DevServerStatus] {
        let entries = stateLock.withLock {
            serversByRoot.values
                .sorted { $0.lastActiveAt > $1.lastActiveAt }
                .map { ($0.rootPath, $0.status) }
        }
        var results: [DevServerStatus] = []
        results.reserveCapacity(entries.count)
        for (root, st) in entries {
            if st.running && st.port > 0 {
                let clientCount = ffiAdapter.hmrClientCount(onPort: st.port)
                let updated = stateLock.withLock { () -> DevServerStatus in
                    guard var entry = serversByRoot[root],
                          entry.status.running,
                          entry.port == st.port,
                          entry.status.updatedAtMs == st.updatedAtMs
                    else {
                        return st
                    }
                    let refreshed = DevServerStatus(
                        running: entry.status.running,
                        port: entry.status.port,
                        allowLAN: entry.status.allowLAN,
                        rootPath: entry.status.rootPath,
                        urlString: entry.status.urlString,
                        lanURLString: entry.status.lanURLString,
                        lastError: entry.status.lastError,
                        hmrClientCount: clientCount,
                        updatedAtMs: entry.status.updatedAtMs
                    )
                    entry.status = refreshed
                    serversByRoot[root] = entry
                    return refreshed
                }
                results.append(updated)
            } else {
                results.append(st)
            }
        }
        return results
    }

    func recentLogs(limit: Int = 100) -> [String] {
        logLock.withLock {
            Array(logRingBuffer.suffix(max(1, limit)))
        }
    }

    func setWatcherPaused(_ paused: Bool) {
        stateLock.withLock {
            watcherPaused = paused
        }
        ffiAdapter.setWatcherPaused(paused)
        appendLog("File watcher \(paused ? "paused" : "resumed").")
    }

    func evictCaches() {
        tailwindHost.evictCaches()
        RustRuntimeFFIAdapter.evictCaches()
        stateLock.withLock {
            cachedViteClientJS = nil
        }
        appendLog("Evicted Tailwind, OXC resolver, and asset caches.")
    }

    // MARK: - File Changes & HMR Pipeline

    @discardableResult
    func handleFilesChanged(paths: [String], rootPath: String? = nil) -> Int32 {
        let targetServers: [ManagedServer] = stateLock.withLock {
            if let rootPath {
                let canon = Self.canonicalizePath(rootPath)
                if let server = serversByRoot[canon], server.status.running, server.port > 0 {
                    return [server]
                }
                return []
            }
            return serversByRoot.values.filter { $0.status.running && $0.port > 0 }
        }
        guard !targetServers.isEmpty else {
            return 0
        }

        let allowRelativeFallback = (rootPath != nil || targetServers.count == 1)
        var totalProcessed: Int32 = 0

        for server in targetServers {
            let cleanedPaths = Self.filterAndNormalizeChangedPaths(
                paths,
                forRootPath: server.rootPath,
                allowRelative: allowRelativeFallback
            )
            guard !cleanedPaths.isEmpty else { continue }
            totalProcessed += Int32(cleanedPaths.count)

            ffiAdapter.notifyFilesChanged(onPort: server.port, paths: cleanedPaths)

            let hasCSSChange = cleanedPaths.contains { $0.lowercased().hasSuffix(".css") }
            let hasCodeOrAssetChange = cleanedPaths.contains { path in
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                return Self.codeOrAssetExtensions.contains(ext)
            }

            if hasCSSChange {
                let tracked = trackedStylesheetsForProject(rootPath: server.rootPath)
                var cssSucceeded = false
                for (fsPath, urlPath) in tracked {
                    let compiled = tailwindHost.compileStylesheet(
                        entryCSSPath: fsPath,
                        projectRoot: server.rootPath,
                        workspaceRoots: server.workspaceRoots,
                        changedPaths: cleanedPaths
                    )
                    if let err = compiled.error {
                        appendLog("CSS HMR error (\(urlPath)): \(err)")
                        broadcastHMRJSON([
                            "type": "error",
                            "message": "Tailwind CSS compilation failed for \(urlPath): \(err)",
                        ], onPort: server.port)
                    } else {
                        cssSucceeded = true
                        broadcastHMRJSON([
                            "type": "css-update",
                            "path": urlPath,
                            "css": compiled.css,
                            "ts": Self.nowMs(),
                        ], onPort: server.port)
                    }
                }
                if !cssSucceeded && tracked.isEmpty {
                    broadcastHMRJSON([
                        "type": "full-reload",
                        "paths": cleanedPaths,
                    ], onPort: server.port)
                }
            }

            if hasCodeOrAssetChange {
                // Pre-warm Tailwind v4 incremental compiler with new candidates from edited TSX/JSX/HTML
                // files before triggering `full-reload`, ensuring new utility classes are ready on reload.
                let tracked = trackedStylesheetsForProject(rootPath: server.rootPath)
                for (fsPath, _) in tracked {
                    _ = tailwindHost.compileStylesheet(
                        entryCSSPath: fsPath,
                        projectRoot: server.rootPath,
                        workspaceRoots: server.workspaceRoots,
                        changedPaths: cleanedPaths
                    )
                }
                broadcastHMRJSON([
                    "type": "full-reload",
                    "paths": cleanedPaths,
                ], onPort: server.port)
            }

            appendLog("Processed \(cleanedPaths.count) changed file(s) on :\(server.port): \(cleanedPaths.prefix(3).joined(separator: ", "))")
        }

        return totalProcessed
    }

    // MARK: - Dynamic Callback Dispatch

    fileprivate func handleDynamicCallbackJSON(_ requestJSON: String, rootPath: String) -> String? {
        guard let data = requestJSON.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = payload["kind"] as? String
        else {
            return encodeDynamicResponse(.json(["error": "Invalid dynamic callback request JSON"], status: 400))
        }

        switch kind {
        case "vite_client":
            return encodeDynamicResponse(handleViteClientRequest())

        case "css":
            return encodeDynamicResponse(handleCSSRequest(payload: payload, asModule: false, rootPath: rootPath))

        case "css_module":
            return encodeDynamicResponse(handleCSSRequest(payload: payload, asModule: true, rootPath: rootPath))

        case "dynamic_request":
            return encodeDynamicResponse(handleDynamicHTTPRequest(payload: payload, rootPath: rootPath))

        case "files_changed":
            let paths = payload["paths"] as? [String] ?? []
            if !paths.isEmpty {
                watcherDispatchQueue.async { [weak self] in
                    _ = self?.handleFilesChanged(paths: paths, rootPath: rootPath)
                }
            }
            return nil

        default:
            return encodeDynamicResponse(.json(["error": "Unsupported callback kind '\(kind)'"], status: 400))
        }
    }

    private func handleViteClientRequest() -> DynamicHTTPResponse {
        if let cached = stateLock.withLock({ cachedViteClientJS }) {
            return DynamicHTTPResponse(
                status: 200,
                headers: [
                    "Content-Type": "text/javascript; charset=utf-8",
                    "Cache-Control": "no-cache",
                ],
                body: Data(cached.utf8)
            )
        }

        guard let clientURL = assetsDirectoryURL?.appendingPathComponent("vite-client.js"),
              let contents = try? String(contentsOf: clientURL, encoding: .utf8)
        else {
            appendLog("Missing BunRuntime/vite-client.js in worker bundle")
            return DynamicHTTPResponse.text(
                "console.error('[VibeArbor] Missing BunRuntime/vite-client.js resource');\n",
                status: 500,
                contentType: "text/javascript; charset=utf-8"
            )
        }

        stateLock.withLock {
            cachedViteClientJS = contents
        }
        return DynamicHTTPResponse(
            status: 200,
            headers: [
                "Content-Type": "text/javascript; charset=utf-8",
                "Cache-Control": "no-cache",
            ],
            body: Data(contents.utf8)
        )
    }

    private func handleCSSRequest(payload: [String: Any], asModule: Bool, rootPath: String) -> DynamicHTTPResponse {
        let reqPath = (payload["path"] as? String) ?? "/index.css"
        let fsPath = (payload["fsPath"] as? String) ?? reqPath
        let canonicalFSPath = Self.canonicalizePath(fsPath)

        guard let serverState = stateLock.withLock({ () -> ManagedServer? in
            guard var entry = serversByRoot[rootPath] else { return nil }
            entry.trackedCSSURLs[canonicalFSPath] = reqPath
            entry.lastActiveAt = Self.nowUptimeNanos()
            serversByRoot[rootPath] = entry
            return entry
        }) else {
            return DynamicHTTPResponse.text(
                "/* Dev server is not active */\n",
                status: 503,
                contentType: asModule ? "text/javascript; charset=utf-8" : "text/css; charset=utf-8"
            )
        }

        let compiled = tailwindHost.compileStylesheet(
            entryCSSPath: canonicalFSPath,
            projectRoot: serverState.rootPath,
            workspaceRoots: serverState.workspaceRoots,
            changedPaths: nil
        )

        if let err = compiled.error {
            appendLog("CSS compile error (\(reqPath)): \(err)")
            let sanitized = err.replacingOccurrences(of: "*/", with: "* /")
            if asModule {
                let errLiteral = Self.jsonStringLiteral("CSS compilation failed for \(reqPath): \(err)") ?? "\"CSS error\""
                let jsBody = "console.error(\(errLiteral));\nexport default \"\";\n"
                return DynamicHTTPResponse(
                    status: 500,
                    headers: [
                        "Content-Type": "text/javascript; charset=utf-8",
                        "Cache-Control": "no-cache",
                    ],
                    body: Data(jsBody.utf8)
                )
            }
            return DynamicHTTPResponse(
                status: 500,
                headers: [
                    "Content-Type": "text/css; charset=utf-8",
                    "Cache-Control": "no-cache",
                ],
                body: Data("/* VibeArbor CSS compilation error:\n\(sanitized)\n*/\n".utf8)
            )
        }

        if asModule {
            let jsModule = tailwindHost.wrapAsViteCSSModule(css: compiled.css, urlPath: reqPath)
            return DynamicHTTPResponse(
                status: 200,
                headers: [
                    "Content-Type": "text/javascript; charset=utf-8",
                    "Cache-Control": "no-cache",
                ],
                body: Data(jsModule.utf8)
            )
        }

        return DynamicHTTPResponse(
            status: 200,
            headers: [
                "Content-Type": "text/css; charset=utf-8",
                "Cache-Control": "no-cache",
            ],
            body: Data(compiled.css.utf8)
        )
    }

    private func handleDynamicHTTPRequest(payload: [String: Any], rootPath: String) -> DynamicHTTPResponse {
        let method = ((payload["method"] as? String) ?? "GET").uppercased()
        let path = (payload["path"] as? String) ?? "/"
        let query = (payload["query"] as? String) ?? ""
        let headers = payload["headers"] as? [String: String] ?? [:]
        let bodyData = (payload["bodyBase64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()

        let request = DynamicHTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: bodyData
        )

        let serverState = stateLock.withLock { () -> ManagedServer? in
            guard var entry = serversByRoot[rootPath] else { return nil }
            entry.lastActiveAt = Self.nowUptimeNanos()
            serversByRoot[rootPath] = entry
            return entry
        }

        if let customServeHandler = serverState?.bunServeHandler, let response = customServeHandler(request) {
            return response
        }

        guard let serverState else {
            return DynamicHTTPResponse.json(["error": "Dev server not active"], status: 503)
        }

        if let matchedRule = Self.matchProxyRule(path: path, rules: serverState.proxyRules) {
            return forwardProxyRequest(request, rule: matchedRule)
        }

        if (method == "GET" || method == "HEAD"),
           path == "/api" || path.hasPrefix("/api/"),
           let apiFile = resolveLocalAPIFile(for: path, rootPath: serverState.rootPath)
        {
            return executeLocalAPIHandler(
                filePath: apiFile,
                request: request,
                serverState: serverState
            )
        }

        return DynamicHTTPResponse.json(["error": "Not Found", "path": path], status: 404)
    }

    // MARK: - Proxy Forwarding

    private func forwardProxyRequest(_ request: DynamicHTTPRequest, rule: DevServerProxyRule) -> DynamicHTTPResponse {
        guard var baseComponents = URLComponents(string: rule.target),
              let scheme = baseComponents.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = baseComponents.host,
              !host.isEmpty
        else {
            return DynamicHTTPResponse.json(["error": "Invalid proxy target URL '\(rule.target)'"], status: 502)
        }

        let rewrittenPath = Self.rewriteProxyPath(request.path, rule: rule)
        let basePath = baseComponents.path == "/" ? "" : baseComponents.path
        let combinedPath: String
        if rewrittenPath.hasPrefix("/") {
            combinedPath = basePath + rewrittenPath
        } else if rewrittenPath.isEmpty {
            combinedPath = basePath.isEmpty ? "/" : basePath
        } else {
            combinedPath = basePath + "/" + rewrittenPath
        }
        baseComponents.path = combinedPath.isEmpty ? "/" : combinedPath

        if !request.query.isEmpty {
            let strippedQuery = request.query.hasPrefix("?") ? String(request.query.dropFirst()) : request.query
            if let existing = baseComponents.percentEncodedQuery, !existing.isEmpty {
                baseComponents.percentEncodedQuery = "\(existing)&\(strippedQuery)"
            } else {
                baseComponents.percentEncodedQuery = strippedQuery
            }
        }

        guard let targetURL = baseComponents.url,
              let targetHost = targetURL.host,
              !targetHost.isEmpty
        else {
            return DynamicHTTPResponse.json(["error": "Failed to build proxy URL"], status: 502)
        }
        if FetchURLSecurityPolicy.isBlockedInitialProxyHost(targetHost) {
            return DynamicHTTPResponse.json(
                ["error": "Proxy target host '\(targetHost)' is blocked by SSRF policy"],
                status: 502
            )
        }

        var urlRequest = URLRequest(url: targetURL, timeoutInterval: Self.proxyTimeoutSeconds)
        urlRequest.httpMethod = request.method
        for (key, value) in request.headers {
            let lower = key.lowercased()
            if Self.hopByHopHeaders.contains(lower) || lower == "accept-encoding" {
                continue
            }
            if lower == "host" && rule.changeOrigin {
                continue
            }
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !request.body.isEmpty && request.method != "GET" && request.method != "HEAD" {
            urlRequest.httpBody = request.body
        }

        final class ProxyResultBox: @unchecked Sendable {
            var response: DynamicHTTPResponse?
        }

        let box = ProxyResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let initialIsLoopback = FetchURLSecurityPolicy.isLoopbackHost(targetHost)
        let task = proxySession.dataTask(with: urlRequest) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                box.response = DynamicHTTPResponse.json(
                    ["error": "Proxy upstream error: \(error.localizedDescription)"],
                    status: 502
                )
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                box.response = DynamicHTTPResponse.json(["error": "Invalid upstream response"], status: 502)
                return
            }
            if let finalURL = httpResponse.url, let finalHost = finalURL.host {
                let blockedPrivate = !FetchURLSecurityPolicy.isSameOrigin(targetURL, finalURL)
                    && FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(finalHost)
                let blockedLoopbackRedirect = !initialIsLoopback
                    && FetchURLSecurityPolicy.isLoopbackHost(finalHost)
                    && !FetchURLSecurityPolicy.isSameOrigin(targetURL, finalURL)
                if blockedPrivate || blockedLoopbackRedirect {
                    box.response = DynamicHTTPResponse.json(
                        ["error": "Proxy redirect target blocked by SSRF policy"],
                        status: 502
                    )
                    return
                }
            }
            var responseHeaders: [String: String] = [:]
            for (rawKey, rawValue) in httpResponse.allHeaderFields {
                guard let key = rawKey as? String, let val = rawValue as? String else { continue }
                let lower = key.lowercased()
                if Self.hopByHopHeaders.contains(lower) || lower == "content-encoding" {
                    continue
                }
                responseHeaders[key] = val
            }
            box.response = DynamicHTTPResponse(
                status: httpResponse.statusCode,
                headers: responseHeaders,
                body: data ?? Data()
            )
        }
        task.resume()

        let waitResult = semaphore.wait(timeout: .now() + Self.proxyTimeoutSeconds + 2.0)
        if waitResult == .timedOut {
            task.cancel()
            return DynamicHTTPResponse.json(["error": "Proxy upstream request timed out"], status: 504)
        }
        return box.response ?? DynamicHTTPResponse.json(["error": "Empty proxy response"], status: 502)
    }

    // MARK: - Local Vercel-Style `api/*.ts` Handler

    private func resolveLocalAPIFile(for urlPath: String, rootPath: String) -> String? {
        SandboxPolicy.resolveConfinedAPIFile(for: urlPath, rootPath: rootPath)
    }

    private func executeLocalAPIHandler(
        filePath: String,
        request: DynamicHTTPRequest,
        serverState: ManagedServer
    ) -> DynamicHTTPResponse {
        let sentinel = "__VA_API_RESP__:"
        let reqMeta: [String: Any] = [
            "method": request.method,
            "path": request.path,
            "query": request.query,
            "url": request.query.isEmpty ? request.path : "\(request.path)?\(request.query)",
            "headers": request.headers,
        ]
        guard let reqJSONData = try? JSONSerialization.data(withJSONObject: reqMeta, options: [.withoutEscapingSlashes]),
              let reqJSON = String(data: reqJSONData, encoding: .utf8),
              let fileLiteral = Self.jsonStringLiteral(filePath),
              let sentinelLiteral = Self.jsonStringLiteral(sentinel)
        else {
            return DynamicHTTPResponse.json(["error": "Failed to encode API request metadata"], status: 500)
        }

        let wrapperScript = """
        (function() {
          const __reqMeta = \(reqJSON);
          const __targetFile = \(fileLiteral);
          const __sentinel = \(sentinelLiteral);
          function __parseQuery(qs) {
            const out = {};
            if (!qs) return out;
            const clean = qs.startsWith("?") ? qs.slice(1) : qs;
            for (const part of clean.split("&")) {
              if (!part) continue;
              const eq = part.indexOf("=");
              const k = decodeURIComponent((eq >= 0 ? part.slice(0, eq) : part).replace(/\\+/g, " "));
              const v = eq >= 0 ? decodeURIComponent(part.slice(eq + 1).replace(/\\+/g, " ")) : "";
              out[k] = v;
            }
            return out;
          }
          function __emit(status, headers, bodyData) {
            let b64 = "";
            if (bodyData !== undefined && bodyData !== null) {
              if (typeof Buffer !== "undefined") {
                if (bodyData instanceof ArrayBuffer) {
                  b64 = Buffer.from(new Uint8Array(bodyData)).toString("base64");
                } else if (ArrayBuffer.isView(bodyData)) {
                  b64 = Buffer.from(bodyData).toString("base64");
                } else {
                  b64 = Buffer.from(String(bodyData), "utf8").toString("base64");
                }
              }
            }
            console.log(__sentinel + JSON.stringify({
              status: status || 200,
              headers: headers || {},
              bodyBase64: b64
            }));
          }

          let __sent = false;
          const __resHeaders = {};
          const __res = {
            statusCode: 200,
            status(code) { this.statusCode = Number(code) || 200; return this; },
            setHeader(k, v) { __resHeaders[String(k)] = String(v); return this; },
            getHeader(k) { return __resHeaders[String(k)]; },
            json(obj) {
              if (__sent) return this;
              __sent = true;
              if (!__resHeaders["Content-Type"] && !__resHeaders["content-type"]) {
                __resHeaders["Content-Type"] = "application/json; charset=utf-8";
              }
              __emit(this.statusCode, __resHeaders, JSON.stringify(obj));
              return this;
            },
            send(body) {
              if (__sent) return this;
              __sent = true;
              if (body !== null && typeof body === "object" && !(body instanceof Uint8Array) && !(body instanceof ArrayBuffer)) {
                if (!__resHeaders["Content-Type"] && !__resHeaders["content-type"]) {
                  __resHeaders["Content-Type"] = "application/json; charset=utf-8";
                }
                __emit(this.statusCode, __resHeaders, JSON.stringify(body));
              } else {
                if (!__resHeaders["Content-Type"] && !__resHeaders["content-type"]) {
                  __resHeaders["Content-Type"] = "text/plain; charset=utf-8";
                }
                __emit(this.statusCode, __resHeaders, body);
              }
              return this;
            },
            end(body) {
              if (__sent) return this;
              __sent = true;
              __emit(this.statusCode, __resHeaders, body || "");
              return this;
            }
          };

          const __req = {
            method: __reqMeta.method,
            url: __reqMeta.url,
            path: __reqMeta.path,
            query: __parseQuery(__reqMeta.query),
            headers: __reqMeta.headers || {}
          };

          const __mod = require(__targetFile);
          const __methodName = __reqMeta.method;
          let __fn = null;
          let __isWebHandler = false;
          if (__mod && typeof __mod[__methodName] === "function") {
            __fn = __mod[__methodName];
            __isWebHandler = true;
          } else if (__methodName === "HEAD" && __mod && typeof __mod.GET === "function") {
            __fn = __mod.GET;
            __isWebHandler = true;
          } else if (__mod && __mod.default && typeof __mod.default.fetch === "function") {
            __fn = __mod.default.fetch.bind(__mod.default);
            __isWebHandler = true;
          } else if (__mod && typeof __mod.default === "function") {
            __fn = __mod.default;
          } else if (typeof __mod === "function") {
            __fn = __mod;
          }

          if (!__fn) {
            __emit(405, { "Content-Type": "application/json; charset=utf-8" }, JSON.stringify({ error: "Method Not Allowed" }));
            return;
          }

          Promise.resolve(__isWebHandler ? __fn(__req) : __fn(__req, __res))
            .then(async (ret) => {
              if (__sent) return;
              if (ret && typeof ret === "object" && typeof ret.status === "number") {
                const hdrs = {};
                if (ret.headers && typeof ret.headers.forEach === "function") {
                  ret.headers.forEach((v, k) => { hdrs[k] = v; });
                } else if (ret.headers && typeof ret.headers === "object") {
                  Object.assign(hdrs, ret.headers);
                }
                let bodyBuf = "";
                if (typeof ret.arrayBuffer === "function") {
                  bodyBuf = await ret.arrayBuffer();
                } else if (typeof ret.text === "function") {
                  bodyBuf = await ret.text();
                } else if (ret.body !== undefined) {
                  bodyBuf = ret.body;
                }
                __sent = true;
                __emit(ret.status, hdrs, bodyBuf);
                return;
              }
              if (ret !== undefined) {
                __res.send(ret);
              } else {
                __res.end("");
              }
            })
            .catch((err) => {
              if (__sent) return;
              __sent = true;
              __emit(500, { "Content-Type": "application/json; charset=utf-8" }, JSON.stringify({ error: String(err && err.message ? err.message : err) }));
            });
        })();
        """

        var runtimeEnv = serverState.serverEnv
        runtimeEnv["VIBEARBOR_SANDBOX_ROOT"] = serverState.rootPath

        let runtime = VibeArborJSRuntime(
            moduleCompiler: ffiAdapter,
            archiveExtractor: ffiAdapter
        )
        let result = runtime.execute(
            argv: ["bun", "eval", wrapperScript],
            cwd: serverState.rootPath,
            env: runtimeEnv
        )

        guard result.exitCode == 0 else {
            appendLog("API handler error (\(filePath)): \(result.stderr)")
            return DynamicHTTPResponse.json(
                ["error": "API handler execution failed", "detail": result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)],
                status: 500
            )
        }

        let lines = result.stdout.components(separatedBy: .newlines)
        guard let respLine = lines.last(where: { $0.hasPrefix(sentinel) }) else {
            return DynamicHTTPResponse.json(
                ["error": "API handler produced no response"],
                status: 500
            )
        }

        let jsonStr = String(respLine.dropFirst(sentinel.count))
        guard let respData = jsonStr.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
        else {
            return DynamicHTTPResponse.json(["error": "Invalid API handler response payload"], status: 500)
        }

        let status = parsed["status"] as? Int ?? 200
        let headers = parsed["headers"] as? [String: String] ?? [:]
        let body: Data
        if request.method == "HEAD" {
            body = Data()
        } else if let b64 = parsed["bodyBase64"] as? String {
            body = Data(base64Encoded: b64) ?? Data()
        } else {
            body = Data()
        }
        return DynamicHTTPResponse(status: status, headers: headers, body: body)
    }

    // MARK: - Helpers

    private func trackedStylesheetsForProject(rootPath: String) -> [(fsPath: String, urlPath: String)] {
        let canonRoot = Self.canonicalizePath(rootPath)
        let existing = stateLock.withLock { serversByRoot[canonRoot]?.trackedCSSURLs ?? [:] }
        if !existing.isEmpty {
            return existing.map { ($0.key, $0.value) }.sorted { $0.urlPath < $1.urlPath }
        }
        let candidates = [
            ("src/index.css", "/src/index.css"),
            ("src/app.css", "/src/app.css"),
            ("src/main.css", "/src/main.css"),
            ("app/globals.css", "/app/globals.css"),
            ("styles/globals.css", "/styles/globals.css"),
        ]
        for (relPath, urlPath) in candidates {
            let full = (canonRoot as NSString).appendingPathComponent(relPath)
            if FileManager.default.fileExists(atPath: full) {
                let canon = Self.canonicalizePath(full)
                stateLock.withLock {
                    serversByRoot[canonRoot]?.trackedCSSURLs[canon] = urlPath
                }
                return [(canon, urlPath)]
            }
        }
        return []
    }

    private func broadcastHMRJSON(_ object: [String: Any], onPort port: UInt16) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        ffiAdapter.hmrBroadcast(onPort: port, jsonPayload: json)
    }

    private func encodeDynamicResponse(_ response: DynamicHTTPResponse) -> String? {
        var filteredHeaders: [String: String] = [:]
        for (k, v) in response.headers {
            if !Self.hopByHopHeaders.contains(k.lowercased()) {
                filteredHeaders[k] = v
            }
        }
        let payload: [String: Any] = [
            "status": response.status,
            "headers": filteredHeaders,
            "bodyBase64": response.body.base64EncodedString(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return json
    }

    private func makeRunningStatus(port: UInt16, allowLAN: Bool, rootPath: String) -> DevServerStatus {
        let lanURLString: String? = allowLAN
            ? "http://\(LocalNetworkAddressResolver.currentIPv4Address() ?? "0.0.0.0"):\(port)"
            : nil
        return DevServerStatus(
            running: true,
            port: port,
            allowLAN: allowLAN,
            rootPath: rootPath,
            urlString: "http://127.0.0.1:\(port)",
            lanURLString: lanURLString,
            lastError: nil,
            hmrClientCount: ffiAdapter.hmrClientCount(onPort: port),
            updatedAtMs: Self.nowMs()
        )
    }

    private func makeErrorStatus(allowLAN: Bool, rootPath: String, message: String) -> DevServerStatus {
        DevServerStatus(
            running: false,
            port: 0,
            allowLAN: allowLAN,
            rootPath: rootPath,
            urlString: nil,
            lanURLString: nil,
            lastError: message,
            hmrClientCount: 0,
            updatedAtMs: Self.nowMs()
        )
    }

    private func setLastKnownStatus(_ status: DevServerStatus) {
        stateLock.withLock {
            lastKnownStatus = status
        }
    }

    private func snapshotStatusesLocked() -> [String: DevServerStatus] {
        stateLock.withLock {
            serversByRoot.mapValues(\.status)
        }
    }

    private func emitStatus(_ status: DevServerStatus) {
        let handler = stateLock.withLock { _onStatusChanged }
        handler?(status)
    }

    private func emitStatuses(_ snapshot: [String: DevServerStatus]) {
        let handler = stateLock.withLock { _onStatusesChanged }
        handler?(snapshot)
    }

    private func appendLog(_ message: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        let line = "[\(timestamp)] \(message)"
        logLock.withLock {
            logRingBuffer.append(line)
            if logRingBuffer.count > Self.maxLogLines {
                logRingBuffer.removeFirst(logRingBuffer.count - Self.maxLogLines)
            }
        }
    }

    private static func canonicalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func normalizeWorkspaceRoots(_ roots: [String], primaryRoot: String) -> [String] {
        var result = [primaryRoot]
        var seen: Set<String> = [primaryRoot]
        for raw in roots where !raw.isEmpty {
            let norm = canonicalizePath(raw)
            if seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        return result
    }

    private static func findTsconfigPath(in rootPath: String) -> String? {
        let candidate = (rootPath as NSString).appendingPathComponent("tsconfig.json")
        return FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }

    private static func resolvePublicDir(_ publicDir: String?, rootPath: String) -> String {
        if let publicDir, !publicDir.isEmpty {
            if (publicDir as NSString).isAbsolutePath {
                return publicDir
            }
            return (rootPath as NSString).appendingPathComponent(publicDir)
        }
        return (rootPath as NSString).appendingPathComponent("public")
    }

    private static func filterAndNormalizeChangedPaths(
        _ paths: [String],
        forRootPath rootPath: String,
        allowRelative: Bool
    ) -> [String] {
        let canonRoot = canonicalizePath(rootPath)
        let rootPrefix = canonRoot.hasSuffix("/") ? canonRoot : canonRoot + "/"
        var seen: Set<String> = []
        var output: [String] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let abs: String
            if (trimmed as NSString).isAbsolutePath {
                abs = canonicalizePath(trimmed)
                guard abs == canonRoot || abs.hasPrefix(rootPrefix) else {
                    continue
                }
            } else {
                guard allowRelative else { continue }
                abs = canonicalizePath((canonRoot as NSString).appendingPathComponent(trimmed))
                guard abs == canonRoot || abs.hasPrefix(rootPrefix) else {
                    continue
                }
            }
            if seen.insert(abs).inserted {
                output.append(abs)
            }
        }
        return output
    }

    private static func matchProxyRule(path: String, rules: [DevServerProxyRule]) -> DevServerProxyRule? {
        let sorted = rules.sorted { $0.prefix.count > $1.prefix.count }
        for rule in sorted {
            let prefix = rule.prefix
            guard !prefix.isEmpty else { continue }
            let normalizedPrefix = prefix.hasPrefix("/") ? prefix : "/" + prefix
            if path == normalizedPrefix {
                return rule
            }
            let slashPrefix = normalizedPrefix.hasSuffix("/") ? normalizedPrefix : normalizedPrefix + "/"
            if path.hasPrefix(slashPrefix) {
                return rule
            }
        }
        return nil
    }

    private static func rewriteProxyPath(_ path: String, rule: DevServerProxyRule) -> String {
        guard let rewrite = rule.rewritePrefix else {
            return path
        }
        let normalizedPrefix = rule.prefix.hasPrefix("/") ? rule.prefix : "/" + rule.prefix
        let suffix = String(path.dropFirst(normalizedPrefix.count))
        if rewrite.isEmpty {
            return suffix.isEmpty ? "/" : (suffix.hasPrefix("/") ? suffix : "/" + suffix)
        }
        let normRewrite = rewrite.hasPrefix("/") ? rewrite : "/" + rewrite
        if suffix.isEmpty {
            return normRewrite
        }
        if normRewrite.hasSuffix("/") && suffix.hasPrefix("/") {
            return String(normRewrite.dropLast()) + suffix
        }
        if !normRewrite.hasSuffix("/") && !suffix.hasPrefix("/") {
            return normRewrite + "/" + suffix
        }
        return normRewrite + suffix
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2
        else {
            return nil
        }
        return String(arrStr.dropFirst().dropLast())
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func nowUptimeNanos() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    // MARK: - C Callback Trampoline

    private static let devServerDynamicCallback: VibeArborDynamicRequestCallback = { cbCtx, requestJSONPtr in
        guard let cbCtx else { return nil }
        let box = Unmanaged<CallbackContextBox>.fromOpaque(cbCtx).takeUnretainedValue()
        guard let coordinator = box.coordinator else { return nil }
        let requestJSON = String(cString: requestJSONPtr)
        guard let responseJSON = coordinator.handleDynamicCallbackJSON(requestJSON, rootPath: box.rootPath) else {
            return nil
        }
        return responseJSON.withCString { cStr in
            Darwin.strdup(cStr)
        }
    }
}

private final class ProxyRedirectValidatorDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let sanitized = FetchURLSecurityPolicy.validateProxyRedirect(
            initialURL: task.originalRequest?.url,
            currentURL: task.currentRequest?.url,
            redirectRequest: request
        )
        completionHandler(sanitized)
    }
}
