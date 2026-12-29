import Foundation

/// Supported Bring-Your-Own-Key (BYOK) web search providers.
public enum WebSearchProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case brave
    case tavily
    case exa

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .brave:
            return "Brave Search"
        case .tavily:
            return "Tavily"
        case .exa:
            return "Exa"
        }
    }

    public var endpointURL: URL {
        switch self {
        case .brave:
            return URL(string: "https://api.search.brave.com/res/v1/web/search")!
        case .tavily:
            return URL(string: "https://api.tavily.com/search")!
        case .exa:
            return URL(string: "https://api.exa.ai/search")!
        }
    }

    public var apiKeyPlaceholder: String {
        switch self {
        case .brave:
            return "BSA..."
        case .tavily:
            return "tvly-..."
        case .exa:
            return "exa-..."
        }
    }
}

/// Non-secret metadata for a configured BYOK web search provider.
/// API keys are stored strictly in device-only Apple Keychain referenced by `keychainRef`.
public struct WebSearchProviderConfig: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: WebSearchProviderKind
    public let enabled: Bool
    public let keychainRef: String
    public let updatedAtMs: Int64

    public init(
        id: UUID = UUID(),
        kind: WebSearchProviderKind,
        enabled: Bool = true,
        keychainRef: String,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.kind = kind
        self.enabled = enabled
        self.keychainRef = keychainRef
        self.updatedAtMs = updatedAtMs
    }
}

/// Normalized search hit returned by `WebSearchService`.
public struct WebSearchResultItem: Codable, Sendable, Equatable {
    public let title: String
    public let url: String
    public let snippet: String
    public let publishedDate: String?

    public init(
        title: String,
        url: String,
        snippet: String,
        publishedDate: String? = nil
    ) {
        self.title = title
        self.url = url
        self.snippet = snippet
        self.publishedDate = publishedDate
    }
}

/// Normalized response returned by `WebSearchService.search`.
public struct WebSearchResponse: Codable, Sendable, Equatable {
    public let provider: WebSearchProviderKind
    public let query: String
    public let results: [WebSearchResultItem]
    public let durationMs: Int

    public init(
        provider: WebSearchProviderKind,
        query: String,
        results: [WebSearchResultItem],
        durationMs: Int
    ) {
        self.provider = provider
        self.query = query
        self.results = results
        self.durationMs = durationMs
    }
}
