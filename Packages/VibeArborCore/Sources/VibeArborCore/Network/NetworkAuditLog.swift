import Foundation

/// Outcome of an outbound network request or policy gate recorded in `NetworkAuditLog`.
public enum NetworkAuditDecision: String, Codable, Sendable, Equatable, CaseIterable {
    case approved
    case denied
    case blockedSSRF = "blocked_ssrf"
}

/// Immutable audit entry describing a single outbound network attempt (`web_fetch` or `curl`).
public struct NetworkAuditEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let tool: String
    public let method: String
    public let sanitizedURL: String
    public let host: String
    public let decision: NetworkAuditDecision
    public let httpStatus: Int?
    public let bytesReceived: Int
    public let durationMs: Int
    public let errorSummary: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        tool: String,
        method: String,
        sanitizedURL: String,
        host: String,
        decision: NetworkAuditDecision,
        httpStatus: Int? = nil,
        bytesReceived: Int = 0,
        durationMs: Int = 0,
        errorSummary: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.tool = tool
        self.method = method
        self.sanitizedURL = sanitizedURL
        self.host = host
        self.decision = decision
        self.httpStatus = httpStatus
        self.bytesReceived = bytesReceived
        self.durationMs = durationMs
        self.errorSummary = errorSummary
    }
}

/// Thread-safe bounded ring buffer auditing all outbound network operations (`web_fetch`, `curl`).
public final class NetworkAuditLog: @unchecked Sendable {
    public static let defaultMaxEntries = 200

    public let maxEntries: Int
    private let lock = NSLock()
    private var buffer: [NetworkAuditEntry] = []

    public init(maxEntries: Int = NetworkAuditLog.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
        self.buffer.reserveCapacity(min(self.maxEntries, 64))
    }

    /// Appends an entry, sanitizing `sanitizedURL` and evicting oldest entries past `maxEntries`.
    public func record(_ entry: NetworkAuditEntry) {
        let cleanEntry = NetworkAuditEntry(
            id: entry.id,
            timestamp: entry.timestamp,
            tool: entry.tool,
            method: entry.method,
            sanitizedURL: Self.sanitizeURL(entry.sanitizedURL),
            host: entry.host,
            decision: entry.decision,
            httpStatus: entry.httpStatus,
            bytesReceived: entry.bytesReceived,
            durationMs: entry.durationMs,
            errorSummary: entry.errorSummary
        )
        lock.withLock {
            if buffer.count >= maxEntries {
                let overflow = buffer.count - maxEntries + 1
                buffer.removeFirst(overflow)
            }
            buffer.append(cleanEntry)
        }
    }

    /// Convenience helper building and recording a `NetworkAuditEntry` from a raw URL string.
    public func record(
        tool: String,
        method: String,
        url: String,
        host: String? = nil,
        decision: NetworkAuditDecision,
        httpStatus: Int? = nil,
        bytesReceived: Int = 0,
        durationMs: Int = 0,
        errorSummary: String? = nil
    ) {
        let resolvedHost = host ?? URL(string: url)?.host?.lowercased() ?? ""
        record(
            NetworkAuditEntry(
                tool: tool,
                method: method,
                sanitizedURL: Self.sanitizeURL(url),
                host: resolvedHost,
                decision: decision,
                httpStatus: httpStatus,
                bytesReceived: bytesReceived,
                durationMs: durationMs,
                errorSummary: errorSummary
            )
        )
    }

    public func entries() -> [NetworkAuditEntry] {
        lock.withLock { buffer }
    }

    public var count: Int {
        lock.withLock { buffer.count }
    }

    public func clear() {
        lock.withLock {
            buffer.removeAll(keepingCapacity: true)
        }
    }

    /// Keeps scheme, host, optional port, and path while stripping userinfo, query parameters, and fragments.
    public static func sanitizeURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if var components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           !scheme.isEmpty
        {
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            if let sanitized = components.string {
                return sanitized
            }
        }

        // Fallback sanitization if URLComponents could not parse a malformed URL.
        var fallback = trimmed
        if let qIdx = fallback.firstIndex(of: "?") {
            fallback = String(fallback[..<qIdx])
        }
        if let fIdx = fallback.firstIndex(of: "#") {
            fallback = String(fallback[..<fIdx])
        }
        if let schemeRange = fallback.range(of: "://") {
            let afterScheme = fallback[schemeRange.upperBound...]
            let authorityEnd = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
            let authority = afterScheme[..<authorityEnd]
            if let atIdx = authority.lastIndex(of: "@") {
                let cleanHost = authority[authority.index(after: atIdx)...]
                fallback = String(fallback[..<schemeRange.upperBound]) + cleanHost + afterScheme[authorityEnd...]
            }
        }
        return fallback
    }

    public static func sanitizeURL(_ url: URL) -> String {
        sanitizeURL(url.absoluteString)
    }
}
