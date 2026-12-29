import Foundation
import VibeArborContracts

/// Persists remote MCP server metadata in `VibeArborInternal.noindex/db/mcp-servers.json`,
/// mirrors enabled secret-free server definitions to `<ompConfigRoot>/agent/mcp.json`,
/// and stores optional auth header secrets strictly in device-only `KeychainStoring`.
public final class MCPServerStore: @unchecked Sendable {
    public enum StoreError: Error, LocalizedError, Sendable, Equatable {
        case stdioUnavailable(String)
        case unsupportedTransport(String)
        case invalidName(String)
        case duplicateName(String)
        case invalidAuthHeaderName(String)
        case serverNotFound(UUID)

        public var errorDescription: String? {
            switch self {
            case let .stdioUnavailable(message):
                return message
            case let .unsupportedTransport(transport):
                return "Unsupported MCP transport '\(transport)'. Only 'http' and 'sse' are permitted."
            case let .invalidName(reason):
                return reason
            case let .duplicateName(name):
                return "An MCP server named '\(name)' already exists."
            case let .invalidAuthHeaderName(header):
                return "Invalid HTTP auth header name '\(header)': must be a non-empty RFC 7230 HTTP token."
            case let .serverNotFound(id):
                return "MCP server '\(id.uuidString)' was not found."
            }
        }
    }

    private struct MirrorDocument: Codable, Equatable {
        let mcpServers: [String: MirrorServerEntry]
    }

    private struct MirrorServerEntry: Codable, Equatable {
        let type: String
        let url: String
    }

    private struct NormalizedEndpointKey: Equatable {
        let scheme: String
        let host: String
        let port: Int
        let path: String
        let query: String
    }

    private let keychain: KeychainStoring
    private let metadataFileURL: URL
    private let ompConfigRoot: URL
    private let lock = NSLock()

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        let layout = appGroupContainer.layoutURLs()
        self.keychain = keychain
        self.metadataFileURL = layout.db.appendingPathComponent("mcp-servers.json", isDirectory: false)
        self.ompConfigRoot = layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL,
        ompConfigRoot: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
        self.ompConfigRoot = ompConfigRoot
    }

    public var mirrorFileURL: URL {
        ompConfigRoot
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("mcp.json", isDirectory: false)
    }

    public static func keychainTag(for serverID: UUID, headerName: String) -> String {
        "\(OmpMCPClient.keychainTagPrefix)\(serverID.uuidString).\(sanitizeHeaderForTag(headerName))"
    }

    public func listServers() throws -> [MCPServerRecord] {
        try lock.withLock {
            try loadMetadataUnlocked()
        }
    }

    @discardableResult
    public func saveServer(
        _ record: MCPServerRecord,
        authHeaderValue: String?,
        requireBiometrics: Bool = false
    ) throws -> MCPServerRecord {
        let cleanName = try Self.validateName(record.name)
        let cleanTransport = try Self.validateTransport(record.transport)
        let validatedURL = try LLMProviderStore.validateEndpointURL(
            record.url,
            isLANEndpoint: record.isLANEndpoint,
            allowPlaintextLAN: record.allowPlaintextLAN
        )
        if let components = URLComponents(url: validatedURL, resolvingAgainstBaseURL: true),
           components.user != nil || components.password != nil
        {
            throw LLMProviderStore.StoreError.invalidEndpointURL(record.url)
        }
        let cleanHeaderName = try Self.validateOptionalAuthHeaderName(record.authHeaderName)

        return try lock.withLock {
            var servers = try loadMetadataUnlocked()
            if servers.contains(where: { $0.id != record.id && $0.name.lowercased() == cleanName.lowercased() }) {
                throw StoreError.duplicateName(cleanName)
            }

            let existingIndex = servers.firstIndex(where: { $0.id == record.id })
            let existingRecord = existingIndex.map { servers[$0] }
            let oldTag = existingRecord?.authHeaderKeychainTag

            let resolvedTag: String?
            if let cleanHeaderName {
                let newTag = Self.keychainTag(for: record.id, headerName: cleanHeaderName)
                if let oldTag, oldTag != newTag {
                    try keychain.deleteData(forTag: oldTag)
                }

                if let authHeaderValue {
                    let trimmedSecret = authHeaderValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedSecret.isEmpty {
                        try keychain.deleteData(forTag: newTag)
                        resolvedTag = nil
                    } else {
                        try keychain.setData(
                            Data(trimmedSecret.utf8),
                            forTag: newTag,
                            requireBiometrics: requireBiometrics
                        )
                        resolvedTag = newTag
                    }
                } else {
                    let hasExistingSecret = (existingRecord?.authHeaderKeychainTag == newTag)
                        || ((try? keychain.listTags(prefix: newTag))?.contains(newTag) ?? false)
                    resolvedTag = hasExistingSecret ? newTag : nil
                }
            } else {
                if let oldTag {
                    try keychain.deleteData(forTag: oldTag)
                }
                resolvedTag = nil
            }

            let normalized = MCPServerRecord(
                id: record.id,
                name: cleanName,
                transport: cleanTransport,
                url: validatedURL.absoluteString,
                enabled: record.enabled,
                isLANEndpoint: record.isLANEndpoint,
                allowPlaintextLAN: record.allowPlaintextLAN,
                authHeaderName: cleanHeaderName,
                authHeaderKeychainTag: resolvedTag,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )

            if let existingIndex {
                servers[existingIndex] = normalized
            } else {
                servers.append(normalized)
            }

            try saveMetadataUnlocked(servers)
            try writeMirrorUnlocked(servers)
            return normalized
        }
    }

    public func setEnabled(_ enabled: Bool, id: UUID) throws {
        try lock.withLock {
            var servers = try loadMetadataUnlocked()
            guard let index = servers.firstIndex(where: { $0.id == id }) else {
                throw StoreError.serverNotFound(id)
            }
            let current = servers[index]
            servers[index] = MCPServerRecord(
                id: current.id,
                name: current.name,
                transport: current.transport,
                url: current.url,
                enabled: enabled,
                isLANEndpoint: current.isLANEndpoint,
                allowPlaintextLAN: current.allowPlaintextLAN,
                authHeaderName: current.authHeaderName,
                authHeaderKeychainTag: current.authHeaderKeychainTag,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            try saveMetadataUnlocked(servers)
            try writeMirrorUnlocked(servers)
        }
    }

    public func deleteServer(id: UUID) throws {
        try lock.withLock {
            var servers = try loadMetadataUnlocked()
            guard let index = servers.firstIndex(where: { $0.id == id }) else {
                return
            }
            let removed = servers.remove(at: index)
            if let tag = removed.authHeaderKeychainTag, !tag.isEmpty {
                try keychain.deleteData(forTag: tag)
            } else if let headerName = removed.authHeaderName, !headerName.isEmpty {
                try keychain.deleteData(forTag: Self.keychainTag(for: removed.id, headerName: headerName))
            }
            try saveMetadataUnlocked(servers)
            try writeMirrorUnlocked(servers)
        }
    }

    public func hasStoredSecret(for record: MCPServerRecord) -> Bool {
        let tag: String?
        if let explicitTag = record.authHeaderKeychainTag, !explicitTag.isEmpty {
            tag = explicitTag
        } else if let header = record.authHeaderName, !header.isEmpty {
            tag = Self.keychainTag(for: record.id, headerName: header)
        } else {
            tag = nil
        }
        guard let tag, !tag.isEmpty else {
            return false
        }
        return (try? keychain.listTags(prefix: tag))?.contains(tag) ?? false
    }

    public func lookupMetadataForEndpoint(
        url: URL,
        transport: MCPTransportKind
    ) -> (headerKeychainTags: [String: String], isLANEndpoint: Bool, allowPlaintextLAN: Bool)? {
        guard let targetKey = Self.normalizedEndpointKey(for: url) else {
            return nil
        }

        let servers: [MCPServerRecord]
        do {
            servers = try listServers()
        } catch {
            return nil
        }

        for server in servers where server.enabled {
            guard Self.transportMatches(server.transport, target: transport),
                  let serverURL = URL(string: server.url),
                  let serverKey = Self.normalizedEndpointKey(for: serverURL),
                  serverKey == targetKey
            else {
                continue
            }

            var headerTags: [String: String] = [:]
            if let headerName = server.authHeaderName,
               let tag = server.authHeaderKeychainTag,
               !headerName.isEmpty,
               !tag.isEmpty
            {
                headerTags[headerName] = tag
            }
            return (
                headerKeychainTags: headerTags,
                isLANEndpoint: server.isLANEndpoint,
                allowPlaintextLAN: server.allowPlaintextLAN
            )
        }

        return nil
    }

    /// Runs an ephemeral `OmpMCPClient` connection test (`resolve` + `attach` + JSON-RPC `initialize`)
    /// with timeout cancellation and secret redaction on all returned error strings.
    ///
    /// - Parameter overrideAuthHeaderValue:
    ///   - `nil`: reads stored auth header secret from Keychain (if configured).
    ///   - `""` (empty/whitespace): overrides to send no auth header secret without reading Keychain.
    ///   - non-empty: injects the unsaved secret in-memory via an ephemeral Keychain without persisting it,
    ///     and redacts the secret (plus any whitespace-separated token suffix >= 8 chars) from error messages.
    public func testServerConnection(
        _ record: MCPServerRecord,
        overrideAuthHeaderValue: String? = nil,
        transport: HTTPTransport? = nil,
        urlSession: URLSession? = nil,
        timeoutSeconds: TimeInterval = 10
    ) async -> MCPResolveOutcome {
        let normalizedTransport = record.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedTransport == "stdio" {
            return MCPResolveOutcome(ok: false, error: OmpMCPClient.stdioUnavailableMessage)
        }

        if let url = URL(string: record.url.trimmingCharacters(in: .whitespacesAndNewlines)),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
           components.user != nil || components.password != nil
        {
            return MCPResolveOutcome(
                ok: false,
                error: LLMProviderStore.StoreError.invalidEndpointURL(record.url).localizedDescription
            )
        }

        var headerTags: [String: String] = [:]
        var secretsToRedact: [String] = []
        var clientKeychain: KeychainStoring = keychain

        if let overrideAuthHeaderValue {
            let trimmedOverride = overrideAuthHeaderValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedOverride.isEmpty {
                Self.appendRedactionCandidates(from: trimmedOverride, into: &secretsToRedact)
                if let headerName = record.authHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !headerName.isEmpty
                {
                    let ephemeralKeychain = InMemoryKeychainStore()
                    let ephemeralTag = "\(OmpMCPClient.keychainTagPrefix)test-ephemeral.\(UUID().uuidString)"
                    try? ephemeralKeychain.setData(
                        Data(trimmedOverride.utf8),
                        forTag: ephemeralTag,
                        requireBiometrics: false
                    )
                    clientKeychain = ephemeralKeychain
                    headerTags[headerName] = ephemeralTag
                }
            }
        } else if let headerName = record.authHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !headerName.isEmpty
        {
            let tag: String
            if let explicitTag = record.authHeaderKeychainTag, !explicitTag.isEmpty {
                tag = explicitTag
            } else {
                tag = Self.keychainTag(for: record.id, headerName: headerName)
            }
            if let secretData = try? keychain.getData(forTag: tag),
               let secretString = String(data: secretData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !secretString.isEmpty
            {
                headerTags[headerName] = tag
                Self.appendRedactionCandidates(from: secretString, into: &secretsToRedact)
            } else if record.authHeaderKeychainTag != nil {
                headerTags[headerName] = tag
            }
        }

        let spec = MCPServerSpec(
            transport: record.transport,
            url: record.url,
            headerKeychainTags: headerTags.isEmpty ? nil : headerTags,
            isLANEndpoint: record.isLANEndpoint,
            allowPlaintextLAN: record.allowPlaintextLAN
        )

        let collector = ConnectionTestDataCollector()
        let resolvedTransport: HTTPTransport
        if let transport {
            resolvedTransport = transport
        } else if let urlSession {
            resolvedTransport = URLSessionHTTPTransport(session: urlSession)
        } else {
            resolvedTransport = URLSessionHTTPTransport()
        }

        let client = OmpMCPClient(
            keychain: clientKeychain,
            transport: resolvedTransport,
            urlSession: urlSession,
            onData: { _, payload in
                collector.append(payload)
            }
        )

        let ephemeralServerID = "test-\(record.id.uuidString)"
        let ephemeralTunnelID = "test-tunnel-\(UUID().uuidString)"
        let boundedTimeout = max(0.05, timeoutSeconds)
        let deadlineStart = ContinuousClock.now

        let outcome = await withTaskGroup(of: MCPResolveOutcome.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    let resolveOutcome = await client.resolve(serverId: ephemeralServerID, spec: spec)
                    guard resolveOutcome.ok else {
                        return resolveOutcome
                    }

                    let attachOutcome = await client.attach(serverId: ephemeralServerID, tunnelId: ephemeralTunnelID)
                    guard attachOutcome.ok else {
                        return MCPResolveOutcome(
                            ok: false,
                            error: attachOutcome.error ?? "Failed to attach MCP tunnel.",
                            transport: resolveOutcome.transport,
                            sessionId: nil
                        )
                    }

                    let initializePayload =
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"VibeArbor","version":"1.0.0"}}}"#
                    let sendOutcome = await client.send(tunnelId: ephemeralTunnelID, data: initializePayload)
                    let sessionId = await client.sessionId(for: ephemeralServerID) ?? resolveOutcome.sessionId

                    if !sendOutcome.ok {
                        return MCPResolveOutcome(
                            ok: false,
                            error: sendOutcome.error ?? "MCP initialize request failed.",
                            transport: resolveOutcome.transport,
                            sessionId: sessionId
                        )
                    }

                    if resolveOutcome.transport == MCPTransportKind.legacySSE.rawValue, !collector.hasPayloads() {
                        let elapsed = ContinuousClock.now - deadlineStart
                        let elapsedSeconds = Double(elapsed.components.seconds)
                            + Double(elapsed.components.attoseconds) / 1e18
                        let remaining = boundedTimeout - elapsedSeconds
                        if remaining > 0 {
                            await collector.waitForFirstFrame(timeout: min(0.5, remaining))
                        }
                    }

                    if let rpcError = collector.firstJSONRPCErrorMessage() {
                        return MCPResolveOutcome(
                            ok: false,
                            error: rpcError,
                            transport: resolveOutcome.transport,
                            sessionId: sessionId
                        )
                    }

                    return MCPResolveOutcome(
                        ok: true,
                        error: nil,
                        transport: resolveOutcome.transport,
                        sessionId: sessionId
                    )
                } onCancel: {
                    Task {
                        await client.cancelAll()
                    }
                }
            }

            group.addTask {
                try? await Task.sleep(for: .seconds(boundedTimeout))
                return MCPResolveOutcome(
                    ok: false,
                    error: "MCP connection test timed out after \(Int(boundedTimeout.rounded(.up)))s."
                )
            }

            let first = await group.next()
                ?? MCPResolveOutcome(ok: false, error: "MCP connection test cancelled.")
            group.cancelAll()
            return first
        }

        await client.detach(tunnelId: ephemeralTunnelID)
        await client.cancelAll()

        let sanitizedError = outcome.error.map { Self.redactSecrets($0, secrets: secretsToRedact) }
        return MCPResolveOutcome(
            ok: outcome.ok,
            error: sanitizedError,
            transport: outcome.transport,
            sessionId: outcome.sessionId
        )
    }

    // MARK: - Validation & Helpers

    private static func validateName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 100 else {
            throw StoreError.invalidName("MCP server name must be between 1 and 100 characters.")
        }
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("\0") || trimmed.contains("..") {
            throw StoreError.invalidName("MCP server name '\(trimmed)' contains invalid path characters.")
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw StoreError.invalidName("MCP server name cannot contain control characters.")
        }
        return trimmed
    }

    private static func validateTransport(_ raw: String) throws -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "stdio" {
            throw StoreError.stdioUnavailable(OmpMCPClient.stdioUnavailableMessage)
        }
        guard normalized == "http" || normalized == "sse" else {
            throw StoreError.unsupportedTransport(raw)
        }
        return normalized
    }

    private static func validateOptionalAuthHeaderName(_ raw: String?) throws -> String? {
        guard let raw else {
            return nil
        }
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy(isRFC7230TokenChar) else {
            throw StoreError.invalidAuthHeaderName(raw)
        }
        return raw
    }

    private static func isRFC7230TokenChar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
            return true
        }
        switch v {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B,
             0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    private static func sanitizeHeaderForTag(_ headerName: String) -> String {
        var result = ""
        result.reserveCapacity(headerName.count)
        for scalar in headerName.unicodeScalars {
            let v = scalar.value
            let isSafe = (0x30...0x39).contains(v)
                || (0x41...0x5A).contains(v)
                || (0x61...0x7A).contains(v)
                || v == 0x2D // '-'
                || v == 0x2E // '.'
                || v == 0x5F // '_'
            result.append(isSafe ? Character(scalar) : "_")
        }
        return result
    }

    private static func transportMatches(_ stored: String, target: MCPTransportKind) -> Bool {
        let normalized = stored.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch target {
        case .streamableHTTP:
            return normalized == "http" || normalized == "streamable-http"
        case .legacySSE:
            return normalized == "sse"
        }
    }

    private static func normalizedEndpointKey(for url: URL) -> NormalizedEndpointKey? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.user == nil,
              components.password == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }

        let effectivePort: Int
        if let port = components.port {
            effectivePort = port
        } else if scheme == "https" {
            effectivePort = 443
        } else if scheme == "http" {
            effectivePort = 80
        } else {
            return nil
        }

        var path = components.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }

        return NormalizedEndpointKey(
            scheme: scheme,
            host: host,
            port: effectivePort,
            path: path,
            query: components.percentEncodedQuery ?? ""
        )
    }

    private static func appendRedactionCandidates(from secret: String, into secrets: inout [String]) {
        guard !secret.isEmpty else { return }
        secrets.append(secret)
        let schemeAndToken = secret.split(
            maxSplits: 1,
            omittingEmptySubsequences: true,
            whereSeparator: \.isWhitespace
        )
        if schemeAndToken.count == 2, schemeAndToken[1].count >= 8 {
            secrets.append(String(schemeAndToken[1]))
        }
    }

    private static func redactSecrets(_ message: String, secrets: [String]) -> String {
        var sanitized = UnifiedLLMClient.redactSecrets(in: message, apiKey: nil)
        for secret in secrets where !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "***")
        }
        return sanitized
    }

    // MARK: - Persistence

    private func loadMetadataUnlocked() throws -> [MCPServerRecord] {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: metadataFileURL)
        return try JSONDecoder().decode([MCPServerRecord].self, from: data)
    }

    private func saveMetadataUnlocked(_ servers: [MCPServerRecord]) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(servers)
        try data.write(to: metadataFileURL, options: .atomic)
    }

    private func writeMirrorUnlocked(_ servers: [MCPServerRecord]) throws {
        let mirrorURL = mirrorFileURL
        try FileManager.default.createDirectory(
            at: mirrorURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var entries: [String: MirrorServerEntry] = [:]
        for server in servers where server.enabled {
            entries[server.name] = MirrorServerEntry(type: server.transport, url: server.url)
        }

        let document = MirrorDocument(mcpServers: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(document)
        try data.write(to: mirrorURL, options: .atomic)
    }
}

private final class ConnectionTestDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var payloads: [String] = []
    private var firstFrameWaiter: CheckedContinuation<Void, Never>?

    func append(_ payload: String) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            payloads.append(payload)
            let cont = firstFrameWaiter
            firstFrameWaiter = nil
            return cont
        }
        waiter?.resume()
    }

    func hasPayloads() -> Bool {
        lock.withLock { !payloads.isEmpty }
    }

    func waitForFirstFrame(timeout: TimeInterval) async {
        if hasPayloads() || timeout <= 0 {
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let alreadyHasPayload = self.lock.withLock { () -> Bool in
                            if !self.payloads.isEmpty {
                                return true
                            }
                            self.firstFrameWaiter = cont
                            return false
                        }
                        if alreadyHasPayload {
                            cont.resume()
                        }
                    }
                } onCancel: {
                    let waiter = self.lock.withLock { () -> CheckedContinuation<Void, Never>? in
                        let cont = self.firstFrameWaiter
                        self.firstFrameWaiter = nil
                        return cont
                    }
                    waiter?.resume()
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
            }
            await group.next()
            group.cancelAll()
        }
    }

    func firstJSONRPCErrorMessage() -> String? {
        let snapshot = lock.withLock { payloads }
        for raw in snapshot {
            for line in raw.components(separatedBy: .newlines) {
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty,
                      let data = clean.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let errorObj = json["error"] as? [String: Any]
                else {
                    continue
                }
                let message = (errorObj["message"] as? String) ?? "MCP JSON-RPC error"
                if let code = errorObj["code"] as? Int {
                    return "MCP JSON-RPC error \(code): \(message)"
                }
                return message
            }
        }
        return nil
    }
}
