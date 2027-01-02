import Darwin
import Foundation
import VibeArborContracts

/// Transport kind resolved for an MCP server endpoint.
public enum MCPTransportKind: String, Codable, Sendable, Equatable {
    case streamableHTTP = "streamable-http"
    case legacySSE = "sse"
}

/// Server specification passed from `omp-ios` JS runtime to Swift `OmpMCPClient`.
public struct MCPServerSpec: Codable, Sendable, Equatable {
    public let transport: String
    public let url: String?
    public let headers: [String: String]?
    public let headerKeychainTags: [String: String]?
    public let isLANEndpoint: Bool
    public let allowPlaintextLAN: Bool

    public init(
        transport: String,
        url: String? = nil,
        headers: [String: String]? = nil,
        headerKeychainTags: [String: String]? = nil,
        isLANEndpoint: Bool = false,
        allowPlaintextLAN: Bool = false
    ) {
        self.transport = transport
        self.url = url
        self.headers = headers
        self.headerKeychainTags = headerKeychainTags
        self.isLANEndpoint = isLANEndpoint
        self.allowPlaintextLAN = allowPlaintextLAN
    }
}

public struct MCPResolveOutcome: Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public let transport: String?
    public let sessionId: String?

    public init(ok: Bool, error: String? = nil, transport: String? = nil, sessionId: String? = nil) {
        self.ok = ok
        self.error = error
        self.transport = transport
        self.sessionId = sessionId
    }
}

public struct MCPAttachOutcome: Sendable, Equatable {
    public let ok: Bool
    public let error: String?

    public init(ok: Bool, error: String? = nil) {
        self.ok = ok
        self.error = error
    }
}

public struct MCPSendOutcome: Sendable, Equatable {
    public let ok: Bool
    public let error: String?

    public init(ok: Bool, error: String? = nil) {
        self.ok = ok
        self.error = error
    }
}

/// Cross-platform MCP HTTP Streamable & legacy HTTP+SSE transport actor.
/// Keychain header secrets (`app.vibearbor.mcp.<serverId>.<header>`) are injected strictly
/// inside Swift `URLRequest` headers and never enter the JS runtime.
public actor OmpMCPClient {
    public typealias DataHandler = @Sendable (_ tunnelId: String, _ data: String) async -> Void
    public typealias CloseHandler = @Sendable (_ tunnelId: String, _ reason: String?) async -> Void
    public typealias CanExecuteProvider = @Sendable () async -> Bool
    public typealias PermissionChecker = @Sendable (_ serverID: String, _ toolName: String, _ argumentsJSON: String) async -> Bool
    public typealias EndpointSpecAugmenter = @Sendable (_ url: URL, _ transport: MCPTransportKind) -> (headerKeychainTags: [String: String], isLANEndpoint: Bool, allowPlaintextLAN: Bool)?
    public typealias CloudConsentChecker = @Sendable (_ serverID: String, _ endpointURL: URL) async -> Bool

    public static let stdioUnavailableMessage =
        "Local stdio MCP servers are unavailable on iPadOS. Use an HTTP Streamable or SSE endpoint."
    public static let keychainTagPrefix = "app.vibearbor.mcp."

    private struct ResolvedServer {
        let serverId: String
        let transportKind: MCPTransportKind
        let endpointURL: URL
        let spec: MCPServerSpec
        let generation: UInt64
        var sessionId: String?
    }

    private struct AttachedTunnel {
        let tunnelId: String
        let serverId: String
        let transportKind: MCPTransportKind
        let token: UInt64
        var postEndpointURL: URL
        var sseTask: Task<Void, Never>?
    }

    private let keychain: KeychainStoring
    private let transport: HTTPTransport
    private let urlSession: URLSession?
    private var canExecute: CanExecuteProvider
    private var permissionChecker: PermissionChecker?
    private var onData: DataHandler?
    private var onClose: CloseHandler?
    private var endpointSpecAugmenter: EndpointSpecAugmenter?
    private var cloudConsentChecker: CloudConsentChecker?

    private var servers: [String: ResolvedServer] = [:]
    private var tunnels: [String: AttachedTunnel] = [:]
    private var resolveCounter: UInt64 = 0
    private var attachCounter: UInt64 = 0
    private var activeTunnelTokens: [String: UInt64] = [:]
    private var pendingAttachCancels: [String: (token: UInt64, cancel: @Sendable () -> Void)] = [:]

    private var activeURLSession: URLSession? {
        if let urlSession {
            return urlSession
        }
        if transport is URLSessionHTTPTransport {
            return URLSession.shared
        }
        return nil
    }

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        transport: HTTPTransport = URLSessionHTTPTransport(),
        urlSession: URLSession? = nil,
        canExecute: @escaping CanExecuteProvider = { true },
        permissionChecker: PermissionChecker? = nil,
        onData: DataHandler? = nil,
        onClose: CloseHandler? = nil,
        endpointSpecAugmenter: EndpointSpecAugmenter? = nil,
        cloudConsentChecker: CloudConsentChecker? = nil
    ) {
        self.keychain = keychain
        self.transport = transport
        self.urlSession = urlSession
        self.canExecute = canExecute
        self.permissionChecker = permissionChecker
        self.onData = onData
        self.onClose = onClose
        self.endpointSpecAugmenter = endpointSpecAugmenter
        self.cloudConsentChecker = cloudConsentChecker
    }

    public func setCallbacks(
        canExecute: CanExecuteProvider? = nil,
        permissionChecker: PermissionChecker? = nil,
        onData: DataHandler? = nil,
        onClose: CloseHandler? = nil,
        endpointSpecAugmenter: EndpointSpecAugmenter? = nil,
        cloudConsentChecker: CloudConsentChecker? = nil
    ) {
        if let canExecute {
            self.canExecute = canExecute
        }
        if let permissionChecker {
            self.permissionChecker = permissionChecker
        }
        if let onData {
            self.onData = onData
        }
        if let onClose {
            self.onClose = onClose
        }
        if let endpointSpecAugmenter {
            self.endpointSpecAugmenter = endpointSpecAugmenter
        }
        if let cloudConsentChecker {
            self.cloudConsentChecker = cloudConsentChecker
        }
    }

    /// Validates an MCP server specification, rejects `stdio`, validates endpoint URL security,
    /// and stores the resolved configuration keyed by `serverId`.
    public func resolve(serverId: String, spec: MCPServerSpec) async -> MCPResolveOutcome {
        let cleanServerID = serverId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServerID.isEmpty else {
            return MCPResolveOutcome(ok: false, error: "MCP serverId cannot be empty.")
        }

        let normalizedTransport = spec.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedTransport == "stdio" {
            return MCPResolveOutcome(ok: false, error: Self.stdioUnavailableMessage)
        }

        let transportKind: MCPTransportKind
        switch normalizedTransport {
        case "http", "streamable-http", "streamable_http", "streamablehttp":
            transportKind = .streamableHTTP
        case "sse", "http-sse", "http+sse":
            transportKind = .legacySSE
        default:
            return MCPResolveOutcome(ok: false, error: "Unsupported MCP transport '\(spec.transport)'.")
        }

        guard let rawURL = spec.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
            return MCPResolveOutcome(ok: false, error: "MCP server '\(cleanServerID)' requires a non-empty URL.")
        }

        let augmented = URL(string: rawURL).flatMap { endpointSpecAugmenter?($0, transportKind) }
        let effectiveIsLANEndpoint = spec.isLANEndpoint || (augmented?.isLANEndpoint ?? false)
        let effectiveAllowPlaintextLAN = spec.allowPlaintextLAN || (augmented?.allowPlaintextLAN ?? false)

        var mergedHeaderTags = spec.headerKeychainTags ?? [:]
        if let augmentedTags = augmented?.headerKeychainTags, !augmentedTags.isEmpty {
            var explicitLowercaseHeaders = Set(
                mergedHeaderTags.keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            )
            if let explicitHeaders = spec.headers {
                for headerName in explicitHeaders.keys {
                    explicitLowercaseHeaders.insert(
                        headerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    )
                }
            }
            for (headerName, tag) in augmentedTags {
                let normalizedHeader = headerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !explicitLowercaseHeaders.contains(normalizedHeader) {
                    mergedHeaderTags[headerName] = tag
                }
            }
        }

        let effectiveSpec = MCPServerSpec(
            transport: spec.transport,
            url: spec.url,
            headers: spec.headers,
            headerKeychainTags: mergedHeaderTags.isEmpty ? nil : mergedHeaderTags,
            isLANEndpoint: effectiveIsLANEndpoint,
            allowPlaintextLAN: effectiveAllowPlaintextLAN
        )

        let validatedURL: URL
        do {
            validatedURL = try LLMProviderStore.validateEndpointURL(
                rawURL,
                isLANEndpoint: effectiveSpec.isLANEndpoint,
                allowPlaintextLAN: effectiveSpec.allowPlaintextLAN
            )
        } catch {
            return MCPResolveOutcome(ok: false, error: error.localizedDescription)
        }

        if let tagMap = effectiveSpec.headerKeychainTags {
            for (headerName, tag) in tagMap {
                let cleanHeader = headerName.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanHeader.isEmpty, cleanTag.hasPrefix(Self.keychainTagPrefix) else {
                    return MCPResolveOutcome(
                        ok: false,
                        error: "Invalid MCP keychain tag for header '\(headerName)'; must use '\(Self.keychainTagPrefix)' prefix."
                    )
                }
            }
        }

        let existingServer = servers[cleanServerID]
        let existingSessionId: String?
        if let existingServer,
           Self.normalizedOrigin(for: existingServer.endpointURL) == Self.normalizedOrigin(for: validatedURL)
        {
            existingSessionId = existingServer.sessionId
        } else {
            existingSessionId = nil
        }

        resolveCounter &+= 1
        servers[cleanServerID] = ResolvedServer(
            serverId: cleanServerID,
            transportKind: transportKind,
            endpointURL: validatedURL,
            spec: effectiveSpec,
            generation: resolveCounter,
            sessionId: existingSessionId
        )

        return MCPResolveOutcome(
            ok: true,
            error: nil,
            transport: transportKind.rawValue,
            sessionId: existingSessionId
        )
    }

    /// Attaches a logical tunnel to a previously resolved MCP server.
    /// For legacy HTTP+SSE, opens the `GET` SSE stream and captures the `endpoint` event first.
    public func attach(serverId: String, tunnelId: String) async -> MCPAttachOutcome {
        let cleanServerID = serverId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTunnelID = tunnelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTunnelID.isEmpty else {
            return MCPAttachOutcome(ok: false, error: "MCP tunnelId cannot be empty.")
        }
        guard let server = servers[cleanServerID] else {
            return MCPAttachOutcome(ok: false, error: "MCP server '\(cleanServerID)' has not been resolved.")
        }

        if let existing = tunnels.removeValue(forKey: cleanTunnelID) {
            existing.sseTask?.cancel()
        }
        if let pending = pendingAttachCancels.removeValue(forKey: cleanTunnelID) {
            pending.cancel()
        }

        attachCounter &+= 1
        let attachToken = attachCounter
        activeTunnelTokens[cleanTunnelID] = attachToken

        if let consentError = await ensureRemoteCloudConsent(for: server) {
            if activeTunnelTokens[cleanTunnelID] == attachToken {
                activeTunnelTokens.removeValue(forKey: cleanTunnelID)
            }
            return MCPAttachOutcome(ok: false, error: consentError)
        }
        guard activeTunnelTokens[cleanTunnelID] == attachToken,
              let latestServer = servers[cleanServerID],
              latestServer.generation == server.generation
        else {
            if activeTunnelTokens[cleanTunnelID] == attachToken {
                activeTunnelTokens.removeValue(forKey: cleanTunnelID)
            }
            return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(cleanTunnelID)' was detached during attach.")
        }

        switch latestServer.transportKind {
        case .streamableHTTP:
            tunnels[cleanTunnelID] = AttachedTunnel(
                tunnelId: cleanTunnelID,
                serverId: cleanServerID,
                transportKind: .streamableHTTP,
                token: attachToken,
                postEndpointURL: latestServer.endpointURL,
                sseTask: nil
            )
            return MCPAttachOutcome(ok: true)

        case .legacySSE:
            return await attachLegacySSE(server: latestServer, tunnelId: cleanTunnelID, token: attachToken)
        }
    }

    /// Dispatches a JSON-RPC payload over an attached MCP tunnel, gating `tools/call`
    /// through `canExecute` and `permissionChecker` before any network request is made.
    @discardableResult
    public func send(tunnelId: String, data: String) async -> MCPSendOutcome {
        guard let initialTunnel = tunnels[tunnelId],
              let initialServer = servers[initialTunnel.serverId]
        else {
            return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
        }

        let expectedTunnelToken = initialTunnel.token
        let expectedServerGeneration = initialServer.generation
        let extractedIds = Self.extractJSONRPCIds(from: data)
        if let blockedReason = await checkToolsCallPermission(data: data, serverId: initialServer.serverId) {
            guard tunnels[tunnelId]?.token == expectedTunnelToken else {
                return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
            }
            await emitJSONRPCErrorIfPossible(
                ids: extractedIds,
                tunnelId: tunnelId,
                expectedToken: expectedTunnelToken,
                code: -32001,
                message: blockedReason
            )
            return MCPSendOutcome(ok: false, error: blockedReason)
        }

        guard let preConsentTunnel = tunnels[tunnelId],
              preConsentTunnel.token == expectedTunnelToken,
              let preConsentServer = servers[preConsentTunnel.serverId],
              preConsentServer.generation == expectedServerGeneration
        else {
            return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
        }

        if let consentError = await ensureRemoteCloudConsent(for: preConsentServer) {
            guard tunnels[tunnelId]?.token == expectedTunnelToken,
                  servers[preConsentServer.serverId]?.generation == expectedServerGeneration
            else {
                return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
            }
            await emitJSONRPCErrorIfPossible(
                ids: extractedIds,
                tunnelId: tunnelId,
                expectedToken: expectedTunnelToken,
                code: -32001,
                message: consentError
            )
            return MCPSendOutcome(ok: false, error: consentError)
        }

        guard let activeTunnel = tunnels[tunnelId],
              activeTunnel.token == expectedTunnelToken,
              let activeServer = servers[activeTunnel.serverId],
              activeServer.generation == expectedServerGeneration
        else {
            return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
        }

        let built = buildAuthorizedRequest(
            url: activeTunnel.postEndpointURL,
            method: "POST",
            server: activeServer,
            accept: "application/json, text/event-stream",
            contentType: "application/json",
            body: Data(data.utf8)
        )

        do {
            let responseData: Data
            let response: HTTPURLResponse
            let redirectDelegate: MCPRedirectValidatorDelegate?

            if let activeSession = activeURLSession {
                let delegate = MCPRedirectValidatorDelegate(
                    expectedOriginURL: activeServer.endpointURL,
                    isLANEndpoint: activeServer.spec.isLANEndpoint,
                    allowPlaintextLAN: activeServer.spec.allowPlaintextLAN
                )
                redirectDelegate = delegate
                let (dataOut, urlResponse) = try await activeSession.data(for: built.request, delegate: delegate)
                guard let httpResponse = urlResponse as? HTTPURLResponse else {
                    throw ForgeError.invalidResponse
                }
                responseData = dataOut
                response = httpResponse
            } else {
                redirectDelegate = nil
                (responseData, response) = try await transport.send(built.request)
            }

            guard let postSendTunnel = tunnels[tunnelId],
                  postSendTunnel.token == expectedTunnelToken,
                  let latestServer = servers[postSendTunnel.serverId]
            else {
                return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
            }

            if let blockedRedirect = redirectDelegate?.rejectedErrorMessage {
                let safeErr = Self.redactSecrets(blockedRedirect, secrets: built.secrets)
                await emitJSONRPCErrorIfPossible(
                    ids: extractedIds,
                    tunnelId: tunnelId,
                    expectedToken: expectedTunnelToken,
                    code: -32000,
                    message: safeErr
                )
                return MCPSendOutcome(ok: false, error: safeErr)
            }

            if let finalURL = response.url {
                _ = try Self.validateSameOriginEndpoint(
                    candidateURL: finalURL,
                    expectedOriginURL: activeServer.endpointURL,
                    spec: activeServer.spec
                )
            }

            if latestServer.generation == activeServer.generation,
               let newSessionId = Self.headerValue(named: "Mcp-Session-Id", in: response),
               !newSessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                var updated = latestServer
                updated.sessionId = newSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
                servers[latestServer.serverId] = updated
            }

            guard response.isSuccessStatusCode else {
                let rawErr = ForgeJSONCoding.extractErrorMessage(from: responseData)
                let safeErr = Self.redactSecrets(rawErr, secrets: built.secrets)
                if response.statusCode == 404,
                   let currentLatest = servers[postSendTunnel.serverId],
                   currentLatest.generation == activeServer.generation
                {
                    var updated = currentLatest
                    updated.sessionId = nil
                    servers[currentLatest.serverId] = updated
                }
                let errorMsg = "MCP HTTP \(response.statusCode): \(safeErr)"
                await emitJSONRPCErrorIfPossible(
                    ids: extractedIds,
                    tunnelId: tunnelId,
                    expectedToken: expectedTunnelToken,
                    code: -32000,
                    message: errorMsg
                )
                return MCPSendOutcome(ok: false, error: errorMsg)
            }

            if response.statusCode == 202 || response.statusCode == 204 || responseData.isEmpty {
                return MCPSendOutcome(ok: true)
            }

            let contentType = (Self.headerValue(named: "Content-Type", in: response) ?? "").lowercased()
            if contentType.contains("text/event-stream") {
                let events = Self.parseSSEBuffer(from: responseData).events
                for event in events {
                    guard tunnels[tunnelId]?.token == expectedTunnelToken else {
                        return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
                    }
                    await emitNormalizedData(
                        tunnelId: tunnelId,
                        expectedToken: expectedTunnelToken,
                        rawPayload: event.data
                    )
                }
            } else if let text = String(data: responseData, encoding: .utf8) {
                await emitNormalizedData(
                    tunnelId: tunnelId,
                    expectedToken: expectedTunnelToken,
                    rawPayload: text
                )
            }

            return MCPSendOutcome(ok: true)
        } catch {
            guard tunnels[tunnelId]?.token == expectedTunnelToken else {
                return MCPSendOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' is not attached.")
            }
            let safeErr = Self.redactSecrets(error.localizedDescription, secrets: built.secrets)
            await emitJSONRPCErrorIfPossible(
                ids: extractedIds,
                tunnelId: tunnelId,
                expectedToken: expectedTunnelToken,
                code: -32000,
                message: safeErr
            )
            return MCPSendOutcome(ok: false, error: safeErr)
        }
    }

    /// Detaches and cancels an active MCP tunnel.
    public func detach(tunnelId: String) async {
        activeTunnelTokens.removeValue(forKey: tunnelId)
        if let pending = pendingAttachCancels.removeValue(forKey: tunnelId) {
            pending.cancel()
        }
        if let existing = tunnels.removeValue(forKey: tunnelId) {
            existing.sseTask?.cancel()
        }
    }

    /// Cancels all active MCP tunnels and clears session state.
    public func cancelAll() async {
        activeTunnelTokens.removeAll()
        let pendingCancels = Array(pendingAttachCancels.values)
        pendingAttachCancels.removeAll()
        for pending in pendingCancels {
            pending.cancel()
        }
        let activeTunnels = Array(tunnels.values)
        tunnels.removeAll()
        for tunnel in activeTunnels {
            tunnel.sseTask?.cancel()
        }
    }

    /// Returns the persisted `Mcp-Session-Id` for a resolved server, if any.
    public func sessionId(for serverId: String) -> String? {
        servers[serverId]?.sessionId
    }

    // MARK: - Legacy HTTP+SSE

    private func attachLegacySSE(server: ResolvedServer, tunnelId: String, token: UInt64) async -> MCPAttachOutcome {
        let built = buildAuthorizedRequest(
            url: server.endpointURL,
            method: "GET",
            server: server,
            accept: "text/event-stream",
            contentType: nil,
            body: nil,
            timeoutInterval: 3600
        )

        if let activeSession = activeURLSession {
            return await attachLiveSSEStream(
                session: activeSession,
                request: built.request,
                secrets: built.secrets,
                server: server,
                tunnelId: tunnelId,
                token: token
            )
        }

        // Mock HTTPTransport path (used in unit tests without URLProtocol).
        do {
            let (data, response) = try await transport.send(built.request)
            guard activeTunnelTokens[tunnelId] == token,
                  servers[server.serverId]?.generation == server.generation
            else {
                if activeTunnelTokens[tunnelId] == token {
                    activeTunnelTokens.removeValue(forKey: tunnelId)
                }
                return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' was detached during attach.")
            }
            if let finalURL = response.url {
                _ = try Self.validateSameOriginEndpoint(
                    candidateURL: finalURL,
                    expectedOriginURL: server.endpointURL,
                    spec: server.spec
                )
            }
            guard response.isSuccessStatusCode else {
                let rawErr = ForgeJSONCoding.extractErrorMessage(from: data)
                return MCPAttachOutcome(
                    ok: false,
                    error: "MCP SSE HTTP \(response.statusCode): \(Self.redactSecrets(rawErr, secrets: built.secrets))"
                )
            }

            let parsed = Self.parseSSEBuffer(from: data, flushTrailing: true)
            var capturedEndpointURL: URL?
            var bufferedMessages: [String] = []

            for event in parsed.events {
                if event.event == "endpoint" && capturedEndpointURL == nil {
                    capturedEndpointURL = try validateRedirectedEndpoint(
                        rawEndpoint: event.data,
                        baseURL: server.endpointURL,
                        spec: server.spec
                    )
                } else {
                    let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !payload.isEmpty, payload != "[DONE]" {
                        bufferedMessages.append(payload)
                    }
                }
            }

            guard let postEndpoint = capturedEndpointURL else {
                return MCPAttachOutcome(ok: false, error: "MCP SSE stream closed before providing an 'endpoint' event.")
            }
            guard activeTunnelTokens[tunnelId] == token else {
                return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' was detached during attach.")
            }

            tunnels[tunnelId] = AttachedTunnel(
                tunnelId: tunnelId,
                serverId: server.serverId,
                transportKind: .legacySSE,
                token: token,
                postEndpointURL: postEndpoint,
                sseTask: nil
            )

            for payload in bufferedMessages {
                await emitNormalizedData(tunnelId: tunnelId, expectedToken: token, rawPayload: payload)
            }
            return MCPAttachOutcome(ok: true)
        } catch {
            return MCPAttachOutcome(
                ok: false,
                error: Self.redactSecrets(error.localizedDescription, secrets: built.secrets)
            )
        }
    }

    private func attachLiveSSEStream(
        session: URLSession,
        request: URLRequest,
        secrets: [String],
        server: ResolvedServer,
        tunnelId: String,
        token: UInt64
    ) async -> MCPAttachOutcome {
        let redirectDelegate = MCPRedirectValidatorDelegate(
            expectedOriginURL: server.endpointURL,
            isLANEndpoint: server.spec.isLANEndpoint,
            allowPlaintextLAN: server.spec.allowPlaintextLAN
        )

        let bytesTask = Task<OmpMCPBytesBox, Error> {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirectDelegate)
            return OmpMCPBytesBox(bytes: bytes, response: response)
        }
        pendingAttachCancels[tunnelId] = (
            token: token,
            cancel: {
                bytesTask.cancel()
            }
        )

        let bytesBox: OmpMCPBytesBox
        do {
            bytesBox = try await withTaskCancellationHandler {
                try await bytesTask.value
            } onCancel: {
                bytesTask.cancel()
            }
        } catch {
            if pendingAttachCancels[tunnelId]?.token == token {
                pendingAttachCancels.removeValue(forKey: tunnelId)
            }
            if activeTunnelTokens[tunnelId] != token {
                return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' was detached during attach.")
            }
            activeTunnelTokens.removeValue(forKey: tunnelId)
            return MCPAttachOutcome(
                ok: false,
                error: Self.redactSecrets(error.localizedDescription, secrets: secrets)
            )
        }

        if pendingAttachCancels[tunnelId]?.token == token {
            pendingAttachCancels.removeValue(forKey: tunnelId)
        }

        let bytesStream = bytesBox.bytes
        let urlResponse = bytesBox.response

        guard activeTunnelTokens[tunnelId] == token else {
            return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' was detached during attach.")
        }

        if let blockedRedirect = redirectDelegate.rejectedErrorMessage {
            return MCPAttachOutcome(
                ok: false,
                error: Self.redactSecrets(blockedRedirect, secrets: secrets)
            )
        }

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            return MCPAttachOutcome(ok: false, error: "MCP SSE endpoint returned a non-HTTP response.")
        }

        if let finalURL = httpResponse.url {
            do {
                _ = try Self.validateSameOriginEndpoint(
                    candidateURL: finalURL,
                    expectedOriginURL: server.endpointURL,
                    spec: server.spec
                )
            } catch {
                return MCPAttachOutcome(ok: false, error: error.localizedDescription)
            }
        }

        guard httpResponse.isSuccessStatusCode else {
            return MCPAttachOutcome(ok: false, error: "MCP SSE HTTP \(httpResponse.statusCode)")
        }

        let endpointBox = MCPEndpointCaptureBox()
        let readerTask = Task<Void, Never> { [weak self] in
            var lineBuffer = Data()
            var currentEvent = "message"
            var dataLines: [String] = []
            var didCaptureEndpoint = false

            func processCompletedEvent() async {
                guard !dataLines.isEmpty else {
                    currentEvent = "message"
                    return
                }
                let joined = dataLines.joined(separator: "\n")
                let eventName = currentEvent
                currentEvent = "message"
                dataLines.removeAll()

                if eventName == "endpoint" && !didCaptureEndpoint {
                    didCaptureEndpoint = true
                    do {
                        let validated = try OmpMCPClient.validateRedirectedEndpointStatic(
                            rawEndpoint: joined,
                            baseURL: server.endpointURL,
                            spec: server.spec
                        )
                        endpointBox.resolve(with: .success(validated))
                    } catch {
                        endpointBox.resolve(with: .failure(error))
                    }
                    return
                }

                let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed != "[DONE]" {
                    if endpointBox.bufferIfNotAttached(trimmed) {
                        await self?.deliverStreamData(tunnelId: tunnelId, token: token, data: trimmed)
                    }
                }
            }

            func processLine(_ line: String) async {
                let clean = line.hasSuffix("\r") ? String(line.dropLast()) : line
                if clean.isEmpty {
                    await processCompletedEvent()
                    return
                }
                if clean.hasPrefix(":") {
                    return
                }
                if clean.hasPrefix("event:") {
                    currentEvent = String(clean.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    if currentEvent.isEmpty { currentEvent = "message" }
                } else if clean.hasPrefix("data:") {
                    var payload = String(clean.dropFirst(5))
                    if payload.hasPrefix(" ") {
                        payload = String(payload.dropFirst())
                    }
                    dataLines.append(payload)
                }
            }

            do {
                for try await byte in bytesStream {
                    if Task.isCancelled { break }
                    if byte == 0x0A { // '\n'
                        let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                        lineBuffer.removeAll(keepingCapacity: true)
                        await processLine(line)
                    } else {
                        lineBuffer.append(byte)
                    }
                }
                if !lineBuffer.isEmpty, let trailing = String(data: lineBuffer, encoding: .utf8) {
                    await processLine(trailing)
                }
                await processCompletedEvent()

                if !didCaptureEndpoint {
                    endpointBox.resolve(
                        with: .failure(ForgeError.decodingError("MCP SSE stream closed before providing an 'endpoint' event."))
                    )
                } else if !Task.isCancelled {
                    if endpointBox.bufferCloseIfNotAttached("SSE stream closed") {
                        await self?.handleStreamClosed(tunnelId: tunnelId, token: token, reason: "SSE stream closed")
                    }
                }
            } catch {
                if !didCaptureEndpoint {
                    let safeErr = OmpMCPClient.redactSecrets(error.localizedDescription, secrets: secrets)
                    endpointBox.resolve(with: .failure(ForgeError.httpError(statusCode: 0, message: safeErr)))
                } else if !Task.isCancelled {
                    let safeErr = OmpMCPClient.redactSecrets(error.localizedDescription, secrets: secrets)
                    if endpointBox.bufferCloseIfNotAttached(safeErr) {
                        await self?.handleStreamClosed(tunnelId: tunnelId, token: token, reason: safeErr)
                    }
                }
            }
        }

        pendingAttachCancels[tunnelId] = (
            token: token,
            cancel: {
                endpointBox.resolve(with: .failure(CancellationError()))
                readerTask.cancel()
            }
        )

        let endpointResult = await withTaskCancellationHandler {
            await endpointBox.wait()
        } onCancel: {
            endpointBox.resolve(with: .failure(CancellationError()))
            readerTask.cancel()
        }
        if pendingAttachCancels[tunnelId]?.token == token {
            pendingAttachCancels.removeValue(forKey: tunnelId)
        }

        guard activeTunnelTokens[tunnelId] == token,
              servers[server.serverId]?.generation == server.generation
        else {
            readerTask.cancel()
            if activeTunnelTokens[tunnelId] == token {
                activeTunnelTokens.removeValue(forKey: tunnelId)
            }
            return MCPAttachOutcome(ok: false, error: "MCP tunnel '\(tunnelId)' was detached during attach.")
        }

        switch endpointResult {
        case let .success(postEndpoint):
            tunnels[tunnelId] = AttachedTunnel(
                tunnelId: tunnelId,
                serverId: server.serverId,
                transportKind: .legacySSE,
                token: token,
                postEndpointURL: postEndpoint,
                sseTask: readerTask
            )
            let drained = endpointBox.markAttachedAndDrain()
            for payload in drained.messages {
                await emitNormalizedData(tunnelId: tunnelId, expectedToken: token, rawPayload: payload)
            }
            if drained.didClose {
                await handleStreamClosed(tunnelId: tunnelId, token: token, reason: drained.closeReason)
            }
            return MCPAttachOutcome(ok: true)

        case let .failure(error):
            readerTask.cancel()
            if activeTunnelTokens[tunnelId] == token {
                activeTunnelTokens.removeValue(forKey: tunnelId)
            }
            return MCPAttachOutcome(
                ok: false,
                error: Self.redactSecrets(error.localizedDescription, secrets: secrets)
            )
        }
    }

    private struct OmpMCPBytesBox: @unchecked Sendable {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
    }

    private func deliverStreamData(tunnelId: String, token: UInt64, data: String) async {
        guard tunnels[tunnelId]?.token == token else { return }
        await emitNormalizedData(tunnelId: tunnelId, expectedToken: token, rawPayload: data)
    }

    private func handleStreamClosed(tunnelId: String, token: UInt64, reason: String?) async {
        guard tunnels[tunnelId]?.token == token else { return }
        tunnels.removeValue(forKey: tunnelId)
        if activeTunnelTokens[tunnelId] == token {
            activeTunnelTokens.removeValue(forKey: tunnelId)
        }
        await onClose?(tunnelId, reason)
    }

    // MARK: - Permission & Request Helpers

    private nonisolated static func isLoopbackOrLocalHost(_ url: URL) -> Bool {
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty
        else {
            return false
        }
        var bareHost: String
        if rawHost.hasPrefix("["), rawHost.hasSuffix("]") {
            bareHost = String(rawHost.dropFirst().dropLast())
        } else {
            bareHost = rawHost
        }
        if bareHost.hasSuffix(".") {
            bareHost.removeLast()
        }
        guard !bareHost.isEmpty else {
            return false
        }

        if bareHost == "localhost"
            || bareHost == "127.0.0.1"
            || bareHost == "::1"
            || (bareHost.count > 6 && bareHost.hasSuffix(".local"))
        {
            return true
        }

        var v4 = in_addr()
        if inet_pton(AF_INET, bareHost, &v4) == 1 {
            let hostOrder = UInt32(bigEndian: v4.s_addr)
            let a = (hostOrder >> 24) & 0xFF
            let b = (hostOrder >> 16) & 0xFF
            if a == 127 { return true }
            if a == 10 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 169 && b == 254 { return true }
            return false
        }

        let unzonedV6 = bareHost.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? bareHost
        var v6 = in6_addr()
        if inet_pton(AF_INET6, unzonedV6, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                return true
            }
            if (bytes[0] & 0xFE) == 0xFC {
                return true
            }
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                return true
            }
        }

        return false
    }

    private func ensureRemoteCloudConsent(for server: ResolvedServer) async -> String? {
        guard !Self.isLoopbackOrLocalHost(server.endpointURL),
              let cloudConsentChecker
        else {
            return nil
        }
        let allowed = await cloudConsentChecker(server.serverId, server.endpointURL)
        guard allowed else {
            return "Third-party AI data sharing consent is required for remote MCP server '\(server.serverId)' before sending requests."
        }
        return nil
    }

    private func checkToolsCallPermission(data: String, serverId: String) async -> String? {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let fullData = trimmed.data(using: .utf8) else {
            return "Invalid MCP JSON-RPC payload: empty payload."
        }

        func extractMessages(from parsed: Any) -> [[String: Any]]? {
            if let single = parsed as? [String: Any] {
                return [single]
            }
            if let batch = parsed as? [Any] {
                return batch.compactMap { $0 as? [String: Any] }
            }
            return nil
        }

        let messages: [[String: Any]]
        if let parsed = try? JSONSerialization.jsonObject(with: fullData) {
            guard let extracted = extractMessages(from: parsed) else {
                return "Invalid MCP JSON-RPC payload: expected JSON object or array."
            }
            messages = extracted
        } else {
            let lines = trimmed
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else {
                return "Invalid MCP JSON-RPC payload: empty payload."
            }
            var collected: [[String: Any]] = []
            for line in lines {
                guard let lineData = line.data(using: .utf8),
                      let parsedLine = try? JSONSerialization.jsonObject(with: lineData),
                      let extracted = extractMessages(from: parsedLine)
                else {
                    return "Invalid MCP JSON-RPC payload: unable to parse JSON-RPC message."
                }
                collected.append(contentsOf: extracted)
            }
            messages = collected
        }

        for item in messages {
            guard (item["method"] as? String) == "tools/call" else { continue }
            let params = item["params"] as? [String: Any]
            let toolName = (params?["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let argsObj = params?["arguments"] ?? [:]
            let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
            let argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"

            let allowedExecute = await canExecute()
            guard allowedExecute else {
                return "MCP tool execution is blocked in Read & Export Only mode."
            }

            if let permissionChecker {
                let permitted = await permissionChecker(serverId, toolName, argsJSON)
                if !permitted {
                    return "MCP tool call '\(toolName.isEmpty ? "unknown" : toolName)' denied by permission policy."
                }
            }
        }

        return nil
    }

    private func emitJSONRPCErrorIfPossible(
        ids: [Any],
        tunnelId: String,
        expectedToken: UInt64,
        code: Int,
        message: String
    ) async {
        guard !ids.isEmpty else { return }
        for id in ids {
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "error": [
                    "code": code,
                    "message": message,
                ],
            ]
            if let encoded = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]),
               let jsonString = String(data: encoded, encoding: .utf8)
            {
                guard tunnels[tunnelId]?.token == expectedToken else { return }
                await onData?(tunnelId, jsonString + "\n")
            }
        }
    }

    private func emitNormalizedData(tunnelId: String, expectedToken: UInt64, rawPayload: String) async {
        let lines = Self.normalizeEmittedPayloads(from: rawPayload)
        for line in lines {
            guard tunnels[tunnelId]?.token == expectedToken else { return }
            await onData?(tunnelId, line)
        }
    }

    private nonisolated static func normalizeEmittedPayloads(from raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]" else {
            return []
        }

        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           JSONSerialization.isValidJSONObject(parsed),
           let compactData = try? JSONSerialization.data(withJSONObject: parsed, options: [.withoutEscapingSlashes]),
           let compact = String(data: compactData, encoding: .utf8)
        {
            return [compact + "\n"]
        }

        var results: [String] = []
        for rawLine in trimmed.components(separatedBy: .newlines) {
            let cleanLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLine.isEmpty, cleanLine != "[DONE]" else { continue }
            if let lineData = cleanLine.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: lineData),
               JSONSerialization.isValidJSONObject(parsed),
               let compactData = try? JSONSerialization.data(withJSONObject: parsed, options: [.withoutEscapingSlashes]),
               let compact = String(data: compactData, encoding: .utf8)
            {
                results.append(compact + "\n")
            } else {
                let singleLine = cleanLine
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                results.append(singleLine + "\n")
            }
        }
        return results
    }

    private static func extractJSONRPCIds(from data: String) -> [Any] {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let fullData = trimmed.data(using: .utf8) else {
            return []
        }

        func ids(from parsed: Any) -> [Any] {
            if let single = parsed as? [String: Any], let id = single["id"], !(id is NSNull) {
                return [id]
            }
            if let batch = parsed as? [Any] {
                return batch.compactMap { elem in
                    guard let item = elem as? [String: Any],
                          let id = item["id"],
                          !(id is NSNull)
                    else { return nil }
                    return id
                }
            }
            return []
        }

        if let parsed = try? JSONSerialization.jsonObject(with: fullData) {
            return ids(from: parsed)
        }

        var collected: [Any] = []
        for line in trimmed.components(separatedBy: .newlines) {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  let lineData = clean.data(using: .utf8),
                  let parsedLine = try? JSONSerialization.jsonObject(with: lineData)
            else { continue }
            collected.append(contentsOf: ids(from: parsedLine))
        }
        return collected
    }

    private func buildAuthorizedRequest(
        url: URL,
        method: String,
        server: ResolvedServer,
        accept: String,
        contentType: String?,
        body: Data?,
        timeoutInterval: TimeInterval? = nil
    ) -> (request: URLRequest, secrets: [String]) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let body {
            request.httpBody = body
        }

        if let headers = server.spec.headers {
            for (name, value) in headers {
                let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanName.isEmpty, cleanName.lowercased() != "mcp-session-id" else { continue }
                request.setValue(value, forHTTPHeaderField: cleanName)
            }
        }

        var injectedSecrets: [String] = []
        if let tagMap = server.spec.headerKeychainTags {
            for (headerName, tag) in tagMap {
                let cleanHeader = headerName.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanHeader.isEmpty,
                      cleanTag.hasPrefix(Self.keychainTagPrefix),
                      let secretData = try? keychain.getData(forTag: cleanTag),
                      let secretValue = String(data: secretData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      !secretValue.isEmpty
                else {
                    continue
                }
                request.setValue(secretValue, forHTTPHeaderField: cleanHeader)
                injectedSecrets.append(secretValue)
            }
        }

        if let sessionId = server.sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }

        return (request, injectedSecrets)
    }

    private func validateRedirectedEndpoint(
        rawEndpoint: String,
        baseURL: URL,
        spec: MCPServerSpec
    ) throws -> URL {
        try Self.validateRedirectedEndpointStatic(rawEndpoint: rawEndpoint, baseURL: baseURL, spec: spec)
    }

    private nonisolated static func validateRedirectedEndpointStatic(
        rawEndpoint: String,
        baseURL: URL,
        spec: MCPServerSpec
    ) throws -> URL {
        let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        else {
            throw LLMProviderStore.StoreError.invalidEndpointURL(rawEndpoint)
        }
        return try validateSameOriginEndpoint(
            candidateURL: resolved,
            expectedOriginURL: baseURL,
            spec: spec
        )
    }

    nonisolated static func validateSameOriginEndpoint(
        candidateURL: URL,
        expectedOriginURL: URL,
        spec: MCPServerSpec
    ) throws -> URL {
        let validated = try LLMProviderStore.validateEndpointURL(
            candidateURL.absoluteString,
            isLANEndpoint: spec.isLANEndpoint,
            allowPlaintextLAN: spec.allowPlaintextLAN
        )
        guard let expectedOrigin = normalizedOrigin(for: expectedOriginURL),
              let candidateOrigin = normalizedOrigin(for: validated),
              expectedOrigin == candidateOrigin
        else {
            throw ForgeError.insecureTransport(
                "Cross-origin MCP redirect/endpoint '\(candidateURL.absoluteString)' rejected; expected origin '\(expectedOriginURL.absoluteString)'."
            )
        }
        return validated
    }

    private struct NormalizedOrigin: Equatable, Sendable {
        let scheme: String
        let host: String
        let port: Int
    }

    private nonisolated static func normalizedOrigin(for url: URL) -> NormalizedOrigin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }
        let effectivePort: Int
        if let explicitPort = components.port {
            effectivePort = explicitPort
        } else if scheme == "https" {
            effectivePort = 443
        } else if scheme == "http" {
            effectivePort = 80
        } else {
            return nil
        }
        return NormalizedOrigin(scheme: scheme, host: host, port: effectivePort)
    }

    private static func headerValue(named target: String, in response: HTTPURLResponse) -> String? {
        if let direct = response.value(forHTTPHeaderField: target) {
            return direct
        }
        let lowered = target.lowercased()
        for (key, value) in response.allHeaderFields {
            if String(describing: key).lowercased() == lowered {
                return String(describing: value)
            }
        }
        return nil
    }

    private nonisolated static func redactSecrets(_ message: String, secrets: [String]) -> String {
        var sanitized = UnifiedLLMClient.redactSecrets(in: message, apiKey: nil)
        for secret in secrets where !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "***")
        }
        return sanitized
    }

    private struct SSEEvent {
        let event: String
        let data: String
    }

    private static func parseSSEBuffer(from data: Data, flushTrailing: Bool = true) -> (events: [SSEEvent], remainder: Data) {
        guard let raw = String(data: data, encoding: .utf8) else {
            return ([], Data())
        }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var events: [SSEEvent] = []
        var currentEvent = "message"
        var dataLines: [String] = []

        func flush() {
            guard !dataLines.isEmpty else {
                currentEvent = "message"
                return
            }
            events.append(SSEEvent(event: currentEvent, data: dataLines.joined(separator: "\n")))
            currentEvent = "message"
            dataLines.removeAll()
        }

        for line in lines {
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix(":") {
                continue
            }
            if line.hasPrefix("event:") {
                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if currentEvent.isEmpty { currentEvent = "message" }
            } else if line.hasPrefix("data:") {
                var payload = String(line.dropFirst(5))
                if payload.hasPrefix(" ") {
                    payload = String(payload.dropFirst())
                }
                dataLines.append(payload)
            }
        }

        if flushTrailing {
            flush()
        }
        return (events, Data())
    }
}

private final class MCPRedirectValidatorDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let expectedOriginURL: URL
    private let isLANEndpoint: Bool
    private let allowPlaintextLAN: Bool
    private let lock = NSLock()
    private var _rejectedErrorMessage: String?

    var rejectedErrorMessage: String? {
        lock.withLock { _rejectedErrorMessage }
    }

    init(expectedOriginURL: URL, isLANEndpoint: Bool, allowPlaintextLAN: Bool) {
        self.expectedOriginURL = expectedOriginURL
        self.isLANEndpoint = isLANEndpoint
        self.allowPlaintextLAN = allowPlaintextLAN
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url else {
            lock.withLock {
                _rejectedErrorMessage = "MCP redirect rejected: missing target URL."
            }
            completionHandler(nil)
            return
        }
        let spec = MCPServerSpec(
            transport: "streamable-http",
            url: expectedOriginURL.absoluteString,
            isLANEndpoint: isLANEndpoint,
            allowPlaintextLAN: allowPlaintextLAN
        )
        do {
            _ = try OmpMCPClient.validateSameOriginEndpoint(
                candidateURL: url,
                expectedOriginURL: expectedOriginURL,
                spec: spec
            )
            completionHandler(request)
        } catch {
            lock.withLock {
                _rejectedErrorMessage = error.localizedDescription
            }
            completionHandler(nil)
        }
    }
}

private final class MCPEndpointCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<URL, Error>?
    private var continuation: CheckedContinuation<Result<URL, Error>, Never>?
    private var isAttached: Bool = false
    private var bufferedMessages: [String] = []
    private var didCloseBeforeAttach: Bool = false
    private var closeReasonBeforeAttach: String?

    func resolve(with value: Result<URL, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Result<URL, Error>, Never>? in
            if result != nil { return nil }
            result = value
            let cont = continuation
            continuation = nil
            return cont
        }
        pending?.resume(returning: value)
    }

    func wait() async -> Result<URL, Error> {
        await withCheckedContinuation { cont in
            let existing = lock.withLock { () -> Result<URL, Error>? in
                if let result {
                    return result
                }
                self.continuation = cont
                return nil
            }
            if let existing {
                cont.resume(returning: existing)
            }
        }
    }

    /// Returns `true` if already attached (caller should deliver immediately);
    /// returns `false` if buffered for delivery upon attach.
    func bufferIfNotAttached(_ data: String) -> Bool {
        lock.withLock {
            if isAttached {
                return true
            }
            bufferedMessages.append(data)
            return false
        }
    }

    /// Returns `true` if already attached (caller should close immediately);
    /// returns `false` if buffered until attach completes.
    func bufferCloseIfNotAttached(_ reason: String?) -> Bool {
        lock.withLock {
            if isAttached {
                return true
            }
            didCloseBeforeAttach = true
            closeReasonBeforeAttach = reason
            return false
        }
    }

    func markAttachedAndDrain() -> (messages: [String], didClose: Bool, closeReason: String?) {
        lock.withLock {
            isAttached = true
            let msgs = bufferedMessages
            bufferedMessages.removeAll()
            let closed = didCloseBeforeAttach
            let reason = closeReasonBeforeAttach
            didCloseBeforeAttach = false
            closeReasonBeforeAttach = nil
            return (msgs, closed, reason)
        }
    }
}
