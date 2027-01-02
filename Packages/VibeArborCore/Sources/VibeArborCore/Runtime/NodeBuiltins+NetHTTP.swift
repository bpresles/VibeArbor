import Darwin
import Foundation
import JavaScriptCore
import Network

extension NodeBuiltins {
    static func installNetHTTPBindings(on context: JSContext, session: JSSession) {
        let manager = NetHTTPManager(session: session)
        session.registerCleanup {
            manager.closeAll()
        }

        let startServer: @convention(block) (Int, String, UInt16, Bool) -> Void = {
            serverID, host, port, isHTTP in
            manager.startListener(serverID: serverID, host: host, port: port, isHTTP: isHTTP)
        }

        let stopServer: @convention(block) (Int) -> Void = { serverID in
            manager.closeServer(serverID: serverID)
        }

        let sendHTTPResponse: @convention(block) (Int, Int, String, JSValue, JSValue) -> Void = {
            [weak session, weak context] connID, statusCode, statusMessage, headersVal, bodyVal in
            let bodyData: Data
            if let ctx = context, let extracted = JSEventLoop.extractBytes(from: bodyVal, in: ctx, wasmBridge: session?.wasmBridge) {
                bodyData = extracted
            } else {
                bodyData = Data()
            }
            let headerPairs = (headersVal.toArray() as? [[String]]) ?? []
            manager.sendHTTPResponse(
                connID: connID,
                statusCode: statusCode,
                statusMessage: statusMessage,
                headerPairs: headerPairs,
                body: bodyData
            )
        }

        let netConnect: @convention(block) (Int, String, UInt16, Bool) -> Void = {
            connID, host, port, useTLS in
            manager.connectSocket(connID: connID, host: host, port: port, useTLS: useTLS)
        }

        let netWrite: @convention(block) (Int, JSValue, Bool) -> Void = {
            [weak session, weak context] connID, dataVal, closeAfter in
            let data: Data
            if dataVal.isString {
                data = Data((dataVal.toString() ?? "").utf8)
            } else if let ctx = context, let bytes = JSEventLoop.extractBytes(from: dataVal, in: ctx, wasmBridge: session?.wasmBridge) {
                data = bytes
            } else {
                data = Data()
            }
            manager.writeSocket(connID: connID, data: data, closeAfter: closeAfter)
        }

        let netCloseSocket: @convention(block) (Int) -> Void = { connID in
            manager.closeSocket(connID: connID)
        }

        let isIPFn: @convention(block) (String) -> Int = { input in
            Self.detectIPVersion(input)
        }

        context.setObject(startServer, forKeyedSubscript: "__vaNetStartServer" as NSString)
        context.setObject(stopServer, forKeyedSubscript: "__vaNetStopServer" as NSString)
        context.setObject(sendHTTPResponse, forKeyedSubscript: "__vaHTTPSendResponse" as NSString)
        context.setObject(netConnect, forKeyedSubscript: "__vaNetConnect" as NSString)
        context.setObject(netWrite, forKeyedSubscript: "__vaNetWrite" as NSString)
        context.setObject(netCloseSocket, forKeyedSubscript: "__vaNetCloseSocket" as NSString)
        context.setObject(isIPFn, forKeyedSubscript: "__vaNetIsIP" as NSString)

        _ = context.evaluateScript(netHTTPJS)
    }

    static func detectIPVersion(_ input: String) -> Int {
        guard !input.isEmpty, !input.contains("%") else { return 0 }
        var addr4 = in_addr()
        if inet_pton(AF_INET, input, &addr4) == 1 {
            return 4
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, input, &addr6) == 1 {
            return 6
        }
        return 0
    }
}

private final class NetHTTPManager: @unchecked Sendable {
    private struct ListenerEntry {
        let serverID: Int
        let listener: NWListener
        let isHTTP: Bool
        var closed: Bool = false
    }

    private struct ConnectionEntry {
        let connID: Int
        let serverID: Int?
        let connection: NWConnection
        let isHTTP: Bool
        var buffer = Data()
        var requestDispatched = false
        var closed = false
    }

    private weak var session: JSSession?
    private let queue = DispatchQueue(label: "app.vibearbor.net-http", qos: .userInitiated)
    private let lock = NSLock()
    private var listeners: [Int: ListenerEntry] = [:]
    private var connections: [Int: ConnectionEntry] = [:]
    private var nextConnID = 1
    private var closedAll = false

    init(session: JSSession) {
        self.session = session
    }

    func startListener(serverID: Int, host: String, port: UInt16, isHTTP: Bool) {
        guard let session else { return }
        if lock.withLock({ closedAll }) { return }

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedLoopbackHosts: Set<String> = ["", "127.0.0.1", "localhost", "::1", "0.0.0.0", "::"]
        guard allowedLoopbackHosts.contains(trimmed.lowercased()) else {
            emitServerError(
                serverID: serverID,
                code: "EACCES",
                message: "listen EACCES: non-loopback host '\(host)' is not permitted on iPadOS sandbox (loopback 127.0.0.1 only)"
            )
            return
        }

        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(IPv4Address("127.0.0.1")!),
            port: nwPort
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            emitServerError(serverID: serverID, code: "EADDRINUSE", message: error.localizedDescription)
            return
        }

        lock.withLock {
            listeners[serverID] = ListenerEntry(serverID: serverID, listener: listener, isHTTP: isHTTP)
        }
        session.eventLoop.incrementPendingAsync()

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let boundPort = listener.port?.rawValue ?? port
                self.session?.eventLoop.enqueueAsync {
                    guard let ctx = self.session?.context else { return }
                    if let fn = ctx.objectForKeyedSubscript("__vaOnNetServerListening") {
                        _ = fn.call(withArguments: [serverID, Int(boundPort)])
                        _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                    }
                }
            case let .failed(err):
                self.closeServer(serverID: serverID)
                self.emitServerError(serverID: serverID, code: "EIO", message: err.localizedDescription)
            case .cancelled:
                break
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn, serverID: serverID, isHTTP: isHTTP)
        }

        listener.start(queue: queue)
    }

    func closeServer(serverID: Int) {
        let removed: ListenerEntry? = lock.withLock {
            guard var entry = listeners[serverID], !entry.closed else { return nil }
            entry.closed = true
            listeners.removeValue(forKey: serverID)
            return entry
        }
        guard let removed else { return }
        removed.listener.cancel()

        let childConns: [ConnectionEntry] = lock.withLock {
            let matching = connections.values.filter { $0.serverID == serverID }
            for item in matching {
                connections.removeValue(forKey: item.connID)
            }
            return matching
        }
        for c in childConns {
            c.connection.cancel()
        }

        session?.eventLoop.enqueueAsync { [weak session] in
            defer { session?.eventLoop.decrementPendingAsync() }
            guard let ctx = session?.context else { return }
            if let fn = ctx.objectForKeyedSubscript("__vaOnNetServerClosed") {
                _ = fn.call(withArguments: [serverID])
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            }
        }
    }

    private func emitServerError(serverID: Int, code: String, message: String) {
        session?.eventLoop.enqueueAsync { [weak session] in
            guard let ctx = session?.context else { return }
            if let fn = ctx.objectForKeyedSubscript("__vaOnNetServerError") {
                _ = fn.call(withArguments: [serverID, code, message])
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            }
        }
    }

    private func acceptConnection(_ conn: NWConnection, serverID: Int, isHTTP: Bool) {
        let connID: Int = lock.withLock {
            if closedAll { return -1 }
            let id = nextConnID
            nextConnID += 1
            connections[id] = ConnectionEntry(connID: id, serverID: serverID, connection: conn, isHTTP: isHTTP)
            return id
        }
        guard connID > 0 else {
            conn.cancel()
            return
        }

        if !isHTTP {
            session?.eventLoop.enqueueAsync { [weak session] in
                guard let ctx = session?.context else { return }
                if let fn = ctx.objectForKeyedSubscript("__vaOnNetServerConnection") {
                    _ = fn.call(withArguments: [serverID, connID])
                    _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                }
            }
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveNext(connID: connID)
            case .failed, .cancelled:
                self.finishSocket(connID: connID, errorMessage: nil)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func connectSocket(connID: Int, host: String, port: UInt16, useTLS: Bool) {
        guard let session else { return }
        if lock.withLock({ closedAll }) { return }

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            emitSocketError(connID: connID, code: "EINVAL", message: "connect EINVAL: empty host")
            return
        }

        if FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(trimmed) {
            emitSocketError(
                connID: connID,
                code: "EACCES",
                message: "connect EACCES: private, link-local, or metadata host '\(host)' is blocked"
            )
            return
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port), port > 0 else {
            emitSocketError(connID: connID, code: "EINVAL", message: "Invalid port \(port)")
            return
        }

        let unbracketed = (trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2)
            ? String(trimmed.dropFirst().dropLast())
            : trimmed
        let isIPLiteral = (NodeBuiltins.detectIPVersion(unbracketed) != 0)

        if isIPLiteral {
            openValidatedConnection(
                connID: connID,
                resolvedIP: unbracketed,
                originalHost: unbracketed,
                nwPort: nwPort,
                useTLS: useTLS,
                session: session
            )
            return
        }

        // Hostname: resolve on background queue and validate ALL returned IPs against SSRF rules before connecting.
        session.eventLoop.incrementPendingAsync()
        queue.async { [weak self, weak session] in
            guard let self, let session else { return }
            if self.lock.withLock({ self.closedAll }) {
                session.eventLoop.decrementPendingAsync()
                return
            }

            let resolution = Self.resolveAndValidateHostname(trimmed)
            switch resolution {
            case let .success(validatedIP):
                self.openValidatedConnection(
                    connID: connID,
                    resolvedIP: validatedIP,
                    originalHost: trimmed,
                    nwPort: nwPort,
                    useTLS: useTLS,
                    session: session,
                    alreadyIncrementedPending: true
                )
            case let .failure(err):
                session.eventLoop.decrementPendingAsync()
                self.emitSocketError(connID: connID, code: err.code, message: err.message)
            }
        }
    }

    private struct SocketResolveError: Error {
        let code: String
        let message: String
    }

    private static func resolveAndValidateHostname(_ hostname: String) -> Result<String, SocketResolveError> {
        if FetchURLSecurityPolicy.isLoopbackHost(hostname) {
            return .success("127.0.0.1")
        }

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(hostname, nil, &hints, &res)
        guard rc == 0, let head = res else {
            return .failure(SocketResolveError(code: "ENOTFOUND", message: "getaddrinfo ENOTFOUND \(hostname)"))
        }
        defer { freeaddrinfo(head) }

        var resolvedIPs: [String] = []
        var ptr: UnsafeMutablePointer<addrinfo>? = head
        while let cur = ptr {
            if let sa = cur.pointee.ai_addr {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let nameRC = getnameinfo(
                    sa,
                    cur.pointee.ai_addrlen,
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if nameRC == 0 {
                    let ip = hostBuf.withUnsafeBufferPointer { buf -> String in
                        guard let base = buf.baseAddress else { return "" }
                        return String(cString: base)
                    }
                    if !ip.isEmpty {
                        if FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(ip) {
                            return .failure(SocketResolveError(
                                code: "EACCES",
                                message: "connect EACCES: hostname '\(hostname)' resolved to blocked private, link-local, or metadata IP '\(ip)'"
                            ))
                        }
                        resolvedIPs.append(ip)
                    }
                }
            }
            ptr = cur.pointee.ai_next
        }

        guard let firstIP = resolvedIPs.first else {
            return .failure(SocketResolveError(code: "ENOTFOUND", message: "getaddrinfo ENOTFOUND \(hostname)"))
        }
        return .success(firstIP)
    }

    private func openValidatedConnection(
        connID: Int,
        resolvedIP: String,
        originalHost: String,
        nwPort: NWEndpoint.Port,
        useTLS: Bool,
        session: JSSession,
        alreadyIncrementedPending: Bool = false
    ) {
        if lock.withLock({ closedAll }) {
            if alreadyIncrementedPending {
                session.eventLoop.decrementPendingAsync()
            }
            return
        }

        let params: NWParameters
        if useTLS {
            let tlsOpts = NWProtocolTLS.Options()
            if !originalHost.isEmpty {
                originalHost.withCString { cStr in
                    sec_protocol_options_set_tls_server_name(tlsOpts.securityProtocolOptions, cStr)
                }
            }
            params = NWParameters(tls: tlsOpts)
        } else {
            params = .tcp
        }
        let conn = NWConnection(host: NWEndpoint.Host(resolvedIP), port: nwPort, using: params)

        lock.withLock {
            connections[connID] = ConnectionEntry(connID: connID, serverID: nil, connection: conn, isHTTP: false)
        }
        if !alreadyIncrementedPending {
            session.eventLoop.incrementPendingAsync()
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.session?.eventLoop.enqueueAsync {
                    guard let ctx = self.session?.context else { return }
                    if let fn = ctx.objectForKeyedSubscript("__vaOnNetSocketConnect") {
                        _ = fn.call(withArguments: [connID])
                        _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                    }
                }
                self.receiveNext(connID: connID)
            case let .failed(err):
                self.emitSocketError(connID: connID, code: "ECONNREFUSED", message: err.localizedDescription)
                self.finishSocket(connID: connID, errorMessage: err.localizedDescription)
            case .cancelled:
                self.finishSocket(connID: connID, errorMessage: nil)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func writeSocket(connID: Int, data: Data, closeAfter: Bool) {
        guard let entry = lock.withLock({ connections[connID] }), !entry.closed else { return }
        entry.connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            if closeAfter {
                self?.closeSocket(connID: connID)
            }
        })
    }

    func closeSocket(connID: Int) {
        let removed: ConnectionEntry? = lock.withLock {
            guard var entry = connections[connID], !entry.closed else { return nil }
            entry.closed = true
            connections.removeValue(forKey: connID)
            return entry
        }
        guard let removed else { return }
        removed.connection.cancel()
        if removed.serverID == nil {
            session?.eventLoop.decrementPendingAsync()
        }
        if !removed.isHTTP {
            session?.eventLoop.enqueueAsync { [weak session] in
                guard let ctx = session?.context else { return }
                if let fn = ctx.objectForKeyedSubscript("__vaOnNetSocketEnd") {
                    _ = fn.call(withArguments: [connID])
                    _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                }
            }
        }
    }

    private func finishSocket(connID: Int, errorMessage: String?) {
        _ = errorMessage
        closeSocket(connID: connID)
    }

    private func emitSocketError(connID: Int, code: String, message: String) {
        session?.eventLoop.enqueueAsync { [weak session] in
            guard let ctx = session?.context else { return }
            if let fn = ctx.objectForKeyedSubscript("__vaOnNetSocketError") {
                _ = fn.call(withArguments: [connID, code, message])
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            }
        }
    }

    private func receiveNext(connID: Int) {
        guard let entry = lock.withLock({ connections[connID] }), !entry.closed else { return }
        entry.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if entry.isHTTP {
                    self.handleHTTPChunk(connID: connID, chunk: data, isEOF: isComplete)
                } else {
                    self.session?.eventLoop.enqueueAsync {
                        guard let ctx = self.session?.context else { return }
                        let u8 = JSEventLoop.makeUint8Array(from: data, in: ctx)
                        if let fn = ctx.objectForKeyedSubscript("__vaOnNetSocketData") {
                            _ = fn.call(withArguments: [connID, u8])
                            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                        }
                    }
                }
            } else if isComplete && entry.isHTTP {
                self.handleHTTPChunk(connID: connID, chunk: Data(), isEOF: true)
            }

            if error != nil || isComplete {
                if !entry.isHTTP {
                    self.closeSocket(connID: connID)
                }
                return
            }
            self.receiveNext(connID: connID)
        }
    }

    private func handleHTTPChunk(connID: Int, chunk: Data, isEOF: Bool) {
        var exceededBufferCap = false
        let parsedRequest: (serverID: Int, method: String, url: String, version: String, headers: [[String]], body: Data)? = lock.withLock {
            guard var entry = connections[connID], !entry.closed, !entry.requestDispatched else {
                return nil
            }
            if !chunk.isEmpty {
                entry.buffer.append(chunk)
            }
            // Cap buffered HTTP request to 16 MiB
            if entry.buffer.count > 16 * 1024 * 1024 {
                exceededBufferCap = true
                return nil
            }

            let sep = Data("\r\n\r\n".utf8)
            guard let headerEndRange = entry.buffer.range(of: sep) else {
                connections[connID] = entry
                return nil
            }

            let headerData = entry.buffer[..<headerEndRange.lowerBound]
            let headerStr = String(decoding: headerData, as: UTF8.self)
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                connections[connID] = entry
                return nil
            }
            let reqParts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
            let method = reqParts.count > 0 ? reqParts[0] : "GET"
            let url = reqParts.count > 1 ? reqParts[1] : "/"
            let rawVersion = reqParts.count > 2 ? reqParts[2] : "HTTP/1.1"
            let httpVersion = rawVersion.hasPrefix("HTTP/") ? String(rawVersion.dropFirst(5)) : "1.1"

            var headerPairs: [[String]] = []
            var contentLength = 0
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headerPairs.append([key, val])
                    if key == "content-length", let len = Int(val), len >= 0 {
                        contentLength = len
                    }
                }
            }

            let bodyStart = headerEndRange.upperBound
            let availableBody = entry.buffer.count - bodyStart
            if availableBody < contentLength && !isEOF {
                connections[connID] = entry
                return nil
            }

            let bodyEnd = min(entry.buffer.count, bodyStart + contentLength)
            let body = contentLength > 0 && bodyEnd > bodyStart ? Data(entry.buffer[bodyStart..<bodyEnd]) : Data()
            entry.requestDispatched = true
            connections[connID] = entry
            return (entry.serverID ?? 0, method, url, httpVersion, headerPairs, body)
        }

        if exceededBufferCap {
            closeSocket(connID: connID)
            return
        }
        guard let req = parsedRequest else { return }
        session?.eventLoop.enqueueAsync { [weak session] in
            guard let ctx = session?.context else { return }
            let bodyU8 = JSEventLoop.makeUint8Array(from: req.body, in: ctx)
            if let fn = ctx.objectForKeyedSubscript("__vaOnHTTPServerRequest") {
                _ = fn.call(withArguments: [
                    req.serverID,
                    connID,
                    req.method,
                    req.url,
                    req.version,
                    req.headers,
                    bodyU8,
                ])
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            }
        }
    }

    func sendHTTPResponse(
        connID: Int,
        statusCode: Int,
        statusMessage: String,
        headerPairs: [[String]],
        body: Data
    ) {
        guard let entry = lock.withLock({ connections[connID] }), !entry.closed else { return }
        let reason = statusMessage.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: statusCode) : statusMessage
        var head = "HTTP/1.1 \(statusCode) \(reason)\r\n"
        var hasContentLength = false
        var hasConnection = false
        for pair in headerPairs where pair.count >= 2 {
            let cleanKey = pair[0].replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let cleanVal = pair[1].replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            if cleanKey.lowercased() == "content-length" { hasContentLength = true }
            if cleanKey.lowercased() == "connection" { hasConnection = true }
            head += "\(cleanKey): \(cleanVal)\r\n"
        }
        if !hasContentLength {
            head += "Content-Length: \(body.count)\r\n"
        }
        if !hasConnection {
            head += "Connection: close\r\n"
        }
        head += "\r\n"

        var payload = Data(head.utf8)
        payload.append(body)

        entry.connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.closeSocket(connID: connID)
        })
    }

    func closeAll() {
        let (allListeners, allConns) = lock.withLock { () -> ([ListenerEntry], [ConnectionEntry]) in
            closedAll = true
            let ls = Array(listeners.values)
            let cs = Array(connections.values)
            listeners.removeAll()
            connections.removeAll()
            return (ls, cs)
        }
        for l in allListeners {
            l.listener.cancel()
        }
        for c in allConns {
            c.connection.cancel()
        }
    }
}

private let netHTTPJS = """
var __vaNetHTTP = (function() {
    var Readable = __vaStreamModule.Readable;
    var Writable = __vaStreamModule.Writable;
    var Duplex = __vaStreamModule.Duplex;

    var servers = Object.create(null);
    var sockets = Object.create(null);
    var pendingHTTPResponses = Object.create(null);
    var nextServerId = 1;
    var nextSocketId = 100000;

    function makeNetErr(code, message) {
        var e = new Error(message);
        e.code = code;
        return e;
    }

    globalThis.__vaOnNetServerListening = function(serverId, port) {
        var srv = servers[serverId];
        if (!srv) return;
        srv._port = port;
        srv.listening = true;
        srv.emit("listening");
    };

    globalThis.__vaOnNetServerError = function(serverId, code, message) {
        var srv = servers[serverId];
        if (!srv) return;
        srv.emit("error", makeNetErr(code || "EIO", message));
    };

    globalThis.__vaOnNetServerClosed = function(serverId) {
        var srv = servers[serverId];
        if (!srv) return;
        srv.listening = false;
        delete servers[serverId];
        srv.emit("close");
    };

    globalThis.__vaOnNetServerConnection = function(serverId, connId) {
        var srv = servers[serverId];
        if (!srv) return;
        var sock = new Socket({ _connId: connId });
        sockets[connId] = sock;
        srv.emit("connection", sock);
    };

    globalThis.__vaOnNetSocketConnect = function(connId) {
        var sock = sockets[connId];
        if (!sock) return;
        sock.connecting = false;
        sock.emit("connect");
        sock.emit("ready");
    };

    globalThis.__vaOnNetSocketData = function(connId, bytes) {
        var sock = sockets[connId];
        if (!sock) return;
        sock.push(Buffer.from(bytes));
    };

    globalThis.__vaOnNetSocketEnd = function(connId) {
        var sock = sockets[connId];
        if (!sock) return;
        delete sockets[connId];
        sock.push(null);
        sock.emit("close", false);
    };

    globalThis.__vaOnNetSocketError = function(connId, code, message) {
        var sock = sockets[connId];
        if (!sock) return;
        sock.emit("error", makeNetErr(code || "EIO", message));
    };

    // ---- Socket ----
    function Socket(options) {
        Duplex.call(this);
        options = options || {};
        this._connId = options._connId || (nextSocketId++);
        this.connecting = false;
        this.remoteAddress = "127.0.0.1";
        this.localAddress = "127.0.0.1";
        sockets[this._connId] = this;
    }
    Socket.prototype = Object.create(Duplex.prototype);
    Socket.prototype.constructor = Socket;
    Socket.prototype._write = function(chunk, encoding, callback) {
        var buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, encoding || "utf8");
        __vaNetWrite(this._connId, buf, false);
        callback();
    };
    Socket.prototype._final = function(callback) {
        __vaNetCloseSocket(this._connId);
        callback();
    };
    Socket.prototype.connect = function(portOrOpts, hostOrCb, cb) {
        var port, host = "127.0.0.1", callback = null;
        if (typeof portOrOpts === "object" && portOrOpts !== null) {
            port = Number(portOrOpts.port);
            host = portOrOpts.host || "127.0.0.1";
            callback = typeof hostOrCb === "function" ? hostOrCb : null;
        } else {
            port = Number(portOrOpts);
            if (typeof hostOrCb === "function") {
                callback = hostOrCb;
            } else {
                host = hostOrCb || "127.0.0.1";
                callback = typeof cb === "function" ? cb : null;
            }
        }
        if (callback) this.once("connect", callback);
        this.connecting = true;
        __vaNetConnect(this._connId, String(host), port, false);
        return this;
    };
    Socket.prototype.setTimeout = function() { return this; };
    Socket.prototype.setNoDelay = function() { return this; };
    Socket.prototype.setKeepAlive = function() { return this; };
    Socket.prototype.ref = function() { return this; };
    Socket.prototype.unref = function() { return this; };
    Socket.prototype.destroy = function(err) {
        __vaNetCloseSocket(this._connId);
        return Duplex.prototype.destroy.call(this, err);
    };

    // ---- net.Server ----
    function NetServer(options, connectionListener) {
        EventEmitter.call(this);
        if (typeof options === "function") {
            connectionListener = options;
            options = {};
        }
        this._serverId = nextServerId++;
        this._port = 0;
        this._host = "127.0.0.1";
        this.listening = false;
        if (typeof connectionListener === "function") {
            this.on("connection", connectionListener);
        }
    }
    NetServer.prototype = Object.create(EventEmitter.prototype);
    NetServer.prototype.constructor = NetServer;
    NetServer.prototype.listen = function(port, host, backlog, cb) {
        var p = 0;
        var h = "127.0.0.1";
        var callback = null;
        if (typeof port === "object" && port !== null) {
            p = Number(port.port) || 0;
            h = port.host || "127.0.0.1";
            callback = typeof host === "function" ? host : null;
        } else {
            p = Number(port) || 0;
            if (typeof host === "function") {
                callback = host;
            } else {
                if (typeof host === "string") h = host;
                if (typeof backlog === "function") callback = backlog;
                else if (typeof cb === "function") callback = cb;
            }
        }
        if (callback) this.once("listening", callback);
        this._host = "127.0.0.1";
        servers[this._serverId] = this;
        __vaNetStartServer(this._serverId, String(h), p, false);
        return this;
    };
    NetServer.prototype.address = function() {
        if (!this.listening) return null;
        return { address: "127.0.0.1", family: "IPv4", port: this._port };
    };
    NetServer.prototype.close = function(cb) {
        if (typeof cb === "function") this.once("close", cb);
        __vaNetStopServer(this._serverId);
        return this;
    };
    NetServer.prototype.ref = function() { return this; };
    NetServer.prototype.unref = function() { return this; };

    var netMod = {
        Socket: Socket,
        Server: NetServer,
        createServer: function(options, listener) {
            return new NetServer(options, listener);
        },
        connect: function(portOrOpts, hostOrCb, cb) {
            var s = new Socket();
            return s.connect(portOrOpts, hostOrCb, cb);
        },
        createConnection: function(portOrOpts, hostOrCb, cb) {
            var s = new Socket();
            return s.connect(portOrOpts, hostOrCb, cb);
        },
        isIP: function(input) { return __vaNetIsIP(String(input || "")); },
        isIPv4: function(input) { return __vaNetIsIP(String(input || "")) === 4; },
        isIPv6: function(input) { return __vaNetIsIP(String(input || "")) === 6; }
    };
    netMod.default = netMod;

    // ---- tls ----
    function TLSSocket(socket, options) {
        Socket.call(this, options);
        this.encrypted = true;
        this.authorized = true;
    }
    TLSSocket.prototype = Object.create(Socket.prototype);
    TLSSocket.prototype.constructor = TLSSocket;
    TLSSocket.prototype.getPeerCertificate = function() { return {}; };

    var tlsMod = {
        TLSSocket: TLSSocket,
        connect: function(portOrOpts, hostOrCb, cb) {
            var port, host = "127.0.0.1", callback = null;
            if (typeof portOrOpts === "object" && portOrOpts !== null) {
                port = Number(portOrOpts.port) || 443;
                host = portOrOpts.host || portOrOpts.servername || "127.0.0.1";
                callback = typeof hostOrCb === "function" ? hostOrCb : null;
            } else {
                port = Number(portOrOpts) || 443;
                if (typeof hostOrCb === "function") callback = hostOrCb;
                else { host = hostOrCb || "127.0.0.1"; callback = typeof cb === "function" ? cb : null; }
            }
            var s = new TLSSocket();
            if (callback) s.once("secureConnect", callback);
            s.once("connect", function() { s.emit("secureConnect"); });
            s.connecting = true;
            __vaNetConnect(s._connId, String(host), port, true);
            return s;
        },
        createSecureContext: function() { return {}; },
        createServer: function() {
            throw new Error("tls.createServer requires a TLS certificate identity not configured in sandbox");
        }
    };
    tlsMod.default = tlsMod;

    // ---- HTTP / HTTPS ----
    function IncomingMessage(opts) {
        Readable.call(this);
        opts = opts || {};
        this.method = opts.method || null;
        this.url = opts.url || "";
        this.httpVersion = opts.httpVersion || "1.1";
        this.statusCode = opts.statusCode;
        this.statusMessage = opts.statusMessage;
        this.headers = opts.headers || {};
        this.rawHeaders = opts.rawHeaders || [];
        this.complete = false;
    }
    IncomingMessage.prototype = Object.create(Readable.prototype);
    IncomingMessage.prototype.constructor = IncomingMessage;

    function ServerResponse(connId) {
        Writable.call(this);
        this._connId = connId;
        this.statusCode = 200;
        this.statusMessage = "";
        this.headersSent = false;
        this._headers = Object.create(null);
        this._chunks = [];
    }
    ServerResponse.prototype = Object.create(Writable.prototype);
    ServerResponse.prototype.constructor = ServerResponse;
    // IMPORTANT: Do NOT define ServerResponse.prototype.writeHeader (removed in Node.js 26)!

    ServerResponse.prototype.setHeader = function(name, value) {
        this._headers[String(name).toLowerCase()] = Array.isArray(value) ? value.map(String).join(", ") : String(value);
        return this;
    };
    ServerResponse.prototype.getHeader = function(name) {
        return this._headers[String(name).toLowerCase()];
    };
    ServerResponse.prototype.getHeaders = function() {
        return Object.assign({}, this._headers);
    };
    ServerResponse.prototype.hasHeader = function(name) {
        return Object.prototype.hasOwnProperty.call(this._headers, String(name).toLowerCase());
    };
    ServerResponse.prototype.removeHeader = function(name) {
        delete this._headers[String(name).toLowerCase()];
    };
    ServerResponse.prototype.writeHead = function(statusCode, statusMessage, headers) {
        this.statusCode = Number(statusCode) || 200;
        if (typeof statusMessage === "object" && statusMessage !== null) {
            headers = statusMessage;
            statusMessage = "";
        }
        if (typeof statusMessage === "string") {
            this.statusMessage = statusMessage;
        }
        if (headers && typeof headers === "object") {
            var keys = Object.keys(headers);
            for (var i = 0; i < keys.length; i++) {
                this.setHeader(keys[i], headers[keys[i]]);
            }
        }
        this.headersSent = true;
        return this;
    };
    ServerResponse.prototype.flushHeaders = function() {
        this.headersSent = true;
    };
    ServerResponse.prototype._write = function(chunk, encoding, callback) {
        this.headersSent = true;
        this._chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, encoding || "utf8"));
        callback();
    };
    ServerResponse.prototype._final = function(callback) {
        this.headersSent = true;
        var body = this._chunks.length > 0 ? Buffer.concat(this._chunks) : Buffer.alloc(0);
        this._chunks = [];
        var pairs = [];
        var keys = Object.keys(this._headers);
        for (var i = 0; i < keys.length; i++) {
            pairs.push([keys[i], this._headers[keys[i]]]);
        }
        __vaHTTPSendResponse(this._connId, this.statusCode, this.statusMessage || "", pairs, body);
        this.emit("close");
        callback();
    };

    globalThis.__vaOnHTTPServerRequest = function(serverId, connId, method, url, httpVersion, headerPairs, bodyBytes) {
        var srv = servers[serverId];
        if (!srv) {
            __vaHTTPSendResponse(connId, 500, "Server Closed", [], Buffer.alloc(0));
            return;
        }
        var headers = Object.create(null);
        var rawHeaders = [];
        for (var i = 0; i < headerPairs.length; i++) {
            var k = headerPairs[i][0];
            var v = headerPairs[i][1];
            rawHeaders.push(k, v);
            var lk = k.toLowerCase();
            headers[lk] = headers[lk] !== undefined ? (headers[lk] + ", " + v) : v;
        }
        var req = new IncomingMessage({
            method: method,
            url: url,
            httpVersion: httpVersion,
            headers: headers,
            rawHeaders: rawHeaders
        });
        var res = new ServerResponse(connId);
        if (bodyBytes && bodyBytes.length > 0) {
            req.push(Buffer.from(bodyBytes));
        }
        req.push(null);
        req.complete = true;
        srv.emit("request", req, res);
    };

    function HTTPServer(options, requestListener) {
        EventEmitter.call(this);
        if (typeof options === "function") {
            requestListener = options;
            options = {};
        }
        this._serverId = nextServerId++;
        this._port = 0;
        this.listening = false;
        if (typeof requestListener === "function") {
            this.on("request", requestListener);
        }
    }
    HTTPServer.prototype = Object.create(EventEmitter.prototype);
    HTTPServer.prototype.constructor = HTTPServer;
    HTTPServer.prototype.listen = function(port, host, backlog, cb) {
        var p = 0;
        var h = "127.0.0.1";
        var callback = null;
        if (typeof port === "object" && port !== null) {
            p = Number(port.port) || 0;
            h = port.host || "127.0.0.1";
            callback = typeof host === "function" ? host : null;
        } else {
            p = Number(port) || 0;
            if (typeof host === "function") {
                callback = host;
            } else {
                if (typeof host === "string") h = host;
                if (typeof backlog === "function") callback = backlog;
                else if (typeof cb === "function") callback = cb;
            }
        }
        if (callback) this.once("listening", callback);
        servers[this._serverId] = this;
        __vaNetStartServer(this._serverId, String(h), p, true);
        return this;
    };
    HTTPServer.prototype.address = function() {
        if (!this.listening) return null;
        return { address: "127.0.0.1", family: "IPv4", port: this._port };
    };
    HTTPServer.prototype.close = function(cb) {
        if (typeof cb === "function") this.once("close", cb);
        __vaNetStopServer(this._serverId);
        return this;
    };
    HTTPServer.prototype.setTimeout = function() { return this; };

    function ClientRequest(fullURL, options, cb) {
        Writable.call(this);
        this._url = fullURL;
        this._method = (options.method || "GET").toUpperCase();
        this._headers = Object.create(null);
        if (options.headers && typeof options.headers === "object") {
            var keys = Object.keys(options.headers);
            for (var i = 0; i < keys.length; i++) {
                this._headers[keys[i].toLowerCase()] = String(options.headers[keys[i]]);
            }
        }
        this._chunks = [];
        this._aborted = false;
        this._controller = new AbortController();
        if (typeof cb === "function") {
            this.once("response", cb);
        }
    }
    ClientRequest.prototype = Object.create(Writable.prototype);
    ClientRequest.prototype.constructor = ClientRequest;
    ClientRequest.prototype.setHeader = function(k, v) {
        this._headers[String(k).toLowerCase()] = String(v);
    };
    ClientRequest.prototype.getHeader = function(k) {
        return this._headers[String(k).toLowerCase()];
    };
    ClientRequest.prototype.removeHeader = function(k) {
        delete this._headers[String(k).toLowerCase()];
    };
    ClientRequest.prototype.setTimeout = function(ms, cb) {
        var self = this;
        if (typeof cb === "function") this.once("timeout", cb);
        if (ms > 0) {
            var h = setTimeout(function() {
                self.emit("timeout");
                self.abort();
            }, ms);
            if (h && h.unref) h.unref();
        }
        return this;
    };
    ClientRequest.prototype.abort = function() {
        this._aborted = true;
        this._controller.abort();
    };
    ClientRequest.prototype.destroy = function(err) {
        this.abort();
        return Writable.prototype.destroy.call(this, err);
    };
    ClientRequest.prototype._write = function(chunk, encoding, callback) {
        this._chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, encoding || "utf8"));
        callback();
    };
    ClientRequest.prototype._final = function(callback) {
        var self = this;
        var fetchInit = {
            method: this._method,
            headers: this._headers,
            signal: this._controller.signal
        };
        if (this._method !== "GET" && this._method !== "HEAD" && this._chunks.length > 0) {
            fetchInit.body = Buffer.concat(this._chunks);
        }
        this._chunks = [];
        fetch(this._url, fetchInit).then(function(resp) {
            var headers = Object.create(null);
            var rawHeaders = [];
            resp.headers.forEach(function(v, k) {
                rawHeaders.push(k, v);
                headers[k.toLowerCase()] = v;
            });
            return resp.bytes().then(function(bytes) {
                var incoming = new IncomingMessage({
                    statusCode: resp.status,
                    statusMessage: resp.statusText,
                    headers: headers,
                    rawHeaders: rawHeaders
                });
                self.emit("response", incoming);
                if (bytes && bytes.length > 0) {
                    incoming.push(Buffer.from(bytes));
                }
                incoming.push(null);
                incoming.complete = true;
                callback();
            });
        }).catch(function(err) {
            self.emit("error", err);
            callback();
        });
    };

    function buildRequestArgs(defaultProto, input, options, cb) {
        if (typeof options === "function") {
            cb = options;
            options = {};
        }
        options = options || {};
        var fullURL;
        if (typeof input === "string" || input instanceof URL) {
            var parsed = new URL(String(input));
            fullURL = parsed.href;
        } else if (input && typeof input === "object") {
            options = Object.assign({}, input, options);
            var proto = options.protocol || defaultProto;
            var host = options.hostname || options.host || "127.0.0.1";
            var portPart = (options.port && !String(host).includes(":")) ? (":" + options.port) : "";
            var pathPart = options.path || "/";
            if (!String(pathPart).startsWith("/")) pathPart = "/" + pathPart;
            fullURL = proto + "//" + host + portPart + pathPart;
        } else {
            throw new TypeError("Invalid URL or options passed to http.request");
        }
        return { url: fullURL, options: options, cb: cb };
    }

    function Agent() {}
    Agent.prototype.destroy = function() {};

    var METHODS = ["GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH"];
    var STATUS_CODES = {
        200: "OK", 201: "Created", 204: "No Content",
        301: "Moved Permanently", 302: "Found", 304: "Not Modified",
        400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
        500: "Internal Server Error", 502: "Bad Gateway", 503: "Service Unavailable"
    };

    var httpMod = {
        METHODS: METHODS,
        STATUS_CODES: STATUS_CODES,
        Agent: Agent,
        globalAgent: new Agent(),
        Server: HTTPServer,
        IncomingMessage: IncomingMessage,
        ServerResponse: ServerResponse,
        ClientRequest: ClientRequest,
        createServer: function(opts, listener) { return new HTTPServer(opts, listener); },
        request: function(input, opts, cb) {
            var reqArgs = buildRequestArgs("http:", input, opts, cb);
            return new ClientRequest(reqArgs.url, reqArgs.options, reqArgs.cb);
        },
        get: function(input, opts, cb) {
            var req = httpMod.request(input, opts, cb);
            req.end();
            return req;
        }
    };
    httpMod.default = httpMod;

    var httpsMod = {
        Agent: Agent,
        globalAgent: new Agent(),
        Server: HTTPServer,
        IncomingMessage: IncomingMessage,
        ServerResponse: ServerResponse,
        ClientRequest: ClientRequest,
        createServer: function(opts, listener) { return new HTTPServer(opts, listener); },
        request: function(input, opts, cb) {
            var reqArgs = buildRequestArgs("https:", input, opts, cb);
            return new ClientRequest(reqArgs.url, reqArgs.options, reqArgs.cb);
        },
        get: function(input, opts, cb) {
            var req = httpsMod.request(input, opts, cb);
            req.end();
            return req;
        }
    };
    httpsMod.default = httpsMod;

    return { net: netMod, tls: tlsMod, http: httpMod, https: httpsMod };
})();
"""
