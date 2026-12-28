import Foundation
import SwiftUI
import WebKit

/// Structured JavaScript console or runtime exception message captured from `LoopbackWebView`.
struct ConsoleLogEntry: Identifiable, Sendable, Equatable {
    enum Level: String, Sendable {
        case log
        case warn
        case error
        case exception

        var badgeText: String {
            switch self {
            case .log: return "LOG"
            case .warn: return "WARN"
            case .error: return "ERR"
            case .exception: return "EXC"
            }
        }
    }

    let id: UUID
    let timestamp: Date
    let level: Level
    let message: String

    init(id: UUID = UUID(), timestamp: Date = Date(), level: Level, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}

/// Embedded `WKWebView` wired with a document-start console bridge (`vaConsole`) for loopback HMR inspection.
struct LoopbackWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    let onConsoleMessage: (ConsoleLogEntry) -> Void
    let onNavigationFinished: (URL?) -> Void
    let onNavigationError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onConsoleMessage: onConsoleMessage,
            onNavigationFinished: onNavigationFinished,
            onNavigationError: onNavigationError
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContentController = WKUserContentController()
        let script = WKUserScript(
            source: Self.consoleHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContentController.addUserScript(script)
        userContentController.add(WeakScriptMessageHandler(delegate: context.coordinator), name: Coordinator.handlerName)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        #if DEBUG
        webView.isInspectable = true
        #endif

        context.coordinator.lastLoadedURL = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onConsoleMessage = onConsoleMessage
        context.coordinator.onNavigationFinished = onNavigationFinished
        context.coordinator.onNavigationError = onNavigationError

        if context.coordinator.lastLoadedURL != url {
            context.coordinator.lastLoadedURL = url
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        } else if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.reloadFromOrigin()
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.handlerName)
        uiView.navigationDelegate = nil
    }

    private static let consoleHookScript = """
    (function() {
      if (window.__vaConsoleHookInstalled) { return; }
      window.__vaConsoleHookInstalled = true;

      function formatArg(arg) {
        if (typeof arg === 'string') { return arg; }
        if (arg instanceof Error) { return arg.stack || (arg.name + ': ' + arg.message); }
        try { return JSON.stringify(arg); } catch (_) { return String(arg); }
      }

      function emit(level, args) {
        try {
          var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vaConsole;
          if (!handler) { return; }
          var text = Array.prototype.slice.call(args).map(formatArg).join(' ');
          handler.postMessage({ level: level, message: text });
        } catch (_) {}
      }

      ['log', 'warn', 'error'].forEach(function(level) {
        var original = console[level];
        console[level] = function() {
          emit(level, arguments);
          if (typeof original === 'function') {
            return original.apply(console, arguments);
          }
        };
      });

      window.addEventListener('error', function(event) {
        var location = event.filename ? (' (' + event.filename + ':' + event.lineno + ':' + event.colno + ')') : '';
        emit('exception', [(event.message || 'Unhandled error') + location]);
      });

      window.addEventListener('unhandledrejection', function(event) {
        emit('exception', ['Unhandled rejection:', event.reason]);
      });
    })();
    """

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        static let handlerName = "vaConsole"

        var onConsoleMessage: (ConsoleLogEntry) -> Void
        var onNavigationFinished: (URL?) -> Void
        var onNavigationError: (String) -> Void
        var lastLoadedURL: URL?
        var lastReloadToken: Int = 0

        init(
            onConsoleMessage: @escaping (ConsoleLogEntry) -> Void,
            onNavigationFinished: @escaping (URL?) -> Void,
            onNavigationError: @escaping (String) -> Void
        ) {
            self.onConsoleMessage = onConsoleMessage
            self.onNavigationFinished = onNavigationFinished
            self.onNavigationError = onNavigationError
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == Self.handlerName else { return }

            if let payload = message.body as? [String: Any],
               let rawLevel = payload["level"] as? String,
               let text = payload["message"] as? String
            {
                let level = ConsoleLogEntry.Level(rawValue: rawLevel) ?? .log
                onConsoleMessage(ConsoleLogEntry(level: level, message: text))
            } else {
                onConsoleMessage(ConsoleLogEntry(level: .log, message: String(describing: message.body)))
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onNavigationFinished(webView.url)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onNavigationError(error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            onNavigationError(error.localizedDescription)
        }
    }
}

/// Prevents `WKUserContentController` from retaining the `Coordinator` strongly.
@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
