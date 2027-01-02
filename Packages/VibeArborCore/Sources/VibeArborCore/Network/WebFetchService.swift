import Foundation
import VibeArborContracts

/// Output format supported by `WebFetchService.fetch`.
public enum WebFetchFormat: String, Sendable, Codable, CaseIterable {
    case markdown
    case text
    case raw
}

/// Errors thrown by `WebFetchService`.
public enum WebFetchError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case blockedSSRF(String)
    case responseTooLarge(bytes: Int, limit: Int)
    case timedOut(seconds: TimeInterval)
    case tooManyRedirects(Int)
    case httpError(statusCode: Int, message: String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(detail):
            return "Invalid URL: \(detail)"
        case let .blockedSSRF(reason):
            return "Blocked outbound request (SSRF policy): \(reason)"
        case let .responseTooLarge(bytes, limit):
            return "Response size (\(bytes) bytes) exceeds limit of \(limit) bytes."
        case let .timedOut(seconds):
            return "Request timed out after \(String(format: "%.1f", seconds))s."
        case let .tooManyRedirects(count):
            return "Exceeded maximum redirect limit (\(count))."
        case let .httpError(statusCode, message):
            return "HTTP \(statusCode): \(message)"
        case let .networkError(message):
            return "Network error: \(message)"
        }
    }

    var isSSRFBlock: Bool {
        if case .blockedSSRF = self { return true }
        return false
    }
}

/// Structured output returned by `WebFetchService.fetch`.
public struct WebFetchResult: Sendable, Equatable {
    public let finalURL: String
    public let httpStatus: Int
    public let contentType: String
    public let bytesReceived: Int
    public let durationMs: Int
    public let content: String
    public let isBinaryOmitted: Bool

    public init(
        finalURL: String,
        httpStatus: Int,
        contentType: String,
        bytesReceived: Int,
        durationMs: Int,
        content: String,
        isBinaryOmitted: Bool = false
    ) {
        self.finalURL = finalURL
        self.httpStatus = httpStatus
        self.contentType = contentType
        self.bytesReceived = bytesReceived
        self.durationMs = durationMs
        self.content = content
        self.isBinaryOmitted = isBinaryOmitted
    }
}

/// Native `URLSession`-based outbound HTTP client with strict SSRF guards, redirect validation,
/// streaming byte caps, HTML/JSON/RSS conversion, and a sandboxed `curl` CLI implementation.
public final class WebFetchService: @unchecked Sendable {
    public static let defaultMaxDownloadBytes = 2 * 1024 * 1024 // 2 MiB
    public static let defaultTimeoutSeconds: TimeInterval = 15.0
    public static let maxTimeoutSeconds: TimeInterval = 30.0
    public static let defaultMaxOutputChars = RTKToolLimits.defaultMaxChars // 24_000
    public static let maxRedirectCount = 10

    private let urlSession: URLSession
    private let maxDownloadBytes: Int
    private let defaultTimeoutSeconds: TimeInterval

    public static func makeDefaultURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = defaultTimeoutSeconds
        config.timeoutIntervalForResource = maxTimeoutSeconds
        return URLSession(configuration: config)
    }

    public init(
        urlSession: URLSession = WebFetchService.makeDefaultURLSession(),
        maxDownloadBytes: Int = WebFetchService.defaultMaxDownloadBytes,
        defaultTimeoutSeconds: TimeInterval = WebFetchService.defaultTimeoutSeconds
    ) {
        self.urlSession = urlSession
        self.maxDownloadBytes = max(1, maxDownloadBytes)
        self.defaultTimeoutSeconds = min(max(defaultTimeoutSeconds, 0.05), Self.maxTimeoutSeconds)
    }

    // MARK: - SSRF & Outbound URL Validation

    /// Validates that `url` is a safe outbound HTTP(S) target using `FetchURLSecurityPolicy`.
    @discardableResult
    public static func validateOutboundURL(
        _ url: URL,
        allowPlaintextHTTP: Bool = false,
        allowLoopback: Bool = false,
        allowLANHosts: Bool = false
    ) throws -> URL {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            throw WebFetchError.blockedSSRF("Missing URL scheme.")
        }

        let forbiddenSchemes: Set<String> = ["file", "data", "javascript", "blob", "ftp", "vbscript"]
        if forbiddenSchemes.contains(scheme) {
            throw WebFetchError.blockedSSRF("Scheme '\(scheme):' is forbidden.")
        }
        guard scheme == "https" || scheme == "http" else {
            throw WebFetchError.blockedSSRF("Unsupported URL scheme '\(scheme):'.")
        }

        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw WebFetchError.invalidURL("Missing host in '\(url.absoluteString)'.")
        }

        let normalizedHost = normalizeHost(rawHost)
        guard !normalizedHost.isEmpty else {
            throw WebFetchError.invalidURL("Empty host in '\(url.absoluteString)'.")
        }

        // Metadata service hostnames are unconditionally blocked.
        if normalizedHost == "metadata.google.internal"
            || normalizedHost == "metadata"
            || normalizedHost == "instance-data"
        {
            throw WebFetchError.blockedSSRF("Cloud metadata host '\(normalizedHost)' is forbidden.")
        }

        // Link-local (169.254.0.0/16), unspecified (0.0.0.0/8, ::), and IPv4-mapped equivalents are unconditionally blocked.
        if FetchURLSecurityPolicy.isBlockedInitialProxyHost(rawHost) {
            throw WebFetchError.blockedSSRF("Link-local, metadata, or unspecified address '\(normalizedHost)' is forbidden.")
        }

        // Loopback (127.0.0.0/8, ::1, localhost, *.localhost) requires explicit opt-in.
        let isLoopback = FetchURLSecurityPolicy.isLoopbackHost(rawHost)
        if isLoopback && !allowLoopback {
            throw WebFetchError.blockedSSRF("Loopback host '\(normalizedHost)' is blocked.")
        }

        // .local mDNS hostnames require explicit LAN opt-in.
        if normalizedHost == "local" || normalizedHost.hasSuffix(".local") {
            if !allowLANHosts {
                throw WebFetchError.blockedSSRF("Local mDNS host '\(normalizedHost)' is blocked.")
            }
        }

        // Private, CGNAT, unique-local, link-local IPv6, multicast ranges via FetchURLSecurityPolicy.
        if FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(rawHost) && !allowLANHosts {
            throw WebFetchError.blockedSSRF("Private, CGNAT, or reserved IP '\(normalizedHost)' is blocked.")
        }

        if scheme == "http" {
            let permittedPlaintext = allowPlaintextHTTP
                || (isLoopback && allowLoopback)
                || (FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(rawHost) && allowLANHosts)
            if !permittedPlaintext {
                throw WebFetchError.blockedSSRF("Plaintext http:// is disabled; use https://.")
            }
        }

        return url
    }

    @discardableResult
    public static func validateOutboundURL(
        _ urlString: String,
        allowPlaintextHTTP: Bool = false,
        allowLoopback: Bool = false,
        allowLANHosts: Bool = false
    ) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw WebFetchError.invalidURL(urlString)
        }
        return try validateOutboundURL(
            url,
            allowPlaintextHTTP: allowPlaintextHTTP,
            allowLoopback: allowLoopback,
            allowLANHosts: allowLANHosts
        )
    }

    // MARK: - High-Level Web Fetch

    public func fetch(
        urlString: String,
        format: WebFetchFormat = .markdown,
        maxChars: Int = WebFetchService.defaultMaxOutputChars,
        timeoutSeconds: TimeInterval? = nil,
        allowPlaintextHTTP: Bool = false,
        allowLoopback: Bool = false,
        allowLANHosts: Bool = false,
        auditLog: NetworkAuditLog? = nil
    ) async throws -> WebFetchResult {
        let start = Date()
        let clampedTimeout = min(max(timeoutSeconds ?? defaultTimeoutSeconds, 0.05), Self.maxTimeoutSeconds)

        let url: URL
        do {
            url = try Self.validateOutboundURL(
                urlString,
                allowPlaintextHTTP: allowPlaintextHTTP,
                allowLoopback: allowLoopback,
                allowLANHosts: allowLANHosts
            )
        } catch let error as WebFetchError {
            auditLog?.record(
                tool: "web_fetch",
                method: "GET",
                url: urlString,
                decision: error.isSSRFBlock ? .blockedSSRF : .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: error.localizedDescription
            )
            throw error
        }

        var request = URLRequest(url: url, timeoutInterval: clampedTimeout)
        request.httpMethod = "GET"
        request.setValue("VibeArbor/1.0 (iPadOS; +https://vibearbor.app)", forHTTPHeaderField: "User-Agent")
        request.setValue("text/markdown, text/html, application/json, application/rss+xml, application/atom+xml, text/plain;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")

        var recordedAudit = false
        do {
            let transfer = try await performValidatedRequest(
                request,
                timeoutSeconds: clampedTimeout,
                followRedirects: true,
                allowPlaintextHTTP: allowPlaintextHTTP,
                allowLoopback: allowLoopback,
                allowLANHosts: allowLANHosts
            )

            let durationMs = elapsedMs(since: start)
            let finalURLString = transfer.finalURL?.absoluteString ?? url.absoluteString
            let sanitizedFinal = NetworkAuditLog.sanitizeURL(finalURLString)
            let status = transfer.httpResponse?.statusCode ?? 200
            let rawContentType = transfer.httpResponse?.value(forHTTPHeaderField: "Content-Type")
                ?? transfer.httpResponse?.mimeType
                ?? "text/plain"

            guard status < 400 else {
                let err = WebFetchError.httpError(
                    statusCode: status,
                    message: HTTPURLResponse.localizedString(forStatusCode: status)
                )
                auditLog?.record(
                    tool: "web_fetch",
                    method: "GET",
                    url: sanitizedFinal,
                    host: transfer.finalURL?.host?.lowercased() ?? url.host?.lowercased(),
                    decision: .approved,
                    httpStatus: status,
                    bytesReceived: transfer.data.count,
                    durationMs: durationMs,
                    errorSummary: err.localizedDescription
                )
                recordedAudit = true
                throw err
            }

            let converted = Self.convertBody(
                transfer.data,
                contentType: rawContentType,
                format: format,
                sanitizedURL: sanitizedFinal,
                maxChars: maxChars
            )

            auditLog?.record(
                tool: "web_fetch",
                method: "GET",
                url: sanitizedFinal,
                host: transfer.finalURL?.host?.lowercased() ?? url.host?.lowercased(),
                decision: .approved,
                httpStatus: status,
                bytesReceived: transfer.data.count,
                durationMs: durationMs
            )
            recordedAudit = true

            return WebFetchResult(
                finalURL: sanitizedFinal,
                httpStatus: status,
                contentType: rawContentType,
                bytesReceived: transfer.data.count,
                durationMs: durationMs,
                content: converted.text,
                isBinaryOmitted: converted.isBinaryOmitted
            )
        } catch let error as WebFetchError {
            if !recordedAudit {
                auditLog?.record(
                    tool: "web_fetch",
                    method: "GET",
                    url: url.absoluteString,
                    host: url.host?.lowercased(),
                    decision: error.isSSRFBlock ? .blockedSSRF : .approved,
                    durationMs: elapsedMs(since: start),
                    errorSummary: error.localizedDescription
                )
            }
            throw error
        } catch {
            let wrapped = WebFetchError.networkError(error.localizedDescription)
            if !recordedAudit {
                auditLog?.record(
                    tool: "web_fetch",
                    method: "GET",
                    url: url.absoluteString,
                    host: url.host?.lowercased(),
                    decision: .approved,
                    durationMs: elapsedMs(since: start),
                    errorSummary: wrapped.localizedDescription
                )
            }
            throw wrapped
        }
    }

    // MARK: - Sandboxed Native `curl` Execution

    public func executeCurl(
        argv: [String],
        cwd: String,
        sandbox: SandboxPolicy? = nil,
        allowLoopback: Bool = false,
        allowPlaintextHTTP: Bool = false,
        allowLANHosts: Bool = false,
        permissionEvaluator: (@Sendable (_ host: String) async -> ACPPermissionDecision)? = nil,
        auditLog: NetworkAuditLog? = nil
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let start = Date()
        let parsed: ParsedCurlCommand
        do {
            parsed = try CurlCommandParser.parse(argv)
        } catch let parseErr as CurlArgumentError {
            return (2, "", "curl: \(parseErr.localizedDescription)\n")
        } catch {
            return (2, "", "curl: \(error.localizedDescription)\n")
        }

        let targetURL: URL
        do {
            targetURL = try Self.validateOutboundURL(
                parsed.primaryURL,
                allowPlaintextHTTP: allowPlaintextHTTP,
                allowLoopback: allowLoopback,
                allowLANHosts: allowLANHosts
            )
        } catch let error as WebFetchError {
            auditLog?.record(
                tool: "curl",
                method: parsed.resolvedMethod,
                url: parsed.primaryURL,
                decision: error.isSSRFBlock ? .blockedSSRF : .denied,
                durationMs: elapsedMs(since: start),
                errorSummary: error.localizedDescription
            )
            let errLine = parsed.silent && !parsed.showError ? "" : "curl: \(error.localizedDescription)\n"
            return (1, "", errLine)
        } catch {
            return (3, "", "curl: invalid URL '\(parsed.primaryURL)'\n")
        }

        let host = Self.normalizeHost(targetURL.host ?? "")
        if let permissionEvaluator {
            let decision = await permissionEvaluator(host)
            switch decision {
            case .autoApprove:
                break
            case let .deny(reason), let .requireUserConfirmation(reason):
                auditLog?.record(
                    tool: "curl",
                    method: parsed.resolvedMethod,
                    url: targetURL.absoluteString,
                    host: host,
                    decision: .denied,
                    durationMs: elapsedMs(since: start),
                    errorSummary: reason
                )
                return (1, "", "curl: denied: \(reason)\n")
            }
        }

        enum CurlOutputSink {
            case stdout
            case devNull
            case file(String)
        }

        let activeSandbox = sandbox ?? SandboxPolicy(sandboxRoot: cwd)
        let sink: CurlOutputSink
        if let rawOutputPath = parsed.outputPath {
            if rawOutputPath == "/dev/null" {
                sink = .devNull
            } else {
                switch activeSandbox.resolveWritePath(rawOutputPath, relativeTo: cwd) {
                case let .success(path):
                    sink = .file(path)
                case let .failure(sandboxError):
                    auditLog?.record(
                        tool: "curl",
                        method: parsed.resolvedMethod,
                        url: targetURL.absoluteString,
                        host: host,
                        decision: .denied,
                        durationMs: elapsedMs(since: start),
                        errorSummary: sandboxError.localizedDescription
                    )
                    return (23, "", "curl: (23) \(sandboxError.localizedDescription)\n")
                }
            }
        } else {
            sink = .stdout
        }

        let timeout = min(max(parsed.maxTimeSeconds ?? defaultTimeoutSeconds, 0.05), Self.maxTimeoutSeconds)
        var request = URLRequest(url: targetURL, timeoutInterval: timeout)
        request.httpMethod = parsed.resolvedMethod
        request.setValue(parsed.userAgent ?? "curl/8.7.1 VibeArbor", forHTTPHeaderField: "User-Agent")
        for (headerName, headerValue) in parsed.headers {
            request.setValue(headerValue, forHTTPHeaderField: headerName)
        }
        if let bodyData = parsed.bodyData {
            request.httpBody = bodyData
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }

        do {
            let transfer = try await performValidatedRequest(
                request,
                timeoutSeconds: timeout,
                followRedirects: parsed.followRedirects,
                allowPlaintextHTTP: allowPlaintextHTTP,
                allowLoopback: allowLoopback,
                allowLANHosts: allowLANHosts
            )

            let durationMs = elapsedMs(since: start)
            let finalURL = transfer.finalURL ?? targetURL
            let sanitizedFinal = NetworkAuditLog.sanitizeURL(finalURL)
            let status = transfer.httpResponse?.statusCode ?? 200
            let contentType = transfer.httpResponse?.value(forHTTPHeaderField: "Content-Type")
                ?? transfer.httpResponse?.mimeType
                ?? ""

            if parsed.failOnHTTPError && status >= 400 {
                let errMsg = "The requested URL returned error: \(status)"
                auditLog?.record(
                    tool: "curl",
                    method: parsed.resolvedMethod,
                    url: sanitizedFinal,
                    host: finalURL.host?.lowercased() ?? host,
                    decision: .approved,
                    httpStatus: status,
                    bytesReceived: transfer.data.count,
                    durationMs: durationMs,
                    errorSummary: errMsg
                )
                let writeOut = parsed.writeOutFormat.map {
                    Self.renderWriteOut($0, status: status, contentType: contentType, sizeDownload: transfer.data.count, finalURL: sanitizedFinal)
                } ?? ""
                let stderrMsg = parsed.silent && !parsed.showError ? "" : "curl: (22) \(errMsg)\n"
                return (22, writeOut, stderrMsg)
            }

            if case let .file(outputFile) = sink {
                let outputURL = URL(fileURLWithPath: outputFile)
                let parentURL = outputURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
                try transfer.data.write(to: outputURL, options: .atomic)
            }

            auditLog?.record(
                tool: "curl",
                method: parsed.resolvedMethod,
                url: sanitizedFinal,
                host: finalURL.host?.lowercased() ?? host,
                decision: .approved,
                httpStatus: status,
                bytesReceived: transfer.data.count,
                durationMs: durationMs
            )

            var stdout = ""
            if parsed.includeHeaders || parsed.headOnly {
                stdout += Self.formatResponseHeaders(statusCode: status, response: transfer.httpResponse)
            }
            if !parsed.headOnly, case .stdout = sink {
                if let text = String(data: transfer.data, encoding: .utf8) {
                    stdout += text
                } else {
                    stdout += "[Binary output omitted: \(transfer.data.count) bytes, content-type=\(contentType)]\n"
                }
            }
            if let writeOutFmt = parsed.writeOutFormat {
                stdout += Self.renderWriteOut(
                    writeOutFmt,
                    status: status,
                    contentType: contentType,
                    sizeDownload: transfer.data.count,
                    finalURL: sanitizedFinal
                )
            }
            return (0, stdout, "")
        } catch let error as WebFetchError {
            auditLog?.record(
                tool: "curl",
                method: parsed.resolvedMethod,
                url: targetURL.absoluteString,
                host: host,
                decision: error.isSSRFBlock ? .blockedSSRF : .approved,
                durationMs: elapsedMs(since: start),
                errorSummary: error.localizedDescription
            )
            let errLine = parsed.silent && !parsed.showError ? "" : "curl: \(error.localizedDescription)\n"
            let code: Int32 = if case .timedOut = error { 28 } else if case .tooManyRedirects = error { 47 } else { 1 }
            return (code, "", errLine)
        } catch {
            auditLog?.record(
                tool: "curl",
                method: parsed.resolvedMethod,
                url: targetURL.absoluteString,
                host: host,
                decision: .approved,
                durationMs: elapsedMs(since: start),
                errorSummary: error.localizedDescription
            )
            let errLine = parsed.silent && !parsed.showError ? "" : "curl: \(error.localizedDescription)\n"
            return (1, "", errLine)
        }
    }

    // MARK: - Low-Level URLSession Execution

    fileprivate struct TransferResult: Sendable {
        let data: Data
        let httpResponse: HTTPURLResponse?
        let finalURL: URL?
    }

    private func performValidatedRequest(
        _ request: URLRequest,
        timeoutSeconds: TimeInterval,
        followRedirects: Bool,
        allowPlaintextHTTP: Bool,
        allowLoopback: Bool,
        allowLANHosts: Bool
    ) async throws -> TransferResult {
        try Task.checkCancellation()
        let delegate = WebFetchTaskDelegate(
            initialURL: request.url,
            maxDownloadBytes: maxDownloadBytes,
            timeoutSeconds: timeoutSeconds,
            followRedirects: followRedirects,
            allowPlaintextHTTP: allowPlaintextHTTP,
            allowLoopback: allowLoopback,
            allowLANHosts: allowLANHosts
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = urlSession.dataTask(with: request)
                task.delegate = delegate
                delegate.start(task: task, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    // MARK: - Format & Content Conversion

    struct ConvertedBody {
        let text: String
        let isBinaryOmitted: Bool
    }

    static func convertBody(
        _ data: Data,
        contentType: String,
        format: WebFetchFormat,
        sanitizedURL: String,
        maxChars: Int
    ) -> ConvertedBody {
        let mime = normalizeMIMEType(contentType)
        if isBinaryMIMEType(mime) {
            let summary = "[Binary content omitted: content-type=\(mime.isEmpty ? "application/octet-stream" : mime), bytes=\(data.count), url=\(sanitizedURL)]"
            return ConvertedBody(
                text: RTKToolLimits.truncatePreservingFormatting(summary, maxChars: maxChars),
                isBinaryOmitted: true
            )
        }

        guard let rawText = decodeText(data) else {
            let summary = "[Binary content omitted: non-UTF8 payload, content-type=\(mime.isEmpty ? "application/octet-stream" : mime), bytes=\(data.count), url=\(sanitizedURL)]"
            return ConvertedBody(
                text: RTKToolLimits.truncatePreservingFormatting(summary, maxChars: maxChars),
                isBinaryOmitted: true
            )
        }

        let effectiveMaxChars = maxChars > 0 ? maxChars : defaultMaxOutputChars
        if format == .raw {
            return ConvertedBody(
                text: RTKToolLimits.truncatePreservingFormatting(rawText, maxChars: effectiveMaxChars),
                isBinaryOmitted: false
            )
        }

        let converted: String
        if mime == "text/html" || mime == "application/xhtml+xml" {
            converted = HTMLToMarkdownConverter.convert(rawText, format: format)
        } else if mime == "application/json" || mime == "text/json" || mime.hasSuffix("+json") {
            converted = prettyPrintJSONIfValid(data, fallback: rawText)
        } else if mime == "application/rss+xml"
            || mime == "application/atom+xml"
            || mime == "application/xml"
            || mime == "text/xml"
            || mime.hasSuffix("+xml")
        {
            converted = convertXMLOrFeed(rawText, data: data)
        } else {
            converted = rawText
        }

        return ConvertedBody(
            text: RTKToolLimits.truncatePreservingFormatting(converted, maxChars: effectiveMaxChars),
            isBinaryOmitted: false
        )
    }

    private static func normalizeMIMEType(_ raw: String) -> String {
        let base = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true).first ?? ""
        return String(base).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isBinaryMIMEType(_ mime: String) -> Bool {
        if mime.hasPrefix("image/")
            || mime.hasPrefix("video/")
            || mime.hasPrefix("audio/")
            || mime.hasPrefix("font/")
        {
            return true
        }
        let binaryExact: Set<String> = [
            "application/pdf",
            "application/zip",
            "application/x-zip-compressed",
            "application/gzip",
            "application/x-gzip",
            "application/x-tar",
            "application/x-bzip2",
            "application/x-xz",
            "application/octet-stream",
            "application/wasm",
            "application/vnd.ms-excel",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "application/msword",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        ]
        return binaryExact.contains(mime)
    }

    private static func decodeText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let latin1 = String(data: data, encoding: .isoLatin1),
           !latin1.unicodeScalars.contains(where: { $0.value == 0 })
        {
            return latin1
        }
        return nil
    }

    private static func prettyPrintJSONIfValid(_ data: Data, fallback: String) -> String {
        guard data.count <= 1_000_000,
              let jsonObj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(jsonObj),
              let prettyData = try? JSONSerialization.data(withJSONObject: jsonObj, options: [.prettyPrinted, .sortedKeys]),
              let prettyStr = String(data: prettyData, encoding: .utf8)
        else {
            return fallback
        }
        return prettyStr
    }

    private static func convertXMLOrFeed(_ rawText: String, data: Data) -> String {
        if let feedSummary = FeedXMLConverter.parseFeed(data: data), !feedSummary.isEmpty {
            return feedSummary
        }
        // Fallback plain XML text extraction (strip tags, decode entities, normalize whitespace).
        return HTMLToMarkdownConverter.convert(rawText, format: .text)
    }

    // MARK: - Curl Response Formatting

    private static func formatResponseHeaders(statusCode: Int, response: HTTPURLResponse?) -> String {
        let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized
        var lines = ["HTTP/1.1 \(statusCode) \(reason)"]
        if let headers = response?.allHeaderFields {
            let pairs = headers.compactMap { key, val -> (String, String)? in
                guard let k = key as? String else { return nil }
                return (k, "\(val)")
            }
            .sorted { $0.0.lowercased() < $1.0.lowercased() }
            for (k, v) in pairs {
                lines.append("\(k): \(v)")
            }
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private static func renderWriteOut(
        _ format: String,
        status: Int,
        contentType: String,
        sizeDownload: Int,
        finalURL: String
    ) -> String {
        format
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "%{http_code}", with: "\(status)")
            .replacingOccurrences(of: "%{content_type}", with: contentType)
            .replacingOccurrences(of: "%{size_download}", with: "\(sizeDownload)")
            .replacingOccurrences(of: "%{url_effective}", with: finalURL)
    }

    private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if let zoneIdx = host.firstIndex(of: "%") {
            host = String(host[..<zoneIdx])
        }
        return host
    }

    private func elapsedMs(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1000))
    }
}

// MARK: - Per-Task Redirect, Timeout & Size-Capped Streaming Delegate

private final class WebFetchTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let initialURL: URL?
    private let maxDownloadBytes: Int
    private let timeoutSeconds: TimeInterval
    private let followRedirects: Bool
    private let allowPlaintextHTTP: Bool
    private let allowLoopback: Bool
    private let allowLANHosts: Bool

    private let lock = NSLock()
    private weak var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<WebFetchService.TransferResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var overrideError: WebFetchError?
    private var redirectCount = 0
    private var settled = false
    private var cancelled = false

    init(
        initialURL: URL?,
        maxDownloadBytes: Int,
        timeoutSeconds: TimeInterval,
        followRedirects: Bool,
        allowPlaintextHTTP: Bool,
        allowLoopback: Bool,
        allowLANHosts: Bool
    ) {
        self.initialURL = initialURL
        self.maxDownloadBytes = maxDownloadBytes
        self.timeoutSeconds = timeoutSeconds
        self.followRedirects = followRedirects
        self.allowPlaintextHTTP = allowPlaintextHTTP
        self.allowLoopback = allowLoopback
        self.allowLANHosts = allowLANHosts
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<WebFetchService.TransferResult, Error>
    ) {
        let timerItem = DispatchWorkItem { [weak self, weak task] in
            guard let self else { return }
            let shouldCancel: Bool = self.lock.withLock {
                guard !self.settled, !self.cancelled, self.overrideError == nil else { return false }
                self.overrideError = .timedOut(seconds: self.timeoutSeconds)
                return true
            }
            if shouldCancel {
                task?.cancel()
            }
        }
        lock.withLock {
            self.task = task
            self.continuation = continuation
            self.timeoutWorkItem = timerItem
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timerItem)
    }

    func cancel() {
        let activeTask = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            if !settled && overrideError == nil {
                overrideError = .networkError("Cancelled")
            }
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            return task
        }
        activeTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard followRedirects else {
            completionHandler(nil)
            return
        }

        let currentRedirects: Int = lock.withLock {
            redirectCount += 1
            return redirectCount
        }
        if currentRedirects > WebFetchService.maxRedirectCount {
            lock.withLock {
                overrideError = .tooManyRedirects(WebFetchService.maxRedirectCount)
            }
            task.cancel()
            completionHandler(nil)
            return
        }

        guard let newURL = request.url else {
            lock.withLock {
                overrideError = .blockedSSRF("Invalid redirect URL.")
            }
            task.cancel()
            completionHandler(nil)
            return
        }

        let initialWasLoopback = initialURL?.host.map(FetchURLSecurityPolicy.isLoopbackHost) ?? false
        let allowLoopbackRedirect = allowLoopback
            && initialWasLoopback
            && FetchURLSecurityPolicy.isSameOrigin(initialURL, newURL)
        let allowPlaintextRedirect = allowPlaintextHTTP || allowLoopbackRedirect

        do {
            try WebFetchService.validateOutboundURL(
                newURL,
                allowPlaintextHTTP: allowPlaintextRedirect,
                allowLoopback: allowLoopbackRedirect,
                allowLANHosts: allowLANHosts
            )
        } catch let error as WebFetchError {
            lock.withLock {
                overrideError = error
            }
            task.cancel()
            completionHandler(nil)
            return
        } catch {
            lock.withLock {
                overrideError = .blockedSSRF(error.localizedDescription)
            }
            task.cancel()
            completionHandler(nil)
            return
        }

        var sanitized = request
        if !FetchURLSecurityPolicy.isSameOrigin(initialURL, newURL)
            || !FetchURLSecurityPolicy.isSameOrigin(task.currentRequest?.url, newURL)
        {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let expected = response.expectedContentLength
        if expected > Int64(maxDownloadBytes) {
            lock.withLock {
                httpResponse = response as? HTTPURLResponse
                overrideError = .responseTooLarge(bytes: Int(expected), limit: maxDownloadBytes)
            }
            completionHandler(.cancel)
            return
        }
        lock.withLock {
            httpResponse = response as? HTTPURLResponse
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let exceededBytes: Int? = lock.withLock {
            guard !settled, !cancelled, overrideError == nil else {
                return nil
            }
            let newCount = buffer.count + data.count
            if newCount > maxDownloadBytes {
                overrideError = .responseTooLarge(bytes: newCount, limit: maxDownloadBytes)
                return newCount
            }
            buffer.append(data)
            return nil
        }
        if exceededBytes != nil {
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let completion: (CheckedContinuation<WebFetchService.TransferResult, Error>?, Result<WebFetchService.TransferResult, Error>) = lock.withLock {
            guard !settled else { return (nil, .failure(WebFetchError.networkError("Already settled"))) }
            settled = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            let cont = continuation
            continuation = nil

            if let overrideError {
                return (cont, .failure(overrideError))
            }
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                    return (cont, .failure(WebFetchError.timedOut(seconds: timeoutSeconds)))
                }
                return (cont, .failure(WebFetchError.networkError(error.localizedDescription)))
            }
            let finalURL = task.currentRequest?.url ?? httpResponse?.url ?? initialURL
            return (
                cont,
                .success(WebFetchService.TransferResult(
                    data: buffer,
                    httpResponse: httpResponse,
                    finalURL: finalURL
                ))
            )
        }

        guard let cont = completion.0 else { return }
        switch completion.1 {
        case let .success(result):
            cont.resume(returning: result)
        case let .failure(err):
            cont.resume(throwing: err)
        }
    }
}

// MARK: - HTML to Markdown / Text Converter

/// Lightweight native HTML-to-Markdown and HTML-to-Text converter.
public enum HTMLToMarkdownConverter: Sendable {
    public static func convert(_ html: String, format: WebFetchFormat = .markdown) -> String {
        if format == .raw {
            return html
        }

        var working = html
        // Remove HTML comments
        working = replacingRegex(#"<!--[\s\S]*?-->"#, in: working, with: "")
        // Remove script, style, noscript, svg blocks
        for tag in ["script", "style", "noscript", "svg"] {
            working = replacingRegex(#"<\#(tag)\b[^>]*>[\s\S]*?</\#(tag)\s*>"#, in: working, with: "", options: [.caseInsensitive])
            working = replacingRegex(#"<\#(tag)\b[^>]*/\s*>"#, in: working, with: "", options: [.caseInsensitive])
        }

        if format == .text {
            working = replacingRegex(#"<br\s*/?>"#, in: working, with: "\n", options: [.caseInsensitive])
            working = replacingRegex(#"</(?:p|div|section|article|blockquote|li|tr|h[1-6]|pre|ul|ol)\s*>"#, in: working, with: "\n", options: [.caseInsensitive])
            working = replacingRegex(#"<[^>]+>"#, in: working, with: " ")
            working = decodeHTMLEntities(working)
            return normalizeWhitespace(working)
        }

        // Preserve <pre> blocks and inline formatted elements (<code>, <a>, <h1>-<h6>) in placeholders
        // so HTML entities inside them are decoded exactly once and never double-decoded by the final pass.
        var preBlocks: [String] = []
        working = replaceMatches(
            pattern: #"<pre\b[^>]*>([\s\S]*?)</pre\s*>"#,
            in: working,
            options: [.caseInsensitive]
        ) { _, groups in
            var inner = groups.first ?? ""
            inner = replacingRegex(#"^<code\b[^>]*>"#, in: inner, with: "", options: [.caseInsensitive])
            inner = replacingRegex(#"</code\s*>$"#, in: inner, with: "", options: [.caseInsensitive])
            inner = replacingRegex(#"<[^>]+>"#, in: inner, with: "")
            inner = decodeHTMLEntities(inner).trimmingCharacters(in: .newlines)
            let token = "\u{0000}VAPRE\(preBlocks.count)\u{0000}"
            preBlocks.append("\n```\n\(inner)\n```\n")
            return token
        }

        var inlineBlocks: [String] = []

        // Inline <code>...</code>
        working = replaceMatches(
            pattern: #"<code\b[^>]*>([\s\S]*?)</code\s*>"#,
            in: working,
            options: [.caseInsensitive]
        ) { _, groups in
            let inner = decodeHTMLEntities(replacingRegex(#"<[^>]+>"#, in: groups.first ?? "", with: ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return "" }
            let token = "\u{0000}VAINL\(inlineBlocks.count)\u{0000}"
            inlineBlocks.append("`\(inner)`")
            return token
        }

        // Links <a ... href="...">label</a> (filtering javascript:, vbscript:, data: after stripping whitespace/control chars)
        working = replaceMatches(
            pattern: #"<a\b([^>]*)>([\s\S]*?)</a\s*>"#,
            in: working,
            options: [.caseInsensitive]
        ) { _, groups in
            let attrs = groups.count > 0 ? groups[0] : ""
            let innerRaw = groups.count > 1 ? groups[1] : ""
            let label = collapseInlineSpaces(decodeHTMLEntities(replacingRegex(#"<[^>]+>"#, in: innerRaw, with: "")))
            let rendered: String
            if let href = extractHrefAttribute(from: attrs) {
                let normalizedSchemeCheck = String(
                    href.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F }
                ).lowercased()
                if normalizedSchemeCheck.hasPrefix("javascript:")
                    || normalizedSchemeCheck.hasPrefix("vbscript:")
                    || normalizedSchemeCheck.hasPrefix("data:")
                {
                    rendered = label
                } else if label.isEmpty {
                    rendered = href
                } else {
                    rendered = "[\(label)](\(href))"
                }
            } else {
                rendered = label
            }
            guard !rendered.isEmpty else { return "" }
            let token = "\u{0000}VAINL\(inlineBlocks.count)\u{0000}"
            inlineBlocks.append(rendered)
            return token
        }

        // Headings h1-h6
        for level in 1...6 {
            let prefix = String(repeating: "#", count: level)
            working = replaceMatches(
                pattern: #"<h\#(level)\b[^>]*>([\s\S]*?)</h\#(level)\s*>"#,
                in: working,
                options: [.caseInsensitive]
            ) { _, groups in
                let text = collapseInlineSpaces(decodeHTMLEntities(replacingRegex(#"<[^>]+>"#, in: groups.first ?? "", with: "")))
                guard !text.isEmpty else { return "" }
                let token = "\u{0000}VAINL\(inlineBlocks.count)\u{0000}"
                inlineBlocks.append("\n\n\(prefix) \(text)\n\n")
                return token
            }
        }

        // Lists, breaks, paragraphs, rules
        working = replacingRegex(#"<li\b[^>]*>"#, in: working, with: "\n- ", options: [.caseInsensitive])
        working = replacingRegex(#"</li\s*>"#, in: working, with: "", options: [.caseInsensitive])
        working = replacingRegex(#"<hr\b[^>]*/?>"#, in: working, with: "\n---\n", options: [.caseInsensitive])
        working = replacingRegex(#"<br\s*/?>"#, in: working, with: "\n", options: [.caseInsensitive])
        working = replacingRegex(#"</(?:p|div|section|article|blockquote|ul|ol)\s*>"#, in: working, with: "\n\n", options: [.caseInsensitive])
        working = replacingRegex(#"</tr\s*>"#, in: working, with: "\n", options: [.caseInsensitive])
        working = replacingRegex(#"<t[dh]\b[^>]*>"#, in: working, with: " ", options: [.caseInsensitive])

        // Strip remaining tags & decode remaining body entities (single pass)
        working = replacingRegex(#"<[^>]+>"#, in: working, with: "")
        working = decodeHTMLEntities(working)

        // Restore inline placeholders in reverse order (so headings containing links/code resolve cleanly)
        for idx in (0..<inlineBlocks.count).reversed() {
            working = working.replacingOccurrences(of: "\u{0000}VAINL\(idx)\u{0000}", with: inlineBlocks[idx])
        }
        working = normalizeWhitespace(working)

        // Restore <pre> placeholders
        for (idx, block) in preBlocks.enumerated() {
            working = working.replacingOccurrences(of: "\u{0000}VAPRE\(idx)\u{0000}", with: block)
        }
        return normalizeWhitespace(working)
    }

    /// Single-pass HTML entity decoder handling named entities and decimal/hex numeric character references.
    public static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let named: [String: String] = [
            "amp": "&",
            "lt": "<",
            "gt": ">",
            "quot": "\"",
            "apos": "'",
            "nbsp": " ",
            "mdash": "—",
            "ndash": "–",
            "hellip": "…",
            "laquo": "«",
            "raquo": "»",
        ]
        return replaceMatches(
            pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#,
            in: input
        ) { fullMatch, groups in
            guard let token = groups.first else { return fullMatch }
            if token.hasPrefix("#x") || token.hasPrefix("#X") {
                if let code = UInt32(token.dropFirst(2), radix: 16), let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
                return fullMatch
            }
            if token.hasPrefix("#") {
                if let code = UInt32(token.dropFirst(1), radix: 10), let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
                return fullMatch
            }
            return named[token.lowercased()] ?? fullMatch
        }
    }

    private static func extractHrefAttribute(from attributes: String) -> String? {
        let patterns = [
            #"href\s*=\s*"([^"]*)""#,
            #"href\s*=\s*'([^']*)'"#,
            #"href\s*=\s*([^\s"'=<>`]+)"#,
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) {
                let ns = attributes as NSString
                if let match = regex.firstMatch(in: attributes, options: [], range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges > 1
                {
                    let range = match.range(at: 1)
                    if range.location != NSNotFound {
                        return decodeHTMLEntities(ns.substring(with: range)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
        return nil
    }

    private static func collapseInlineSpaces(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let s = String(line)
            if s.contains("\u{0000}VAPRE") {
                return s
            }
            return s
                .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        var collapsed: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 {
                    collapsed.append("")
                }
            } else {
                blankRun = 0
                collapsed.append(line)
            }
        }
        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacingRegex(
        _ pattern: String,
        in input: String,
        with replacement: String,
        options: NSRegularExpression.Options = []
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return input
        }
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: replacement)
    }

    private static func replaceMatches(
        pattern: String,
        in input: String,
        options: NSRegularExpression.Options = [],
        transform: (String, [String]) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return input
        }
        let nsInput = input as NSString
        let matches = regex.matches(in: input, options: [], range: NSRange(location: 0, length: nsInput.length))
        guard !matches.isEmpty else { return input }

        let result = NSMutableString(string: input)
        for match in matches.reversed() {
            let fullMatch = nsInput.substring(with: match.range)
            var groups: [String] = []
            for idx in 1..<match.numberOfRanges {
                let r = match.range(at: idx)
                groups.append(r.location == NSNotFound ? "" : nsInput.substring(with: r))
            }
            let replacement = transform(fullMatch, groups)
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }
}

// MARK: - RSS & Atom XML Feed Parser

private final class FeedXMLConverter: NSObject, XMLParserDelegate {
    private struct FeedItem {
        var title = ""
        var link = ""
        var date = ""
        var summary = ""
    }

    private var feedTitle = ""
    private var items: [FeedItem] = []
    private var elementStack: [String] = []
    private var currentItem: FeedItem?
    private var insideItem = false
    private var isAtom = false
    private var isRSS = false
    private var currentText = ""

    static func parseFeed(data: Data) -> String? {
        let converter = FeedXMLConverter()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = converter
        guard parser.parse(), (converter.isRSS || converter.isAtom), !converter.items.isEmpty else {
            return nil
        }

        var lines: [String] = []
        let cleanFeedTitle = converter.feedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanFeedTitle.isEmpty {
            lines.append("# \(cleanFeedTitle)")
        }

        for item in converter.items {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let link = item.link.trimmingCharacters(in: .whitespacesAndNewlines)
            let date = item.date.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = HTMLToMarkdownConverter.convert(item.summary, format: .text)

            var block: [String] = []
            block.append("## \(title.isEmpty ? "(Untitled)" : title)")
            if !link.isEmpty { block.append("- Link: \(link)") }
            if !date.isEmpty { block.append("- Date: \(date)") }
            if !summary.isEmpty { block.append(summary) }
            lines.append(block.joined(separator: "\n"))
        }

        return lines.joined(separator: "\n\n")
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(elementName)
        elementStack.append(local)
        currentText = ""

        if local == "rss" || local == "channel" {
            isRSS = true
        } else if local == "feed" {
            isAtom = true
        } else if local == "item" || local == "entry" {
            insideItem = true
            currentItem = FeedItem()
            if local == "entry" { isAtom = true }
        } else if local == "link" && insideItem {
            if let href = attributeDict["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty {
                let rel = attributeDict["rel"]?.lowercased()
                if rel == nil || rel == "alternate" || currentItem?.link.isEmpty == true {
                    currentItem?.link = href
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let str = String(data: CDATABlock, encoding: .utf8) {
            currentText += str
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = localName(elementName)
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if insideItem {
            switch local {
            case "title":
                if currentItem?.title.isEmpty == true { currentItem?.title = HTMLToMarkdownConverter.decodeHTMLEntities(text) }
            case "link":
                if currentItem?.link.isEmpty == true && !text.isEmpty { currentItem?.link = text }
            case "pubdate", "published", "updated", "date":
                if currentItem?.date.isEmpty == true && !text.isEmpty { currentItem?.date = text }
            case "description", "summary", "content", "encoded":
                if !text.isEmpty {
                    if currentItem?.summary.isEmpty == true {
                        currentItem?.summary = text
                    }
                }
            case "item", "entry":
                if let item = currentItem {
                    items.append(item)
                }
                currentItem = nil
                insideItem = false
            default:
                break
            }
        } else if local == "title" && feedTitle.isEmpty && !text.isEmpty {
            feedTitle = HTMLToMarkdownConverter.decodeHTMLEntities(text)
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }

    private func localName(_ elementName: String) -> String {
        let lower = elementName.lowercased()
        if let colon = lower.lastIndex(of: ":") {
            return String(lower[lower.index(after: colon)...])
        }
        return lower
    }
}
