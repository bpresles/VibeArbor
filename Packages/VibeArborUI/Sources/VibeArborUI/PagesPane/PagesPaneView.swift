import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Displays locally published HTML/JS pages strictly sandboxed to `<pagesRoot>/<slug>/` via `loadFileURL`.
public struct PagesPaneView: View {
    @Environment(\.openURL) private var openURL

    private let pageStore: LocalPageStore
    private let workspaceID: UUID?
    private let allowExternalHTTPLinks: Bool
    public let isReadOnly: Bool

    @State private var pages: [LocalPageRecord] = []
    @State private var selectedSlug: String?
    @State private var resolvedTarget: (entryURL: URL, directoryURL: URL)?
    @State private var reloadToken: Int = 0
    @State private var errorMessage: String?

    @State private var isShowingNewPageSheet: Bool = false
    @State private var draftSlug: String = ""
    @State private var draftTitle: String = ""
    @State private var draftHTML: String = PagesPaneView.defaultReportHTML

    public init(
        pageStore: LocalPageStore = LocalPageStore(),
        workspaceID: UUID? = nil,
        initialSlug: String? = nil,
        allowExternalHTTPLinks: Bool = false,
        isReadOnly: Bool = false
    ) {
        self.pageStore = pageStore
        self.workspaceID = workspaceID
        self.allowExternalHTTPLinks = allowExternalHTTPLinks
        self.isReadOnly = isReadOnly
        self._selectedSlug = State(initialValue: initialSlug)
    }

    public var body: some View {
        VStack(spacing: 0) {
            pagesToolbar
            if let errorMessage {
                errorBanner(errorMessage)
            }
            Divider()
            HStack(spacing: 0) {
                pagesSidebar
                    .frame(width: 220)
                Divider()
                pageContentArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Self.primaryBackground)
        .onAppear {
            refreshPages()
        }
        .sheet(isPresented: $isShowingNewPageSheet) {
            newPageSheet
        }
    }

    // MARK: - Chrome & Sidebar

    private var pagesToolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.richtext")
                .foregroundStyle(.secondary)
            Text("Local Pages")
                .font(.subheadline.weight(.semibold))

            if let selectedSlug {
                Text(selectedSlug)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Self.tertiaryBackground, in: Capsule())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isReadOnly {
                Label("Read & Export Only", systemImage: "lock.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                    .foregroundStyle(.orange)
                    .help("Read & Export Only — unlock VibeArbor Pro to publish pages.")
            }

            Button {
                refreshPages()
                reloadToken &+= 1
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                guard !isReadOnly else { return }
                let timestamp = Int(Date().timeIntervalSince1970)
                draftSlug = "report-\(timestamp)"
                draftTitle = "Workspace Report"
                draftHTML = Self.defaultReportHTML
                isShowingNewPageSheet = true
            } label: {
                Label("New Page", systemImage: isReadOnly ? "lock.fill" : "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isReadOnly)
            .help(
                isReadOnly
                    ? "Read & Export Only — unlock VibeArbor Pro to publish pages."
                    : "Publish a new local HTML page"
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Self.secondaryBackground)
    }

    private var pagesSidebar: some View {
        List(selection: $selectedSlug) {
            Section("Published Pages (\(pages.count))") {
                if pages.isEmpty {
                    Text("No local pages published yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(pages) { page in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(page.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(page.slug)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .tag(page.slug)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: selectedSlug) { _, newValue in
            loadSelectedPage(slug: newValue)
        }
    }

    @ViewBuilder
    private var pageContentArea: some View {
        if let resolvedTarget {
            SandboxedPageWebView(
                entryURL: resolvedTarget.entryURL,
                allowedDirectoryURL: resolvedTarget.directoryURL,
                reloadToken: reloadToken,
                allowExternalHTTPLinks: allowExternalHTTPLinks,
                onOpenExternalURL: { url in
                    openURL(url)
                },
                onNavigationBlocked: { message in
                    errorMessage = message
                }
            )
        } else {
            ContentUnavailableView(
                "No Local Page Selected",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Select a published report from the sidebar or create a new local page.")
            )
        }
    }

    private var newPageSheet: some View {
        NavigationStack {
            Form {
                Section("Metadata") {
                    TextField("Slug (a-z, 0-9, -, _)", text: $draftSlug)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    TextField("Title", text: $draftTitle)
                }
                Section("HTML Content") {
                    TextEditor(text: $draftHTML)
                        .font(.caption.monospaced())
                        .frame(minHeight: 180)
                }
            }
            .navigationTitle("Publish Local Page")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isShowingNewPageSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Publish") {
                        publishDraftPage()
                    }
                    .disabled(isReadOnly || draftSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 380)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(2)
            Spacer()
            Button {
                errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.red.opacity(0.1))
    }

    // MARK: - Store Actions

    private func refreshPages() {
        pages = pageStore.listPages()
        if let selectedSlug, pages.contains(where: { $0.slug == selectedSlug }) {
            loadSelectedPage(slug: selectedSlug)
        } else if let first = pages.first {
            selectedSlug = first.slug
            loadSelectedPage(slug: first.slug)
        } else {
            resolvedTarget = nil
        }
    }

    private func loadSelectedPage(slug: String?) {
        guard let slug else {
            resolvedTarget = nil
            return
        }
        do {
            resolvedTarget = try pageStore.resolveSafeEntryURL(for: slug)
            errorMessage = nil
        } catch {
            resolvedTarget = nil
            errorMessage = error.localizedDescription
        }
    }

    private func publishDraftPage() {
        guard !isReadOnly else {
            errorMessage = "Read & Export Only — unlock VibeArbor Pro to publish pages."
            return
        }
        do {
            let record = try pageStore.publish(
                slug: draftSlug,
                title: draftTitle,
                htmlContent: draftHTML,
                workspaceID: workspaceID
            )
            isShowingNewPageSheet = false
            pages = pageStore.listPages()
            selectedSlug = record.slug
            loadSelectedPage(slug: record.slug)
            reloadToken &+= 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let defaultReportHTML = """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1" />
      <title>Workspace Report</title>
      <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 2rem; line-height: 1.5; }
        code { background: #f2f2f7; padding: 0.15rem 0.35rem; border-radius: 4px; }
      </style>
    </head>
    <body>
      <h1>VibeArbor Local Report</h1>
      <p>Sandboxed local HTML report served inside its single page directory.</p>
    </body>
    </html>
    """

    private static var primaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.clear
        #endif
    }

    private static var secondaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.clear
        #endif
    }

    private static var tertiaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .tertiarySystemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .underPageBackgroundColor)
        #else
        Color.clear
        #endif
    }
}

// MARK: - Sandboxed File WKWebView Representable

#if os(iOS)
private struct SandboxedPageWebView: UIViewRepresentable {
    let entryURL: URL
    let allowedDirectoryURL: URL
    let reloadToken: Int
    let allowExternalHTTPLinks: Bool
    let onOpenExternalURL: @MainActor (URL) -> Void
    let onNavigationBlocked: @MainActor (String) -> Void

    func makeCoordinator() -> SandboxedPageCoordinator {
        SandboxedPageCoordinator(
            allowedDirectoryURL: allowedDirectoryURL,
            allowExternalHTTPLinks: allowExternalHTTPLinks,
            onOpenExternalURL: onOpenExternalURL,
            onNavigationBlocked: onNavigationBlocked
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = context.coordinator.makeWebView()
        context.coordinator.lastEntryURL = entryURL
        context.coordinator.lastReloadToken = reloadToken
        webView.loadFileURL(entryURL, allowingReadAccessTo: allowedDirectoryURL)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.allowedDirectoryURL = allowedDirectoryURL
        context.coordinator.allowExternalHTTPLinks = allowExternalHTTPLinks
        context.coordinator.onOpenExternalURL = onOpenExternalURL
        context.coordinator.onNavigationBlocked = onNavigationBlocked

        if context.coordinator.lastEntryURL != entryURL || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastEntryURL = entryURL
            context.coordinator.lastReloadToken = reloadToken
            webView.loadFileURL(entryURL, allowingReadAccessTo: allowedDirectoryURL)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: SandboxedPageCoordinator) {
        coordinator.teardown(webView: uiView)
    }
}
#elseif os(macOS)
private struct SandboxedPageWebView: NSViewRepresentable {
    let entryURL: URL
    let allowedDirectoryURL: URL
    let reloadToken: Int
    let allowExternalHTTPLinks: Bool
    let onOpenExternalURL: @MainActor (URL) -> Void
    let onNavigationBlocked: @MainActor (String) -> Void

    func makeCoordinator() -> SandboxedPageCoordinator {
        SandboxedPageCoordinator(
            allowedDirectoryURL: allowedDirectoryURL,
            allowExternalHTTPLinks: allowExternalHTTPLinks,
            onOpenExternalURL: onOpenExternalURL,
            onNavigationBlocked: onNavigationBlocked
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = context.coordinator.makeWebView()
        context.coordinator.lastEntryURL = entryURL
        context.coordinator.lastReloadToken = reloadToken
        webView.loadFileURL(entryURL, allowingReadAccessTo: allowedDirectoryURL)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.allowedDirectoryURL = allowedDirectoryURL
        context.coordinator.allowExternalHTTPLinks = allowExternalHTTPLinks
        context.coordinator.onOpenExternalURL = onOpenExternalURL
        context.coordinator.onNavigationBlocked = onNavigationBlocked

        if context.coordinator.lastEntryURL != entryURL || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastEntryURL = entryURL
            context.coordinator.lastReloadToken = reloadToken
            webView.loadFileURL(entryURL, allowingReadAccessTo: allowedDirectoryURL)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: SandboxedPageCoordinator) {
        coordinator.teardown(webView: nsView)
    }
}
#endif

@MainActor
private final class SandboxedPageCoordinator: NSObject, WKNavigationDelegate {
    var allowedDirectoryURL: URL
    var allowExternalHTTPLinks: Bool
    var onOpenExternalURL: @MainActor (URL) -> Void
    var onNavigationBlocked: @MainActor (String) -> Void
    var lastEntryURL: URL?
    var lastReloadToken: Int = 0

    init(
        allowedDirectoryURL: URL,
        allowExternalHTTPLinks: Bool,
        onOpenExternalURL: @escaping @MainActor (URL) -> Void,
        onNavigationBlocked: @escaping @MainActor (String) -> Void
    ) {
        self.allowedDirectoryURL = allowedDirectoryURL
        self.allowExternalHTTPLinks = allowExternalHTTPLinks
        self.onOpenExternalURL = onOpenExternalURL
        self.onNavigationBlocked = onNavigationBlocked
    }

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        return webView
    }

    func teardown(webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "file" {
            let canonicalTarget = url.resolvingSymlinksInPath().standardizedFileURL
            let canonicalAllowed = allowedDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
            let allowedPrefix = canonicalAllowed.path.hasSuffix("/")
                ? canonicalAllowed.path
                : canonicalAllowed.path + "/"

            if canonicalTarget.path == canonicalAllowed.path || canonicalTarget.path.hasPrefix(allowedPrefix) {
                decisionHandler(.allow)
            } else {
                onNavigationBlocked("Blocked file navigation outside page sandbox: \(url.lastPathComponent)")
                decisionHandler(.cancel)
            }
            return
        }

        if scheme == "http" || scheme == "https" {
            if allowExternalHTTPLinks && navigationAction.navigationType == .linkActivated {
                onOpenExternalURL(url)
            } else {
                onNavigationBlocked("Blocked external \(scheme) navigation inside sandboxed page: \(url.absoluteString)")
            }
            decisionHandler(.cancel)
            return
        }

        onNavigationBlocked("Blocked disallowed scheme '\(scheme)' inside sandboxed page.")
        decisionHandler(.cancel)
    }
}
