import Foundation

/// Supported remote Cloud BYOK and LAN/Tailscale LLM provider backends.
/// On-device local LLM execution is explicitly excluded by design.
public enum LLMProviderKind: String, Codable, Sendable, CaseIterable {
    case anthropic
    case openAI
    case googleGemini
    case openRouter
    case mistral
    case customOpenAILAN

    public var defaultBaseURL: String {
        LLMProviderConfig.defaultBaseURL(for: self)
    }

    public var defaultModel: String {
        LLMProviderConfig.defaultModel(for: self)
    }
}

/// Configuration metadata for an LLM provider (API key is stored separately in `SecretsVault`).
public struct LLMProviderConfig: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: LLMProviderKind
    public let displayName: String
    public let baseURL: String
    public let defaultModel: String
    public let isLANEndpoint: Bool
    public let keychainTag: String
    public let allowPlaintextLAN: Bool

    public init(
        id: UUID = UUID(),
        kind: LLMProviderKind,
        displayName: String,
        baseURL: String,
        defaultModel: String,
        isLANEndpoint: Bool,
        keychainTag: String,
        allowPlaintextLAN: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.isLANEndpoint = isLANEndpoint
        self.keychainTag = keychainTag
        self.allowPlaintextLAN = allowPlaintextLAN
    }

    public static func defaultBaseURL(for kind: LLMProviderKind) -> String {
        switch kind {
        case .anthropic:
            return "https://api.anthropic.com/v1"
        case .openAI:
            return "https://api.openai.com/v1"
        case .googleGemini:
            return "https://generativelanguage.googleapis.com/v1beta"
        case .openRouter:
            return "https://openrouter.ai/api/v1"
        case .mistral:
            return "https://api.mistral.ai/v1"
        case .customOpenAILAN:
            return "http://mac-studio.local:11434/v1"
        }
    }

    public static func defaultModel(for kind: LLMProviderKind) -> String {
        switch kind {
        case .anthropic:
            return "claude-sonnet-4-5"
        case .openAI:
            return "gpt-5"
        case .googleGemini:
            return "gemini-2.5-pro"
        case .openRouter:
            return "anthropic/claude-sonnet-4.5"
        case .mistral:
            return "codestral-latest"
        case .customOpenAILAN:
            return "qwen2.5-coder:32b"
        }
    }

    public static func presetConfigs() -> [LLMProviderConfig] {
        LLMProviderKind.allCases.map { kind in
            let displayName: String
            switch kind {
            case .anthropic:
                displayName = "Anthropic"
            case .openAI:
                displayName = "OpenAI"
            case .googleGemini:
                displayName = "Google Gemini"
            case .openRouter:
                displayName = "OpenRouter"
            case .mistral:
                displayName = "Mistral"
            case .customOpenAILAN:
                displayName = "LAN / Tailscale OpenAI-Compatible"
            }

            return LLMProviderConfig(
                kind: kind,
                displayName: displayName,
                baseURL: defaultBaseURL(for: kind),
                defaultModel: defaultModel(for: kind),
                isLANEndpoint: kind == .customOpenAILAN,
                keychainTag: "app.vibearbor.llm.\(kind.rawValue)",
                allowPlaintextLAN: false
            )
        }
    }
}
