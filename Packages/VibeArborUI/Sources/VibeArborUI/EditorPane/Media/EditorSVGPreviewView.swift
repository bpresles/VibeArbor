import QuickLook
import SwiftUI
import UIKit
import VibeArborContracts
import WebKit

/// Sandboxed offline SVG previewer using `XMLParser` validation (with external entities disabled),
/// strict `Content-Security-Policy`, `data:image/svg+xml;base64,...` `<img>` embedding,
/// zoom controls, transparency checkerboard toggle, and Quick Look support.
public struct EditorSVGPreviewView: View {
    private enum SVGZoomMode: Equatable {
        case fit
        case scaled(CGFloat)

        var displayPercentage: String {
            switch self {
            case .fit: "Fit"
            case let .scaled(scale): "\(Int((scale * 100).rounded()))%"
            }
        }
    }

    private enum ValidationResult: Equatable {
        case valid(base64: String)
        case invalid(String)
    }

    private nonisolated static let maxSVGByteCount = 20 * 1024 * 1024

    private let svgContent: String
    private let filePath: String

    @Environment(\.colorScheme) private var colorScheme
    @State private var validationResult: ValidationResult?
    @State private var showCheckerboard: Bool = false
    @State private var zoomMode: SVGZoomMode = .fit
    @State private var quickLookURL: URL?

    public init(
        svgContent: String,
        filePath: String
    ) {
        self.svgContent = svgContent
        self.filePath = filePath
    }

    private var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    public var body: some View {
        VStack(spacing: 0) {
            previewBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            controlsBar
        }
        .background(Color(.systemBackground))
        .quickLookPreview($quickLookURL)
        .task(id: "\(filePath)|\(svgContent)") {
            await validateSVG()
        }
    }

    @ViewBuilder
    private var previewBody: some View {
        switch validationResult {
        case .none:
            ProgressView("Validating SVG…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .valid(base64):
            SandboxedSVGWebViewRepresentable(
                base64SVG: base64,
                zoomMode: zoomMode,
                showCheckerboard: showCheckerboard,
                colorScheme: colorScheme
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .invalid(reason):
            MediaUnsupportedFallbackCard(
                systemImage: "exclamationmark.triangle",
                title: "Invalid SVG Markup",
                message: reason,
                fileName: fileName,
                onOpenQuickLook: {
                    quickLookURL = URL(fileURLWithPath: filePath)
                }
            )
        }
    }

    private var controlsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                PaneIconButton(
                    systemImage: "minus.magnifyingglass",
                    size: 32,
                    accessibilityLabel: "Zoom Out",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.imageZoomOutButton,
                    help: "Zoom Out"
                ) {
                    stepZoom(multiplier: 0.8)
                }

                Button {
                    zoomMode = .fit
                } label: {
                    Text("Fit")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .frame(height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.imageZoomFitButton)
                .help("Fit SVG to Viewport")

                Button {
                    zoomMode = .scaled(1.0)
                } label: {
                    Text("100%")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .padding(.horizontal, 8)
                        .frame(height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.imageZoomActualButton)
                .help("Actual Size (100%)")

                PaneIconButton(
                    systemImage: "plus.magnifyingglass",
                    size: 32,
                    accessibilityLabel: "Zoom In",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.imageZoomInButton,
                    help: "Zoom In"
                ) {
                    stepZoom(multiplier: 1.25)
                }

                Text(zoomMode.displayPercentage)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()

                PaneIconButton(
                    systemImage: "checkerboard.rectangle",
                    variant: showCheckerboard ? .active : .standard,
                    size: 32,
                    isSelected: showCheckerboard,
                    accessibilityLabel: showCheckerboard ? "Hide Transparency Grid" : "Show Transparency Grid",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.imageCheckerboardToggle,
                    help: "Toggle Transparency Checkerboard"
                ) {
                    showCheckerboard.toggle()
                }

                PaneIconButton(
                    systemImage: "eye",
                    size: 32,
                    accessibilityLabel: "Quick Look",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.mediaQuickLookButton,
                    help: "Open in Quick Look"
                ) {
                    quickLookURL = URL(fileURLWithPath: filePath)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemBackground))
    }

    private func stepZoom(multiplier: CGFloat) {
        let current: CGFloat = switch zoomMode {
        case .fit: 1.0
        case let .scaled(scale): scale
        }
        let next = min(8.0, max(0.25, current * multiplier))
        zoomMode = .scaled(next)
    }

    private func validateSVG() async {
        let source = svgContent
        let isInitial = validationResult == nil
        if !isInitial {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
        }

        let work = Task.detached(priority: .userInitiated) {
            Self.validateAndEncodeSVG(source)
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled else { return }
        validationResult = result
    }

    private nonisolated static func validateAndEncodeSVG(_ content: String) -> ValidationResult {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid("This SVG file is empty.")
        }

        let data = Data(content.utf8)
        guard data.count <= maxSVGByteCount else {
            return .invalid("This SVG exceeds the 20 MB inline preview limit.")
        }

        let validator = SVGXMLValidatorDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = validator

        guard parser.parse(), validator.foundSVGRoot else {
            return .invalid("The SVG document could not be parsed as valid XML.")
        }

        return .valid(base64: data.base64EncodedString())
    }

    private final class SVGXMLValidatorDelegate: NSObject, XMLParserDelegate {
        private(set) var foundSVGRoot = false
        private var sawFirstElement = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard !sawFirstElement else { return }
            sawFirstElement = true
            let localName = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? ""
            if localName == "svg" {
                foundSVGRoot = true
            } else {
                parser.abortParsing()
            }
        }
    }

    // MARK: - Sandboxed Offline WKWebView

    private struct SandboxedSVGWebViewRepresentable: UIViewRepresentable {
        let base64SVG: String
        let zoomMode: SVGZoomMode
        let showCheckerboard: Bool
        let colorScheme: ColorScheme

        func makeCoordinator() -> Coordinator {
            Coordinator()
        }

        func makeUIView(context: Context) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.websiteDataStore = .nonPersistent()
            config.suppressesIncrementalRendering = true

            let webView = WKWebView(frame: .zero, configuration: config)
            webView.navigationDelegate = context.coordinator
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear
            webView.scrollView.minimumZoomScale = 0.25
            webView.scrollView.maximumZoomScale = 8.0
            loadCurrentHTML(into: webView, coordinator: context.coordinator)
            return webView
        }

        func updateUIView(_ webView: WKWebView, context: Context) {
            let signature = RenderSignature(
                base64SVG: base64SVG,
                zoomMode: zoomMode,
                showCheckerboard: showCheckerboard,
                colorScheme: colorScheme
            )
            guard context.coordinator.lastSignature != signature else { return }
            loadCurrentHTML(into: webView, coordinator: context.coordinator, signature: signature)
        }

        static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
            uiView.stopLoading()
            uiView.navigationDelegate = nil
            coordinator.isExpectingInitialLoad = false
            uiView.loadHTMLString("", baseURL: nil)
        }

        private func loadCurrentHTML(
            into webView: WKWebView,
            coordinator: Coordinator,
            signature: RenderSignature? = nil
        ) {
            let sig = signature ?? RenderSignature(
                base64SVG: base64SVG,
                zoomMode: zoomMode,
                showCheckerboard: showCheckerboard,
                colorScheme: colorScheme
            )
            coordinator.lastSignature = sig
            coordinator.isExpectingInitialLoad = true
            let html = Self.buildHTML(
                base64SVG: base64SVG,
                zoomMode: zoomMode,
                showCheckerboard: showCheckerboard,
                isDark: colorScheme == .dark
            )
            webView.loadHTMLString(html, baseURL: nil)
        }

        private static func buildHTML(
            base64SVG: String,
            zoomMode: SVGZoomMode,
            showCheckerboard: Bool,
            isDark: Bool
        ) -> String {
            let bgColor = isDark ? "#0d1117" : "#ffffff"
            let tileLight = isDark ? "#383838" : "#f0f0f0"
            let tileDark = isDark ? "#282828" : "#d6d6d6"
            let checkerboardCSS: String
            if showCheckerboard {
                checkerboardCSS = """
                background-color: \(tileLight);
                background-image:
                  linear-gradient(45deg, \(tileDark) 25%, transparent 25%),
                  linear-gradient(-45deg, \(tileDark) 25%, transparent 25%),
                  linear-gradient(45deg, transparent 75%, \(tileDark) 75%),
                  linear-gradient(-45deg, transparent 75%, \(tileDark) 75%);
                background-size: 16px 16px;
                background-position: 0 0, 0 8px, 8px -8px, -8px 0;
                """
            } else {
                checkerboardCSS = "background: transparent;"
            }

            let imageCSS: String
            let stageCSS: String
            switch zoomMode {
            case .fit:
                stageCSS = """
                width: 100vw;
                height: 100vh;
                display: flex;
                align-items: center;
                justify-content: center;
                padding: 16px;
                box-sizing: border-box;
                """
                imageCSS = """
                max-width: 100%;
                max-height: 100%;
                width: auto;
                height: auto;
                object-fit: contain;
                display: block;
                \(checkerboardCSS)
                """
            case let .scaled(scale):
                let formattedScale = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), scale)
                stageCSS = """
                min-width: 100vw;
                min-height: 100vh;
                display: flex;
                align-items: center;
                justify-content: center;
                padding: 16px;
                box-sizing: border-box;
                """
                imageCSS = """
                display: block;
                zoom: \(formattedScale);
                \(checkerboardCSS)
                """
            }

            return """
            <!doctype html>
            <html>
              <head>
                <meta charset="utf-8">
                <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=8.0, user-scalable=yes">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';">
                <style>
                  html, body {
                    margin: 0;
                    padding: 0;
                    background: \(bgColor);
                  }
                  .stage {
                    \(stageCSS)
                  }
                  img {
                    \(imageCSS)
                  }
                </style>
              </head>
              <body>
                <div class="stage">
                  <img src="data:image/svg+xml;base64,\(base64SVG)" alt="SVG Preview">
                </div>
              </body>
            </html>
            """
        }

        struct RenderSignature: Equatable {
            let base64SVG: String
            let zoomMode: SVGZoomMode
            let showCheckerboard: Bool
            let colorScheme: ColorScheme
        }

        @MainActor
        final class Coordinator: NSObject, WKNavigationDelegate {
            var lastSignature: RenderSignature?
            var isExpectingInitialLoad = false

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
            ) {
                let targetURL = navigationAction.request.url?.absoluteString
                if isExpectingInitialLoad,
                   navigationAction.navigationType == .other,
                   (targetURL == nil || targetURL == "about:blank")
                {
                    isExpectingInitialLoad = false
                    decisionHandler(.allow)
                } else {
                    decisionHandler(.cancel)
                }
            }
        }
    }
}
