import Foundation
import VibeArborContracts

/// BYOK & local LAN inline completion client backed by `UnifiedLLMClient` and `LLMProviderStore`.
public actor BYOKInlineCompletionClient {
    public static let maxOutputCharacters = 1_200
    public static let maxOutputLines = 14

    private let llmClient: UnifiedLLMClient
    private let providerStore: LLMProviderStore
    private let consentChecker: (@Sendable (_ provider: LLMProviderConfig) -> Bool)?

    public init(
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        providerStore: LLMProviderStore = LLMProviderStore(),
        consentChecker: (@Sendable (_ provider: LLMProviderConfig) -> Bool)? = nil
    ) {
        self.llmClient = llmClient
        self.providerStore = providerStore
        self.consentChecker = consentChecker
    }

    public func resolveProvider(preferredProviderID: UUID?) throws -> LLMProviderConfig {
        let providers = try providerStore.listProviders()
        if let preferredProviderID,
           let match = providers.first(where: { $0.id == preferredProviderID })
        {
            return match
        }
        if let primary = providers.first {
            return primary
        }
        throw InlineAICompletionError.noProviderConfigured
    }

    public func fetchInlineCompletion(
        _ request: CopilotCompletionRequest,
        preferredProviderID: UUID? = nil,
        modelOverride: String? = nil
    ) async throws -> CopilotCompletionResult? {
        try Task.checkCancellation()

        let provider = try resolveProvider(preferredProviderID: preferredProviderID)
        try ensureCloudConsentIfNeeded(for: provider)

        let resolvedModel = Self.resolveModel(
            modelOverride: modelOverride,
            requestModel: request.modelEngine,
            providerDefaultModel: provider.defaultModel
        )
        guard !resolvedModel.isEmpty else {
            throw InlineAICompletionError.missingModel(providerName: provider.displayName)
        }

        let apiKey = try providerStore.loadAPIKeyNonInteractive(for: provider)
        if apiKey == nil && !provider.isLANEndpoint && providerStore.hasStoredAPIKey(for: provider) {
            throw InlineAICompletionError.biometricUnlockRequired(providerName: provider.displayName)
        }

        let systemPrompt = """
        You are an inline code completion engine. Return ONLY the exact raw code completion to insert at <CURSOR>.
        Do not include markdown code fences, backticks, explanations, or any repeated prefix/suffix text.
        If no completion is appropriate, return an empty response.
        """

        let userPrompt = """
        File: \(request.filePath)
        Language: \(request.languageID)
        <PREFIX>\(request.prefix)</PREFIX><CURSOR><SUFFIX>\(request.suffix)</SUFFIX>
        """

        let clampedMaxTokens = min(max(32, request.maxTokens), 192)
        let stream = llmClient.streamChat(
            provider: provider,
            apiKey: apiKey,
            model: resolvedModel,
            systemPrompt: systemPrompt,
            messages: [LLMChatMessageInput(role: "user", content: userPrompt)],
            tools: [],
            maxTokens: clampedMaxTokens,
            temperature: 0.0
        )

        var accumulated = ""
        do {
            for try await event in stream {
                try Task.checkCancellation()
                if case let .textDelta(delta) = event {
                    accumulated += delta
                    if accumulated.count >= Self.maxOutputCharacters
                        || Self.lineCount(in: accumulated) >= Self.maxOutputLines
                    {
                        accumulated = Self.capOutput(
                            accumulated,
                            maxCharacters: Self.maxOutputCharacters,
                            maxLines: Self.maxOutputLines
                        )
                        break
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InlineAICompletionError {
            throw error
        } catch let forgeError as ForgeError {
            throw Self.mapForgeError(forgeError)
        }

        try Task.checkCancellation()

        let unfenced = CopilotFIMPromptBuilder.stripMarkdownCodeFences(accumulated)
        let sanitized = CopilotFIMPromptBuilder.sanitizeCompletion(
            unfenced,
            prefix: request.prefix,
            suffix: request.suffix
        )
        guard !sanitized.isEmpty else {
            return nil
        }
        return CopilotCompletionResult(text: sanitized, engineUsed: resolvedModel)
    }

    public func testConnection(
        preferredProviderID: UUID? = nil,
        modelOverride: String? = nil
    ) async throws -> String {
        try Task.checkCancellation()

        let provider = try resolveProvider(preferredProviderID: preferredProviderID)
        try ensureCloudConsentIfNeeded(for: provider)

        let resolvedModel = Self.resolveModel(
            modelOverride: modelOverride,
            requestModel: nil,
            providerDefaultModel: provider.defaultModel
        )
        guard !resolvedModel.isEmpty else {
            throw InlineAICompletionError.missingModel(providerName: provider.displayName)
        }

        let apiKey = try providerStore.loadAPIKey(for: provider)
        let stream = llmClient.streamChat(
            provider: provider,
            apiKey: apiKey,
            model: resolvedModel,
            systemPrompt: nil,
            messages: [LLMChatMessageInput(role: "user", content: "Reply with OK.")],
            tools: [],
            maxTokens: 16,
            temperature: 0.0
        )

        do {
            for try await _ in stream {
                try Task.checkCancellation()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InlineAICompletionError {
            throw error
        } catch let forgeError as ForgeError {
            throw Self.mapForgeError(forgeError)
        }

        return "Connected to \(provider.displayName) (\(resolvedModel))"
    }

    // MARK: - Helpers

    private func ensureCloudConsentIfNeeded(for provider: LLMProviderConfig) throws {
        guard !provider.isLANEndpoint else {
            return
        }
        let hasConsent = consentChecker?(provider) ?? false
        guard hasConsent else {
            let host = AppPreferencesBacking.normalizedConsentHost(from: provider.baseURL) ?? provider.baseURL
            throw InlineAICompletionError.cloudConsentRequired(
                providerName: provider.displayName,
                host: host
            )
        }
    }

    private static func resolveModel(
        modelOverride: String?,
        requestModel: String?,
        providerDefaultModel: String
    ) -> String {
        for candidate in [modelOverride, requestModel] {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.caseInsensitiveCompare("auto") != .orderedSame {
                return trimmed
            }
        }
        return providerDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mapForgeError(_ error: ForgeError) -> InlineAICompletionError {
        switch error {
        case let .httpError(statusCode, message):
            return .httpError(statusCode: statusCode, message: message)
        case .invalidResponse:
            return .invalidResponse("")
        default:
            return .invalidResponse(error.localizedDescription)
        }
    }

    private static func lineCount(in text: String) -> Int {
        var count = 1
        for ch in text where ch == "\n" {
            count += 1
        }
        return count
    }

    private static func capOutput(_ text: String, maxCharacters: Int, maxLines: Int) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let cappedLines = lines.count > maxLines
            ? lines.prefix(maxLines).joined(separator: "\n")
            : normalized
        if cappedLines.count > maxCharacters {
            return String(cappedLines.prefix(maxCharacters))
        }
        return cappedLines
    }
}
