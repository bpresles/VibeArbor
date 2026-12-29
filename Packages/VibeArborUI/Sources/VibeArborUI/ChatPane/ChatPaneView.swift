import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Tactile iPadOS Chat UI for Oh My Pi (`omp acp`) with streaming responses,
/// collapsible tool/diff cards, inline permission approvals, and Chat ↔ TUI mode switching.
public struct ChatPaneView<TUIContent: View>: View {
    @Bindable private var orchestrator: ACPOrchestrator
    private let providers: [LLMProviderConfig]
    @Binding private var selectedProviderID: UUID?
    private let activeWorktreePath: String
    private let loadAPIKey: @Sendable (LLMProviderConfig) -> String?
    @ViewBuilder private let tuiContent: () -> TUIContent

    @State private var draftPrompt: String = ""

    public init(
        orchestrator: ACPOrchestrator,
        providers: [LLMProviderConfig],
        selectedProviderID: Binding<UUID?>,
        activeWorktreePath: String,
        loadAPIKey: @escaping @Sendable (LLMProviderConfig) -> String? = { _ in nil },
        @ViewBuilder tuiContent: @escaping () -> TUIContent
    ) {
        self.orchestrator = orchestrator
        self.providers = providers
        self._selectedProviderID = selectedProviderID
        self.activeWorktreePath = activeWorktreePath
        self.loadAPIKey = loadAPIKey
        self.tuiContent = tuiContent
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            Divider()

            let isTUI = orchestrator.mode == .terminalTUI
            ZStack {
                VStack(spacing: 0) {
                    chatTimeline
                    if let pending = orchestrator.pendingPermission {
                        Divider()
                        PermissionApprovalCard(request: pending) { response in
                            orchestrator.respondToPermission(response)
                        }
                        .padding(12)
                        .background(Color(.secondarySystemBackground))
                    }
                    if !orchestrator.queuedPrompts.isEmpty {
                        Divider()
                        queuedPromptsStrip
                    }
                    Divider()
                    composerBar
                }
                .opacity(isTUI ? 0 : 1)
                .allowsHitTesting(!isTUI)
                .accessibilityHidden(isTUI)
                .zIndex(isTUI ? 0 : 1)

                tuiContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isTUI ? 1 : 0)
                    .allowsHitTesting(isTUI)
                    .accessibilityHidden(!isTUI)
                    .zIndex(isTUI ? 1 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemBackground))
        .onAppear {
            if selectedProviderID == nil {
                selectedProviderID = providers.first?.id
            }
        }
    }

    // MARK: - Top Toolbar

    private var headerToolbar: some View {
        HStack(spacing: 10) {
            if providers.isEmpty {
                Label("No LLM Provider", systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            } else {
                Picker("Provider", selection: $selectedProviderID) {
                    ForEach(providers) { provider in
                        Text("\(provider.displayName) · \(provider.defaultModel)")
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .tag(Optional(provider.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 280, alignment: .leading)
            }

            Spacer()

            Picker("Mode", selection: $orchestrator.mode) {
                Text("Chat ACP").tag(AgentInteractionMode.chatACP)
                Text("Terminal TUI").tag(AgentInteractionMode.terminalTUI)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 230)

            AgentStatusPill(state: orchestrator.state)

            Button(role: .destructive) {
                orchestrator.cancel()
            } label: {
                Label("Cancel", systemImage: "stop.circle.fill")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(orchestrator.state != .running && orchestrator.state != .waitingPermission)
            .help("Cancel Active Turn")

            Button {
                orchestrator.clearConversation()
            } label: {
                Label("Clear", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(orchestrator.messages.isEmpty)
            .help("Clear Conversation")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    // MARK: - Timeline

    private var scrollTrigger: String {
        let lastMessage = orchestrator.messages.last
        let lastID = lastMessage?.id.uuidString ?? ""
        let contentCount = lastMessage?.content.count ?? 0
        let toolCallCount = lastMessage?.toolCalls.count ?? 0
        let toolOutputCount = lastMessage?.toolCalls.last?.outputSummary?.count ?? 0
        let permissionID = orchestrator.pendingPermission?.id.uuidString ?? ""
        return "\(orchestrator.messages.count)-\(lastID)-\(contentCount)-\(toolCallCount)-\(toolOutputCount)-\(permissionID)"
    }

    private var chatTimeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if orchestrator.messages.isEmpty {
                    ContentUnavailableView(
                        "Oh My Pi (omp acp)",
                        systemImage: "sparkles",
                        description: Text("Send a prompt to stream responses, inspect hashline diffs, and approve sensitive operations inside \(URL(fileURLWithPath: activeWorktreePath).lastPathComponent).")
                    )
                    .padding(.top, 48)
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(orchestrator.messages) { message in
                            ChatMessageRow(message: message)
                                .id(message.id)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("chat-bottom-anchor")
                    }
                    .padding(14)
                }
            }
            .defaultScrollAnchor(.bottom)
            .onAppear {
                scrollToBottom(proxy: proxy)
            }
            .onChange(of: scrollTrigger) { _, _ in
                scrollToBottom(proxy: proxy)
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
        }
    }

    private var queuedPromptsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Label("Queued Steers (\(orchestrator.queuedPrompts.count)):", systemImage: "arrow.turn.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(orchestrator.queuedPrompts.enumerated()), id: \.offset) { _, prompt in
                    Text(prompt)
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemBackground))
    }

    // MARK: - Composer

    private var composerBar: some View {
        let isBusy = orchestrator.state == .running || orchestrator.state == .waitingPermission
        let selectedProvider = providers.first { $0.id == selectedProviderID } ?? providers.first

        return HStack(alignment: .bottom, spacing: 10) {
            TextField(
                isBusy ? "Steer agent mid-turn…" : "Ask Oh My Pi to inspect or edit files…",
                text: $draftPrompt,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(1...5)

            Button {
                guard let provider = selectedProvider else { return }
                let text = draftPrompt
                draftPrompt = ""
                let apiKey = loadAPIKey(provider)
                orchestrator.sendPrompt(
                    text,
                    provider: provider,
                    apiKey: apiKey,
                    worktreeRoot: activeWorktreePath
                )
            } label: {
                Label(
                    isBusy ? "Steer" : "Send",
                    systemImage: isBusy ? "arrow.triangle.turn.up.right.diamond.fill" : "paperplane.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(isBusy ? .orange : .accentColor)
            .disabled(
                selectedProvider == nil ||
                    draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
    }
}

extension ChatPaneView where TUIContent == EmptyView {
    public init(
        orchestrator: ACPOrchestrator,
        providers: [LLMProviderConfig],
        selectedProviderID: Binding<UUID?>,
        activeWorktreePath: String,
        loadAPIKey: @escaping @Sendable (LLMProviderConfig) -> String? = { _ in nil }
    ) {
        self.init(
            orchestrator: orchestrator,
            providers: providers,
            selectedProviderID: selectedProviderID,
            activeWorktreePath: activeWorktreePath,
            loadAPIKey: loadAPIKey,
            tuiContent: { EmptyView() }
        )
    }
}

// MARK: - Message & Tool Subviews

private struct ChatMessageRow: View {
    let message: ACPChatMessage

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 8) {
            HStack {
                if message.role == .user { Spacer(minLength: 48) }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(roleTitle)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(message.role == .user ? Color.white.opacity(0.85) : Color.secondary)
                        if message.isStreaming {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }

                    if !message.content.isEmpty {
                        Text(message.content)
                            .font(.body)
                            .foregroundStyle(message.role == .user ? Color.white : Color.primary)
                            .textSelection(.enabled)
                    }
                }
                .padding(12)
                .background(bubbleBackground, in: RoundedRectangle(cornerRadius: 12))

                if message.role != .user { Spacer(minLength: 24) }
            }

            if !message.toolCalls.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(message.toolCalls) { toolCall in
                        ToolCallDisclosureCard(toolCall: toolCall)
                    }
                }
            }
        }
    }

    private var roleTitle: String {
        switch message.role {
        case .user: return "You"
        case .assistant: return "Oh My Pi"
        case .tool: return "Tool"
        case .system: return "System"
        }
    }

    private var bubbleBackground: Color {
        switch message.role {
        case .user: return Color.accentColor
        case .assistant: return Color(.secondarySystemBackground)
        case .tool: return Color(.tertiarySystemBackground)
        case .system: return Color.red.opacity(0.12)
        }
    }
}

private struct ToolCallDisclosureCard: View {
    let toolCall: ACPToolCallRecord
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if !toolCall.inputSummary.isEmpty {
                    Text("Input: \(toolCall.inputSummary)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let output = toolCall.outputSummary, !output.isEmpty {
                    Text(output)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
                if let patch = toolCall.diffPatch, !patch.isEmpty {
                    UnifiedDiffView(patch: patch)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(.secondary)
                Text(toolCall.title)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(toolCall.status)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(statusColor)
                    .background(statusColor.opacity(0.14), in: Capsule())
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private var iconName: String {
        switch toolCall.toolKind {
        case .readFile: return "doc.text"
        case .editFileHashline, .writeFile: return "pencil.line"
        case .searchFiles: return "magnifyingglass"
        case .runShell: return "terminal"
        case .gitCommand: return "arrow.triangle.branch"
        case .bunCommand: return "shippingbox"
        case .browserAction: return "globe"
        case .webFetch: return "network"
        case .webSearch: return "magnifyingglass.circle"
        case .spawnSubAgent: return "person.3"
        }
    }

    private var statusColor: Color {
        switch toolCall.status.lowercased() {
        case "completed", "ok": return .green
        case "denied", "failed": return .red
        default: return .orange
        }
    }
}

private struct UnifiedDiffView: View {
    let patch: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(patch.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(foregroundColor(for: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(backgroundColor(for: line))
                }
            }
            .padding(6)
        }
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
        .textSelection(.enabled)
    }

    private func foregroundColor(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return .cyan }
        return .primary
    }

    private func backgroundColor(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.12) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.12) }
        if line.hasPrefix("@@") { return Color.cyan.opacity(0.08) }
        return Color.clear
    }
}

private struct PermissionApprovalCard: View {
    let request: ACPPermissionRequest
    let onRespond: (ACPPermissionResponse) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: request.isDestructive ? "exclamationmark.octagon.fill" : "hand.raised.fill")
                    .foregroundStyle(request.isDestructive ? .red : .orange)
                Text(request.isDestructive ? "Destructive Action Requires Confirmation" : "Permission Required")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(request.isDestructive ? .red : .primary)
                Spacer()
                Text(request.toolKind.rawValue)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            Text(request.summary)
                .font(.caption.weight(.medium))

            if let path = request.targetPath, !path.isEmpty {
                Text("Path: \(path)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            if !request.detail.isEmpty {
                Text(request.detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }

            HStack(spacing: 10) {
                Button("Approve Once") {
                    onRespond(.approveOnce)
                }
                .buttonStyle(.borderedProminent)
                .tint(request.isDestructive ? .red : .accentColor)

                Button("Approve for Worktree") {
                    onRespond(.approveForWorktree)
                }
                .buttonStyle(.bordered)
                .disabled(request.isDestructive)

                Spacer()

                Button("Deny", role: .destructive) {
                    onRespond(.deny)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(
            (request.isDestructive ? Color.red.opacity(0.10) : Color.orange.opacity(0.10)),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(request.isDestructive ? Color.red.opacity(0.5) : Color.orange.opacity(0.5), lineWidth: 1)
        )
    }
}

private struct AgentStatusPill: View {
    let state: AgentSessionState

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var label: String {
        switch state {
        case .queued: return "Queued"
        case .idle: return "Idle"
        case .running: return "Running"
        case .waitingPermission: return "Awaiting Approval"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var tint: Color {
        switch state {
        case .queued, .idle: return .secondary
        case .running: return .green
        case .waitingPermission: return .orange
        case .failed: return .red
        case .cancelled: return .purple
        }
    }
}
