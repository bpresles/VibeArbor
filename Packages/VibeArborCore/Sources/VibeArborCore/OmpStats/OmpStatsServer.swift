import Foundation
import Network

public enum OmpStatsServerError: Error, Sendable, Equatable {
    case invalidPort
    case listenerFailed(String)
    case stopped
}

/// Pure-Swift loopback HTTP/1.1 + SSE server serving the upstream `omp stats` React client
/// and JSON APIs strictly on `127.0.0.1` via Apple `Network.framework`.
public final class OmpStatsServer: @unchecked Sendable {
    public let store: OmpStatsStore

    private let networkQueue = DispatchQueue(label: "com.vibearbor.ompstats.network", qos: .userInitiated)
    private let lock = NSLock()

    private var listener: NWListener?
    private var boundPort: UInt16?
    private var startTask: Task<URL, Error>?
    private var heartbeatTask: Task<Void, Never>?
    private var activeConnections: [ObjectIdentifier: ClientConnection] = [:]
    private var sseClients: [ObjectIdentifier: ClientConnection] = [:]

    private static let dashboardHeaderName = "X-Omp-Stats-Dashboard"
    private static let dashboardHeaderValue = "2"
    private static let hostnameHeaderName = "X-Omp-Stats-Hostname"
    private static let hostnameHeaderValue = "127.0.0.1"

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 1024 * 1024
    private static let heartbeatIntervalNanoseconds: UInt64 = 15_000_000_000

    private static let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    public init(store: OmpStatsStore) {
        self.store = store
    }

    public convenience init(sessionsDirectory: URL) {
        self.init(store: OmpStatsStore(sessionsDirectory: sessionsDirectory))
    }

    deinit {
        stop()
    }

    /// Current dashboard URL when the server is running (`http://127.0.0.1:<port>/#/overview?range=24h`).
    public var currentURL: URL? {
        lock.withLock {
            guard let port = boundPort, listener != nil else { return nil }
            return Self.makeDashboardURL(port: port)
        }
    }

    /// Starts the loopback server if not already running, falling back to an ephemeral port on `EADDRINUSE`.
    public func start(preferredPort: UInt16 = 3847) async throws -> URL {
        if let existingURL = currentURL {
            return existingURL
        }

        let task: Task<URL, Error> = lock.withLock {
            if let existing = startTask {
                return existing
            }
            let created = Task<URL, Error> { [weak self] in
                guard let self else { throw OmpStatsServerError.stopped }
                return try await self.performStart(preferredPort: preferredPort)
            }
            startTask = created
            return created
        }

        defer {
            lock.withLock {
                if startTask == task {
                    startTask = nil
                }
            }
        }

        return try await task.value
    }

    /// Stops the listener, heartbeat task, and all open HTTP/SSE connections.
    public func stop() {
        let (listenerToStop, heartbeat, connections): (NWListener?, Task<Void, Never>?, [ClientConnection]) = lock.withLock {
            let l = listener
            let hb = heartbeatTask
            let conns = Array(activeConnections.values)
            listener = nil
            boundPort = nil
            heartbeatTask = nil
            activeConnections.removeAll()
            sseClients.removeAll()
            return (l, hb, conns)
        }

        heartbeat?.cancel()
        listenerToStop?.stateUpdateHandler = nil
        listenerToStop?.newConnectionHandler = nil
        listenerToStop?.cancel()
        for conn in connections {
            conn.close()
        }
    }

    /// Triggers an asynchronous session re-scan and notifies connected SSE clients.
    public func requestSync() {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.syncNow()
        }
    }

    /// Notifies the server that session files changed on disk; re-scans and broadcasts via SSE.
    public func notifySessionsChanged() {
        requestSync()
    }

    /// Synchronously awaits a store re-scan and broadcasts the latest status to SSE clients.
    @discardableResult
    public func syncNow() async -> OmpStatsLiveStatus {
        let status = await store.sync()
        await broadcastSSEStatus(status)
        return status
    }

    // MARK: - Listener Lifecycle

    private func performStart(preferredPort: UInt16) async throws -> URL {
        _ = await store.sync()

        let (startedListener, port): (NWListener, UInt16)
        do {
            (startedListener, port) = try await bindLoopbackListener(port: preferredPort)
        } catch let error as POSIXError where error.code == .EADDRINUSE && preferredPort != 0 {
            (startedListener, port) = try await bindLoopbackListener(port: 0)
        } catch let nwError as NWError where Self.isAddressInUse(nwError) && preferredPort != 0 {
            (startedListener, port) = try await bindLoopbackListener(port: 0)
        }

        let shouldStartHeartbeat: Bool = lock.withLock {
            if let existingPort = boundPort, listener != nil {
                startedListener.cancel()
                _ = existingPort
                return false
            }
            listener = startedListener
            boundPort = port
            return true
        }

        if shouldStartHeartbeat {
            let hb = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: Self.heartbeatIntervalNanoseconds)
                    guard !Task.isCancelled, let self else { break }
                    self.sendSSEHeartbeat()
                }
            }
            lock.withLock {
                heartbeatTask?.cancel()
                heartbeatTask = hb
            }
        }

        let finalPort = lock.withLock { boundPort ?? port }
        return Self.makeDashboardURL(port: finalPort)
    }

    private func bindLoopbackListener(port: UInt16) async throws -> (NWListener, UInt16) {
        let parameters = NWParameters.tcp
        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: port) {
            nwPort = explicit
        } else {
            throw OmpStatsServerError.invalidPort
        }

        // Bind strictly to 127.0.0.1 — never 0.0.0.0.
        // Omit acceptLocalOnly because iOS Simulator WebKit.Networking XPC connections to 127.0.0.1
        // get reset with ECONNRESET when acceptLocalOnly is enabled on NWListener.
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        parameters.allowLocalEndpointReuse = true

        let candidate = try NWListener(using: parameters)

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()

            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let candidate else { return }
                switch state {
                case .ready:
                    guard resumed.markIfFirst() else { return }
                    let actualPort = candidate.port?.rawValue ?? port
                    candidate.stateUpdateHandler = { [weak self] newState in
                        if case .failed = newState {
                            self?.handleListenerFailure()
                        }
                    }
                    continuation.resume(returning: (candidate, actualPort))

                case .failed(let error):
                    guard resumed.markIfFirst() else { return }
                    candidate.cancel()
                    continuation.resume(throwing: error)

                case .waiting(let error) where Self.isAddressInUse(error):
                    guard resumed.markIfFirst() else { return }
                    candidate.cancel()
                    continuation.resume(throwing: error)

                case .cancelled:
                    guard resumed.markIfFirst() else { return }
                    continuation.resume(throwing: OmpStatsServerError.stopped)

                default:
                    break
                }
            }

            candidate.newConnectionHandler = { [weak self] nwConnection in
                self?.acceptConnection(nwConnection)
            }

            candidate.start(queue: networkQueue)
        }
    }

    private func handleListenerFailure() {
        stop()
    }

    private static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error {
            return code == .EADDRINUSE
        }
        return false
    }

    private static func makeDashboardURL(port: UInt16) -> URL {
        URL(string: "http://127.0.0.1:\(port)/#/overview?range=24h")!
    }

    // MARK: - Connection Handling

    private func acceptConnection(_ nwConnection: NWConnection) {
        let client = ClientConnection(connection: nwConnection, queue: networkQueue)
        let key = ObjectIdentifier(client)
        lock.withLock {
            activeConnections[key] = client
        }

        client.onClose = { [weak self] closed in
            self?.removeConnection(closed)
        }
        client.onRequest = { [weak self] conn, request in
            guard let self else {
                conn.close()
                return
            }
            Task {
                await self.handleRequest(request, on: conn)
            }
        }
        client.start()
    }

    private func removeConnection(_ client: ClientConnection) {
        let key = ObjectIdentifier(client)
        lock.withLock {
            activeConnections.removeValue(forKey: key)
            sseClients.removeValue(forKey: key)
        }
    }

    // MARK: - HTTP Request Routing

    private func handleRequest(_ request: HTTPRequestData, on connection: ClientConnection) async {
        // DNS-rebinding Host header guard
        guard Self.isAllowedHostHeader(request.headerValue("host")) else {
            let body = Data("Host not allowed\n".utf8)
            await sendResponse(
                status: 403,
                reason: "Forbidden",
                contentType: "text/plain; charset=utf-8",
                body: body,
                closeAfter: true,
                on: connection
            )
            return
        }

        if request.method == "OPTIONS" {
            await sendEmptyResponse(status: 204, reason: "No Content", closeAfter: request.wantsClose, on: connection)
            return
        }

        let path = request.path

        if path == "/api/events" {
            await openSSEStream(request: request, on: connection)
            return
        }

        if path.hasPrefix("/api/") {
            let result = await handleAPIRequest(request)
            await sendResponse(
                status: result.status,
                reason: Self.reasonPhrase(for: result.status),
                contentType: result.contentType,
                extraHeaders: result.extraHeaders,
                body: result.body,
                includeBody: request.method != "HEAD",
                closeAfter: request.wantsClose,
                on: connection
            )
            return
        }

        let staticResult = handleStaticRequest(path: path)
        await sendResponse(
            status: staticResult.status,
            reason: Self.reasonPhrase(for: staticResult.status),
            contentType: staticResult.contentType,
            body: staticResult.body,
            includeBody: request.method != "HEAD",
            closeAfter: request.wantsClose,
            on: connection
        )
    }

    private struct HTTPResult: Sendable {
        let status: Int
        let contentType: String
        let extraHeaders: [(String, String)]
        let body: Data

        init(
            status: Int = 200,
            contentType: String = "application/json; charset=utf-8",
            extraHeaders: [(String, String)] = [],
            body: Data = Data()
        ) {
            self.status = status
            self.contentType = contentType
            self.extraHeaders = extraHeaders
            self.body = body
        }
    }

    private func handleAPIRequest(_ request: HTTPRequestData) async -> HTTPResult {
        let path = request.path
        let range = request.queryParam("range")

        switch path {
        case "/api/status":
            return encodeJSON(await store.currentStatus())

        case "/api/stats":
            return encodeJSON(await store.dashboardStats(range: range))

        case "/api/stats/overview":
            return encodeJSON(await store.overviewStats(range: range))

        case "/api/stats/model-dashboard":
            return encodeJSON(await store.modelDashboardStats(range: range))

        case "/api/stats/models":
            return encodeJSON(await store.modelStats(range: range))

        case "/api/stats/providers":
            return encodeJSON(await store.providerDashboardStats(range: range))

        case "/api/stats/provider-windows":
            return HTTPResult(body: Data("{\"windowInsights\":[],\"usageSeries\":[]}".utf8))

        case "/api/stats/costs":
            return encodeJSON(await store.costDashboardStats(range: range))

        case "/api/stats/tools":
            return encodeJSON(await store.toolDashboardStats(range: range))

        case "/api/stats/folders":
            return encodeJSON(await store.folderStats(range: range))

        case "/api/stats/timeseries":
            return encodeJSON(await store.timeSeries(range: range))

        case "/api/stats/recent":
            let limit = request.queryParam("limit").flatMap(Int.init) ?? 50
            return encodeJSON(await store.recentRequests(limit: limit))

        case "/api/stats/errors":
            let limit = request.queryParam("limit").flatMap(Int.init) ?? 50
            return encodeJSON(await store.recentErrors(range: range, limit: limit))

        case "/api/stats/frustration":
            return encodeJSON(await store.frustrationDashboardStats(range: range))

        case "/api/frustration/estimate":
            return jsonObject(
                ["available": false, "reason": "Frustration LLM judge is unavailable on iPadOS"],
                status: 200
            )

        case "/api/frustration/judge", "/api/frustration/cancel":
            guard request.method == "POST" else {
                return jsonError("POST required", status: 405)
            }
            guard request.headerValue("x-omp-stats-action") == "1" else {
                return jsonError("X-Omp-Stats-Action: 1 header required", status: 403)
            }
            if path == "/api/frustration/cancel" {
                return encodeJSON(OmpStatsFrustrationJobStatus.idle)
            }
            return jsonError("Frustration LLM judge is unavailable on iPadOS", status: 503)

        case "/api/stats/gain":
            let project = request.queryParam("project")
            return encodeJSON(await store.gainDashboardStats(range: range, project: project))

        case "/api/stats/spotlight":
            return encodeJSON(OmpStatsSpotlightDashboard.empty)

        case "/api/stats/spotlight/session":
            guard let file = request.queryParam("file"), !file.isEmpty else {
                return jsonError("file required", status: 400)
            }
            return jsonError("not a Spotlight experiment session", status: 404)

        case "/api/sessions":
            let limit = request.queryParam("limit").flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? 100
            let q = request.queryParam("q")
            return encodeJSON(await store.sessionSummaries(limit: limit, query: q))

        case "/api/session/trace":
            guard let file = request.queryParam("file"), !file.isEmpty else {
                return jsonError("file required", status: 400)
            }
            do {
                if let clientETag = request.headerValue("if-none-match") {
                    let currentETag = try await store.traceETag(for: file)
                    if clientETag.trimmingCharacters(in: .whitespacesAndNewlines) == currentETag {
                        return HTTPResult(status: 304, contentType: "application/json; charset=utf-8", body: Data())
                    }
                }
                let (trace, etagHeader) = try await store.buildSessionTrace(fileParam: file)
                return encodeJSON(trace, extraHeaders: [("ETag", etagHeader)])
            } catch let error as OmpStatsTraceError {
                switch error {
                case .invalidPath(let msg): return jsonError(msg, status: 400)
                case .notFound(let msg): return jsonError(msg, status: 404)
                }
            } catch {
                return jsonError(error.localizedDescription, status: 500)
            }

        case "/api/session/entry":
            guard let file = request.queryParam("file"), !file.isEmpty,
                  let id = request.queryParam("id"), !id.isEmpty
            else {
                return jsonError("file and id required", status: 400)
            }
            do {
                guard let data = try await store.sessionEntryJSON(fileParam: file, entryId: id) else {
                    return jsonError("entry not found", status: 404)
                }
                return HTTPResult(status: 200, body: data)
            } catch let error as OmpStatsTraceError {
                switch error {
                case .invalidPath(let msg): return jsonError(msg, status: 400)
                case .notFound(let msg): return jsonError(msg, status: 404)
                }
            } catch {
                return jsonError(error.localizedDescription, status: 500)
            }

        case "/api/close":
            if request.method == "GET" {
                return HTTPResult(body: Data("{\"closable\":false}".utf8))
            }
            guard request.method == "POST" else {
                return jsonError("GET or POST required", status: 405)
            }
            guard request.headerValue("x-omp-stats-action") == "1" else {
                return jsonError("X-Omp-Stats-Action: 1 header required", status: 403)
            }
            return jsonError("this dashboard is not closed from its page", status: 404)

        case "/api/sync":
            guard request.method == "POST" else {
                return jsonError("POST required", status: 405)
            }
            let status = await syncNow()
            return encodeJSON(status, status: 202)

        default:
            if path.hasPrefix("/api/request/") {
                let rawId = String(path.dropFirst("/api/request/".count))
                guard !rawId.isEmpty, let id = Int(rawId) else {
                    return jsonError("Bad Request", status: 400)
                }
                guard let data = await store.requestDetailsJSON(id: id) else {
                    return jsonError("Not Found", status: 404)
                }
                return HTTPResult(status: 200, body: data)
            }
            return jsonError("Not Found", status: 404)
        }
    }

    // MARK: - Static Asset Serving

    private static let resourcesRootURL: URL? = {
        if let dir = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "StatsWeb")?.deletingLastPathComponent() {
            return dir.resolvingSymlinksInPath().standardizedFileURL
        }
        if let dir = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "OmpStats/StatsWeb")?.deletingLastPathComponent() {
            return dir.resolvingSymlinksInPath().standardizedFileURL
        }
        if let resourceURL = Bundle.module.resourceURL {
            for candidate in ["StatsWeb", "OmpStats/StatsWeb"] {
                let dir = resourceURL.appendingPathComponent(candidate, isDirectory: true)
                if FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.html").path) {
                    return dir.resolvingSymlinksInPath().standardizedFileURL
                }
            }
        }
        return Bundle.module.url(forResource: "index", withExtension: "html")?.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    }()

    private func handleStaticRequest(path rawPath: String) -> HTTPResult {
        guard let rootDir = Self.resourcesRootURL else {
            return HTTPResult(status: 404, contentType: "text/plain; charset=utf-8", body: Data("Resources missing".utf8))
        }

        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        if decodedPath.contains("\0") || decodedPath.contains("\\") {
            return HTTPResult(status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
        }

        let segments = decodedPath.split(separator: "/", omittingEmptySubsequences: true)
        if segments.contains("..") || segments.contains(".") {
            return HTTPResult(status: 403, contentType: "text/plain; charset=utf-8", body: Data("Forbidden".utf8))
        }

        let relativePath = segments.isEmpty ? "index.html" : segments.joined(separator: "/")
        let rootPrefix = rootDir.path.hasSuffix("/") ? rootDir.path : rootDir.path + "/"
        let fileURL = rootDir.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL

        if fileURL.path.hasPrefix(rootPrefix),
           let data = try? Data(contentsOf: fileURL)
        {
            return HTTPResult(
                status: 200,
                contentType: Self.mimeType(forPathExtension: fileURL.pathExtension),
                body: data
            )
        }

        // SPA fallback for extensionless non-API routes
        if URL(fileURLWithPath: relativePath).pathExtension.isEmpty {
            let indexURL = rootDir.appendingPathComponent("index.html")
            if let indexData = try? Data(contentsOf: indexURL) {
                return HTTPResult(status: 200, contentType: "text/html; charset=utf-8", body: indexData)
            }
        }

        return HTTPResult(status: 404, contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
    }

    private static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "ico": return "image/x-icon"
        case "svg": return "image/svg+xml"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }

    // MARK: - SSE Streaming

    private func openSSEStream(request: HTTPRequestData, on connection: ClientConnection) async {
        _ = request
        connection.enterSSEMode()
        let key = ObjectIdentifier(connection)
        lock.withLock {
            sseClients[key] = connection
        }

        let headerLines = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream",
            "Cache-Control: no-cache",
            "Connection: keep-alive",
            "\(Self.dashboardHeaderName): \(Self.dashboardHeaderValue)",
            "\(Self.hostnameHeaderName): \(Self.hostnameHeaderValue)",
            "",
            "",
        ].joined(separator: "\r\n")

        let status = await store.currentStatus()
        let payload = Self.sseFrame(for: status)
        var initial = Data(headerLines.utf8)
        initial.append(payload)
        connection.sendRaw(initial, closeAfter: false)
    }

    private func broadcastSSEStatus(_ status: OmpStatsLiveStatus) async {
        let clients = lock.withLock { Array(sseClients.values) }
        guard !clients.isEmpty else { return }
        let frame = Self.sseFrame(for: status)
        for client in clients {
            client.sendRaw(frame, closeAfter: false)
        }
    }

    private func sendSSEHeartbeat() {
        let clients = lock.withLock { Array(sseClients.values) }
        guard !clients.isEmpty else { return }
        let frame = Data(": keep-alive\n\n".utf8)
        for client in clients {
            client.sendRaw(frame, closeAfter: false)
        }
    }

    private static func sseFrame(for status: OmpStatsLiveStatus) -> Data {
        let json = (try? JSONEncoder().encode(status)) ?? Data("{}".utf8)
        var data = Data("data: ".utf8)
        data.append(json)
        data.append(Data("\n\n".utf8))
        return data
    }

    // MARK: - Response Serialization

    private func encodeJSON<T: Encodable>(
        _ value: T,
        status: Int = 200,
        extraHeaders: [(String, String)] = []
    ) -> HTTPResult {
        do {
            let data = try JSONEncoder().encode(value)
            return HTTPResult(status: status, contentType: "application/json; charset=utf-8", extraHeaders: extraHeaders, body: data)
        } catch {
            return jsonError("JSON encoding error", status: 500)
        }
    }

    private func jsonObject(_ dict: [String: Any], status: Int) -> HTTPResult {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        return HTTPResult(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func jsonError(_ message: String, status: Int) -> HTTPResult {
        jsonObject(["error": message], status: status)
    }

    private func sendEmptyResponse(status: Int, reason: String, closeAfter: Bool, on connection: ClientConnection) async {
        await sendResponse(
            status: status,
            reason: reason,
            contentType: "text/plain; charset=utf-8",
            body: Data(),
            closeAfter: closeAfter,
            on: connection
        )
    }

    private func sendResponse(
        status: Int,
        reason: String,
        contentType: String,
        extraHeaders: [(String, String)] = [],
        body: Data,
        includeBody: Bool = true,
        closeAfter: Bool,
        on connection: ClientConnection
    ) async {
        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "\(Self.dashboardHeaderName): \(Self.dashboardHeaderValue)",
            "\(Self.hostnameHeaderName): \(Self.hostnameHeaderValue)",
            "Connection: \(closeAfter ? "close" : "keep-alive")",
        ]
        if status != 304 && status != 204 {
            lines.append("Content-Type: \(contentType)")
            lines.append("Content-Length: \(body.count)")
        }
        for (k, v) in extraHeaders {
            lines.append("\(k): \(v)")
        }
        lines.append("")
        lines.append("")

        var payload = Data(lines.joined(separator: "\r\n").utf8)
        if includeBody && status != 304 && status != 204 && !body.isEmpty {
            payload.append(body)
        }
        connection.sendRaw(payload, closeAfter: closeAfter)
    }

    // MARK: - Host Validation

    static func isAllowedHostHeader(_ rawHost: String?) -> Bool {
        guard let raw = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        let hostWithoutPort: String
        if raw.hasPrefix("[") {
            guard let endBracket = raw.firstIndex(of: "]") else { return false }
            let afterBracket = raw[raw.index(after: endBracket)...]
            if !afterBracket.isEmpty {
                guard afterBracket.hasPrefix(":") else { return false }
                let portStr = afterBracket.dropFirst()
                guard !portStr.isEmpty, portStr.allSatisfy(\.isNumber) else { return false }
            }
            hostWithoutPort = String(raw[...endBracket])
        } else {
            let firstColon = raw.firstIndex(of: ":")
            let lastColon = raw.lastIndex(of: ":")
            if let firstColon, let lastColon, firstColon == lastColon {
                let portStr = raw[raw.index(after: firstColon)...]
                guard !portStr.isEmpty, portStr.allSatisfy(\.isNumber) else { return false }
                hostWithoutPort = String(raw[..<firstColon])
            } else {
                // Either no colon (e.g. "localhost", "127.0.0.1") or multiple colons (e.g. bare "::1")
                hostWithoutPort = raw
            }
        }
        return allowedHosts.contains(hostWithoutPort)
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "OK"
        }
    }
}

// MARK: - Helper Types

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func markIfFirst() -> Bool {
        lock.withLock {
            if flag { return false }
            flag = true
            return true
        }
    }
}

private struct HTTPRequestData: Sendable {
    let method: String
    let path: String
    let queryItems: [URLQueryItem]
    let headers: [String: String]
    let body: Data
    let wantsClose: Bool

    func headerValue(_ lowercasedName: String) -> String? {
        headers[lowercasedName]
    }

    func queryParam(_ name: String) -> String? {
        queryItems.first(where: { $0.name == name })?.value
    }
}

private final class ClientConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var buffer = Data()
    private var isSSE = false
    private var closed = false
    private var processingRequest = false
    private var sawPeerEOF = false

    var onRequest: (@Sendable (ClientConnection, HTTPRequestData) -> Void)?
    var onClose: (@Sendable (ClientConnection) -> Void)?

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 1024 * 1024

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveNextChunk()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func enterSSEMode() {
        lock.withLock {
            isSSE = true
            processingRequest = false
        }
    }

    func sendRaw(_ data: Data, closeAfter: Bool) {
        let alreadyClosed = lock.withLock { closed }
        guard !alreadyClosed else { return }

        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            let shouldClose = closeAfter || self.lock.withLock { self.sawPeerEOF }
            if error != nil || shouldClose {
                self.close()
            } else {
                let resumeRead = self.lock.withLock { () -> Bool in
                    if self.isSSE || self.closed { return false }
                    self.processingRequest = false
                    return true
                }
                if resumeRead {
                    self.queue.async { [weak self] in
                        self?.tryParseBufferedRequest()
                    }
                }
            }
        })
    }

    func close() {
        let shouldClose: Bool = lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose?(self)
    }

    private func receiveNextChunk() {
        let shouldRead = lock.withLock { !closed }
        guard shouldRead else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.withLock {
                    self.buffer.append(data)
                }
                self.tryParseBufferedRequest()
            }
            if error != nil || isComplete {
                let shouldClose = self.lock.withLock {
                    self.sawPeerEOF = true
                    return self.isSSE || !self.processingRequest
                }
                if shouldClose {
                    self.close()
                }
                return
            }
            self.receiveNextChunk()
        }
    }

    private enum ParseResult {
        case needMore
        case parsed(HTTPRequestData)
        case error(Int, String)
    }

    private func tryParseBufferedRequest() {
        let result: ParseResult = lock.withLock {
            if closed || isSSE || processingRequest { return .needMore }
            let headerSeparator = Data("\r\n\r\n".utf8)
            guard let sepRange = buffer.range(of: headerSeparator) else {
                if buffer.count > Self.maxHeaderBytes {
                    return .error(431, "Request Header Fields Too Large")
                }
                return .needMore
            }

            let headerByteCount = sepRange.lowerBound
            if headerByteCount > Self.maxHeaderBytes {
                return .error(431, "Request Header Fields Too Large")
            }

            let headerData = buffer.subdata(in: 0..<headerByteCount)
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                return .error(400, "Bad Request")
            }

            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first, !requestLine.isEmpty else {
                return .error(400, "Bad Request")
            }

            let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else {
                return .error(400, "Bad Request")
            }

            let method = String(parts[0]).uppercased()
            let target = String(parts[1])
            let httpVersion = String(parts[2])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            var contentLength = 0
            if let clStr = headers["content-length"] {
                guard let cl = Int(clStr), cl >= 0 else {
                    return .error(400, "Invalid Content-Length")
                }
                if cl > Self.maxBodyBytes {
                    return .error(413, "Payload Too Large")
                }
                contentLength = cl
            }

            let bodyStart = sepRange.upperBound
            let totalNeeded = bodyStart + contentLength
            guard buffer.count >= totalNeeded else {
                return .needMore
            }

            let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<totalNeeded) : Data()
            buffer.removeSubrange(0..<totalNeeded)

            let urlComps = URLComponents(string: target)
            let path = urlComps?.path ?? target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
            let queryItems = urlComps?.queryItems ?? []

            let connHeader = headers["connection"]?.lowercased()
            let wantsClose = (connHeader == "close") || (httpVersion == "HTTP/1.0" && connHeader != "keep-alive")

            processingRequest = true
            return .parsed(HTTPRequestData(
                method: method,
                path: path,
                queryItems: queryItems,
                headers: headers,
                body: body,
                wantsClose: wantsClose
            ))
        }

        switch result {
        case .needMore:
            return
        case .error(let status, let msg):
            let body = Data(msg.utf8)
            let header = "HTTP/1.1 \(status) \(msg)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var data = Data(header.utf8)
            data.append(body)
            sendRaw(data, closeAfter: true)
        case .parsed(let request):
            onRequest?(self, request)
        }
    }
}
