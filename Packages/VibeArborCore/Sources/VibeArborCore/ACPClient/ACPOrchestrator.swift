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

/// Coordinates Oh My Pi (`omp acp`) streaming chat turns, tool-call permission gates,
/// mid-turn steering queues, and cancellation on `@MainActor`.
@MainActor
@Observable
public final class ACPOrchestrator {
    public typealias ToolExecutor = @Sendable (_ toolCall: LLMToolCall, _ worktreeRoot: String) async throws -> ACPToolExecutionOutput

    public private(set) var messages: [ACPChatMessage] = []
    public private(set) var state: AgentSessionState = .idle
    public private(set) var pendingPermission: ACPPermissionRequest?
    public private(set) var queuedPrompts: [String] = []
    public var mode: AgentInteractionMode = .chatACP
    public private(set) var lastErrorMessage: String?

    public let permissionPolicy: ACPPermissionPolicy
    private let llmClient: UnifiedLLMClient
    private let toolExecutor: ToolExecutor
    private let sessionID: String

    private let permissionBox = PermissionContinuationBox()
    private var activeTurnTask: Task<Void, Never>?
    private var turnGeneration: UInt64 = 0

    deinit {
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
        queuedPrompts.append(trimmed)
    }

    /// Resolves a suspended `.waitingPermission` prompt.
    public func respondToPermission(_ response: ACPPermissionResponse) {
        pendingPermission = nil
        permissionBox.resumeIfPending(with: response)
    }

    /// Cancels the active turn, denies any pending permission gate, and clears queued steering prompts.
    public func cancel() {
        turnGeneration &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil

        permissionBox.resumeIfPending(with: .deny)
        pendingPermission = nil
        queuedPrompts.removeAll()
        finalizeStreamingMessages()
        state = .cancelled
    }

    public func clearConversation() {
        cancel()
        messages.removeAll()
        lastErrorMessage = nil
        state = .idle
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

                    case .completed:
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
                        permissionPolicy.recordApproval(
                            for: action.toolKind,
                            response: response,
                            worktreeRoot: worktreeRoot
                        )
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
        if lower.contains("read") { return .readFile }
        if lower.contains("hashline") || lower.contains("edit") { return .editFileHashline }
        if lower.contains("write") { return .writeFile }
        if lower.contains("search") || lower.contains("grep") || lower.contains("rg") { return .searchFiles }
        if lower.contains("git") { return .gitCommand }
        if lower.contains("bun") { return .bunCommand }
        if lower.contains("browser") { return .browserAction }
        if lower.contains("fetch") || lower.contains("web") { return .webFetch }
        if lower.contains("subagent") || lower.contains("spawn") { return .spawnSubAgent }
        return .runShell
    }
}

private final class PermissionContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ACPPermissionResponse, Never>?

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
    private nonisolated static func actionDescriptor(from toolCall: LLMToolCall) -> ACPActionDescriptor {
        let kind = inferToolKind(from: toolCall.name)
        let args = (try? JSONSerialization.jsonObject(with: Data(toolCall.argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let targetPath = (args["path"] as? String)
            ?? (args["relativePath"] as? String)
            ?? (args["file"] as? String)
        let commandLine = (args["command"] as? String)
            ?? (args["cmd"] as? String)
            ?? ((args["argv"] as? [String])?.joined(separator: " "))
        let host = (args["host"] as? String)
            ?? (args["url"] as? String).flatMap { URL(string: $0)?.host }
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
