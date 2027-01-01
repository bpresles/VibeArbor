import Foundation

/// Request parameters for a Fill-In-the-Middle (FIM) inline completion.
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
        modelEngine: String = "",
        maxTokens: Int = 128,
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

/// Sanitized completion result returned by `BYOKInlineCompletionClient`.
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

/// Runtime status of BYOK/LAN AI inline autocomplete in the editor.
public enum CopilotStatusState: Sendable, Equatable {
    case disabled
    case notConfigured
    case consentRequired(providerName: String, host: String)
    case idle
    case fetching
    case blockedSensitiveFile
    case error(String)
}

/// Errors thrown by BYOK/LAN inline completion resolution and requests.
public enum InlineAICompletionError: Error, LocalizedError, Sendable, Equatable {
    case noProviderConfigured
    case missingModel(providerName: String)
    case cloudConsentRequired(providerName: String, host: String)
    case biometricUnlockRequired(providerName: String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .noProviderConfigured:
            return "No AI provider is configured. Add a provider in Settings to use inline suggestions."
        case let .missingModel(providerName):
            return "No model is configured for \(providerName). Set a default model or enter a model override."
        case let .cloudConsentRequired(providerName, host):
            return "Permission is required before sending code context to \(providerName) (\(host))."
        case let .biometricUnlockRequired(providerName):
            return "Face ID / Touch ID unlock is required to access the API key for \(providerName)."
        case let .httpError(statusCode, message):
            if message.isEmpty {
                return "AI completion request failed with HTTP \(statusCode)."
            }
            return "AI completion request failed (HTTP \(statusCode)): \(message)"
        case let .invalidResponse(detail):
            if detail.isEmpty {
                return "The AI provider returned an invalid response."
            }
            return "The AI provider returned an invalid response: \(detail)"
        }
    }
}
