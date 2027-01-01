import ImageIO
import SwiftUI
import UIKit
import VibeArborContracts
import VibeArborCore

/// Native `ImageIO` + `UIScrollView` image viewer supporting pinch/button zoom,
/// double-tap Fit/100% toggle, EXIF rotation, animated GIF/WebP/APNG playback,
/// largest-frame `.ico` selection, and a transparency checkerboard backdrop.
public struct EditorImageViewerView: View {
    private enum ZoomActionKind {
        case zoomIn
        case zoomOut
        case fit
        case actualSize
    }

    private struct ZoomActionRequest: Equatable {
        let id = UUID()
        let kind: ZoomActionKind
    }

    private enum LoadState {
        case loading
        case loaded(DecodedImagePayload)
        case failed(String)
    }

    private nonisolated static let maxFileSizeBytes: Int64 = 100 * 1024 * 1024
    private nonisolated static let maxAnimatedRGBABudgetBytes: Int64 = 48 * 1024 * 1024
    private nonisolated static let maxAnimatedFrameCount = 120
    private nonisolated static let maxStaticPixelSize = 4096

    private let filePath: String
    private let fileRevision: Int
    private let onMetadataChanged: (String?) -> Void
    private let onOpenQuickLook: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var loadState: LoadState = .loading
    @State private var showCheckerboard: Bool = false
    @State private var currentZoomScale: CGFloat = 1.0
    @State private var zoomRequest: ZoomActionRequest?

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
            await loadImage()
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch loadState {
        case .loading:
            ProgressView("Loading image…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .loaded(payload):
            ZoomableImageScrollRepresentable(
                image: payload.image,
                showCheckerboard: showCheckerboard,
                colorScheme: colorScheme,
                zoomRequest: $zoomRequest,
                onZoomScaleChanged: { scale in
                    currentZoomScale = scale
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .failed(reason):
            MediaUnsupportedFallbackCard(
                systemImage: "photo.badge.exclamationmark",
                title: "Image Preview Unavailable",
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
                    zoomRequest = ZoomActionRequest(kind: .zoomOut)
                }

                Button {
                    zoomRequest = ZoomActionRequest(kind: .fit)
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
                .help("Fit Image to Viewport")

                Button {
                    zoomRequest = ZoomActionRequest(kind: .actualSize)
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
                .help("Actual Pixel Size (100%)")

                PaneIconButton(
                    systemImage: "plus.magnifyingglass",
                    size: 32,
                    accessibilityLabel: "Zoom In",
                    accessibilityIdentifier: VibeArborAccessibilityID.Editor.imageZoomInButton,
                    help: "Zoom In"
                ) {
                    zoomRequest = ZoomActionRequest(kind: .zoomIn)
                }

                Text("\(Int((currentZoomScale * 100).rounded()))%")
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
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemBackground))
    }

    private func loadImage() async {
        loadState = .loading
        let targetPath = filePath
        let work = Task.detached(priority: .userInitiated) {
            Self.decodeImage(atPath: targetPath)
        }
        let outcome = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(payload):
            loadState = .loaded(payload)
            onMetadataChanged(payload.metadataDetail)
        case let .failure(error):
            loadState = .failed(error.message)
            onMetadataChanged(error.metadataDetail)
        }
    }

    // MARK: - Off-Main-Actor ImageIO Decoding

    private struct DecodedImagePayload: @unchecked Sendable {
        let image: UIImage
        let metadataDetail: String
    }

    private struct ImageDecodeFailure: Error {
        let message: String
        let metadataDetail: String?
    }

    private nonisolated static func decodeImage(atPath path: String) -> Result<DecodedImagePayload, ImageDecodeFailure> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return .failure(ImageDecodeFailure(message: "This file could not be found on disk.", metadataDetail: nil))
        }

        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > maxFileSizeBytes
        {
            return .failure(
                ImageDecodeFailure(
                    message: "This image exceeds the 100 MB inline preview limit. Use Quick Look to inspect it.",
                    metadataDetail: "> 100 MB"
                )
            )
        }

        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return .failure(ImageDecodeFailure(message: "Unable to decode this image format.", metadataDetail: nil))
        }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            return .failure(ImageDecodeFailure(message: "This image file contains no readable frames.", metadataDetail: nil))
        }

        let ext = url.pathExtension.lowercased()
        let isICO = ext == "ico"

        if isICO {
            let bestIndex = largestFrameIndex(in: source, frameCount: frameCount)
            let dims = orientedDimensions(in: source, at: bestIndex)
            guard let cgImage = decodeStaticThumbnail(from: source, index: bestIndex, maxPixelSize: maxStaticPixelSize) else {
                return .failure(ImageDecodeFailure(message: "Unable to render this icon image.", metadataDetail: nil))
            }
            let image = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
            let detail = formatDimensions(width: dims?.width ?? cgImage.width, height: dims?.height ?? cgImage.height)
            return .success(DecodedImagePayload(image: image, metadataDetail: detail))
        }

        if frameCount > 1 {
            return decodeAnimatedImage(from: source, frameCount: frameCount)
        }

        let dims = orientedDimensions(in: source, at: 0)
        guard let cgImage = decodeStaticThumbnail(from: source, index: 0, maxPixelSize: maxStaticPixelSize) else {
            return .failure(ImageDecodeFailure(message: "Unable to render this image.", metadataDetail: nil))
        }
        let image = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        let detail = formatDimensions(width: dims?.width ?? cgImage.width, height: dims?.height ?? cgImage.height)
        return .success(DecodedImagePayload(image: image, metadataDetail: detail))
    }

    private nonisolated static func decodeAnimatedImage(
        from source: CGImageSource,
        frameCount: Int
    ) -> Result<DecodedImagePayload, ImageDecodeFailure> {
        let usedCount = min(frameCount, maxAnimatedFrameCount)
        let dims = orientedDimensions(in: source, at: 0)
        let srcWidth = max(1, dims?.width ?? 512)
        let srcHeight = max(1, dims?.height ?? 512)

        let totalBytesAtFullRes = Double(srcWidth) * Double(srcHeight) * 4.0 * Double(usedCount)
        let budgetBytes = Double(maxAnimatedRGBABudgetBytes)
        let maxPixelSize: Int
        if !totalBytesAtFullRes.isFinite || totalBytesAtFullRes > budgetBytes {
            let scale = totalBytesAtFullRes.isFinite && totalBytesAtFullRes > 0
                ? sqrt(budgetBytes / totalBytesAtFullRes)
                : 0.0
            let longestEdge = Double(max(srcWidth, srcHeight))
            let scaled = longestEdge * scale
            maxPixelSize = scaled.isFinite
                ? min(maxStaticPixelSize, max(64, Int(floor(scaled))))
                : 64
        } else {
            maxPixelSize = min(maxStaticPixelSize, max(srcWidth, srcHeight))
        }

        var frames: [UIImage] = []
        frames.reserveCapacity(usedCount)
        var totalDuration: TimeInterval = 0

        for idx in 0..<usedCount {
            guard let cgFrame = decodeStaticThumbnail(from: source, index: idx, maxPixelSize: maxPixelSize) else {
                continue
            }
            frames.append(UIImage(cgImage: cgFrame, scale: 1.0, orientation: .up))
            totalDuration += frameDelay(in: source, at: idx)
        }

        guard let first = frames.first else {
            return .failure(ImageDecodeFailure(message: "Unable to decode animated image frames.", metadataDetail: nil))
        }

        let animated = UIImage.animatedImage(with: frames, duration: max(0.1, totalDuration)) ?? first
        let dimText = formatDimensions(width: srcWidth, height: srcHeight)
        let detail = "\(dimText) · \(frameCount) frames"
        return .success(DecodedImagePayload(image: animated, metadataDetail: detail))
    }

    private nonisolated static func decodeStaticThumbnail(
        from source: CGImageSource,
        index: Int,
        maxPixelSize: Int
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    private nonisolated static func largestFrameIndex(in source: CGImageSource, frameCount: Int) -> Int {
        var bestIndex = 0
        var bestArea: Double = -1
        for idx in 0..<frameCount {
            guard let dims = orientedDimensions(in: source, at: idx) else { continue }
            let area = Double(dims.width) * Double(dims.height)
            if area.isFinite, area > bestArea {
                bestArea = area
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private nonisolated static func orientedDimensions(in source: CGImageSource, at index: Int) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let rawWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawWidth > 0,
              rawHeight > 0
        else {
            return nil
        }

        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) {
            return (rawHeight, rawWidth)
        }
        return (rawWidth, rawHeight)
    }

    private nonisolated static func frameDelay(in source: CGImageSource, at index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        let rawDelay: Double? = {
            if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                if let unclamped = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                    return unclamped
                }
                if let delay = (gif[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue, delay > 0 {
                    return delay
                }
            }
            if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
                if let unclamped = (webp[kCGImagePropertyWebPUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                    return unclamped
                }
                if let delay = (webp[kCGImagePropertyWebPDelayTime] as? NSNumber)?.doubleValue, delay > 0 {
                    return delay
                }
            }
            if let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                if let unclamped = (png[kCGImagePropertyAPNGUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                    return unclamped
                }
                if let delay = (png[kCGImagePropertyAPNGDelayTime] as? NSNumber)?.doubleValue, delay > 0 {
                    return delay
                }
            }
            return nil
        }()

        guard let rawDelay, rawDelay.isFinite, rawDelay >= 0.02 else {
            return 0.1
        }
        return min(rawDelay, 60.0)
    }

    private nonisolated static func formatDimensions(width: Int, height: Int) -> String {
        "\(width) × \(height)"
    }

    // MARK: - UIScrollView Zoomable Canvas

    private struct ZoomableImageScrollRepresentable: UIViewRepresentable {
        let image: UIImage
        let showCheckerboard: Bool
        let colorScheme: ColorScheme
        @Binding var zoomRequest: ZoomActionRequest?
        let onZoomScaleChanged: @MainActor (CGFloat) -> Void

        func makeCoordinator() -> Coordinator {
            Coordinator(parent: self)
        }

        func makeUIView(context: Context) -> ImageScrollContainerView {
            let scrollView = ImageScrollContainerView()
            scrollView.delegate = context.coordinator
            scrollView.showsHorizontalScrollIndicator = true
            scrollView.showsVerticalScrollIndicator = true
            scrollView.bouncesZoom = true
            scrollView.decelerationRate = .fast
            scrollView.backgroundColor = .clear

            let doubleTap = UITapGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handleDoubleTap(_:))
            )
            doubleTap.numberOfTapsRequired = 2
            scrollView.addGestureRecognizer(doubleTap)

            scrollView.configure(image: image, showCheckerboard: showCheckerboard, colorScheme: colorScheme)
            scrollView.onBoundsChanged = { [weak coordinator = context.coordinator] view in
                coordinator?.handleBoundsChanged(in: view)
            }
            context.coordinator.lastImage = image
            context.coordinator.needsInitialFit = true
            return scrollView
        }

        func updateUIView(_ scrollView: ImageScrollContainerView, context: Context) {
            context.coordinator.parent = self
            let imageChanged = context.coordinator.lastImage !== image
            if imageChanged {
                context.coordinator.lastImage = image
                context.coordinator.needsInitialFit = true
                scrollView.configure(image: image, showCheckerboard: showCheckerboard, colorScheme: colorScheme)
            } else {
                scrollView.updateAppearance(showCheckerboard: showCheckerboard, colorScheme: colorScheme)
            }

            if let req = zoomRequest, context.coordinator.lastHandledZoomID != req.id {
                let handledID = req.id
                context.coordinator.lastHandledZoomID = handledID
                context.coordinator.applyZoomAction(req.kind, in: scrollView)
                Task { @MainActor in
                    if zoomRequest?.id == handledID {
                        zoomRequest = nil
                    }
                }
            }
        }

        static func dismantleUIView(_ uiView: ImageScrollContainerView, coordinator: Coordinator) {
            uiView.onBoundsChanged = nil
            uiView.delegate = nil
            uiView.imageView.stopAnimating()
            uiView.imageView.image = nil
        }

        @MainActor
        final class Coordinator: NSObject, UIScrollViewDelegate {
            var parent: ZoomableImageScrollRepresentable
            weak var lastImage: UIImage?
            var lastHandledZoomID: UUID?
            var lastReportedZoomScale: CGFloat = -1
            var needsInitialFit = true

            init(parent: ZoomableImageScrollRepresentable) {
                self.parent = parent
            }

            func viewForZooming(in scrollView: UIScrollView) -> UIView? {
                (scrollView as? ImageScrollContainerView)?.imageView
            }

            func scrollViewDidZoom(_ scrollView: UIScrollView) {
                guard let container = scrollView as? ImageScrollContainerView else { return }
                container.centerImageView()
                reportZoomScale(scrollView.zoomScale)
            }

            func handleBoundsChanged(in scrollView: ImageScrollContainerView) {
                scrollView.updateZoomBounds()
                if needsInitialFit && scrollView.bounds.width > 0 && scrollView.bounds.height > 0 {
                    needsInitialFit = false
                    let fit = scrollView.fitScale
                    scrollView.setZoomScale(fit, animated: false)
                    scrollView.centerImageView()
                    reportZoomScale(scrollView.zoomScale)
                } else {
                    scrollView.centerImageView()
                }
            }

            func applyZoomAction(_ kind: ZoomActionKind, in scrollView: ImageScrollContainerView) {
                scrollView.updateZoomBounds()
                switch kind {
                case .fit:
                    needsInitialFit = false
                    scrollView.setZoomScale(scrollView.fitScale, animated: true)
                case .actualSize:
                    needsInitialFit = false
                    let target = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, 1.0))
                    scrollView.setZoomScale(target, animated: true)
                case .zoomIn:
                    needsInitialFit = false
                    let target = min(scrollView.maximumZoomScale, scrollView.zoomScale * 1.25)
                    scrollView.setZoomScale(target, animated: true)
                case .zoomOut:
                    needsInitialFit = false
                    let target = max(scrollView.minimumZoomScale, scrollView.zoomScale / 1.25)
                    scrollView.setZoomScale(target, animated: true)
                }
                reportZoomScale(scrollView.zoomScale)
            }

            private func reportZoomScale(_ scale: CGFloat) {
                guard abs(lastReportedZoomScale - scale) > 0.005 else { return }
                lastReportedZoomScale = scale
                let callback = parent.onZoomScaleChanged
                Task { @MainActor in
                    callback(scale)
                }
            }

            @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
                guard let scrollView = recognizer.view as? ImageScrollContainerView else { return }
                scrollView.updateZoomBounds()
                let fit = scrollView.fitScale
                let target: CGFloat
                if abs(scrollView.zoomScale - fit) < 0.05 {
                    target = abs(fit - 1.0) < 0.05 ? min(scrollView.maximumZoomScale, 2.0) : 1.0
                } else {
                    target = fit
                }
                let clamped = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, target))
                let location = recognizer.location(in: scrollView.imageView)
                let rectWidth = scrollView.bounds.width / clamped
                let rectHeight = scrollView.bounds.height / clamped
                let zoomRect = CGRect(
                    x: location.x - rectWidth * 0.5,
                    y: location.y - rectHeight * 0.5,
                    width: rectWidth,
                    height: rectHeight
                )
                scrollView.zoom(to: zoomRect, animated: true)
            }
        }
    }

    private final class ImageScrollContainerView: UIScrollView {
        let imageView = UIImageView()
        var onBoundsChanged: ((ImageScrollContainerView) -> Void)?
        private var lastBoundsSize: CGSize = .zero
        private var baseImageSize: CGSize = CGSize(width: 1, height: 1)

        override init(frame: CGRect) {
            super.init(frame: frame)
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        var fitScale: CGFloat {
            guard bounds.width > 0, bounds.height > 0,
                  baseImageSize.width > 0, baseImageSize.height > 0
            else {
                return 1.0
            }
            let padding: CGFloat = 24
            let availW = max(1, bounds.width - padding)
            let availH = max(1, bounds.height - padding)
            let rawFit = min(availW / baseImageSize.width, availH / baseImageSize.height)
            return min(max(rawFit, 0.05), 8.0)
        }

        func configure(image: UIImage, showCheckerboard: Bool, colorScheme: ColorScheme) {
            imageView.stopAnimating()
            imageView.image = image
            let size = CGSize(
                width: max(1, image.size.width),
                height: max(1, image.size.height)
            )
            baseImageSize = size
            transformImageReset(to: size)
            updateAppearance(showCheckerboard: showCheckerboard, colorScheme: colorScheme)
            updateZoomBounds()
            if image.images != nil {
                imageView.startAnimating()
            }
        }

        private func transformImageReset(to size: CGSize) {
            zoomScale = 1.0
            imageView.transform = .identity
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }

        func updateAppearance(showCheckerboard: Bool, colorScheme: ColorScheme) {
            if showCheckerboard {
                imageView.backgroundColor = Self.checkerboardColor(isDark: colorScheme == .dark)
            } else {
                imageView.backgroundColor = .clear
            }
        }

        func updateZoomBounds() {
            let fit = fitScale
            minimumZoomScale = min(0.25, fit)
            maximumZoomScale = max(8.0, fit * 2.0)
        }

        func centerImageView() {
            let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
            let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
            imageView.center = CGPoint(
                x: contentSize.width * 0.5 + offsetX,
                y: contentSize.height * 0.5 + offsetY
            )
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if abs(lastBoundsSize.width - bounds.width) > 0.5
                || abs(lastBoundsSize.height - bounds.height) > 0.5
            {
                lastBoundsSize = bounds.size
                onBoundsChanged?(self)
            } else {
                centerImageView()
            }
        }

        private static func checkerboardColor(isDark: Bool) -> UIColor {
            let tileSize: CGFloat = 16
            let half = tileSize * 0.5
            let lightTile = isDark
                ? UIColor(white: 0.22, alpha: 1.0)
                : UIColor(white: 0.94, alpha: 1.0)
            let darkTile = isDark
                ? UIColor(white: 0.16, alpha: 1.0)
                : UIColor(white: 0.84, alpha: 1.0)

            let renderer = UIGraphicsImageRenderer(size: CGSize(width: tileSize, height: tileSize))
            let pattern = renderer.image { ctx in
                lightTile.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: tileSize, height: tileSize))
                darkTile.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: half, height: half))
                ctx.fill(CGRect(x: half, y: half, width: half, height: half))
            }
            return UIColor(patternImage: pattern)
        }
    }
}
