import Foundation
import VibeArborContracts

/// Strict Swift 6 `Sendable` JSON value for provider tool schemas and payloads.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public struct LLMToolDefinition: Sendable, Equatable, Codable {
    public let name: String
    public let description: String
    public let parametersSchema: [String: JSONValue]

    public init(
        name: String,
        description: String,
        parametersSchema: [String: JSONValue]
    ) {
        self.name = name
        self.description = description
        self.parametersSchema = parametersSchema
    }
}

public struct LLMToolCall: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

public struct LLMChatMessageInput: Sendable, Equatable {
    public let role: String
    public let content: String
    public let toolCalls: [LLMToolCall]
    public let toolCallID: String?
    public let toolName: String?

    public init(
        role: String,
        content: String,
        toolCalls: [LLMToolCall] = [],
        toolCallID: String? = nil,
        toolName: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
    }
}

public struct LLMUsageSnapshot: Codable, Sendable, Equatable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reasoningTokens: Int
    public let durationMs: Int?
    public let ttftMs: Int?

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        durationMs: Int? = nil,
        ttftMs: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.durationMs = durationMs
        self.ttftMs = ttftMs
    }
}

public enum LLMStreamEvent: Sendable, Equatable {
    case textDelta(String)
    case toolCall(LLMToolCall)
    case usage(LLMUsageSnapshot)
    case completed(stopReason: String?)
}

/// Unified streaming BYOK + LAN/Tailscale client across Anthropic, OpenAI/OpenRouter/Mistral/Ollama, and Google Gemini.
public struct UnifiedLLMClient: Sendable {
    private let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    /// Streams text deltas and structured tool calls from the configured remote/LAN LLM endpoint.
    public func streamChat(
        provider: LLMProviderConfig,
        apiKey: String?,
        model: String? = nil,
        systemPrompt: String? = nil,
        messages: [LLMChatMessageInput],
        tools: [LLMToolDefinition] = [],
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        reasoningEffort: String? = nil
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let baseURL = try LLMProviderStore.validateEndpointURL(
                        provider.baseURL,
                        isLANEndpoint: provider.isLANEndpoint,
                        allowPlaintextLAN: provider.allowPlaintextLAN
                    )
                    let resolvedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? model!
                        : provider.defaultModel
                    let clampedMaxTokens = maxTokens.map { min(max(1, $0), 200_000) }
                    let normalizedReasoning = Self.normalizeReasoningEffort(reasoningEffort)

                    switch provider.kind {
                    case .anthropic:
                        try await streamAnthropic(
                            baseURL: baseURL,
                            apiKey: apiKey,
                            model: resolvedModel,
                            systemPrompt: systemPrompt,
                            messages: messages,
                            tools: tools,
                            maxTokens: clampedMaxTokens,
                            temperature: temperature,
                            reasoningEffort: normalizedReasoning,
                            continuation: continuation
                        )

                    case .openAI, .openRouter, .mistral, .customOpenAILAN:
                        try await streamOpenAICompatible(
                            baseURL: baseURL,
                            apiKey: apiKey,
                            model: resolvedModel,
                            systemPrompt: systemPrompt,
                            messages: messages,
                            tools: tools,
                            maxTokens: clampedMaxTokens,
                            temperature: temperature,
                            reasoningEffort: normalizedReasoning,
                            continuation: continuation
                        )

                    case .googleGemini:
                        try await streamGemini(
                            baseURL: baseURL,
                            apiKey: apiKey,
                            model: resolvedModel,
                            systemPrompt: systemPrompt,
                            messages: messages,
                            tools: tools,
                            maxTokens: clampedMaxTokens,
                            temperature: temperature,
                            reasoningEffort: normalizedReasoning,
                            continuation: continuation
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Verifies connectivity for the configured provider.
    /// When `provider.defaultModel` is empty, performs a zero-token model catalog probe via `ProviderModelCatalogService`.
    /// When a non-empty `defaultModel` is configured, sends a lightweight 1-turn verification probe.
    public func testConnection(
        provider: LLMProviderConfig,
        apiKey: String?,
        catalogService: ProviderModelCatalogService? = nil
    ) async throws -> String {
        let trimmedDefaultModel = provider.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDefaultModel.isEmpty {
            let service: ProviderModelCatalogService
            if let catalogService {
                service = catalogService
            } else if transport is URLSessionHTTPTransport {
                service = ProviderModelCatalogService()
            } else {
                service = ProviderModelCatalogService(transport: transport)
            }
            let models = try await service.fetchModels(for: provider, apiKey: apiKey)
            return "Connected (\(models.count) models available)"
        }

        var collected = ""
        let stream = streamChat(
            provider: provider,
            apiKey: apiKey,
            systemPrompt: nil,
            messages: [LLMChatMessageInput(role: "user", content: "Reply with OK.")]
        )
        for try await event in stream {
            if case let .textDelta(delta) = event {
                collected += delta
            }
        }
        return collected.isEmpty ? "Connected (\(trimmedDefaultModel))" : collected
    }

    // MARK: - Anthropic (/v1/messages)

    private func streamAnthropic(
        baseURL: URL,
        apiKey: String?,
        model: String,
        systemPrompt: String?,
        messages: [LLMChatMessageInput],
        tools: [LLMToolDefinition],
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        let endpoint = appendEndpointPath(baseURL: baseURL, suffix: "messages", ensurePrefix: "v1")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        var anthropicMessages: [[String: Any]] = []
        for message in messages where message.role != "system" {
            if message.role == "tool", let callID = message.toolCallID {
                anthropicMessages.append([
                    "role": "user",
                    "content": [[
                        "type": "tool_result",
                        "tool_use_id": callID,
                        "content": message.content,
                    ]],
                ])
            } else if !message.toolCalls.isEmpty {
                var blocks: [[String: Any]] = []
                if !message.content.isEmpty {
                    blocks.append(["type": "text", "text": message.content])
                }
                for tc in message.toolCalls {
                    let inputObj = (try? JSONSerialization.jsonObject(with: Data(tc.argumentsJSON.utf8))) ?? [:]
                    blocks.append([
                        "type": "tool_use",
                        "id": tc.id,
                        "name": tc.name,
                        "input": inputObj,
                    ])
                }
                anthropicMessages.append(["role": "assistant", "content": blocks])
            } else {
                anthropicMessages.append(["role": message.role, "content": message.content])
            }
        }

        var resolvedMaxTokens = maxTokens ?? 4096
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": anthropicMessages,
        ]
        if let reasoningEffort, let budget = Self.thinkingBudget(for: reasoningEffort) {
            resolvedMaxTokens = max(resolvedMaxTokens, budget + 1024)
            body["thinking"] = [
                "type": "enabled",
                "budget_tokens": budget,
            ]
        } else if let temperature, temperature.isFinite {
            body["temperature"] = min(max(0.0, temperature), 1.0)
        }
        body["max_tokens"] = resolvedMaxTokens

        if let systemPrompt, !systemPrompt.isEmpty {
            body["system"] = systemPrompt
        }
        if !tools.isEmpty {
            body["tools"] = tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": jsonValueObjectToAny(tool.parametersSchema),
                ] as [String: Any]
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await transport.send(request)
        try ensureHTTPSuccess(response: response, data: data, apiKey: apiKey)

        var activeToolID: String?
        var activeToolName: String?
        var activeToolJSON = ""
        var pendingStopReason: String?
        var didEmitCompleted = false
        var hasUsage = false
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0

        func emitUsageIfAvailable() {
            guard hasUsage else { return }
            continuation.yield(.usage(LLMUsageSnapshot(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: cacheWriteTokens,
                reasoningTokens: 0
            )))
        }

        for line in sseDataPayloads(from: data) {
            guard line != "[DONE]",
                  let jsonData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let type = obj["type"] as? String
            else {
                continue
            }

            switch type {
            case "message_start":
                if let msg = obj["message"] as? [String: Any],
                   let usage = msg["usage"] as? [String: Any]
                {
                    hasUsage = true
                    if let val = Self.intValue(usage["input_tokens"]) { inputTokens = val }
                    if let val = Self.intValue(usage["output_tokens"]) { outputTokens = val }
                    if let val = Self.intValue(usage["cache_read_input_tokens"]) { cacheReadTokens = val }
                    if let val = Self.intValue(usage["cache_creation_input_tokens"]) { cacheWriteTokens = val }
                }

            case "content_block_start":
                if let block = obj["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use"
                {
                    activeToolID = block["id"] as? String ?? UUID().uuidString
                    activeToolName = block["name"] as? String ?? ""
                    if let input = block["input"] as? [String: Any], !input.isEmpty,
                       let raw = try? JSONSerialization.data(withJSONObject: input),
                       let rawStr = String(data: raw, encoding: .utf8)
                    {
                        activeToolJSON = rawStr
                    } else {
                        activeToolJSON = ""
                    }
                }

            case "content_block_delta":
                if let delta = obj["delta"] as? [String: Any],
                   let deltaType = delta["type"] as? String
                {
                    if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                        continuation.yield(.textDelta(text))
                    } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                        activeToolJSON += partial
                    }
                }

            case "content_block_stop":
                if let id = activeToolID, let name = activeToolName {
                    let args = activeToolJSON.isEmpty ? "{}" : activeToolJSON
                    continuation.yield(.toolCall(LLMToolCall(id: id, name: name, argumentsJSON: args)))
                    activeToolID = nil
                    activeToolName = nil
                    activeToolJSON = ""
                }

            case "message_delta":
                let delta = obj["delta"] as? [String: Any]
                if let stopReason = delta?["stop_reason"] as? String {
                    pendingStopReason = stopReason
                }
                if let usage = obj["usage"] as? [String: Any] {
                    hasUsage = true
                    if let val = Self.intValue(usage["input_tokens"]) { inputTokens = val }
                    if let val = Self.intValue(usage["output_tokens"]) { outputTokens = val }
                    if let val = Self.intValue(usage["cache_read_input_tokens"]) { cacheReadTokens = val }
                    if let val = Self.intValue(usage["cache_creation_input_tokens"]) { cacheWriteTokens = val }
                }

            case "message_stop":
                if !didEmitCompleted {
                    didEmitCompleted = true
                    emitUsageIfAvailable()
                    continuation.yield(.completed(stopReason: pendingStopReason ?? "stop"))
                }

            default:
                break
            }
        }

        if !didEmitCompleted {
            emitUsageIfAvailable()
            continuation.yield(.completed(stopReason: pendingStopReason))
        }
    }

    // MARK: - OpenAI / OpenRouter / Mistral / LAN Ollama & LM Studio (/v1/chat/completions)

    private func streamOpenAICompatible(
        baseURL: URL,
        apiKey: String?,
        model: String,
        systemPrompt: String?,
        messages: [LLMChatMessageInput],
        tools: [LLMToolDefinition],
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        let endpoint = appendEndpointPath(baseURL: baseURL, suffix: "chat/completions", ensurePrefix: "v1")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var oaiMessages: [[String: Any]] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            oaiMessages.append(["role": "system", "content": systemPrompt])
        }
        for message in messages {
            if message.role == "tool", let callID = message.toolCallID {
                oaiMessages.append([
                    "role": "tool",
                    "tool_call_id": callID,
                    "content": message.content,
                ])
            } else if !message.toolCalls.isEmpty {
                let encodedCalls = message.toolCalls.map { tc -> [String: Any] in
                    [
                        "id": tc.id,
                        "type": "function",
                        "function": [
                            "name": tc.name,
                            "arguments": tc.argumentsJSON,
                        ],
                    ]
                }
                oaiMessages.append([
                    "role": "assistant",
                    "content": message.content,
                    "tool_calls": encodedCalls,
                ])
            } else {
                oaiMessages.append(["role": message.role, "content": message.content])
            }
        }

        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": oaiMessages,
        ]
        if let maxTokens {
            body["max_tokens"] = maxTokens
        }
        if let temperature, temperature.isFinite {
            body["temperature"] = min(max(0.0, temperature), 2.0)
        }
        if let reasoningEffort {
            body["reasoning_effort"] = reasoningEffort
        }
        if !tools.isEmpty {
            body["tools"] = tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": jsonValueObjectToAny(tool.parametersSchema),
                    ] as [String: Any],
                ] as [String: Any]
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var (data, response) = try await transport.send(request)
        if response.statusCode == 400 {
            let rawBody = String(data: data, encoding: .utf8) ?? ""
            let extracted = ForgeJSONCoding.extractErrorMessage(from: data)
            if rawBody.localizedCaseInsensitiveContains("stream_options")
                || extracted.localizedCaseInsensitiveContains("stream_options")
            {
                body.removeValue(forKey: "stream_options")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                (data, response) = try await transport.send(request)
            }
        }
        try ensureHTTPSuccess(response: response, data: data, apiKey: apiKey)

        var pendingToolCalls: [Int: (id: String, name: String, arguments: String)] = [:]
        var emittedDone = false
        var lastFinishReason: String?
        var hasUsage = false
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var reasoningTokens = 0

        func flushPendingToolCalls() {
            for index in pendingToolCalls.keys.sorted() {
                if let entry = pendingToolCalls[index] {
                    continuation.yield(.toolCall(
                        LLMToolCall(
                            id: entry.id.isEmpty ? "call_\(index)" : entry.id,
                            name: entry.name,
                            argumentsJSON: entry.arguments.isEmpty ? "{}" : entry.arguments
                        )
                    ))
                }
            }
            pendingToolCalls.removeAll()
        }

        func emitUsageIfAvailable() {
            guard hasUsage else { return }
            continuation.yield(.usage(LLMUsageSnapshot(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: 0,
                reasoningTokens: reasoningTokens
            )))
        }

        for payload in sseDataPayloads(from: data) {
            if payload == "[DONE]" {
                flushPendingToolCalls()
                if !emittedDone {
                    emittedDone = true
                    emitUsageIfAvailable()
                    continuation.yield(.completed(stopReason: lastFinishReason ?? "stop"))
                }
                break
            }

            guard let jsonData = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
            else {
                continue
            }

            if let usage = obj["usage"] as? [String: Any] {
                hasUsage = true
                if let val = Self.intValue(usage["prompt_tokens"]) { inputTokens = val }
                if let val = Self.intValue(usage["completion_tokens"]) { outputTokens = val }
                if let promptDetails = usage["prompt_tokens_details"] as? [String: Any],
                   let cached = Self.intValue(promptDetails["cached_tokens"])
                {
                    cacheReadTokens = cached
                }
                if let completionDetails = usage["completion_tokens_details"] as? [String: Any],
                   let reasoning = Self.intValue(completionDetails["reasoning_tokens"])
                {
                    reasoningTokens = reasoning
                }
            }

            guard let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first
            else {
                continue
            }

            if let delta = first["delta"] as? [String: Any] {
                if let text = delta["content"] as? String, !text.isEmpty {
                    continuation.yield(.textDelta(text))
                }
                if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let index = tc["index"] as? Int ?? 0
                        var current = pendingToolCalls[index] ?? (id: "", name: "", arguments: "")
                        if let id = tc["id"] as? String, !id.isEmpty {
                            current.id = id
                        }
                        if let fn = tc["function"] as? [String: Any] {
                            if let name = fn["name"] as? String, !name.isEmpty {
                                current.name += name
                            }
                            if let args = fn["arguments"] as? String, !args.isEmpty {
                                current.arguments += args
                            }
                        }
                        pendingToolCalls[index] = current
                    }
                }
            }

            if let finishReason = first["finish_reason"] as? String, !finishReason.isEmpty {
                flushPendingToolCalls()
                lastFinishReason = finishReason
            }
        }

        flushPendingToolCalls()
        if !emittedDone {
            emitUsageIfAvailable()
            continuation.yield(.completed(stopReason: lastFinishReason))
        }
    }

    // MARK: - Google Gemini (/v1beta/models/{model}:streamGenerateContent?alt=sse)

    private func streamGemini(
        baseURL: URL,
        apiKey: String?,
        model: String,
        systemPrompt: String?,
        messages: [LLMChatMessageInput],
        tools: [LLMToolDefinition],
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        let modelURL = appendEndpointPath(baseURL: baseURL, suffix: "models/\(model):streamGenerateContent", ensurePrefix: "v1beta")
        var components = URLComponents(url: modelURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        components.queryItems = [URLQueryItem(name: "alt", value: "sse")]
        let endpoint = components.url ?? modelURL

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }

        var contents: [[String: Any]] = []
        for message in messages where message.role != "system" {
            let role = (message.role == "assistant" || message.role == "model") ? "model" : "user"
            if message.role == "tool", let name = message.toolName {
                contents.append([
                    "role": "user",
                    "parts": [[
                        "functionResponse": [
                            "name": name,
                            "response": ["output": message.content],
                        ],
                    ]],
                ])
            } else if !message.toolCalls.isEmpty {
                var parts: [[String: Any]] = []
                if !message.content.isEmpty {
                    parts.append(["text": message.content])
                }
                for tc in message.toolCalls {
                    let argsObj = (try? JSONSerialization.jsonObject(with: Data(tc.argumentsJSON.utf8))) ?? [:]
                    parts.append([
                        "functionCall": [
                            "name": tc.name,
                            "args": argsObj,
                        ],
                    ])
                }
                contents.append([
                    "role": "model",
                    "parts": parts,
                ])
            } else {
                contents.append([
                    "role": role,
                    "parts": [["text": message.content]],
                ])
            }
        }

        var body: [String: Any] = ["contents": contents]
        if let systemPrompt, !systemPrompt.isEmpty {
            body["systemInstruction"] = ["parts": [["text": systemPrompt]]]
        }
        var generationConfig: [String: Any] = [:]
        if let maxTokens {
            generationConfig["maxOutputTokens"] = maxTokens
        }
        if let temperature, temperature.isFinite {
            generationConfig["temperature"] = min(max(0.0, temperature), 2.0)
        }
        if let reasoningEffort, let budget = Self.thinkingBudget(for: reasoningEffort) {
            generationConfig["thinkingConfig"] = ["thinkingBudget": budget]
        }
        if !generationConfig.isEmpty {
            body["generationConfig"] = generationConfig
        }
        if !tools.isEmpty {
            body["tools"] = [[
                "functionDeclarations": tools.map { tool in
                    [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": jsonValueObjectToAny(tool.parametersSchema),
                    ] as [String: Any]
                },
            ]]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await transport.send(request)
        try ensureHTTPSuccess(response: response, data: data, apiKey: apiKey)

        var lastFinishReason: String?
        var hasUsage = false
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var reasoningTokens = 0

        for payload in sseDataPayloads(from: data) {
            guard payload != "[DONE]",
                  let jsonData = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
            else {
                continue
            }

            if let usage = obj["usageMetadata"] as? [String: Any] {
                hasUsage = true
                if let val = Self.intValue(usage["promptTokenCount"]) { inputTokens = val }
                if let val = Self.intValue(usage["candidatesTokenCount"]) { outputTokens = val }
                if let val = Self.intValue(usage["cachedContentTokenCount"]) { cacheReadTokens = val }
                if let val = Self.intValue(usage["thoughtsTokenCount"]) { reasoningTokens = val }
            }

            guard let candidates = obj["candidates"] as? [[String: Any]],
                  let first = candidates.first
            else {
                continue
            }

            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]]
            {
                for part in parts {
                    if let text = part["text"] as? String, !text.isEmpty {
                        continuation.yield(.textDelta(text))
                    }
                    if let functionCall = part["functionCall"] as? [String: Any],
                       let name = functionCall["name"] as? String
                    {
                        let argsObj = functionCall["args"] ?? [:]
                        let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                        let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                        continuation.yield(.toolCall(
                            LLMToolCall(id: UUID().uuidString, name: name, argumentsJSON: argsStr)
                        ))
                    }
                }
            }

            if let finishReason = first["finishReason"] as? String, !finishReason.isEmpty {
                lastFinishReason = finishReason
            }
        }
        if hasUsage {
            continuation.yield(.usage(LLMUsageSnapshot(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: 0,
                reasoningTokens: reasoningTokens
            )))
        }
        continuation.yield(.completed(stopReason: lastFinishReason))
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int {
            return intVal
        }
        if let number = raw as? NSNumber {
            return number.intValue
        }
        return nil
    }

    private static func normalizeReasoningEffort(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              trimmed != "none",
              trimmed != "off"
        else {
            return nil
        }
        switch trimmed {
        case "minimal", "low", "medium", "high", "xhigh":
            return trimmed
        default:
            return nil
        }
    }

    private static func thinkingBudget(for effort: String) -> Int? {
        switch effort {
        case "minimal": return 1024
        case "low": return 2048
        case "medium": return 8192
        case "high": return 16384
        case "xhigh": return 24576
        default: return nil
        }
    }

    // MARK: - Helpers

    private func ensureHTTPSuccess(response: HTTPURLResponse, data: Data, apiKey: String?) throws {
        guard response.isSuccessStatusCode else {
            let rawMessage = ForgeJSONCoding.extractErrorMessage(from: data)
            let redacted = Self.redactSecrets(in: rawMessage, apiKey: apiKey)
            throw ForgeError.httpError(
                statusCode: response.statusCode,
                message: redacted
            )
        }
    }

    public static func redactSecrets(in message: String, apiKey: String?) -> String {
        var sanitized = message
        if let apiKey {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                sanitized = sanitized.replacingOccurrences(of: trimmed, with: "***")
            }
        }

        let patterns = [
            #"(?i)Bearer\s+[A-Za-z0-9._\-+/=]+"#,
            #"sk-[A-Za-z0-9_-]+"#,
            #"AIza[A-Za-z0-9_-]+"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                if pattern.contains("Bearer") {
                    sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "Bearer ***")
                } else if pattern.hasPrefix("AIza") {
                    sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "AIza***")
                } else {
                    sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "sk-***")
                }
            }
        }
        return sanitized
    }

    private func appendEndpointPath(baseURL: URL, suffix: String, ensurePrefix: String) -> URL {
        let trimmedPath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            return baseURL.appendingPathComponent(ensurePrefix).appendingPathComponent(suffix)
        }
        return baseURL.appendingPathComponent(suffix)
    }

    private func sseDataPayloads(from data: Data) -> [String] {
        guard let raw = String(data: data, encoding: .utf8) else {
            return []
        }
        return raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .compactMap { line -> String? in
                guard line.hasPrefix("data:") else { return nil }
                return String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            }
    }

    private func jsonValueObjectToAny(_ dict: [String: JSONValue]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in dict {
            result[key] = jsonValueToAny(value)
        }
        return result
    }

    private func jsonValueToAny(_ value: JSONValue) -> Any {
        switch value {
        case let .string(s): return s
        case let .number(n): return n
        case let .bool(b): return b
        case let .object(o): return jsonValueObjectToAny(o)
        case let .array(a): return a.map { jsonValueToAny($0) }
        case .null: return NSNull()
        }
    }
}
