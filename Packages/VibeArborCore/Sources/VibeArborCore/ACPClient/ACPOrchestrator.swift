import Foundation
import Observation
import VibeArborContracts

/// Result produced by an executed ACP tool invocation.
public struct ACPToolExecutionOutput: Sendable, Equatable {
    public let toolKind: ACPToolKind
    public let title: String
    public let outputSummary: String
    public let diffPatch: String?
    public let status: String

    public init(
        toolKind: ACPToolKind,
        title: String,
        outputSummary: String,
        diffPatch: String? = nil,
        status: String = "completed"
    ) {
        self.toolKind = toolKind
        self.title = title
        self.outputSummary = outputSummary
        self.diffPatch = diffPatch
        self.status = status
    }
}

/// Coordinates Oh My Pi (`omp`) agent turns, tool-call permission gates,
/// mid-turn steering queues, and cancellation on `@MainActor`.
@MainActor
@Observable
public final class ACPOrchestrator {
    public typealias ToolExecutor = @Sendable (_ toolCall: LLMToolCall, _ worktreeRoot: String) async throws -> ACPToolExecutionOutput

    public private(set) var messages: [ACPChatMessage] = []
    public private(set) var state: AgentSessionState = .idle
    public private(set) var pendingPermission: ACPPermissionRequest?
    public private(set) var queuedPrompts: [String] = []
    public var mode: AgentInteractionMode = .terminalTUI
    public private(set) var lastErrorMessage: String?
    public var useOmpHost: Bool = true
    public private(set) var lastThinkingText: String = ""
    public private(set) var lastUsage: LLMUsageSnapshot?
    public private(set) var sessionTotalTokens: Int = 0
    public private(set) var sessionTotalCostUsd: Double = 0
    public private(set) var activeOmpProviderID: String?
    public private(set) var activeOmpModelID: String?
    public private(set) var activeOmpSessionID: String?
    public private(set) var activeOmpSessionTitle: String?
    public private(set) var activeExternalTUIPermissionID: String?

    @ObservationIgnored public var onModelChanged: (@MainActor (_ providerID: String, _ modelID: String) -> Void)?
    @ObservationIgnored public var onExternalPermissionResponded: (@MainActor (_ permissionID: String, _ decision: String) -> Void)?
    @ObservationIgnored public var cloudConsentChecker: (@MainActor (_ provider: LLMProviderConfig) async -> Bool)?

    public let permissionPolicy: ACPPermissionPolicy
    private let llmClient: UnifiedLLMClient
    private var toolExecutor: ToolExecutor
    private let sessionID: String

    private let permissionBox = PermissionContinuationBox()
    private let externalPermissionQueue = ExternalPermissionQueueBox()
    private var activeTurnTask: Task<Void, Never>?
    private var turnGeneration: UInt64 = 0
    private var ompActiveAssistantMessageID: UUID?

    #if os(iOS)
    private weak var ompHost: OmpWebKitHost?
    #endif

    deinit {
        externalPermissionQueue.cancelQueuedWaiters()
        permissionBox.resumeIfPending(with: .deny)
    }

    public init(
        sessionID: String = UUID().uuidString,
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        permissionPolicy: ACPPermissionPolicy = ACPPermissionPolicy(),
        toolExecutor: ToolExecutor? = nil
    ) {
        self.sessionID = sessionID
        self.llmClient = llmClient
        self.permissionPolicy = permissionPolicy
        self.toolExecutor = toolExecutor ?? { toolCall, _ in
            ACPToolExecutionOutput(
                toolKind: Self.inferToolKind(from: toolCall.name),
                title: toolCall.name,
                outputSummary: "No tool executor configured for \(toolCall.name).",
                diffPatch: nil,
                status: "skipped"
            )
        }
    }

    /// Replaces the active tool executor without resetting conversation messages or session state.
    public func setToolExecutor(_ executor: @escaping ToolExecutor) {
        self.toolExecutor = executor
    }

    #if os(iOS)
    /// Wires an `OmpWebKitHost` so agent turns execute through the bundled `oh-my-pi` runtime.
    /// Note: callers wiring `host.onRuntimeTerminated` (e.g. `RootIDEView`) should invoke
    /// `handleOmpRuntimeTerminated()` directly inside their handler so chaining stays explicit.
    public func attachOmpHost(_ host: OmpWebKitHost) {
        self.ompHost = host
        host.onAgentEvent = { [weak self] event in
            self?.handleOmpAgentEvent(event)
        }
    }
    #endif

    /// Applies structured `agent.event` notifications emitted by `OmpAgentRuntime`.
    public func handleOmpAgentEvent(_ event: [String: Any]) {
        guard let eventType = event["eventType"] as? String else { return }

        switch eventType {
        case "agent_start":
            if state != .waitingPermission {
                state = .running
            }

        case "assistant_start":
            finalizeStreamingMessages()
            lastThinkingText = ""
            let messageID = UUID()
            ompActiveAssistantMessageID = messageID
            messages.append(
                ACPChatMessage(
                    id: messageID,
                    role: .assistant,
                    content: "",
                    toolCalls: [],
                    isStreaming: true
                )
            )

        case "thinking_delta":
            let delta = event["delta"] as? String ?? ""
            let fullThinking = event["thinking"] as? String
            lastThinkingText = fullThinking ?? (lastThinkingText + delta)

        case "text_delta":
            let delta = event["delta"] as? String ?? ""
            let fullText = event["text"] as? String
            if let messageID = ompActiveAssistantMessageID {
                updateMessage(id: messageID) { msg in
                    ACPChatMessage(
                        id: msg.id,
                        role: msg.role,
                        content: fullText ?? (msg.content + delta),
                        toolCalls: msg.toolCalls,
                        timestamp: msg.timestamp,
                        isStreaming: true
                    )
                }
            } else {
                let messageID = UUID()
                ompActiveAssistantMessageID = messageID
                messages.append(
                    ACPChatMessage(
                        id: messageID,
                        role: .assistant,
                        content: fullText ?? delta,
                        toolCalls: [],
                        isStreaming: true
                    )
                )
            }

        case "assistant_end":
            let text = event["text"] as? String
            let errorMessage = event["errorMessage"] as? String
            if let messageID = ompActiveAssistantMessageID {
                updateMessage(id: messageID) { msg in
                    ACPChatMessage(
                        id: msg.id,
                        role: msg.role,
                        content: text ?? msg.content,
                        toolCalls: msg.toolCalls,
                        timestamp: msg.timestamp,
                        isStreaming: false
                    )
                }
                ompActiveAssistantMessageID = nil
            } else {
                finalizeStreamingMessages()
            }
            if let errorMessage, !errorMessage.isEmpty {
                lastErrorMessage = errorMessage
                messages.append(
                    ACPChatMessage(
                        role: .system,
                        content: "Agent error: \(errorMessage)"
                    )
                )
            }

        case "tool_start":
            let rawToolCallID = (event["toolCallId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let toolCallID = (rawToolCallID?.isEmpty == false) ? rawToolCallID! : UUID().uuidString
            let toolName = event["toolName"] as? String ?? "tool"
            let argsJSON = event["argsJSON"] as? String ?? "{}"
            let record = ACPToolCallRecord(
                id: toolCallID,
                toolKind: Self.inferToolKind(from: toolName),
                title: toolName,
                inputSummary: argsJSON,
                outputSummary: nil,
                diffPatch: nil,
                status: "running"
            )
            if let messageID = ompActiveAssistantMessageID {
                updateMessage(id: messageID) { msg in
                    var updatedCalls = msg.toolCalls
                    if let existingIndex = updatedCalls.firstIndex(where: { $0.id == toolCallID }) {
                        updatedCalls[existingIndex] = record
                    } else {
                        updatedCalls.append(record)
                    }
                    return ACPChatMessage(
                        id: msg.id,
                        role: msg.role,
                        content: msg.content,
                        toolCalls: updatedCalls,
                        timestamp: msg.timestamp,
                        isStreaming: msg.isStreaming
                    )
                }
            } else {
                let messageID = UUID()
                ompActiveAssistantMessageID = messageID
                messages.append(
                    ACPChatMessage(
                        id: messageID,
                        role: .assistant,
                        content: "",
                        toolCalls: [record],
                        isStreaming: true
                    )
                )
            }

        case "tool_end":
            let rawToolCallID = (event["toolCallId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let toolCallID = (rawToolCallID?.isEmpty == false) ? rawToolCallID! : UUID().uuidString
            let toolName = event["toolName"] as? String ?? "tool"
            let summary = event["summary"] as? String ?? ""
            let diffPatch = event["diffPatch"] as? String
            let isError = (event["isError"] as? Bool) ?? ((event["isError"] as? NSNumber)?.boolValue ?? false)
            let finalStatus = isError ? "failed" : "completed"

            let targetIndex = messages.indices.reversed().first { idx in
                messages[idx].toolCalls.contains(where: { $0.id == toolCallID })
            } ?? ompActiveAssistantMessageID.flatMap { activeID in
                messages.firstIndex(where: { $0.id == activeID })
            }

            if let idx = targetIndex {
                let msg = messages[idx]
                var updatedCalls = msg.toolCalls
                if let callIdx = updatedCalls.firstIndex(where: { $0.id == toolCallID }) {
                    let existing = updatedCalls[callIdx]
                    updatedCalls[callIdx] = ACPToolCallRecord(
                        id: existing.id,
                        toolKind: existing.toolKind,
                        title: existing.title,
                        inputSummary: existing.inputSummary,
                        outputSummary: summary,
                        diffPatch: diffPatch,
                        status: finalStatus
                    )
                } else {
                    updatedCalls.append(
                        ACPToolCallRecord(
                            id: toolCallID,
                            toolKind: Self.inferToolKind(from: toolName),
                            title: toolName,
                            inputSummary: "{}",
                            outputSummary: summary,
                            diffPatch: diffPatch,
                            status: finalStatus
                        )
                    )
                }
                messages[idx] = ACPChatMessage(
                    id: msg.id,
                    role: msg.role,
                    content: msg.content,
                    toolCalls: updatedCalls,
                    timestamp: msg.timestamp,
                    isStreaming: msg.isStreaming
                )
            }

        case "queued_steer":
            if let text = event["text"] as? String, !text.isEmpty {
                queuedPrompts.append(text)
            }

        case "usage_update":
            guard let usage = event["usage"] as? [String: Any] else { break }
            let inputTokens = Self.intValue(usage, key: "inputTokens") ?? 0
            let outputTokens = Self.intValue(usage, key: "outputTokens") ?? 0
            let cacheReadTokens = Self.intValue(usage, key: "cacheReadTokens") ?? 0
            let cacheWriteTokens = Self.intValue(usage, key: "cacheWriteTokens") ?? 0
            let reasoningTokens = Self.intValue(usage, key: "reasoningTokens") ?? 0
            let durationMs = Self.intValue(usage, key: "durationMs")
            let ttftMs = Self.intValue(usage, key: "ttftMs")
            let costUsd = Self.doubleValue(usage, key: "costUsd") ?? 0

            lastUsage = LLMUsageSnapshot(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: cacheWriteTokens,
                reasoningTokens: reasoningTokens,
                durationMs: durationMs,
                ttftMs: ttftMs
            )
            sessionTotalTokens += max(0, inputTokens) + max(0, outputTokens) + max(0, cacheReadTokens) + max(0, cacheWriteTokens)
            sessionTotalCostUsd += max(0, costUsd)

        case "model_changed":
            let providerID = (event["providerId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelID = (event["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !providerID.isEmpty {
                activeOmpProviderID = providerID
            }
            if !modelID.isEmpty {
                activeOmpModelID = modelID
            }
            if !providerID.isEmpty || !modelID.isEmpty {
                onModelChanged?(providerID, modelID)
            }

        case "session_changed":
            let newSessionID = (event["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sessionChanged = (newSessionID != nil && newSessionID?.isEmpty == false && newSessionID != activeOmpSessionID)
            if let newSessionID, !newSessionID.isEmpty {
                activeOmpSessionID = newSessionID
            }
            if let title = event["title"] as? String {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                activeOmpSessionTitle = trimmed.isEmpty ? nil : trimmed
            } else if sessionChanged || event.keys.contains("title") {
                activeOmpSessionTitle = nil
            }

        case "permission_request":
            let rawPermissionID = (event["permissionId"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawPermissionID.isEmpty else { break }
            // Never clobber a higher-priority active Swift permission continuation.
            if permissionBox.hasPendingContinuation || (pendingPermission != nil && activeExternalTUIPermissionID == nil) {
                break
            }
            if activeExternalTUIPermissionID == rawPermissionID, pendingPermission != nil {
                break
            }

            let toolName = event["toolName"] as? String ?? "tool"
            let argsJSON = event["argumentsJSON"] as? String ?? "{}"
            let reason = event["reason"] as? String ?? "Permission required"
            let toolKind = Self.inferToolKind(from: toolName)
            let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
            let targetPath = (args["path"] as? String)
                ?? (args["relativePath"] as? String)
                ?? (args["file"] as? String)
            let isDestructive = toolKind == .writeFile
                || toolKind == .editFileHashline
                || toolKind == .runShell
                || toolKind == .gitCommand
                || toolKind == .bunCommand

            activeExternalTUIPermissionID = rawPermissionID
            pendingPermission = ACPPermissionRequest(
                id: UUID(uuidString: rawPermissionID) ?? UUID(),
                sessionID: sessionID,
                toolKind: toolKind,
                summary: "\(toolName): \(reason)",
                detail: argsJSON,
                targetPath: targetPath,
                isDestructive: isDestructive
            )
            state = .waitingPermission

        case "permission_resolved":
            let rawPermissionID = (event["permissionId"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawPermissionID.isEmpty, let pending = pendingPermission else { break }
            let matchesExternalID = activeExternalTUIPermissionID == rawPermissionID
            let matchesRequestUUID = UUID(uuidString: rawPermissionID) == pending.id
            guard matchesExternalID || matchesRequestUUID else { break }

            pendingPermission = nil
            activeExternalTUIPermissionID = nil
            if permissionBox.hasPendingContinuation {
                let decision = event["decision"] as? String ?? "deny"
                permissionBox.resumeIfPending(with: Self.permissionResponse(from: decision))
            }
            if state == .waitingPermission {
                state = .running
            }

        case "cancelled":
            turnGeneration &+= 1
            activeTurnTask?.cancel()
            activeTurnTask = nil
            externalPermissionQueue.cancelQueuedWaiters()
            permissionBox.resumeIfPending(with: .deny)
            pendingPermission = nil
            activeExternalTUIPermissionID = nil
            ompActiveAssistantMessageID = nil
            finalizeStreamingMessages()
            queuedPrompts.removeAll()
            state = .cancelled

        case "cleared":
            turnGeneration &+= 1
            activeTurnTask?.cancel()
            activeTurnTask = nil
            externalPermissionQueue.cancelQueuedWaiters()
            permissionBox.resumeIfPending(with: .deny)
            pendingPermission = nil
            activeExternalTUIPermissionID = nil
            ompActiveAssistantMessageID = nil
            lastThinkingText = ""
            lastUsage = nil
            sessionTotalTokens = 0
            sessionTotalCostUsd = 0
            messages.removeAll()
            queuedPrompts.removeAll()
            lastErrorMessage = nil
            state = .idle

        case "agent_end":
            ompActiveAssistantMessageID = nil
            finalizeStreamingMessages()
            queuedPrompts.removeAll()
            state = .idle

        default:
            break
        }
    }

    /// Sends a prompt or queues it as a mid-turn steer if an agent turn is already active.
    public func sendPrompt(
        _ text: String,
        provider: LLMProviderConfig,
        apiKey: String?,
        worktreeRoot: String,
        systemPrompt: String? = nil,
        tools: [LLMToolDefinition] = ACPOrchestrator.defaultTools
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if state == .running || state == .waitingPermission {
            steer(trimmed)
            return
        }

        #if os(iOS)
        if useOmpHost, let host = ompHost, host.isReady {
            lastErrorMessage = nil
            messages.append(ACPChatMessage(role: .user, content: trimmed))
            state = .running
            turnGeneration &+= 1
            let generation = turnGeneration

            activeTurnTask?.cancel()
            activeTurnTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let resolvedModelID: String
                    if let activeModel = activeOmpModelID, !activeModel.isEmpty,
                       (activeOmpProviderID == nil || activeOmpProviderID == provider.id.uuidString || activeOmpProviderID == provider.kind.rawValue)
                    {
                        resolvedModelID = activeModel
                    } else {
                        resolvedModelID = provider.defaultModel
                    }
                    try await host.sendPrompt(
                        prompt: trimmed,
                        providerID: provider.id.uuidString,
                        modelID: resolvedModelID,
                        worktreeRoot: worktreeRoot,
                        systemPrompt: systemPrompt
                    )
                } catch {
                    guard generation == self.turnGeneration, !Task.isCancelled else { return }
                    self.finalizeStreamingMessages()
                    self.lastErrorMessage = error.localizedDescription
                    self.messages.append(
                        ACPChatMessage(
                            role: .system,
                            content: "Agent error: \(error.localizedDescription)"
                        )
                    )
                    self.state = .failed
                }
            }
            return
        }
        #endif

        lastErrorMessage = nil
        turnGeneration &+= 1
        let generation = turnGeneration

        activeTurnTask?.cancel()
        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runPromptQueue(
                initialPrompt: trimmed,
                provider: provider,
                apiKey: apiKey,
                worktreeRoot: worktreeRoot,
                systemPrompt: systemPrompt,
                tools: tools,
                generation: generation
            )
        }
    }

    /// Queues a steering instruction mid-turn to be processed immediately after the active turn finishes.
    public func steer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        #if os(iOS)
        if useOmpHost, let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.steer(trimmed)
            }
            return
        }
        #endif

        queuedPrompts.append(trimmed)
    }

    /// Requests interactive user approval for an external tool execution (such as `OmpWebKitHost.toolExecutor`).
    /// Concurrent requests are serialized FIFO so a second tool call never auto-denies the first.
    /// `onDecision` runs strictly before the next queued request is released so worktree-scoped approvals
    /// take effect before `recheckAutoApproved` runs on subsequent queued calls.
    public func requestExternalPermission(
        toolCallID: String,
        toolName: String,
        argumentsJSON: String,
        reason: String,
        recheckAutoApproved: (@MainActor () -> Bool)? = nil,
        onDecision: (@MainActor (ACPPermissionResponse) -> Void)? = nil
    ) async -> ACPPermissionResponse {
        let generationBeforeWait = turnGeneration
        let acquired = await externalPermissionQueue.acquire()
        guard acquired else {
            return .deny
        }
        defer {
            externalPermissionQueue.release()
        }

        guard generationBeforeWait == turnGeneration else {
            return .deny
        }

        if recheckAutoApproved?() == true {
            return .approveForWorktree
        }

        let toolKind = Self.inferToolKind(from: toolName)
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let targetPath = (args["path"] as? String)
            ?? (args["relativePath"] as? String)
            ?? (args["file"] as? String)
        let isDestructive = toolKind == .writeFile
            || toolKind == .editFileHashline
            || toolKind == .runShell
            || toolKind == .gitCommand
            || toolKind == .bunCommand

        let request = ACPPermissionRequest(
            sessionID: sessionID,
            toolKind: toolKind,
            summary: "\(toolName): \(reason)",
            detail: argumentsJSON,
            targetPath: targetPath,
            isDestructive: isDestructive
        )

        state = .waitingPermission
        pendingPermission = request

        #if os(iOS)
        if let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.setPermissionState("\(toolName): \(reason)")
            }
        }
        #endif

        let response = await withCheckedContinuation { continuation in
            self.permissionBox.store(continuation)
        }

        pendingPermission = nil
        #if os(iOS)
        if generationBeforeWait == turnGeneration, let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.setPermissionState(nil)
            }
        }
        #endif

        guard generationBeforeWait == turnGeneration, state == .waitingPermission else {
            return .deny
        }

        state = .running
        onDecision?(response)
        return response
    }

    /// Handles unexpected termination of the bundled `oh-my-pi` WebContent process.
    /// Callers wiring `OmpWebKitHost.onRuntimeTerminated` should invoke this alongside TUI teardown.
    public func handleOmpRuntimeTerminated() {
        let wasActive = state == .running || state == .waitingPermission || messages.contains(where: \.isStreaming)
        cancelLocalTurnState()
        let terminationMessage = "Oh My Pi WebContent process terminated unexpectedly. Restarting runtime…"
        lastErrorMessage = terminationMessage
        if wasActive {
            messages.append(
                ACPChatMessage(
                    role: .system,
                    content: "Agent error: \(terminationMessage)"
                )
            )
        }
        state = .failed
    }

    /// Resolves a suspended `.waitingPermission` prompt.
    public func respondToPermission(_ response: ACPPermissionResponse) {
        let matchingExternalID: String?
        if let externalID = activeExternalTUIPermissionID,
           let pending = pendingPermission,
           (UUID(uuidString: externalID) == nil || UUID(uuidString: externalID) == pending.id)
        {
            matchingExternalID = externalID
        } else {
            matchingExternalID = nil
        }

        let hadPendingSwiftContinuation = permissionBox.hasPendingContinuation
        pendingPermission = nil
        activeExternalTUIPermissionID = nil
        permissionBox.resumeIfPending(with: response)
        if !hadPendingSwiftContinuation && matchingExternalID != nil && state == .waitingPermission {
            state = .running
        }

        if let matchingExternalID {
            let decision = Self.ompDecisionString(from: response)
            if let onExternalPermissionResponded {
                onExternalPermissionResponded(matchingExternalID, decision)
            } else {
                #if os(iOS)
                if let host = ompHost, host.isReady {
                    Task { @MainActor in
                        await host.resolvePermission(permissionID: matchingExternalID, decision: decision)
                    }
                }
                #endif
            }
        }
        #if os(iOS)
        if let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.setPermissionState(nil)
            }
        }
        #endif
    }

    /// Cancels the active turn, denies any pending permission gate, and clears queued steering prompts.
    public func cancel() {
        cancelLocalTurnState()
        state = .cancelled
        #if os(iOS)
        if useOmpHost, let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.cancel()
            }
        }
        #endif
    }

    public func clearConversation() {
        cancelLocalTurnState()
        messages.removeAll()
        lastErrorMessage = nil
        lastThinkingText = ""
        lastUsage = nil
        sessionTotalTokens = 0
        sessionTotalCostUsd = 0
        state = .idle
        #if os(iOS)
        if useOmpHost, let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.clear()
            }
        }
        #endif
    }

    private func cancelLocalTurnState() {
        turnGeneration &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil

        externalPermissionQueue.cancelQueuedWaiters()
        permissionBox.resumeIfPending(with: .deny)
        pendingPermission = nil
        activeExternalTUIPermissionID = nil
        queuedPrompts.removeAll()
        finalizeStreamingMessages()
        ompActiveAssistantMessageID = nil
        #if os(iOS)
        if let host = ompHost, host.isReady {
            Task { @MainActor in
                await host.setPermissionState(nil)
            }
        }
        #endif
    }

    // MARK: - Turn Execution Loop

    private func runPromptQueue(
        initialPrompt: String,
        provider: LLMProviderConfig,
        apiKey: String?,
        worktreeRoot: String,
        systemPrompt: String?,
        tools: [LLMToolDefinition],
        generation: UInt64
    ) async {
        var nextPrompt: String? = initialPrompt

        while let prompt = nextPrompt {
            guard generation == turnGeneration, !Task.isCancelled else {
                return
            }

            messages.append(ACPChatMessage(role: .user, content: prompt))
            state = .running

            let succeeded = await executeSingleTurn(
                provider: provider,
                apiKey: apiKey,
                worktreeRoot: worktreeRoot,
                systemPrompt: systemPrompt,
                tools: tools,
                generation: generation
            )

            guard generation == turnGeneration, !Task.isCancelled else {
                return
            }

            if !succeeded {
                queuedPrompts.removeAll()
                return
            }

            if !queuedPrompts.isEmpty {
                nextPrompt = queuedPrompts.removeFirst()
            } else {
                nextPrompt = nil
            }
        }

        if generation == turnGeneration && !Task.isCancelled {
            state = .idle
        }
    }

    private func executeSingleTurn(
        provider: LLMProviderConfig,
        apiKey: String?,
        worktreeRoot: String,
        systemPrompt: String?,
        tools: [LLMToolDefinition],
        generation: UInt64
    ) async -> Bool {
        var llmHistory = buildLLMHistory()
        let maxToolRounds = 8

        for _ in 0..<maxToolRounds {
            guard generation == turnGeneration, !Task.isCancelled else {
                return false
            }

            if !provider.isLANEndpoint, let cloudConsentChecker {
                let consented = await cloudConsentChecker(provider)
                guard generation == turnGeneration, !Task.isCancelled else {
                    return false
                }
                guard consented else {
                    let message = "Third-party AI data sharing consent is required for \(provider.displayName) before sending prompts or code."
                    lastErrorMessage = message
                    messages.append(
                        ACPChatMessage(
                            role: .system,
                            content: "Agent error: \(message)"
                        )
                    )
                    state = .failed
                    return false
                }
            }

            let assistantMessageID = UUID()
            messages.append(
                ACPChatMessage(
                    id: assistantMessageID,
                    role: .assistant,
                    content: "",
                    toolCalls: [],
                    isStreaming: true
                )
            )

            var streamedText = ""
            var receivedToolCalls: [LLMToolCall] = []

            do {
                let stream = llmClient.streamChat(
                    provider: provider,
                    apiKey: apiKey,
                    model: provider.defaultModel,
                    systemPrompt: systemPrompt,
                    messages: llmHistory,
                    tools: tools
                )

                for try await event in stream {
                    guard generation == turnGeneration, !Task.isCancelled else {
                        finalizeStreamingMessages()
                        return false
                    }

                    switch event {
                    case let .textDelta(delta):
                        streamedText += delta
                        updateMessage(id: assistantMessageID) { msg in
                            ACPChatMessage(
                                id: msg.id,
                                role: msg.role,
                                content: streamedText,
                                toolCalls: msg.toolCalls,
                                timestamp: msg.timestamp,
                                isStreaming: true
                            )
                        }

                    case let .toolCall(call):
                        receivedToolCalls.append(call)

                    case .usage, .completed:
                        break
                    }
                }
            } catch {
                guard generation == turnGeneration, !Task.isCancelled else {
                    finalizeStreamingMessages()
                    return false
                }
                finalizeStreamingMessages()
                lastErrorMessage = error.localizedDescription
                messages.append(
                    ACPChatMessage(
                        role: .system,
                        content: "Agent error: \(error.localizedDescription)"
                    )
                )
                state = .failed
                return false
            }

            // Mark assistant text segment complete before processing tool calls.
            updateMessage(id: assistantMessageID) { msg in
                ACPChatMessage(
                    id: msg.id,
                    role: msg.role,
                    content: streamedText,
                    toolCalls: msg.toolCalls,
                    timestamp: msg.timestamp,
                    isStreaming: false
                )
            }

            if receivedToolCalls.isEmpty {
                return true
            }

            llmHistory.append(
                LLMChatMessageInput(
                    role: "assistant",
                    content: streamedText,
                    toolCalls: receivedToolCalls
                )
            )

            var records: [ACPToolCallRecord] = []
            for call in receivedToolCalls {
                guard generation == turnGeneration, !Task.isCancelled else {
                    return false
                }

                let action = Self.actionDescriptor(from: call)
                let evaluation = permissionPolicy.evaluate(action, worktreeRoot: worktreeRoot)
                let toolOutput: ACPToolExecutionOutput

                switch evaluation.decision {
                case .autoApprove:
                    toolOutput = await runToolSafely(call, worktreeRoot: worktreeRoot)

                case let .deny(reason):
                    toolOutput = ACPToolExecutionOutput(
                        toolKind: action.toolKind,
                        title: call.name,
                        outputSummary: "Denied by ACPPermissionPolicy: \(reason)",
                        diffPatch: nil,
                        status: "denied"
                    )

                case let .requireUserConfirmation(reason):
                    let request = ACPPermissionRequest(
                        sessionID: sessionID,
                        toolKind: action.toolKind,
                        summary: "\(call.name): \(reason)",
                        detail: call.argumentsJSON,
                        targetPath: evaluation.resolvedTargetPath ?? action.targetPath,
                        isDestructive: evaluation.isDestructive
                    )
                    state = .waitingPermission
                    pendingPermission = request

                    let response = await withCheckedContinuation { continuation in
                        self.permissionBox.store(continuation)
                    }

                    guard generation == turnGeneration, !Task.isCancelled else {
                        pendingPermission = nil
                        return false
                    }

                    pendingPermission = nil
                    state = .running

                    if response == .deny {
                        toolOutput = ACPToolExecutionOutput(
                            toolKind: action.toolKind,
                            title: call.name,
                            outputSummary: "User denied permission for \(call.name).",
                            diffPatch: nil,
                            status: "denied"
                        )
                    } else {
                        if action.toolKind == .webFetch || action.toolKind == .webSearch {
                            permissionPolicy.recordApproval(
                                for: action.toolKind,
                                response: response,
                                worktreeRoot: worktreeRoot,
                                host: action.host ?? ACPPermissionPolicy.extractHost(fromCommandLine: action.commandLine)
                            )
                        } else if action.toolKind == .runShell,
                                  let curlHost = ACPPermissionPolicy.extractCurlHost(from: action.commandLine)
                        {
                            permissionPolicy.recordApproval(
                                for: .webFetch,
                                response: response,
                                worktreeRoot: worktreeRoot,
                                host: curlHost
                            )
                        } else if action.toolKind == .readFile
                            || action.toolKind == .searchFiles
                            || action.toolKind == .writeFile
                            || action.toolKind == .editFileHashline
                        {
                            permissionPolicy.recordApproval(
                                for: action.toolKind,
                                response: response,
                                worktreeRoot: worktreeRoot,
                                targetPath: evaluation.resolvedTargetPath ?? action.targetPath
                            )
                        } else {
                            permissionPolicy.recordApproval(
                                for: action.toolKind,
                                response: response,
                                worktreeRoot: worktreeRoot
                            )
                        }
                        toolOutput = await runToolSafely(call, worktreeRoot: worktreeRoot)
                    }
                }

                let record = ACPToolCallRecord(
                    id: call.id,
                    toolKind: toolOutput.toolKind,
                    title: toolOutput.title,
                    inputSummary: call.argumentsJSON,
                    outputSummary: toolOutput.outputSummary,
                    diffPatch: toolOutput.diffPatch,
                    status: toolOutput.status
                )
                records.append(record)

                updateMessage(id: assistantMessageID) { msg in
                    ACPChatMessage(
                        id: msg.id,
                        role: msg.role,
                        content: msg.content,
                        toolCalls: records,
                        timestamp: msg.timestamp,
                        isStreaming: false
                    )
                }

                llmHistory.append(
                    LLMChatMessageInput(
                        role: "tool",
                        content: toolOutput.outputSummary,
                        toolCallID: call.id,
                        toolName: call.name
                    )
                )
            }
        }

        return true
    }

    private func runToolSafely(_ call: LLMToolCall, worktreeRoot: String) async -> ACPToolExecutionOutput {
        do {
            return try await toolExecutor(call, worktreeRoot)
        } catch {
            return ACPToolExecutionOutput(
                toolKind: Self.inferToolKind(from: call.name),
                title: call.name,
                outputSummary: "Tool failed: \(error.localizedDescription)",
                diffPatch: nil,
                status: "failed"
            )
        }
    }

    private func buildLLMHistory() -> [LLMChatMessageInput] {
        var history: [LLMChatMessageInput] = []
        for msg in messages {
            switch msg.role {
            case .user:
                history.append(LLMChatMessageInput(role: "user", content: msg.content))
            case .assistant:
                let mappedToolCalls = msg.toolCalls.map {
                    LLMToolCall(id: $0.id, name: $0.toolKind.rawValue, argumentsJSON: $0.inputSummary)
                }
                history.append(
                    LLMChatMessageInput(
                        role: "assistant",
                        content: msg.content,
                        toolCalls: mappedToolCalls
                    )
                )
                for tc in msg.toolCalls {
                    if let output = tc.outputSummary {
                        history.append(
                            LLMChatMessageInput(
                                role: "tool",
                                content: output,
                                toolCallID: tc.id,
                                toolName: tc.toolKind.rawValue
                            )
                        )
                    }
                }
            case .tool:
                history.append(LLMChatMessageInput(role: "tool", content: msg.content))
            case .system:
                continue
            }
        }
        return history
    }

    private func updateMessage(id: UUID, transform: (ACPChatMessage) -> ACPChatMessage) {
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index] = transform(messages[index])
        }
    }

    private func finalizeStreamingMessages() {
        for index in messages.indices where messages[index].isStreaming {
            let msg = messages[index]
            messages[index] = ACPChatMessage(
                id: msg.id,
                role: msg.role,
                content: msg.content,
                toolCalls: msg.toolCalls,
                timestamp: msg.timestamp,
                isStreaming: false
            )
        }
    }

    // MARK: - Tool Mapping & Default Definitions

    public nonisolated static func inferToolKind(from name: String) -> ACPToolKind {
        let lower = name.lowercased()
        if lower == "web_search" || lower == "websearch" { return .webSearch }
        if lower == "web_fetch" || lower == "webfetch" { return .webFetch }
        if lower.contains("read") { return .readFile }
        if lower.contains("hashline") || lower.contains("edit") { return .editFileHashline }
        if lower.contains("write") { return .writeFile }
        if lower.contains("search") || lower.contains("grep") || lower.contains("rg") || lower.contains("find") { return .searchFiles }
        if lower.contains("git") { return .gitCommand }
        if lower.contains("bun") { return .bunCommand }
        if lower.contains("browser") { return .browserAction }
        if lower.contains("fetch") || lower.contains("web") { return .webFetch }
        if lower.contains("subagent") || lower.contains("spawn") { return .spawnSubAgent }
        return .runShell
    }

    private nonisolated static func intValue(_ dict: [String: Any], key: String) -> Int? {
        if let intVal = dict[key] as? Int {
            return intVal
        }
        if let numVal = dict[key] as? NSNumber {
            return numVal.intValue
        }
        return nil
    }

    private nonisolated static func doubleValue(_ dict: [String: Any], key: String) -> Double? {
        if let doubleVal = dict[key] as? Double {
            return doubleVal
        }
        if let intVal = dict[key] as? Int {
            return Double(intVal)
        }
        if let numVal = dict[key] as? NSNumber {
            return numVal.doubleValue
        }
        return nil
    }

    private nonisolated static func ompDecisionString(from response: ACPPermissionResponse) -> String {
        switch response {
        case .approveOnce:
            return "allowOnce"
        case .approveForWorktree:
            return "allowSession"
        case .deny:
            return "deny"
        }
    }

    private nonisolated static func permissionResponse(from decision: String) -> ACPPermissionResponse {
        switch decision {
        case "allowOnce":
            return .approveOnce
        case "allowSession":
            return .approveForWorktree
        default:
            return .deny
        }
    }
}

private final class ExternalPermissionQueueBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isActive: Bool = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func acquire() async -> Bool {
        await withCheckedContinuation { continuation in
            let acquiredImmediately = lock.withLock { () -> Bool in
                if !isActive {
                    isActive = true
                    return true
                }
                waiters.append(continuation)
                return false
            }
            if acquiredImmediately {
                continuation.resume(returning: true)
            }
        }
    }

    func release() {
        let next = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            isActive = false
            return nil
        }
        next?.resume(returning: true)
    }

    func cancelQueuedWaiters() {
        let pending = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            let drained = waiters
            waiters.removeAll()
            return drained
        }
        for waiter in pending {
            waiter.resume(returning: false)
        }
    }
}

private final class PermissionContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ACPPermissionResponse, Never>?

    var hasPendingContinuation: Bool {
        lock.withLock { continuation != nil }
    }

    func store(_ continuation: CheckedContinuation<ACPPermissionResponse, Never>) {
        let stale = lock.withLock { () -> CheckedContinuation<ACPPermissionResponse, Never>? in
            let prev = self.continuation
            self.continuation = continuation
            return prev
        }
        stale?.resume(returning: .deny)
    }

    func resumeIfPending(with response: ACPPermissionResponse) {
        let pending = lock.withLock { () -> CheckedContinuation<ACPPermissionResponse, Never>? in
            let current = self.continuation
            self.continuation = nil
            return current
        }
        pending?.resume(returning: response)
    }
}

extension ACPOrchestrator {
    public nonisolated static func actionDescriptor(from toolCall: LLMToolCall) -> ACPActionDescriptor {
        let kind = inferToolKind(from: toolCall.name)
        let args = (try? JSONSerialization.jsonObject(with: Data(toolCall.argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let targetPath = (args["path"] as? String)
            ?? (args["relativePath"] as? String)
            ?? (args["file"] as? String)
        let commandLine = (args["command"] as? String)
            ?? (args["cmd"] as? String)
            ?? ((args["argv"] as? [String])?.joined(separator: " "))
        let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedURLHost = rawURL.flatMap { URL(string: $0)?.host }.flatMap(ACPPermissionPolicy.normalizeHost)
        let host: String? = if kind == .webFetch {
            parsedURLHost
        } else if kind == .webSearch {
            WebSearchService.scopedPolicyHost(fromArguments: args)
        } else {
            parsedURLHost ?? (args["host"] as? String).flatMap(ACPPermissionPolicy.normalizeHost)
        }
        let subAgentCount = args["subAgentCount"] as? Int ?? 1

        return ACPActionDescriptor(
            toolKind: kind,
            targetPath: targetPath,
            commandLine: commandLine,
            subAgentCount: subAgentCount,
            host: host
        )
    }

    public static let defaultTools: [LLMToolDefinition] = [
        LLMToolDefinition(
            name: "read_file",
            description: "Read a file inside the active worktree with stable hashline anchors.",
            parametersSchema: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("Relative file path inside worktree")]),
                ]),
                "required": .array([.string("path")]),
            ]
        ),
        LLMToolDefinition(
            name: "edit_file_hashline",
            description: "Apply atomic hashline-anchored edits to a file inside the active worktree.",
            parametersSchema: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "edits": .object(["type": .string("array")]),
                ]),
                "required": .array([.string("path"), .string("edits")]),
            ]
        ),
        LLMToolDefinition(
            name: "run_shell",
            description: "Execute a command inside the workspace shell.",
            parametersSchema: [
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("command")]),
            ]
        ),
        LLMToolDefinition(
            name: "git_command",
            description: "Execute a git command inside the active worktree.",
            parametersSchema: [
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("command")]),
            ]
        ),
    ]
}
