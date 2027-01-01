#if os(iOS)
import CoreFoundation
import Foundation
import Observation
import OSLog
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
    @ObservationIgnored public let vcsSnapshotCache: OmpVcsSnapshotCache
    @ObservationIgnored public var mcpClient: OmpMCPClient? {
        didSet {
            lifecycleBox.setMCPClient(mcpClient)
            if let mcpClient {
                configureMCPClient(mcpClient)
            }
        }
    }
    @ObservationIgnored public var mcpPermissionChecker: (@Sendable (_ serverID: String, _ toolName: String, _ argumentsJSON: String) async -> Bool)?
    @ObservationIgnored public var vcsGitExecHandler: (@Sendable (_ worktreeRoot: String, _ argv: [String]) async -> (exitCode: Int32, stdout: String, stderr: String))?
    @ObservationIgnored public var agentsHandler: (@Sendable (_ action: String, _ payload: [String: Any]) async -> (ok: Bool, error: String?, data: Any?))?
    @ObservationIgnored public var openRouterKeyInfoFetcher: (@Sendable () async -> OpenRouterKeyInfoResult)?
    @ObservationIgnored public var statsDashboardLauncher: (@MainActor (_ requestedPort: Int?) async throws -> URL)?
    @ObservationIgnored public var onModelChanged: (@MainActor (_ providerID: String, _ modelID: String) -> Void)?
    @ObservationIgnored public var onPermissionResolved: (@MainActor (_ permissionID: String, _ decision: String) -> Void)?
    @ObservationIgnored public var providerResolver: (@MainActor (_ providerID: String) -> (LLMProviderConfig, String?)?)?
    @ObservationIgnored public var cloudConsentChecker: (@MainActor (_ provider: LLMProviderConfig) async -> Bool)?
    @ObservationIgnored public var toolExecutor: (@Sendable (_ toolName: String, _ argumentsJSON: String, _ toolCallID: String, _ worktreeRoot: String?) async -> (ok: Bool, title: String, outputSummary: String, diffPatch: String?, isError: Bool))?
    @ObservationIgnored public var workspaceFileListProvider: (@Sendable (_ worktreeRoot: String) async -> [String])?
    @ObservationIgnored public var currentWorktreeRootProvider: (@MainActor () -> String)? {
        didSet {
            if let resolved = currentWorktreeRootProvider?() {
                worktreeRootBox.updateCachedRoot(resolved)
            }
        }
    }
    @ObservationIgnored public var canMutateWorktreeProvider: (@MainActor () -> Bool)?
    @ObservationIgnored public var ompConfigProvider: (@MainActor () -> [String: Any]?)?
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
    @ObservationIgnored private var cachedOmpConfig: [String: Any]?
    @ObservationIgnored private var lastHydratedWorktreeRoot: String?
    @ObservationIgnored private var hasReceivedRuntimeReady = false
    @ObservationIgnored private var runtimeEpoch: UInt64 = 0

    private static let entryURL = URL(string: "vibearbor-omp://local/index.html")!
    private static let messageHandlerName = "vaOmp"
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "omp-host")

    public init(
        llmClient: UnifiedLLMClient = UnifiedLLMClient(),
        vfsBridge: OmpVfsBridge = OmpVfsBridge(),
        vcsSnapshotCache: OmpVcsSnapshotCache = OmpVcsSnapshotCache(),
        schemeHandler: OmpSchemeHandler? = nil
    ) {
        self.llmClient = llmClient
        self.vfsBridge = vfsBridge
        self.vcsSnapshotCache = vcsSnapshotCache
        let rootBox = self.worktreeRootBox
        let resolvedSchemeHandler = schemeHandler ?? OmpSchemeHandler(
            vfsBridge: vfsBridge,
            worktreeRootProvider: { rootBox.resolveOnMainActor() },
            vcsSnapshotProvider: {
                let currentRoot = rootBox.resolveThreadSafe()
                return vcsSnapshotCache.snapshotJSONData(for: currentRoot)
            }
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

    /// Canonicalizes `worktreeRoot` identically to `OmpVfsBridge.buildHydrationPayload`
    /// so `/private/var` vs `/var` aliases never split session directories.
    private func canonicalizeWorktreeRoot(_ worktreeRoot: String) -> String {
        vfsBridge.containment.canonicalizeAllowedWorktreeRoot(worktreeRoot)?.path ?? worktreeRoot
    }

    /// Starts the ANSI TUI surface inside `OmpAgentRuntime`.
    @discardableResult
    public func startTUI(
        columns: Int,
        rows: Int,
        dark: Bool,
        modelID: String,
        worktreeRoot: String,
        files: [String],
        approvalMode: OmpApprovalMode? = nil,
        isApprovalModeOverride: Bool = false
    ) async -> Bool {
        let canonicalWorktreeRoot = canonicalizeWorktreeRoot(worktreeRoot)
        worktreeRootBox.updateCachedRoot(canonicalWorktreeRoot)
        await lifecycleBox.waitForCurrentVfsQueue()
        if lastHydratedWorktreeRoot != canonicalWorktreeRoot {
            await rehydrateWorkspace(worktreeRoot: canonicalWorktreeRoot)
        }

        var args: [String: Any] = [
            "columns": columns,
            "rows": rows,
            "dark": dark,
            "modelId": modelID,
            "worktreeRoot": canonicalWorktreeRoot,
            "files": files,
        ]
        if let approvalMode {
            args["approvalMode"] = approvalMode.rawValue
            args["isApprovalModeOverride"] = isApprovalModeOverride
        }
        do {
            let result = try await webView.callAsyncJavaScript(
                """
                try {
                    if (!window.__vaOmp?.startTUI) {
                        return { ok: false, error: "window.__vaOmp.startTUI is unavailable" };
                    }
                    await window.__vaOmp.startTUI(args);
                    return { ok: true };
                } catch (err) {
                    const detail = err && typeof err === "object"
                        ? String(err.stack || err.message || err)
                        : String(err);
                    return { ok: false, error: detail };
                }
                """,
                arguments: ["args": args],
                in: nil,
                contentWorld: .page
            )
            if let dict = result as? [String: Any] {
                if dict["ok"] as? Bool == true {
                    return true
                }
                let detail = dict["error"] as? String ?? "Unknown JS error"
                lastError = detail
                Self.logger.error("startTUI JS error: \(detail, privacy: .private)")
                return false
            }
            lastError = "Unexpected startTUI return payload"
            Self.logger.error("startTUI returned unexpected payload")
            return false
        } catch {
            lastError = error.localizedDescription
            Self.logger.error("startTUI failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Stops the active ANSI TUI surface and flushes pending VFS writes.
    public func stopTUI() async {
        _ = try? await webView.callAsyncJavaScript(
            "return await window.__vaOmp?.stopTUI()",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        await flushVfsWrites()
    }

    /// Applies or clears a transient per-session approval mode override in `OmpAgentRuntime`.
    public func setApprovalModeOverride(_ mode: OmpApprovalMode?) async {
        let argValue: Any = mode.map { $0.rawValue as Any } ?? NSNull()
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.setApprovalModeOverride?.(mode)",
            arguments: ["mode": argValue],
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

    /// Reads the current composer draft text from the live `oh-my-pi` TUI.
    public func tuiDraftText() async -> String {
        let result = try? await webView.callAsyncJavaScript(
            "return window.__vaOmp?.getTUIDraft?.() ?? ''",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        return result as? String ?? ""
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

    /// Resolves a TUI-originated permission request in the JS runtime (`allowOnce`, `allowSession`, or `deny`).
    public func resolvePermission(permissionID: String, decision: String) async {
        _ = try? await webView.callAsyncJavaScript(
            "window.__vaOmp?.resolvePermission(permissionId, decision)",
            arguments: [
                "permissionId": permissionID,
                "decision": decision,
            ],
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
        let canonicalWorktreeRoot = canonicalizeWorktreeRoot(worktreeRoot)
        worktreeRootBox.updateCachedRoot(canonicalWorktreeRoot)
        let generation = lifecycleBox.nextHydrationGeneration()
        let capturedEpoch = runtimeEpoch
        let task = scheduleTrackedVfsTask { host in
            await host.pushHydrationPayload(worktreeRoot: canonicalWorktreeRoot, generation: generation)
            guard !Task.isCancelled,
                  host.hasReceivedRuntimeReady,
                  host.runtimeEpoch == capturedEpoch,
                  generation == host.lifecycleBox.currentHydrationGeneration(),
                  !host.isReady
            else {
                return
            }
            host.isReady = true
            host.lastError = nil
            host.lifecycleBox.resumeAllReadinessWaiters(with: true)
        }
        await task.value
    }

    /// Pushes sanitized LLM provider descriptors (without raw API keys) to the JS runtime.
    public func syncProviders(
        _ providers: [[String: Any]],
        selectedProviderID: String?,
        selectedModelID: String? = nil
    ) async {
        var payload: [String: Any] = [
            "type": "providers.sync",
            "providers": providers,
        ]
        payload["selectedProviderId"] = selectedProviderID.map { $0 as Any } ?? NSNull()
        payload["selectedModelId"] = selectedModelID.map { $0 as Any } ?? NSNull()
        await sendToJS(payload)
    }

    /// Pushes a refreshed VCS snapshot to the JS runtime.
    public func pushVcsSnapshot(_ snapshot: OmpVcsSnapshot) async {
        guard let snapshotObj = Self.encodeCodableToJSONObject(snapshot) else {
            return
        }
        await sendToJS([
            "type": "vcs.snapshot",
            "snapshot": snapshotObj,
        ])
    }

    /// Pushes an updated orchestrated agents snapshot to the JS runtime.
    public func pushAgentsChanged(_ snapshot: Any) async {
        await sendToJS([
            "type": "agents.changed",
            "snapshot": snapshot,
        ])
    }

    /// Pushes sanitized `oh-my-pi` configuration (`OmpConfigurationStore.buildJSConfigSyncPayload`) to the JS runtime.
    public func syncOmpConfiguration(_ config: [String: Any], reloadDiscovery: Bool = false) async {
        var payload = config
        let payloadReload = (payload["reloadDiscovery"] as? Bool) ?? false
        payload["reloadDiscovery"] = payloadReload || reloadDiscovery

        var cached = payload
        cached.removeValue(forKey: "type")
        if isReady {
            cached["reloadDiscovery"] = false
        }
        cachedOmpConfig = cached

        payload["type"] = "omp.configSync"
        await sendToJS(payload)
    }

    /// Queries `window.__vaOmp?.getEffectiveConfig?.() ?? null` for live inspection and tests.
    public func effectiveOmpConfig() async -> [String: Any]? {
        do {
            let result = try await webView.callAsyncJavaScript(
                "return window.__vaOmp?.getEffectiveConfig?.() ?? null",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            return result as? [String: Any]
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Flushes any microtask-coalesced JS VFS and `ompStore` writes, then suspends until all in-flight native write tasks complete (or are reset on termination).
    public func flushVfsWrites() async {
        if isReady {
            _ = try? await webView.callAsyncJavaScript(
                "return await window.__vaOmp?.flushVfsWrites()",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
        }
        await lifecycleBox.waitForCurrentVfsQueue()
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
        runtimeEpoch &+= 1
        hasReceivedRuntimeReady = false
        isReady = false
        lastHydratedWorktreeRoot = nil
        lastError = error.localizedDescription
        lifecycleBox.resumeAllReadinessWaiters(with: false)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        runtimeEpoch &+= 1
        hasReceivedRuntimeReady = false
        isReady = false
        lastHydratedWorktreeRoot = nil
        lastError = "OmpWebKitHost WebContent process terminated"
        _ = lifecycleBox.nextHydrationGeneration()
        lifecycleBox.cancelAllStreamTasks()
        lifecycleBox.cancelAllToolTasks()
        lifecycleBox.cancelAllBridgeTasks()
        lifecycleBox.cancelAllVfsTasksAndResumeFlushWaiters()
        lifecycleBox.resumeAllReadinessWaiters(with: false)
        if let client = mcpClient {
            Task {
                await client.cancelAll()
            }
        }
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
            hasReceivedRuntimeReady = true
            lastHydratedWorktreeRoot = nil
            let readyEpoch = runtimeEpoch
            let rawWorktreeRoot = currentWorktreeRootProvider?() ?? "/workspace"
            let canonicalWorktreeRoot = canonicalizeWorktreeRoot(rawWorktreeRoot)
            worktreeRootBox.updateCachedRoot(canonicalWorktreeRoot)
            let generation = lifecycleBox.nextHydrationGeneration()
            scheduleTrackedVfsTask { host in
                await host.pushHydrationPayload(worktreeRoot: canonicalWorktreeRoot, generation: generation)
                guard !Task.isCancelled,
                      host.hasReceivedRuntimeReady,
                      host.runtimeEpoch == readyEpoch,
                      generation == host.lifecycleBox.currentHydrationGeneration()
                else {
                    return
                }
                host.isReady = true
                host.lastError = nil
                host.lifecycleBox.resumeAllReadinessWaiters(with: true)
            }

        case "runtime.error":
            let kind = body["kind"] as? String ?? "error"
            let message = body["message"] as? String ?? "Unknown JS runtime error"
            lastError = "[\(kind)] \(message)"
            if !isReady {
                runtimeEpoch &+= 1
                hasReceivedRuntimeReady = false
                lifecycleBox.resumeAllReadinessWaiters(with: false)
            }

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

        case "permission.resolve":
            let permissionID = body["permissionId"] as? String ?? ""
            let decision = body["decision"] as? String ?? "deny"
            onPermissionResolved?(permissionID, decision)

        case "model.changed":
            let providerID = body["providerId"] as? String ?? ""
            let modelID = body["modelId"] as? String ?? ""
            onModelChanged?(providerID, modelID)

        case "mcp.resolve":
            handleMCPResolve(body)

        case "mcp.attach":
            handleMCPAttach(body)

        case "mcp.send":
            handleMCPSend(body)

        case "mcp.detach":
            handleMCPDetach(body)

        case "vcs.refresh":
            handleVcsRefresh(body)

        case "vcs.gitExec":
            handleVcsGitExec(body)

        case "agents.list", "agents.spawn", "agents.send", "agents.close", "agents.snapshot":
            let action = String(type.dropFirst("agents.".count))
            handleAgentsMessage(action: action, body: body)

        case "openrouter.keyInfo":
            handleOpenRouterKeyInfo(body)

        case "stats.launch":
            handleStatsLaunch(body)

        case "tui.prompt":
            // `omp-runtime.ts` already invokes `sendPrompt` directly on TUI submit.
            break

        default:
            break
        }
    }

    // MARK: - Private Bridge Helpers

    private func loadRuntime() {
        runtimeEpoch &+= 1
        hasReceivedRuntimeReady = false
        isReady = false
        lastHydratedWorktreeRoot = nil
        lastError = nil
        webView.load(URLRequest(url: Self.entryURL))
    }

    @discardableResult
    private func sendToJS(_ payload: [String: Any]) async -> Bool {
        do {
            _ = try await webView.callAsyncJavaScript(
                "window.__vaOmpReceive?.(payload)",
                arguments: ["payload": payload],
                in: nil,
                contentWorld: .page
            )
            return true
        } catch {
            if !Task.isCancelled {
                lastError = error.localizedDescription
            }
            return false
        }
    }

    private func pushHydrationPayload(worktreeRoot: String, generation: UInt64) async {
        let canonicalWorktreeRoot = canonicalizeWorktreeRoot(worktreeRoot)
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }
        let bridge = vfsBridge
        let kvLoader = ompKVLoader
        let vfsPayloadBox = await Task.detached(priority: .userInitiated) {
            OmpUncheckedSendableBox(await bridge.buildHydrationPayload(worktreeRoot: canonicalWorktreeRoot))
        }.value
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }
        let ompKV = await kvLoader?() ?? [:]
        guard !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() else {
            return
        }

        var hydratePayload: [String: Any] = [
            "type": "runtime.hydrate",
            "vfs": vfsPayloadBox.value,
            "ompKV": ompKV,
        ]
        if let ompConfig = ompConfigProvider?() ?? cachedOmpConfig {
            hydratePayload["ompConfig"] = ompConfig
        }

        let delivered = await sendToJS(hydratePayload)
        if delivered, !Task.isCancelled, generation == lifecycleBox.currentHydrationGeneration() {
            lastHydratedWorktreeRoot = canonicalWorktreeRoot
        }
    }

    internal func handleVfsMessage(_ body: [String: Any], explicitOp: String?) {
        var normalized = body
        if let explicitOp {
            normalized["op"] = explicitOp
        }
        let requestId = normalized["requestId"] as? String
        let worktreeRoot = canonicalizeWorktreeRoot(currentWorktreeRootProvider?() ?? "/workspace")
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
        let maxTokens: Int? = {
            guard let number = body["maxTokens"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite,
                  number.doubleValue >= 0,
                  number.doubleValue <= Double(Int.max)
            else {
                return nil
            }
            return number.intValue
        }()
        let temperature: Double? = {
            guard let number = body["temperature"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite
            else {
                return nil
            }
            return number.doubleValue
        }()
        let reasoningEffort = body["reasoning"] as? String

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
        let consentChecker = cloudConsentChecker

        let streamToken = UUID()
        lifecycleBox.cancelStreamTask(for: streamId)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.lifecycleBox.removeStreamTaskIfCurrent(for: streamId, token: streamToken)
            }

            if !provider.isLANEndpoint, let consentChecker {
                let consented = await consentChecker(provider)
                if Task.isCancelled {
                    await self.sendToJS([
                        "type": "llm.streamError",
                        "streamId": streamId,
                        "aborted": true,
                        "message": "Aborted",
                    ])
                    return
                }
                guard consented else {
                    await self.sendToJS([
                        "type": "llm.streamError",
                        "streamId": streamId,
                        "aborted": false,
                        "message": "Third-party AI data sharing consent is required for \(provider.displayName) before sending prompts or code.",
                    ])
                    return
                }
            }

            let clock = ContinuousClock()
            let startTime = clock.now
            var firstTokenTime: ContinuousClock.Instant?
            var latestUsage = LLMUsageSnapshot()

            do {
                let stream = client.streamChat(
                    provider: provider,
                    apiKey: apiKey,
                    model: resolvedModel,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    tools: tools,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    reasoningEffort: reasoningEffort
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
                        if firstTokenTime == nil {
                            firstTokenTime = clock.now
                        }
                        await self.sendToJS([
                            "type": "llm.streamDelta",
                            "streamId": streamId,
                            "delta": delta,
                        ])

                    case let .toolCall(call):
                        if firstTokenTime == nil {
                            firstTokenTime = clock.now
                        }
                        await self.sendToJS([
                            "type": "llm.streamToolCall",
                            "streamId": streamId,
                            "toolCallId": call.id,
                            "name": call.name,
                            "argumentsJSON": call.argumentsJSON,
                        ])

                    case let .usage(usage):
                        latestUsage = usage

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
                    let endTime = clock.now
                    let durationMs = Self.elapsedMilliseconds(from: startTime, to: endTime)
                    let ttftMs = firstTokenTime.map { Self.elapsedMilliseconds(from: startTime, to: $0) } ?? durationMs
                    await self.sendToJS([
                        "type": "llm.streamUsage",
                        "streamId": streamId,
                        "usage": [
                            "inputTokens": latestUsage.inputTokens,
                            "outputTokens": latestUsage.outputTokens,
                            "cacheReadTokens": latestUsage.cacheReadTokens,
                            "cacheWriteTokens": latestUsage.cacheWriteTokens,
                            "reasoningTokens": latestUsage.reasoningTokens,
                            "durationMs": latestUsage.durationMs ?? durationMs,
                            "ttftMs": latestUsage.ttftMs ?? ttftMs,
                        ],
                    ])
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

    // MARK: - MCP / VCS / Agents Bridge Handlers

    private func configureMCPClient(_ client: OmpMCPClient) {
        Task { @MainActor [weak self, weak client] in
            guard let self, let client else { return }
            await client.setCallbacks(
                permissionChecker: { [weak self] serverID, toolName, argumentsJSON in
                    let checker = await MainActor.run { self?.mcpPermissionChecker }
                    guard let checker else { return true }
                    return await checker(serverID, toolName, argumentsJSON)
                },
                onData: { [weak self] tunnelId, data in
                    await self?.emitMCPData(tunnelId: tunnelId, data: data)
                },
                onClose: { [weak self] tunnelId, reason in
                    await self?.emitMCPClose(tunnelId: tunnelId, reason: reason)
                }
            )
        }
    }

    private func emitMCPData(tunnelId: String, data: String) async {
        await sendToJS([
            "type": "mcp.data",
            "tunnelId": tunnelId,
            "data": data,
        ])
    }

    private func emitMCPClose(tunnelId: String, reason: String?) async {
        var payload: [String: Any] = [
            "type": "mcp.close",
            "tunnelId": tunnelId,
        ]
        if let reason {
            payload["reason"] = reason
        }
        await sendToJS(payload)
    }

    private func handleMCPResolve(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let serverId = body["serverId"] as? String ?? ""
        let specDict = body["spec"] as? [String: Any] ?? [:]
        let spec = Self.parseMCPSpec(from: specDict, serverId: serverId)
        let client = mcpClient

        scheduleBridgeTask { host in
            guard let client else {
                await host.sendToJS([
                    "type": "mcp.resolved",
                    "requestId": requestId,
                    "ok": false,
                    "error": "MCP client is not configured.",
                ])
                return
            }
            let outcome = await client.resolve(serverId: serverId, spec: spec)
            if Task.isCancelled { return }
            var reply: [String: Any] = [
                "type": "mcp.resolved",
                "requestId": requestId,
                "ok": outcome.ok,
            ]
            if let error = outcome.error { reply["error"] = error }
            if let transport = outcome.transport { reply["transport"] = transport }
            if let sessionId = outcome.sessionId { reply["sessionId"] = sessionId }
            await host.sendToJS(reply)
        }
    }

    private func handleMCPAttach(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let serverId = body["serverId"] as? String ?? ""
        let tunnelId = body["tunnelId"] as? String ?? ""
        let client = mcpClient

        scheduleBridgeTask { host in
            guard let client else {
                await host.sendToJS([
                    "type": "mcp.attached",
                    "requestId": requestId,
                    "tunnelId": tunnelId,
                    "ok": false,
                    "error": "MCP client is not configured.",
                ])
                return
            }
            let outcome = await client.attach(serverId: serverId, tunnelId: tunnelId)
            if Task.isCancelled { return }
            var reply: [String: Any] = [
                "type": "mcp.attached",
                "requestId": requestId,
                "tunnelId": tunnelId,
                "ok": outcome.ok,
            ]
            if let error = outcome.error { reply["error"] = error }
            await host.sendToJS(reply)
        }
    }

    private func handleMCPSend(_ body: [String: Any]) {
        guard let tunnelId = body["tunnelId"] as? String, !tunnelId.isEmpty,
              let data = body["data"] as? String
        else {
            return
        }
        let client = mcpClient
        scheduleBridgeTask { _ in
            guard let client else { return }
            _ = await client.send(tunnelId: tunnelId, data: data)
        }
    }

    private func handleMCPDetach(_ body: [String: Any]) {
        guard let tunnelId = body["tunnelId"] as? String, !tunnelId.isEmpty else {
            return
        }
        let client = mcpClient
        scheduleBridgeTask { _ in
            await client?.detach(tunnelId: tunnelId)
        }
    }

    private func handleVcsRefresh(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let rawRoot = (body["worktreeRoot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktreeRoot = (rawRoot?.isEmpty == false)
            ? rawRoot!
            : (currentWorktreeRootProvider?() ?? "/workspace")
        worktreeRootBox.updateCachedRoot(worktreeRoot)
        let cache = vcsSnapshotCache

        scheduleBridgeTask { host in
            let snapshot = await cache.refresh(worktreeRoot: worktreeRoot)
            if Task.isCancelled { return }
            let snapshotObj: Any = snapshot.flatMap(Self.encodeCodableToJSONObject) ?? NSNull()
            await host.sendToJS([
                "type": "vcs.snapshot",
                "requestId": requestId,
                "snapshot": snapshotObj,
            ])
        }
    }

    private func handleVcsGitExec(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let rawRoot = (body["worktreeRoot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktreeRoot = (rawRoot?.isEmpty == false)
            ? rawRoot!
            : (currentWorktreeRootProvider?() ?? "/workspace")
        let argv = body["argv"] as? [String] ?? []
        let handler = vcsGitExecHandler

        scheduleBridgeTask { host in
            guard let handler else {
                await host.sendToJS([
                    "type": "vcs.gitResult",
                    "requestId": requestId,
                    "exitCode": 1,
                    "stdout": "",
                    "stderr": "VCS git handler is not configured.",
                ])
                return
            }
            let result = await handler(worktreeRoot, argv)
            if Task.isCancelled { return }
            await host.sendToJS([
                "type": "vcs.gitResult",
                "requestId": requestId,
                "exitCode": Int(result.exitCode),
                "stdout": result.stdout,
                "stderr": result.stderr,
            ])
        }
    }

    private func handleAgentsMessage(action: String, body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let handler = agentsHandler
        let payloadBox = OmpUncheckedSendableBox(body)

        scheduleBridgeTask { host in
            guard let handler else {
                await host.sendToJS([
                    "type": "agents.result",
                    "requestId": requestId,
                    "ok": false,
                    "error": "Agents orchestration handler is not configured.",
                ])
                return
            }
            let resultBox = OmpUncheckedSendableBox(await handler(action, payloadBox.value))
            if Task.isCancelled { return }
            let result = resultBox.value
            var reply: [String: Any] = [
                "type": "agents.result",
                "requestId": requestId,
                "ok": result.ok,
            ]
            if let error = result.error {
                reply["error"] = error
            }
            if let data = result.data {
                reply["data"] = data
            }
            await host.sendToJS(reply)
        }
    }

    private func handleOpenRouterKeyInfo(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }
        let fetcher = openRouterKeyInfoFetcher

        scheduleBridgeTask { host in
            let res: OpenRouterKeyInfoResult
            if let fetcher {
                res = await fetcher()
            } else {
                res = OpenRouterKeyInfoResult(
                    ok: false,
                    status: 0,
                    sanitizedJSON: nil,
                    error: "no OpenRouter key"
                )
            }
            if Task.isCancelled { return }
            await host.sendToJS([
                "type": "openrouter.keyInfoResult",
                "requestId": requestId,
                "ok": res.ok,
                "status": res.status,
                "json": res.sanitizedJSON ?? NSNull(),
                "error": res.error ?? NSNull(),
            ])
        }
    }

    private func handleStatsLaunch(_ body: [String: Any]) {
        guard let requestId = body["requestId"] as? String, !requestId.isEmpty else {
            return
        }

        var requestedPort: Int?
        if let rawPort = body["port"], !(rawPort is NSNull) {
            if let num = rawPort as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                let value = num.intValue
                guard num.doubleValue == Double(value), (1...65535).contains(value) else {
                    scheduleBridgeTask { host in
                        await host.sendToJS([
                            "type": "stats.launchResult",
                            "requestId": requestId,
                            "ok": false,
                            "error": "Invalid port \(rawPort). Must be between 1 and 65535.",
                        ])
                    }
                    return
                }
                requestedPort = value
            } else {
                scheduleBridgeTask { host in
                    await host.sendToJS([
                        "type": "stats.launchResult",
                        "requestId": requestId,
                        "ok": false,
                        "error": "Invalid port value.",
                    ])
                }
                return
            }
        }

        let launcher = statsDashboardLauncher
        scheduleBridgeTask { host in
            guard let launcher else {
                await host.sendToJS([
                    "type": "stats.launchResult",
                    "requestId": requestId,
                    "ok": false,
                    "error": "OMP Stats dashboard launcher is unavailable.",
                ])
                return
            }
            do {
                let url = try await launcher(requestedPort)
                if Task.isCancelled { return }
                var reply: [String: Any] = [
                    "type": "stats.launchResult",
                    "requestId": requestId,
                    "ok": true,
                    "url": url.absoluteString,
                ]
                if let port = url.port {
                    reply["port"] = port
                }
                await host.sendToJS(reply)
            } catch {
                if Task.isCancelled { return }
                await host.sendToJS([
                    "type": "stats.launchResult",
                    "requestId": requestId,
                    "ok": false,
                    "error": error.localizedDescription,
                ])
            }
        }
    }

    private func scheduleBridgeTask(
        _ work: @escaping @MainActor @Sendable (OmpWebKitHost) async -> Void
    ) {
        let taskID = UUID()
        let box = lifecycleBox
        let task = Task { @MainActor [weak self] in
            defer {
                box.removeBridgeTask(id: taskID)
            }
            guard let self else { return }
            await work(self)
        }
        box.addBridgeTask(task, id: taskID)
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

    private static func elapsedMilliseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Int {
        let duration = start.duration(to: end)
        let secondsMs = Int(duration.components.seconds) * 1000
        let attoMs = Int(duration.components.attoseconds / 1_000_000_000_000_000)
        return max(0, secondsMs + attoMs)
    }

    private static func parseMCPSpec(from dict: [String: Any], serverId: String) -> MCPServerSpec {
        let transport = dict["transport"] as? String ?? ""
        let url = dict["url"] as? String
        let isLANEndpoint = (dict["isLANEndpoint"] as? Bool) ?? ((dict["isLANEndpoint"] as? NSNumber)?.boolValue ?? false)
        let allowPlaintextLAN = (dict["allowPlaintextLAN"] as? Bool) ?? ((dict["allowPlaintextLAN"] as? NSNumber)?.boolValue ?? false)

        var headers: [String: String]?
        if let rawHeaders = dict["headers"] as? [String: Any] {
            var parsed: [String: String] = [:]
            for (k, v) in rawHeaders {
                if let str = v as? String {
                    parsed[k] = str
                }
            }
            if !parsed.isEmpty {
                headers = parsed
            }
        }

        var tagMap: [String: String]?
        if let rawTags = dict["headerKeychainTags"] as? [String: Any] {
            var parsed: [String: String] = [:]
            for (k, v) in rawTags {
                if let str = v as? String {
                    parsed[k] = str
                }
            }
            if !parsed.isEmpty {
                tagMap = parsed
            }
        } else if let rawHeaderNames = dict["headerKeychainTags"] as? [String] {
            var parsed: [String: String] = [:]
            for headerName in rawHeaderNames where !headerName.isEmpty {
                parsed[headerName] = "\(OmpMCPClient.keychainTagPrefix)\(serverId).\(headerName)"
            }
            if !parsed.isEmpty {
                tagMap = parsed
            }
        }

        return MCPServerSpec(
            transport: transport,
            url: url,
            headers: headers,
            headerKeychainTags: tagMap,
            isLANEndpoint: isLANEndpoint,
            allowPlaintextLAN: allowPlaintextLAN
        )
    }

    private static func encodeCodableToJSONObject<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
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

private final class OmpWorktreeRootBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedRoot: String = "/workspace"
    @MainActor var resolve: @MainActor () -> String = { "/workspace" }

    @MainActor
    func resolveOnMainActor() -> String {
        let value = resolve()
        updateCachedRoot(value)
        return value
    }

    func updateCachedRoot(_ root: String) {
        let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            cachedRoot = trimmed
        }
    }

    func resolveThreadSafe() -> String {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                resolveOnMainActor()
            }
        }
        return lock.withLock { cachedRoot }
    }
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
    private var bridgeTasks: [UUID: Task<Void, Never>] = [:]
    private weak var mcpClient: OmpMCPClient?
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

    func setMCPClient(_ client: OmpMCPClient?) {
        lock.withLock {
            mcpClient = client
        }
    }

    func addBridgeTask(_ task: Task<Void, Never>, id: UUID) {
        lock.withLock {
            bridgeTasks[id] = task
        }
    }

    func removeBridgeTask(id: UUID) {
        _ = lock.withLock {
            bridgeTasks.removeValue(forKey: id)
        }
    }

    func cancelAllBridgeTasks() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            let current = Array(bridgeTasks.values)
            bridgeTasks.removeAll()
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

    func waitForCurrentVfsQueue() async {
        while true {
            let tail = lock.withLock { vfsQueueTail }
            guard let tail else { return }
            await tail.value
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
        cancelAllBridgeTasks()
        let client = lock.withLock { mcpClient }
        if let client {
            Task {
                await client.cancelAll()
            }
        }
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
