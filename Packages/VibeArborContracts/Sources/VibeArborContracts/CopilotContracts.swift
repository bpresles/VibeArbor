import Foundation

/// Built-in GitHub Copilot inline completion model presets.
public enum CopilotModelPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto = "auto"
    case gpt41Copilot = "gpt-41-copilot"
    case gpt4oCopilot = "gpt-4o-copilot"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return "Auto (GPT-4.1 Copilot)"
        case .gpt41Copilot:
            return "GPT-4.1 Copilot"
        case .gpt4oCopilot:
            return "GPT-4o Copilot"
        case .custom:
            return "Custom"
        }
    }

    public var engineID: String? {
        switch self {
        case .auto:
            return "gpt-41-copilot"
        case .gpt41Copilot:
            return "gpt-41-copilot"
        case .gpt4oCopilot:
            return "gpt-4o-copilot"
        case .custom:
            return nil
        }
    }
}

/// Non-secret account metadata for a connected GitHub Copilot account.
/// The underlying GitHub OAuth token lives strictly in `KeychainStoring`.
public struct GitHubCopilotAccountMetadata: Codable, Sendable, Equatable {
    public let username: String
    public let hostURL: String
    public let oauthClientID: String
    public let plan: String?
    public let sku: String?
    public let connectedAt: Date

    public init(
        username: String,
        hostURL: String,
        oauthClientID: String,
        plan: String? = nil,
        sku: String? = nil,
        connectedAt: Date = Date()
    ) {
        self.username = username
        self.hostURL = hostURL
        self.oauthClientID = oauthClientID
        self.plan = plan
        self.sku = sku
        self.connectedAt = connectedAt
    }
}

/// Short-lived Copilot session token obtained from `/copilot_internal/v2/token`.
/// Kept strictly in memory inside `GitHubCopilotClient` and never persisted to disk.
public struct CopilotSessionToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let token: String
    public let expiresAt: Date
    public let refreshInSeconds: Int
    public let proxyEndpoint: URL
    public let apiEndpoint: URL?
    public let plan: String?
    public let sku: String?

    public init(
        token: String,
        expiresAt: Date,
        refreshInSeconds: Int,
        proxyEndpoint: URL,
        apiEndpoint: URL? = nil,
        plan: String? = nil,
        sku: String? = nil
    ) {
        self.token = token
        self.expiresAt = expiresAt
        self.refreshInSeconds = refreshInSeconds
        self.proxyEndpoint = proxyEndpoint
        self.apiEndpoint = apiEndpoint
        self.plan = plan
        self.sku = sku
    }

    public var description: String {
        "CopilotSessionToken(token: <redacted>, expiresAt: \(expiresAt), proxyEndpoint: \(proxyEndpoint.host ?? "<none>"), plan: \(plan ?? "<none>"))"
    }

    public var debugDescription: String {
        description
    }
}

/// Request parameters for a Copilot Fill-In-the-Middle (FIM) inline completion.
public struct CopilotCompletionRequest: Sendable, Equatable {
    public let filePath: String
    public let prefix: String
    public let suffix: String
    public let languageID: String
    public let modelEngine: String
    public let maxTokens: Int
    public let temperature: Double

    public init(
        filePath: String,
        prefix: String,
        suffix: String,
        languageID: String,
        modelEngine: String,
        maxTokens: Int = 256,
        temperature: Double = 0.0
    ) {
        self.filePath = filePath
        self.prefix = prefix
        self.suffix = suffix
        self.languageID = languageID
        self.modelEngine = modelEngine
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

/// Sanitized completion result returned by `GitHubCopilotClient`.
public struct CopilotCompletionResult: Sendable, Equatable {
    public let text: String
    public let engineUsed: String
    public let choiceIndex: Int

    public init(
        text: String,
        engineUsed: String,
        choiceIndex: Int = 0
    ) {
        self.text = text
        self.engineUsed = engineUsed
        self.choiceIndex = choiceIndex
    }
}

/// Active ghost-text suggestion anchored to an editor tab and UTF-16 offset.
public struct CopilotGhostSuggestion: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let tabID: UUID
    public let anchorUTF16Offset: Int
    public let fullText: String
    public let remainingText: String
    public let engineUsed: String

    public init(
        id: UUID = UUID(),
        tabID: UUID,
        anchorUTF16Offset: Int,
        fullText: String,
        remainingText: String,
        engineUsed: String
    ) {
        self.id = id
        self.tabID = tabID
        self.anchorUTF16Offset = anchorUTF16Offset
        self.fullText = fullText
        self.remainingText = remainingText
        self.engineUsed = engineUsed
    }
}

/// Runtime status of GitHub Copilot inline autocomplete in the editor.
public enum CopilotStatusState: Sendable, Equatable {
    case disabled
    case signedOut
    case idle
    case fetching
    case blockedSensitiveFile
    case authExpired(String)
    case error(String)
}

/// Errors thrown by GitHub Copilot authentication, entitlement verification, and completion requests.
public enum CopilotAuthError: Error, LocalizedError, Sendable, Equatable {
    case invalidHostURL(String)
    case insecureEndpoint(String)
    case notAuthenticated
    case tokenRevoked
    case noCopilotSubscription(statusCode: Int, message: String)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case let .invalidHostURL(value):
            return "Invalid GitHub host URL: '\(value)'. An https:// URL is required."
        case let .insecureEndpoint(message):
            return message
        case .notAuthenticated:
            return "No GitHub Copilot account is signed in."
        case .tokenRevoked:
            return "GitHub Copilot authorization was revoked or expired. Please sign in again."
        case let .noCopilotSubscription(statusCode, message):
            if message.isEmpty {
                return "No active GitHub Copilot subscription found (HTTP \(statusCode))."
            }
            return "No active GitHub Copilot subscription found (HTTP \(statusCode)): \(message)"
        case let .httpError(statusCode, message):
            if message.isEmpty {
                return "Copilot request failed with HTTP \(statusCode)."
            }
            return "Copilot request failed (HTTP \(statusCode)): \(message)"
        case let .decodingError(detail):
            return "Failed to decode Copilot response: \(detail)"
        case .invalidResponse:
            return "Copilot server returned an invalid HTTP response."
        }
    }
}
