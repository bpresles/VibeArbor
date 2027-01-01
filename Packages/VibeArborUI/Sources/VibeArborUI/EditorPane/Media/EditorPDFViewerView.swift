import PDFKit
import SwiftUI
import UIKit
import VibeArborContracts

/// Native `PDFKit.PDFView` viewer with continuous vertical scrolling, page counter badge,
/// zoom controls, clean load failure fallback, and deterministic observer teardown.
public struct EditorPDFViewerView: View {
    private enum PDFZoomActionKind {
        case zoomIn
        case zoomOut
        case fit
    }

    private struct PDFZoomRequest: Equatable {
        let id = UUID()
        let kind: PDFZoomActionKind
    }

    private enum LoadState {
        case loading
        case loaded(PDFDocument)
        case failed(String)
    }

    private nonisolated static let maxPDFByteCount: Int64 = 150 * 1024 * 1024

    private let filePath: String
    private let fileRevision: Int
    private let onMetadataChanged: (String?) -> Void
    private let onOpenQuickLook: (() -> Void)?

    @State private var loadState: LoadState = .loading
    @State private var currentPageIndex: Int = 1
    @State private var pageCount: Int = 0
    @State private var zoomRequest: PDFZoomRequest?

    public init(
        filePath: String,
        fileRevision: Int = 0,
        onMetadataChanged: @escaping (String?) -> Void = { _ in },
        onOpenQuickLook: (() -> Void)? = nil
    ) {
        self.filePath = filePath
        self.fileRevision = fileRevision
        self.onMetadataChanged = onMetadataChanged
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    public var body: some View {
        VStack(spacing: 0) {
            contentView
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if case .loaded = loadState {
                Divider()
                controlsBar
            }
        }
        .background(Color(.systemBackground))
        .task(id: "\(filePath)|\(fileRevision)") {
            await loadPDF()
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch loadState {
        case .loading:
            ProgressView("Loading PDF…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .loaded(document):
            NativePDFViewRepresentable(
                document: document,
                zoomRequest: $zoomRequest,
                onCurrentPageChanged: { pageNumber in
                    currentPageIndex = pageNumber
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .failed(reason):
            MediaUnsupportedFallbackCard(
                systemImage: "doc.text.magnifyingglass",
                title: "PDF Preview Unavailable",
                message: reason,
                fileName: fileName,
                onOpenQuickLook: onOpenQuickLook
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
                    zoomRequest = PDFZoomRequest(kind: .zoomOut)
                }

                Button {
                    zoomRequest = PDFZoomRequest(kind: .fit)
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
                .help("Fit PDF Page to Viewport")

                PaneIconButton(
                    systemImage: "plus.magnifyingglass",
                    size: 32,
                    accessibilityLabel: "Zoom In",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.imageZoomInButton,
                    help: "Zoom In"
                ) {
                    zoomRequest = PDFZoomRequest(kind: .zoomIn)
                }

                Text("\(currentPageIndex) / \(pageCount)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(.tertiarySystemFill))
                    )
                    .fixedSize()
                    .accessibilityIdentifier(VibeArborAccessibilityID.Editor.pdfPageCounter)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemBackground))
    }

    private func loadPDF() async {
        loadState = .loading
        currentPageIndex = 1
        pageCount = 0
        let targetPath = filePath

        let readWork = Task.detached(priority: .userInitiated) { () -> Result<Data, PDFReadFailure> in
            let fm = FileManager.default
            guard fm.fileExists(atPath: targetPath) else {
                return .failure(PDFReadFailure(message: "This PDF file could not be found on disk.", detail: nil))
            }
            if let attrs = try? fm.attributesOfItem(atPath: targetPath),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size > Self.maxPDFByteCount
            {
                return .failure(PDFReadFailure(
                    message: "This PDF exceeds the 150 MB inline preview limit. Use Quick Look to inspect it.",
                    detail: "> 150 MB"
                ))
            }
            let url = URL(fileURLWithPath: targetPath)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
                return .failure(PDFReadFailure(message: "Unable to read this PDF document.", detail: nil))
            }
            return .success(data)
        }

        let outcome = await withTaskCancellationHandler {
            await readWork.value
        } onCancel: {
            readWork.cancel()
        }

        guard !Task.isCancelled else { return }

        switch outcome {
        case let .success(data):
            guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
                loadState = .failed("This PDF document appears to be corrupted or empty.")
                onMetadataChanged(nil)
                return
            }
            pageCount = doc.pageCount
            currentPageIndex = 1
            loadState = .loaded(doc)
            let suffix = doc.pageCount == 1 ? "page" : "pages"
            onMetadataChanged("\(doc.pageCount) \(suffix)")

        case let .failure(error):
            loadState = .failed(error.message)
            onMetadataChanged(error.detail)
        }
    }

    private struct PDFReadFailure: Error {
        let message: String
        let detail: String?
    }

    // MARK: - PDFKit Representable

    private struct NativePDFViewRepresentable: UIViewRepresentable {
        let document: PDFDocument
        @Binding var zoomRequest: PDFZoomRequest?
        let onCurrentPageChanged: @MainActor (Int) -> Void

        func makeCoordinator() -> Coordinator {
            Coordinator(parent: self)
        }

        func makeUIView(context: Context) -> PDFView {
            let pdfView = PDFView()
            pdfView.autoScales = true
            pdfView.displayMode = .singlePageContinuous
            pdfView.displayDirection = .vertical
            pdfView.displaysPageBreaks = true
            pdfView.backgroundColor = .systemBackground
            pdfView.document = document
            context.coordinator.lastDocument = document
            context.coordinator.attachObserver(to: pdfView)
            return pdfView
        }

        func updateUIView(_ pdfView: PDFView, context: Context) {
            context.coordinator.parent = self
            if context.coordinator.lastDocument !== document {
                context.coordinator.lastDocument = document
                pdfView.document = document
                pdfView.autoScales = true
            }

            if let req = zoomRequest, context.coordinator.lastHandledZoomID != req.id {
                let handledID = req.id
                context.coordinator.lastHandledZoomID = handledID
                switch req.kind {
                case .zoomIn:
                    pdfView.autoScales = false
                    pdfView.zoomIn(nil)
                case .zoomOut:
                    pdfView.autoScales = false
                    pdfView.zoomOut(nil)
                case .fit:
                    pdfView.autoScales = true
                    let fitFactor = pdfView.scaleFactorForSizeToFit
                    if fitFactor > 0 {
                        pdfView.scaleFactor = fitFactor
                    }
                }
                Task { @MainActor in
                    if zoomRequest?.id == handledID {
                        zoomRequest = nil
                    }
                }
            }
        }

        static func dismantleUIView(_ uiView: PDFView, coordinator: Coordinator) {
            coordinator.detachObserver()
            uiView.document = nil
        }

        @MainActor
        final class Coordinator: NSObject {
            var parent: NativePDFViewRepresentable
            weak var lastDocument: PDFDocument?
            var lastHandledZoomID: UUID?
            private var pageObserver: NSObjectProtocol?

            init(parent: NativePDFViewRepresentable) {
                self.parent = parent
            }

            func attachObserver(to pdfView: PDFView) {
                detachObserver()
                pageObserver = NotificationCenter.default.addObserver(
                    forName: .PDFViewPageChanged,
                    object: pdfView,
                    queue: .main
                ) { [weak self, weak pdfView] _ in
                    Task { @MainActor [weak self, weak pdfView] in
                        guard let self,
                              let pdfView,
                              let document = pdfView.document,
                              let currentPage = pdfView.currentPage
                        else {
                            return
                        }
                        let zeroBased = document.index(for: currentPage)
                        if zeroBased != NSNotFound {
                            self.parent.onCurrentPageChanged(zeroBased + 1)
                        }
                    }
                }
            }

            func detachObserver() {
                if let pageObserver {
                    NotificationCenter.default.removeObserver(pageObserver)
                    self.pageObserver = nil
                }
            }
        }
    }
}
