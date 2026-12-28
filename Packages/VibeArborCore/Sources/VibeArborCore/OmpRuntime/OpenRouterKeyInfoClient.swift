import CoreFoundation
import Foundation

/// Sanitized result from `GET https://openrouter.ai/api/v1/key`.
/// Raw API keys are never included in `sanitizedJSON` or `error`.
public struct OpenRouterKeyInfoResult: Sendable, Equatable {
    public let ok: Bool
    public let status: Int
    public let sanitizedJSON: String?
    public let error: String?

    public init(
        ok: Bool,
        status: Int,
        sanitizedJSON: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.status = status
        self.sanitizedJSON = sanitizedJSON
        self.error = error
    }
}

/// Keychain-safe native client for OpenRouter key budget/spend metadata.
/// Blocks all HTTP redirects so the Bearer token can never be forwarded to another origin,
/// and strictly allowlists only budget/spend fields before returning JSON to the JS runtime.
public final class OpenRouterKeyInfoClient: Sendable {
    public static let keyEndpointURL = URL(string: "https://openrouter.ai/api/v1/key")!
    public static let requestTimeoutSeconds: TimeInterval = 6

    private static let allowedTopLevelNumberKeys: [String] = [
        "limit",
        "usage",
        "usage_daily",
        "usage_weekly",
        "usage_monthly",
        "limit_remaining",
    ]
    private static let allowedTopLevelStringKeys: [String] = [
        "limit_reset",
        "limit_resets_at",
        "resets_at",
    ]
    private static let allowedBudgetStringKeys: [String] = [
        "scope",
        "reset_interval",
        "resets_at",
    ]
    private static let allowedBudgetIDKeys: [String] = [
        "guardrail_id",
        "budget_id",
    ]
    private static let allowedBudgetNumberKeys: [String] = [
        "limit_usd",
        "spend_usd",
        "remaining_usd",
    ]

    private let transport: HTTPTransport
    private let ownedSession: URLSession?
    private let redirectDelegate: OpenRouterRedirectBlockerDelegate?

    public convenience init(transport: HTTPTransport? = nil) {
        if let transport {
            self.init(transport: transport, ownedSession: nil, redirectDelegate: nil)
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.requestTimeoutSeconds
            configuration.timeoutIntervalForResource = Self.requestTimeoutSeconds
            configuration.httpCookieAcceptPolicy = .never
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.init(sessionConfiguration: configuration)
        }
    }

    internal convenience init(sessionConfiguration: URLSessionConfiguration) {
        let delegate = OpenRouterRedirectBlockerDelegate()
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        self.init(
            transport: URLSessionHTTPTransport(session: session),
            ownedSession: session,
            redirectDelegate: delegate
        )
    }

    private init(
        transport: HTTPTransport,
        ownedSession: URLSession?,
        redirectDelegate: OpenRouterRedirectBlockerDelegate?
    ) {
        self.transport = transport
        self.ownedSession = ownedSession
        self.redirectDelegate = redirectDelegate
    }

    deinit {
        ownedSession?.finishTasksAndInvalidate()
    }

    public func fetchKeyInfo(apiKey: String) async -> OpenRouterKeyInfoResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return OpenRouterKeyInfoResult(
                ok: false,
                status: 0,
                sanitizedJSON: nil,
                error: "no OpenRouter key"
            )
        }

        var request = URLRequest(url: Self.keyEndpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeoutSeconds
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, httpResponse) = try await transport.send(request)
            _ = redirectDelegate?.consumeBlockedStatus()

            let status = httpResponse.statusCode
            if (300..<400).contains(status) {
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: status,
                    sanitizedJSON: nil,
                    error: "redirect rejected"
                )
            }

            guard (200..<300).contains(status) else {
                let message = (status == 401 || status == 403)
                    ? "key rejected (\(status))"
                    : "HTTP \(status)"
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: status,
                    sanitizedJSON: nil,
                    error: message
                )
            }

            guard let sanitized = Self.sanitizePayloadData(data) else {
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: status,
                    sanitizedJSON: nil,
                    error: "unavailable"
                )
            }

            return OpenRouterKeyInfoResult(
                ok: true,
                status: status,
                sanitizedJSON: sanitized,
                error: nil
            )
        } catch {
            if let blockedStatus = redirectDelegate?.consumeBlockedStatus() {
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: blockedStatus,
                    sanitizedJSON: nil,
                    error: "redirect rejected"
                )
            }

            let redactedDescription = Self.redactKey(trimmedKey, in: error.localizedDescription)
            _ = redactedDescription // Never surface raw error details or key fragments.

            if Self.isTimeoutOrCancellation(error) {
                return OpenRouterKeyInfoResult(
                    ok: false,
                    status: 0,
                    sanitizedJSON: nil,
                    error: "timeout"
                )
            }

            return OpenRouterKeyInfoResult(
                ok: false,
                status: 0,
                sanitizedJSON: nil,
                error: "unavailable"
            )
        }
    }

    internal static func sanitizePayloadData(_ data: Data) -> String? {
        guard let parsed = try? JSONSerialization.jsonObject(with: data),
              let root = parsed as? [String: Any]
        else {
            return nil
        }

        let source = (root["data"] as? [String: Any]) ?? root
        var sanitizedData: [String: Any] = [:]

        for key in allowedTopLevelNumberKeys {
            if let number = finiteJSONNumber(source[key]) {
                sanitizedData[key] = number
            }
        }

        for key in allowedTopLevelStringKeys {
            if let stringValue = source[key] as? String {
                sanitizedData[key] = stringValue
            }
        }

        if let rawBudgets = source["budgets"] as? [Any] {
            var sanitizedBudgets: [[String: Any]] = []
            sanitizedBudgets.reserveCapacity(rawBudgets.count)

            for rawEntry in rawBudgets {
                guard let entry = rawEntry as? [String: Any] else { continue }
                var cleanEntry: [String: Any] = [:]

                for key in allowedBudgetStringKeys {
                    if let stringValue = entry[key] as? String {
                        cleanEntry[key] = stringValue
                    }
                }
                for key in allowedBudgetIDKeys {
                    if let stringValue = entry[key] as? String {
                        cleanEntry[key] = stringValue
                    } else if let numberValue = finiteJSONNumber(entry[key]) {
                        cleanEntry[key] = numberValue
                    }
                }
                for key in allowedBudgetNumberKeys {
                    if let numberValue = finiteJSONNumber(entry[key]) {
                        cleanEntry[key] = numberValue
                    }
                }

                sanitizedBudgets.append(cleanEntry)
            }

            sanitizedData["budgets"] = sanitizedBudgets
        }

        let envelope: [String: Any] = ["data": sanitizedData]
        guard JSONSerialization.isValidJSONObject(envelope),
              let encoded = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let jsonString = String(data: encoded, encoding: .utf8)
        else {
            return nil
        }
        return jsonString
    }

    private static func finiteJSONNumber(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite
        else {
            return nil
        }
        return number
    }

    private static func isTimeoutOrCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && (nsError.code == NSURLErrorTimedOut || nsError.code == NSURLErrorCancelled)
    }

    private static func redactKey(_ apiKey: String, in text: String) -> String {
        guard !apiKey.isEmpty else { return text }
        return text.replacingOccurrences(of: apiKey, with: "[REDACTED]")
    }
}

private final class OpenRouterRedirectBlockerDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var blockedRedirectStatuses: [Int: Int] = [:]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        lock.withLock {
            blockedRedirectStatuses[task.taskIdentifier] = response.statusCode
        }
        completionHandler(nil)
    }

    func consumeBlockedStatus() -> Int? {
        lock.withLock {
            guard let first = blockedRedirectStatuses.first else {
                return nil
            }
            blockedRedirectStatuses.removeValue(forKey: first.key)
            return first.value
        }
    }
}
