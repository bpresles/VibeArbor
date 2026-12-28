import Foundation

/// Transport abstraction for forge HTTP APIs, backed by `URLSession` in production and mocked in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public enum ForgeError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case insecureTransport(String)
    case invalidResponse
    case httpError(statusCode: Int, message: String)
    case decodingError(String)
    case oauthError(code: String, description: String?)
    case oauthTimedOut

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(value):
            return "Invalid forge URL: \(value)"
        case let .insecureTransport(message):
            return message
        case .invalidResponse:
            return "Forge server returned a non-HTTP response."
        case let .httpError(statusCode, message):
            return "HTTP \(statusCode): \(message)"
        case let .decodingError(detail):
            return "Failed to decode forge response: \(detail)"
        case let .oauthError(code, description):
            if let description, !description.isEmpty {
                return "OAuth error (\(code)): \(description)"
            }
            return "OAuth error: \(code)"
        case .oauthTimedOut:
            return "OAuth Device Flow polling exceeded maximum attempts."
        }
    }
}

/// Default `URLSession`-backed HTTP transport.
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ForgeError.invalidResponse
        }
        return (data, httpResponse)
    }
}

extension HTTPURLResponse {
    var isSuccessStatusCode: Bool {
        (200..<300).contains(statusCode)
    }
}

enum ForgeJSONCoding {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ForgeError.decodingError(error.localizedDescription)
        }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    static func extractErrorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = json["message"] as? String {
                return message
            }
            if let error = json["error_description"] as? String {
                return error
            }
            if let error = json["error"] as? String {
                return error
            }
        }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown HTTP error"
    }
}

/// Redacts credentials embedded in URL userinfo (`https://user:token@host/path` -> `https://***@host/path`).
public enum URLSanitizer {
    public static func redactUserinfo(in argument: String) -> String {
        guard argument.contains("://"), argument.contains("@"),
              var components = URLComponents(string: argument),
              (components.user != nil || components.password != nil)
        else {
            return argument
        }
        components.user = "***"
        components.password = nil
        return components.string ?? argument
    }

    public static func redactArguments(_ argv: [String]) -> String {
        argv.map { redactUserinfo(in: $0) }.joined(separator: " ")
    }
}
