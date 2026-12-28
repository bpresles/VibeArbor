#if os(iOS)
import CoreFoundation
import Foundation
import Observation
import SwiftUI
import UIKit
import VibeArborContracts
import WebKit

/// Headless 1x1 WebKit host running the bundled `oh-my-pi` TypeScript + WASM (`pi_natives`) runtime.
/// Native `UnifiedLLMClient` streams and `Keychain` secrets remain strictly in Swift; raw API keys never enter JS.
@MainActor
@Observable
public final class OmpWebKitHost: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    public let webView: WKWebView

    public private(set) var isReady: Bool = false
    public private(set) var runtimeStatus: OmpRuntimeStatus?
    public private(set) var lastError: String?

    @ObservationIgnored public var llmClient: UnifiedLLMClient
    @ObservationIgnored public let vfsBridge: OmpVfsBridge
    @ObservationIgnored public var providerResolver: (@MainActor (_ providerID: String) -> (LLMProviderConfig, String?)?)?
    @ObservationIgnored public var toolExecutor: (@Sendable (_ toolName: String, _ argumentsJSON: String, _ toolCallID: String, _ worktreeRoot: String?) async -> (ok: Bool, title: String, outputSummary: String, diffPatch: String?, isError: Bool))?
    @ObservationIgnored public var workspaceFileListProvider: (@Sendable (_ worktreeRoot: String) async -> [String])?
    @ObservationIgnored public var currentWorktreeRootProvider: (@MainActor () -> String)?
    @ObservationIgnored public var canMutateWorktreeProvider: (@MainActor () -> Bool)?
    @ObservationIgnored public var ompKVLoader: (@Sendable () async -> [String: [String: String]])?
    @ObservationIgnored public var onOmpKVSet: (@Sendable (_ namespace: String, _ key: String, _ valueJSON: String) async -> Void)?
    @ObservationIgnored public var onOmpKVDelete: (@Sendable (_ namespace: String, _ key: String) async -> Void)?

    @ObservationIgnored public var onAgentEvent: (@MainActor (_ event: [String: Any]) -> Void)?
    @ObservationIgnored public var onRuntimeTerminated: (@MainActor () -> Void)?
    @ObservationIgnored public var onTUIOutput: (@MainActor (_ ansi: String) -> Void)?
    @ObservationIgnored public var onTUIExit: (@MainActor () -> Void)?
    @ObservationIgnored public var onTUITitle: (@MainActor (_ title: String) -> Void)?
    @ObservationIgnored public var onTUIPermissionReply: (@MainActor (_ decision: String) -> Void)?

    @ObservationIgnored private let schemeHandler: OmpSchemeHandler
    @ObservationIgnored private let worktreeRootBox = OmpWorktreeRootBox()
    @ObservationIgnored private let contentControllerBox: OmpUncheckedSendableBox<WKUserContentController>
    @ObservationIgnored private let lifecycleBox = OmpHostLifecycleBox()

    private static let entryURL = URL(string: "vibearbor-omp://local/index.html")!
    private static let messageHandlerName = "vaOmp"

    public init(
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        vfsBridge: OmpVfsBridge = OmpVfsBridge(),
        schemeHandler: OmpSchemeHandler? = nil
    ) {
        self.llmClient = llmClient
        self.vfsBridge = vfsBridge
        let rootBox = self.worktreeRootBox
        let resolvedSchemeHandler = schemeHandler ?? OmpSchemeHandler(
            vfsBridge: vfsBridge,
            worktreeRootProvider: { rootBox.resolve() }
        )
        self.schemeHandler = resolvedSchemeHandler

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.setURLSchemeHandler(resolvedSchemeHandler, forURLScheme: OmpStaticAssetResolver.scheme)

        let contentController = WKUserContentController()
        configuration.userContentController = contentController
        self.contentControllerBox = OmpUncheckedSendableBox(contentController)

        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        let webView = WKWebView(frame: frame, configuration: configuration)
        webView.isOpaque = false
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        self.webView = webView

        super.init()

        rootBox.resolve = { [weak self] in
            self?.currentWorktreeRootProvider?() ?? "/workspace"
        }

        let weakProxy = OmpWeakScriptMessageHandler(delegate: self)
        contentController.add(weakProxy, name: Self.messageHandlerName)
        webView.navigationDelegate = self
        loadRuntime()
    }

    deinit {
        lifecycleBox.cancelAll()
        let box = contentControllerBox
        Task { @MainActor in
            box.value.removeScriptMessageHandler(forName: Self.messageHandlerName)
        }
    }

    // MARK: - Public Runtime Control API

    /// Suspends until the JS runtime posts `"runtime.ready"` or the timeout expires.
    public func waitUntilReady(timeoutSeconds: Double = 15) async -> Bool {
        if isReady {
            return true
        }

        let waiterID = UUID()
        let box = lifecycleBox
        return await withCheckedContinuation { continuation in
            box.addReadinessWaiter(id: waiterID, continuation: continuation)

            let clampedTimeout = max(0.05, timeoutSeconds)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(clampedTimeout))
                guard !Task.isCancelled else { return }
                let pending = box.removeReadinessWaiter(id: waiterID)
                if let pending {
                    pending.resume(returning: self?.isReady ?? false)
                }
            }
        }
    }

    /// Queries `window.__vaOmp.status()` and updates `runtimeStatus`.
    public func refreshStatus() async -> OmpRuntimeStatus? {
        do {
            let result = try await webView.callAsyncJavaScript(
                "return window.__vaOmp?.status() ?? null",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            guard let dict = result as? [String: Any],
                  let decoded = Self.decodeCodable(OmpRuntimeStatus.self, from: dict)
            else {
                return nil
            }
            runtimeStatus = decoded
            return decoded
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Dispatches a user prompt to the `oh-my-pi` Agent inside WebKit and returns the current turn's reply text.
    @discardableResult
    public func sendPrompt(
        prompt: String,
        providerID: String,
        modelID: String,
        worktreeRoot: String,
        systemPrompt: String? = nil
    ) async throws -> String? {
        var args: [String: Any] = [
            "prompt": prompt,
            "providerId": providerID,
            "modelId": modelID,
            "worktreeRoot": worktreeRoot,
        ]
        if let systemPrompt {
            args["systemPrompt"] = systemPrompt
        }

        let result = try await webView.callAsyncJavaScript(
            "if (!window.__vaOmp) { throw new Error('Omp runtime is not ready'); } return await window.__vaOmp.sendPrompt(args);",
            arguments: ["args": args],
            in: nil,
            contentWorld: .page
        )

        guard let dict = result as? [String: Any] else {
            return result as? String
        }
        if let errorText = dict["error"] as? String, !errorText.isEmpty {
            throw NSError(
                domain: "VibeArborCore.OmpWebKitHost",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: errorText]
            )
        }
        if let text = dict["text"] as? String, !text.isEmpty {
            return text
        }
        return nil
    }

    /// Queues a mid-turn steering instruction into the active `oh-my-pi` Agent.
    public func steer(_ text: String) async {
        _ = try? await webView.callAsyncJavaScript(
            "return await window.__vaOmp?.steer(text)",
            arguments: ["text": text],
            in: nil,
            contentWorld: .page
        )
    }

    /// Aborts any active `oh-my-pi` Agent turn.
    public func cancel() async {
        lifecycleBox.cancelAllStreamTasks()
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.cancel()",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Aborts and clears the `oh-my-pi` Agent conversation state.
    public func clear() async {
        lifecycleBox.cancelAllStreamTasks()
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.clear()",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Starts the ANSI TUI surface inside `OmpAgentRuntime`.
    public func startTUI(
        columns: Int,
        rows: Int,
        dark: Bool,
        modelID: String,
        worktreeRoot: String,
        files: [String]
    ) async {
        let args: [String: Any] = [
            "columns": columns,
            "rows": rows,
            "dark": dark,
            "modelId": modelID,
            "worktreeRoot": worktreeRoot,
            "files": files,
        ]
        _ = try? await webView.callAsyncJavaScript(
            "return await window.__vaOmp?.startTUI(args)",
            arguments: ["args": args],
            in: nil,
            contentWorld: .page
        )
    }

    /// Stops the active ANSI TUI surface.
    public func stopTUI() async {
        _ = try? await webView.callAsyncJavaScript(
            "return await window.__vaOmp?.stopTUI()",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Forwards raw terminal bytes / keystrokes into the `oh-my-pi` TUI driver.
    public func sendTUIInput(_ data: String) async {
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.sendTUIInput(data)",
            arguments: ["data": data],
            in: nil,
            contentWorld: .page
        )
    }

    /// Resizes the TUI viewport grid.
    public func resizeTUI(columns: Int, rows: Int) async {
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.resizeTUI(columns, rows)",
            arguments: ["columns": columns, "rows": rows],
            in: nil,
            contentWorld: .page
        )
    }

    /// Switches the TUI theme between dark and light.
    public func setTheme(dark: Bool) async {
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.setTheme(dark)",
            arguments: ["dark": dark],
            in: nil,
            contentWorld: .page
        )
    }

    /// Pushes workspace file paths for `@` autocomplete inside the TUI.
    public func setWorkspaceFiles(_ files: [String]) async {
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.setWorkspaceFiles(files)",
            arguments: ["files": files],
            in: nil,
            contentWorld: .page
        )
    }

    /// Updates the TUI permission banner (`nil` clears it).
    public func setPermissionState(_ text: String?) async {
        let argValue: Any = text.map { $0 as Any } ?? NSNull()
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.setPermissionState(text)",
            arguments: ["text": argValue],
            in: nil,
            contentWorld: .page
        )
    }

    /// Runs `window.__vaOmp.smokeCheck()` and decodes the structured WASM + TUI verification metrics.
    public func runBuiltInSmokeCheck() async throws -> OmpSmokeCheckResult {
        let result = try await webView.callAsyncJavaScript(
            "if (!window.__vaOmp) { throw new Error('Omp runtime is not ready'); } return await window.__vaOmp.smokeCheck();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        guard let dict = result as? [String: Any],
              let decoded = Self.decodeCodable(OmpSmokeCheckResult.self, from: dict)
        else {
            throw OmpHostError.invalidSmokeCheckPayload
        }
        return decoded
    }

    /// Rehydrates the JS VFS and `omp_kv` store for a newly selected or refreshed workspace worktree.
    public func rehydrateWorkspace(worktreeRoot: String) async {
        let generation = lifecycleBox.nextHydrationGeneration()
        let task = scheduleTrackedVfsTask { host in
            await host.pushHydrationPayload(worktreeRoot: worktreeRoot, generation: generation)
        }
        await task.value
    }

    /// Suspends until all in-flight native VFS and `ompStore` write tasks complete (or are reset on termination).
    public func flushVfsWrites() async {
        if !lifecycleBox.hasPendingVfsTasks() {
            return
        }
        let waiterID = UUID()
        let box = lifecycleBox
        await withCheckedContinuation { continuation in
            box.addFlushWaiter(id: waiterID, continuation: continuation)
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url,
           url.scheme?.lowercased() == OmpStaticAssetResolver.scheme,
           url.host?.lowercased() == OmpStaticAssetResolver.host
        {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        lastError = error.localizedDescription
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isReady = false
        lastError = error.localizedDescription
        lifecycleBox.resumeAllReadinessWaiters(with: false)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        lastError = "OmpWebKitHost WebContent process terminated"
        _ = lifecycleBox.nextHydrationGeneration()
        lifecycleBox.cancelAllStreamTasks()
        lifecycleBox.cancelAllToolTasks()
        lifecycleBox.cancelAllVfsTasksAndResumeFlushWaiters()
        lifecycleBox.resumeAllReadinessWaiters(with: false)
        onRuntimeTerminated?()
        loadRuntime()
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.messageHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else {
            return
        }

        switch type {
        case "runtime.ready":
            if let decoded = Self.decodeCodable(OmpRuntimeStatus.self, from: body) {
                runtimeStatus = decoded
            }
            isReady = true
            lastError = nil
            lifecycleBox.resumeAllReadinessWaiters(with: true)
            let worktreeRoot = currentWorktreeRootProvider?() ?? "/workspace"
            let generation = lifecycleBox.nextHydrationGeneration()
            scheduleTrackedVfsTask { host in
                await host.pushHydrationPayload(worktreeRoot: worktreeRoot, generation: generation)
            }

        case "runtime.error":
            let kind = body["kind"] as? String ?? "error"
            let message = body["message"] as? String ?? "Unknown JS runtime error"
            lastError = "[\(kind)] \(message)"
            lifecycleBox.resumeAllReadinessWaiters(with: false)

        case "llm.streamStart":
            handleLLMStreamStart(body)

        case "llm.streamAbort":
            if let streamId = body["streamId"] as? String, !streamId.isEmpty {
                lifecycleBox.cancelStreamTask(for: streamId)
            }

        case "tool.execute":
            handleToolExecute(body)

        case "vfs.write":
            handleVfsMessage(body, explicitOp: "write")

        case "vfs.append":
            handleVfsMessage(body, explicitOp: "append")

        case "vfs.mkdir":
            handleVfsMessage(body, explicitOp: "mkdir")

        case "vfs.rename":
            handleVfsMessage(body, explicitOp: "rename")

        case "vfs.rm":
            handleVfsMessage(body, explicitOp: "rm")

        case "vfs.asyncOp":
            handleVfsMessage(body, explicitOp: nil)

        case "ompStore.set":
            handleOmpStoreSet(body)

        case "ompStore.delete":
            handleOmpStoreDelete(body)

        case "workspace.listFiles":
            let worktreeRoot = body["worktreeRoot"] as? String ?? "/workspace"
            Task { @MainActor [weak self] in
                guard let self, let provider = self.workspaceFileListProvider else { return }
                let files = await provider(worktreeRoot)
                await self.setWorkspaceFiles(files)
            }

        case "agent.event":
            onAgentEvent?(body)

        case "tui.output":
            if let data = body["data"] as? String {
                onTUIOutput?(data)
            }

        case "tui.exit":
            onTUIExit?()

        case "tui.title":
            if let title = body["title"] as? String {
                onTUITitle?(title)
            }

        case "tui.permission":
            if let decision = body["decision"] as? String {
                onTUIPermissionReply?(decision)
            }

        case "tui.prompt":
            // `omp-runtime.ts` already invokes `sendPrompt` directly on TUI submit.
            break

        default:
            break
        }
    }

    // MARK: - Private Bridge Helpers

    private func loadRuntime() {
        lastError = nil
        webView.load(URLRequest(url: Self.entryURL))
    }

    private func sendToJS(_ payload: [String: Any]) async {
        do {
            _ = try await webView.callAsyncJavaScript(
                "window.__vaOmpReceive?.(payload)",
                arguments: ["payload": payload],
                in: nil,
                contentWorld: .page
            )
        } catch {
            if !Task.isCancelled {
                lastError = error.localizedDescription
            }
        }
    }

    private func pushHydrationPayload(worktreeRoot: String, generation: UInt64) async {
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }
        let bridge = vfsBridge
        let kvLoader = ompKVLoader
        let vfsPayloadBox = await Task.detached(priority: .userInitiated) {
            OmpUncheckedSendableBox(await bridge.buildHydrationPayload(worktreeRoot: worktreeRoot))
        }.value
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }
        let ompKV = await kvLoader?() ?? [:]
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }

        await sendToJS([
            "type": "runtime.hydrate",
            "vfs": vfsPayloadBox.value,
            "ompKV": ompKV,
        ])
    }

    private func handleVfsMessage(_ body: [String: Any], explicitOp: String?) {
        var normalized = body
        if let explicitOp {
            normalized["op"] = explicitOp
        }
        let requestId = normalized["requestId"] as? String
        let worktreeRoot = currentWorktreeRootProvider?() ?? "/workspace"
        let canMutate = canMutateWorktreeProvider?() ?? true
        let bridge = vfsBridge
        let bodyBox = OmpUncheckedSendableBox(normalized)

        scheduleTrackedVfsTask { host in
            let resultBox = await Task.detached(priority: .userInitiated) {
                OmpUncheckedSendableBox(
                    await bridge.handleAsyncOp(
                        bodyBox.value,
                        worktreeRoot: worktreeRoot,
                        canMutateWorktree: canMutate
                    )
                )
            }.value
            if Task.isCancelled { return }

            if let requestId, !requestId.isEmpty {
                var reply = resultBox.value
                reply["type"] = "vfs.result"
                reply["requestId"] = requestId
                await host.sendToJS(reply)
            }
        }
    }

    private static func ompStoreTarget(from body: [String: Any]) -> (namespace: String, key: String)? {
        guard let namespace = (body["namespace"] as? String) ?? (body["store"] as? String),
              !namespace.isEmpty,
              let key = body["key"] as? String, !key.isEmpty
        else {
            return nil
        }
        return (namespace, key)
    }

    private func handleOmpStoreSet(_ body: [String: Any]) {
        guard let target = Self.ompStoreTarget(from: body) else {
            return
        }

        let valueJSON: String
        if let raw = body["valueJSON"] as? String {
            valueJSON = raw
        } else if let value = body["value"] {
            if let encoded = Self.serializeJSONFragment(value) {
                valueJSON = encoded
            } else {
                // Fall back to a JSON-encoded string representation so valid JS values are never dropped.
                valueJSON = Self.serializeJSONFragment(String(describing: value)) ?? "\"\""
            }
        } else {
            return
        }

        let callback = onOmpKVSet
        scheduleTrackedVfsTask { _ in
            await callback?(target.namespace, target.key, valueJSON)
        }
    }

    private func handleOmpStoreDelete(_ body: [String: Any]) {
        guard let target = Self.ompStoreTarget(from: body) else {
            return
        }

        let callback = onOmpKVDelete
        scheduleTrackedVfsTask { _ in
            await callback?(target.namespace, target.key)
        }
    }

    @discardableResult
    private func scheduleTrackedVfsTask(
        _ work: @escaping @MainActor @Sendable (OmpWebKitHost) async -> Void
    ) -> Task<Void, Never> {
        lifecycleBox.enqueueVfsTask { [weak self] in
            guard let self else { return }
            await work(self)
        }
    }

    private func handleLLMStreamStart(_ body: [String: Any]) {
        guard let streamId = body["streamId"] as? String, !streamId.isEmpty else {
            return
        }

        let providerID = body["providerId"] as? String ?? ""
        let modelID = body["modelId"] as? String ?? ""
        let systemPrompt = body["systemPrompt"] as? String

        guard let resolved = providerResolver?(providerID) else {
            Task { @MainActor [weak self] in
                await self?.sendToJS([
                    "type": "llm.streamError",
                    "streamId": streamId,
                    "aborted": false,
                    "message": "No LLM provider configured for '\(providerID)'.",
                ])
            }
            return
        }

        let (provider, apiKey) = resolved
        let messages = Self.mapMessages(body["messages"] as? [[String: Any]] ?? [])
        let tools = Self.mapTools(body["tools"] as? [[String: Any]] ?? [])
        let resolvedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultModel
            : modelID
        let client = llmClient

        let streamToken = UUID()
        lifecycleBox.cancelStreamTask(for: streamId)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.lifecycleBox.removeStreamTaskIfCurrent(for: streamId, token: streamToken)
            }

            do {
                let stream = client.streamChat(
                    provider: provider,
                    apiKey: apiKey,
                    model: resolvedModel,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    tools: tools
                )

                for try await event in stream {
                    if Task.isCancelled {
                        await self.sendToJS([
                            "type": "llm.streamError",
                            "streamId": streamId,
                            "aborted": true,
                            "message": "Aborted",
                        ])
                        return
                    }

                    switch event {
                    case let .textDelta(delta):
                        await self.sendToJS([
                            "type": "llm.streamDelta",
                            "streamId": streamId,
                            "delta": delta,
                        ])

                    case let .toolCall(call):
                        await self.sendToJS([
                            "type": "llm.streamToolCall",
                            "streamId": streamId,
                            "toolCallId": call.id,
                            "name": call.name,
                            "argumentsJSON": call.argumentsJSON,
                        ])

                    case .completed:
                        break
                    }
                }

                if Task.isCancelled {
                    await self.sendToJS([
                        "type": "llm.streamError",
                        "streamId": streamId,
                        "aborted": true,
                        "message": "Aborted",
                    ])
                } else {
                    await self.sendToJS([
                        "type": "llm.streamDone",
                        "streamId": streamId,
                    ])
                }
            } catch is CancellationError {
                await self.sendToJS([
                    "type": "llm.streamError",
                    "streamId": streamId,
                    "aborted": true,
                    "message": "Aborted",
                ])
            } catch {
                await self.sendToJS([
                    "type": "llm.streamError",
                    "streamId": streamId,
                    "aborted": Task.isCancelled,
                    "message": error.localizedDescription,
                ])
            }
        }

        lifecycleBox.setStreamTask(task, for: streamId, token: streamToken)
    }

    private func handleToolExecute(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let toolName = body["toolName"] as? String ?? ""
        let argumentsJSON = body["argumentsJSON"] as? String ?? "{}"
        let toolCallID = body["toolCallId"] as? String ?? ""
        let worktreeRoot = body["worktreeRoot"] as? String

        let taskID = UUID()
        let box = lifecycleBox
        let task = Task { @MainActor [weak self] in
            defer {
                box.removeToolTask(id: taskID)
            }
            guard let self else { return }
            guard let executor = self.toolExecutor else {
                await self.sendToJS([
                    "type": "tool.result",
                    "requestId": requestId,
                    "ok": false,
                    "title": toolName,
                    "outputSummary": "No tool executor configured.",
                    "diffPatch": NSNull(),
                    "isError": true,
                ])
                return
            }

            let result = await executor(toolName, argumentsJSON, toolCallID, worktreeRoot)
            if Task.isCancelled { return }
            let payload: [String: Any] = [
                "type": "tool.result",
                "requestId": requestId,
                "ok": result.ok,
                "title": result.title,
                "outputSummary": result.outputSummary,
                "diffPatch": result.diffPatch.map { $0 as Any } ?? NSNull(),
                "isError": result.isError,
            ]
            await self.sendToJS(payload)
        }
        box.addToolTask(task, id: taskID)
    }

    // MARK: - Payload Mapping

    private static func mapMessages(_ rawMessages: [[String: Any]]) -> [LLMChatMessageInput] {
        rawMessages.map { item in
            let role = item["role"] as? String ?? "user"
            let content = item["content"] as? String ?? ""
            let rawCalls = item["toolCalls"] as? [[String: Any]] ?? []
            let toolCalls = rawCalls.compactMap { call -> LLMToolCall? in
                guard let id = call["id"] as? String,
                      let name = call["name"] as? String
                else {
                    return nil
                }
                let argsJSON = call["argumentsJSON"] as? String ?? "{}"
                return LLMToolCall(id: id, name: name, argumentsJSON: argsJSON)
            }
            let toolCallID = item["toolCallID"] as? String
            let toolName = item["toolName"] as? String
            return LLMChatMessageInput(
                role: role,
                content: content,
                toolCalls: toolCalls,
                toolCallID: toolCallID,
                toolName: toolName
            )
        }
    }

    private static func mapTools(_ rawTools: [[String: Any]]) -> [LLMToolDefinition] {
        rawTools.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else {
                return nil
            }
            let description = item["description"] as? String ?? ""
            let rawSchema = item["parameters"] as? [String: Any] ?? [:]
            return LLMToolDefinition(
                name: name,
                description: description,
                parametersSchema: jsonValueObject(from: rawSchema)
            )
        }
    }

    private static func jsonValueObject(from dict: [String: Any]) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        result.reserveCapacity(dict.count)
        for (key, value) in dict {
            result[key] = jsonValue(from: value)
        }
        return result
    }

    private static func jsonValue(from any: Any) -> JSONValue {
        if any is NSNull {
            return .null
        }
        if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        }
        if let string = any as? String {
            return .string(string)
        }
        if let array = any as? [Any] {
            return .array(array.map(jsonValue(from:)))
        }
        if let dict = any as? [String: Any] {
            return .object(jsonValueObject(from: dict))
        }
        return .null
    }

    private static func decodeCodable<T: Decodable>(_ type: T.Type, from dict: [String: Any]) -> T? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict)
        else {
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func serializeJSONFragment(_ value: Any) -> String? {
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value)
        {
            return String(data: data, encoding: .utf8)
        }
        let wrapped = [value]
        guard JSONSerialization.isValidJSONObject(wrapped),
              let data = try? JSONSerialization.data(withJSONObject: wrapped),
              let json = String(data: data, encoding: .utf8),
              json.hasPrefix("["),
              json.hasSuffix("]")
        else {
            return nil
        }
        return String(json.dropFirst().dropLast())
    }
}

/// Invisible 1x1 SwiftUI wrapper keeping `OmpWebKitHost.webView` alive in the iPadOS view hierarchy.
public struct OmpWebKitHostView: UIViewRepresentable {
    private let host: OmpWebKitHost

    public init(host: OmpWebKitHost) {
        self.host = host
    }

    public func makeUIView(context: Context) -> WKWebView {
        host.webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private enum OmpHostError: Error, LocalizedError {
    case invalidSmokeCheckPayload

    var errorDescription: String? {
        switch self {
        case .invalidSmokeCheckPayload:
            return "Failed to decode OmpSmokeCheckResult from window.__vaOmp.smokeCheck()"
        }
    }
}

@MainActor
private final class OmpWorktreeRootBox {
    var resolve: @MainActor () -> String = { "/workspace" }
}

private final class OmpUncheckedSendableBox<T>: @unchecked Sendable {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}

private final class OmpHostLifecycleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var readinessWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var streamTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private var toolTasks: [UUID: Task<Void, Never>] = [:]
    private var vfsQueueTail: Task<Void, Never>?
    private var vfsEpoch: UInt64 = 0
    private var vfsTasks: [UUID: Task<Void, Never>] = [:]
    private var flushWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var hydrationGeneration: UInt64 = 0

    func nextHydrationGeneration() -> UInt64 {
        lock.withLock {
            hydrationGeneration &+= 1
            return hydrationGeneration
        }
    }

    func currentHydrationGeneration() -> UInt64 {
        lock.withLock {
            hydrationGeneration
        }
    }

    func addReadinessWaiter(id: UUID, continuation: CheckedContinuation<Bool, Never>) {
        lock.withLock {
            readinessWaiters[id] = continuation
        }
    }

    func removeReadinessWaiter(id: UUID) -> CheckedContinuation<Bool, Never>? {
        lock.withLock {
            readinessWaiters.removeValue(forKey: id)
        }
    }

    func resumeAllReadinessWaiters(with value: Bool) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            let current = Array(readinessWaiters.values)
            readinessWaiters.removeAll()
            return current
        }
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }

    func setStreamTask(_ task: Task<Void, Never>, for streamID: String, token: UUID) {
        let previous = lock.withLock { () -> Task<Void, Never>? in
            let prev = streamTasks[streamID]?.task
            streamTasks[streamID] = (token, task)
            return prev
        }
        previous?.cancel()
    }

    func cancelStreamTask(for streamID: String) {
        let entry = lock.withLock {
            streamTasks.removeValue(forKey: streamID)
        }
        entry?.task.cancel()
    }

    func removeStreamTaskIfCurrent(for streamID: String, token: UUID) {
        _ = lock.withLock {
            if streamTasks[streamID]?.token == token {
                streamTasks.removeValue(forKey: streamID)
            }
        }
    }

    func cancelAllStreamTasks() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            let current = streamTasks.values.map(\.task)
            streamTasks.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    func addToolTask(_ task: Task<Void, Never>, id: UUID) {
        lock.withLock {
            toolTasks[id] = task
        }
    }

    func removeToolTask(id: UUID) {
        _ = lock.withLock {
            toolTasks.removeValue(forKey: id)
        }
    }

    func cancelAllToolTasks() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            let current = Array(toolTasks.values)
            toolTasks.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    func hasPendingVfsTasks() -> Bool {
        lock.withLock {
            !vfsTasks.isEmpty
        }
    }

    /// Enqueues a VFS / `ompStore` / hydration task onto a strict serial FIFO async queue.
    @discardableResult
    func enqueueVfsTask(
        _ work: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let taskID = UUID()
        return lock.withLock { () -> Task<Void, Never> in
            let previousTail = vfsQueueTail
            let expectedEpoch = vfsEpoch
            let task = Task { @MainActor [weak self] in
                defer {
                    self?.removeVfsTask(id: taskID)
                }
                await previousTail?.value
                guard !Task.isCancelled else { return }
                guard let self, self.currentVfsEpoch() == expectedEpoch else { return }
                await work()
            }
            vfsQueueTail = task
            vfsTasks[taskID] = task
            return task
        }
    }

    private func currentVfsEpoch() -> UInt64 {
        lock.withLock {
            vfsEpoch
        }
    }

    private func removeVfsTask(id: UUID) {
        let waitersToResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            vfsTasks.removeValue(forKey: id)
            guard vfsTasks.isEmpty else { return [] }
            vfsQueueTail = nil
            let waiters = Array(flushWaiters.values)
            flushWaiters.removeAll()
            return waiters
        }
        for waiter in waitersToResume {
            waiter.resume()
        }
    }

    func addFlushWaiter(id: UUID, continuation: CheckedContinuation<Void, Never>) {
        let shouldResumeImmediately = lock.withLock { () -> Bool in
            if vfsTasks.isEmpty {
                return true
            }
            flushWaiters[id] = continuation
            return false
        }
        if shouldResumeImmediately {
            continuation.resume()
        }
    }

    func cancelAllVfsTasksAndResumeFlushWaiters() {
        let (tasks, waiters) = lock.withLock { () -> ([Task<Void, Never>], [CheckedContinuation<Void, Never>]) in
            vfsEpoch &+= 1
            vfsQueueTail = nil
            let currentTasks = Array(vfsTasks.values)
            vfsTasks.removeAll()
            let currentWaiters = Array(flushWaiters.values)
            flushWaiters.removeAll()
            return (currentTasks, currentWaiters)
        }
        for task in tasks {
            task.cancel()
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func cancelAll() {
        _ = nextHydrationGeneration()
        cancelAllStreamTasks()
        cancelAllToolTasks()
        cancelAllVfsTasksAndResumeFlushWaiters()
        resumeAllReadinessWaiters(with: false)
    }
}

private final class OmpWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: (any WKScriptMessageHandler)?

    init(delegate: any WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
#endif
