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

/// Metadata for a model discovered dynamically from an LLM provider's catalog endpoint.
public struct DiscoveredModelMetadata: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let contextWindow: Int?
    public let maxOutputTokens: Int?
    public let supportsReasoning: Bool?
    public let supportsVision: Bool?
    public let inputCostPerMillionUSD: Double?
    public let outputCostPerMillionUSD: Double?
    public let cacheReadCostPerMillionUSD: Double?
    public let cacheWriteCostPerMillionUSD: Double?

    public init(
        id: String,
        name: String,
        contextWindow: Int? = nil,
        maxOutputTokens: Int? = nil,
        supportsReasoning: Bool? = nil,
        supportsVision: Bool? = nil,
        inputCostPerMillionUSD: Double? = nil,
        outputCostPerMillionUSD: Double? = nil,
        cacheReadCostPerMillionUSD: Double? = nil,
        cacheWriteCostPerMillionUSD: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.supportsReasoning = supportsReasoning
        self.supportsVision = supportsVision
        self.inputCostPerMillionUSD = inputCostPerMillionUSD
        self.outputCostPerMillionUSD = outputCostPerMillionUSD
        self.cacheReadCostPerMillionUSD = cacheReadCostPerMillionUSD
        self.cacheWriteCostPerMillionUSD = cacheWriteCostPerMillionUSD
    }
}

/// Non-secret disk-cached catalog of discovered models for a specific provider.
public struct CachedProviderModelCatalog: Codable, Sendable, Equatable {
    public let providerID: UUID
    public let fetchedAtMs: Int64
    public let models: [DiscoveredModelMetadata]

    public init(
        providerID: UUID,
        fetchedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        models: [DiscoveredModelMetadata]
    ) {
        self.providerID = providerID
        self.fetchedAtMs = fetchedAtMs
        self.models = models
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
        defaultModel: String = "",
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.kind = try container.decode(LLMProviderKind.self, forKey: .kind)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.baseURL = try container.decode(String.self, forKey: .baseURL)
        self.defaultModel = try container.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        self.isLANEndpoint = try container.decode(Bool.self, forKey: .isLANEndpoint)
        self.keychainTag = try container.decode(String.self, forKey: .keychainTag)
        self.allowPlaintextLAN = try container.decodeIfPresent(Bool.self, forKey: .allowPlaintextLAN) ?? false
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
                displayName = "OpenAI-Compatible / Local LAN"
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
