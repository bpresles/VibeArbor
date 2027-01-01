#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import VibeArborContracts
import WebKit

/// Headless 1x1 WebKit WASI Preview 1 host executing `.wasm` modules inside `com.apple.WebKit.WebContent`.
/// Extension-safe: does not reference `UIApplication.shared`.
@MainActor
public final class WASIHost: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private struct WireExecutionRequest: Encodable {
        let requestId: String
        let moduleName: String
        let wasmBase64: String
        let args: [String]
        let env: [String: String]
    }

    public let webView: WKWebView

    private var isRuntimeLoaded = false
    private var loadErrorMessage: String?
    private var readinessContinuations: [CheckedContinuation<Result<Void, Error>, Never>] = []
    private var pendingExecutions: [String: CheckedContinuation<WASIExecutionResult, Never>] = [:]
    private var timeoutTasks: [String: Task<Void, Never>] = [:]
    private let executionTimeoutSeconds: Duration
    private let contentControllerBox: UncheckedSendableBox<WKUserContentController>

    public init(executionTimeoutSeconds: Duration = .seconds(30)) {
        self.executionTimeoutSeconds = executionTimeoutSeconds
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let contentController = WKUserContentController()
        configuration.userContentController = contentController
        self.contentControllerBox = UncheckedSendableBox(contentController)

        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        self.webView = WKWebView(frame: frame, configuration: configuration)
        self.webView.isOpaque = false
        self.webView.alpha = 0.01
        self.webView.isUserInteractionEnabled = false

        super.init()

        let weakProxy = WeakScriptMessageHandler(delegate: self)
        contentController.add(weakProxy, name: "vaWASI")
        self.webView.navigationDelegate = self
        self.loadRuntimeHTML()
    }

    deinit {
        let box = contentControllerBox
        Task { @MainActor in
            box.value.removeScriptMessageHandler(forName: "vaWASI")
        }
    }

    /// Executes a base64-encoded WASI Preview 1 module inside the WebKit Wasm engine.
    public func runModule(_ request: WASIExecutionRequest) async -> WASIExecutionResult {
        if case let .failure(error) = await waitUntilLoaded() {
            return WASIExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "WebAssembly runtime failed to initialize: \(error.localizedDescription)",
                durationMs: 0
            )
        }

        let requestId = UUID().uuidString
        let wire = WireExecutionRequest(
            requestId: requestId,
            moduleName: request.moduleName,
            wasmBase64: request.wasmBase64,
            args: request.args,
            env: request.env
        )

        guard
            let jsonData = try? JSONEncoder().encode(wire),
            let jsonString = String(data: jsonData, encoding: .utf8),
            let escapedLiteral = Self.jsStringLiteral(jsonString)
        else {
            return WASIExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "WebAssembly runtime: failed to encode execution request JSON",
                durationMs: 0
            )
        }

        let timeout = executionTimeoutSeconds
        return await withCheckedContinuation { continuation in
            pendingExecutions[requestId] = continuation

            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                self.timeoutTasks.removeValue(forKey: requestId)
                if let pending = self.pendingExecutions.removeValue(forKey: requestId) {
                    pending.resume(
                        returning: WASIExecutionResult(
                            exitCode: 124,
                            stdout: "",
                            stderr: "WebAssembly runtime execution timed out",
                            durationMs: 0
                        )
                    )
                }
            }
            timeoutTasks[requestId] = timeoutTask

            let script = "void window.vibearborRunWASI(\(escapedLiteral));"
            webView.evaluateJavaScript(script) { [weak self] _, error in
                guard let error, let self else { return }
                self.timeoutTasks.removeValue(forKey: requestId)?.cancel()
                if let pending = self.pendingExecutions.removeValue(forKey: requestId) {
                    pending.resume(
                        returning: WASIExecutionResult(
                            exitCode: 1,
                            stdout: "",
                            stderr: "WebAssembly runtime evaluation failed: \(error.localizedDescription)",
                            durationMs: 0
                        )
                    )
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased()
        let isAboutBlank = scheme == "about" && url.absoluteString.lowercased() == "about:blank"
        let isLocalRuntime = scheme == "https"
            && url.host?.lowercased() == "vibearbor.local"
            && url.port == nil
            && url.user == nil
            && url.password == nil
        if isAboutBlank || isLocalRuntime {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isRuntimeLoaded = true
        loadErrorMessage = nil
        resumeReadinessWaiters(with: .success(()))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isRuntimeLoaded = false
        loadErrorMessage = error.localizedDescription
        resumeReadinessWaiters(with: .failure(error))
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isRuntimeLoaded = false
        loadErrorMessage = error.localizedDescription
        resumeReadinessWaiters(with: .failure(error))
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isRuntimeLoaded = false
        loadErrorMessage = "WebAssembly runtime process terminated"
        resumeReadinessWaiters(with: .failure(WASIHostRuntimeError.webContentTerminated))

        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()

        let inFlight = pendingExecutions
        pendingExecutions.removeAll()
        for (_, continuation) in inFlight {
            continuation.resume(
                returning: WASIExecutionResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "WebAssembly runtime process terminated",
                    durationMs: 0
                )
            )
        }

        loadRuntimeHTML()
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard
            message.name == "vaWASI",
            let body = message.body as? [String: Any],
            let requestId = body["requestId"] as? String
        else {
            return
        }

        timeoutTasks.removeValue(forKey: requestId)?.cancel()
        guard let continuation = pendingExecutions.removeValue(forKey: requestId) else {
            return
        }

        let exitCode = (body["exitCode"] as? NSNumber)?.int32Value ?? 1
        let stdout = body["stdout"] as? String ?? ""
        let stderr = body["stderr"] as? String ?? ""
        let durationMs = (body["durationMs"] as? NSNumber)?.doubleValue ?? 0

        continuation.resume(
            returning: WASIExecutionResult(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                durationMs: durationMs
            )
        )
    }

    private func loadRuntimeHTML() {
        loadErrorMessage = nil
        webView.loadHTMLString(WASIHostConstants.runtimeHTML, baseURL: URL(string: "https://vibearbor.local/"))
    }

    private func waitUntilLoaded() async -> Result<Void, Error> {
        if isRuntimeLoaded { return .success(()) }
        if let loadErrorMessage {
            return .failure(WASIHostRuntimeError.navigationFailed(loadErrorMessage))
        }
        return await withCheckedContinuation { continuation in
            readinessContinuations.append(continuation)
        }
    }

    private func resumeReadinessWaiters(with result: Result<Void, Error>) {
        let waiters = readinessContinuations
        readinessContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    private static func jsStringLiteral(_ raw: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [raw]) else { return nil }
        guard let arrayStr = String(data: data, encoding: .utf8), arrayStr.count >= 2 else { return nil }
        // Strip surrounding `[` and `]` to yield a valid JS string literal.
        return String(arrayStr.dropFirst().dropLast())
    }
}

/// Invisible 1x1 SwiftUI wrapper keeping `WASIHost.webView` alive in the iPadOS view hierarchy.
public struct WASIHostView: UIViewRepresentable {
    private let host: WASIHost

    public init(host: WASIHost) {
        self.host = host
    }

    public func makeUIView(context: Context) -> WKWebView {
        host.webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private enum WASIHostRuntimeError: Error, LocalizedError {
    case navigationFailed(String)
    case webContentTerminated

    var errorDescription: String? {
        switch self {
        case let .navigationFailed(message):
            return message
        case .webContentTerminated:
            return "WebContent process terminated"
        }
    }
}

private final class UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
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
