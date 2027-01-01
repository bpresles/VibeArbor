import QuickLook
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Hosts native media viewers (`.image`, `.video`, `.audio`, `.pdf`, `.binary`) inside
/// `CodeEditorPaneView` with a shared metadata header bar and Quick Look preview sheet.
public struct EditorMediaHostView: View {
    private let filePath: String
    private let fileKind: EditorFileKind
    private let fileRevision: Int

    @State private var quickLookURL: URL?
    @State private var fileSizeBytes: Int64?
    @State private var mediaDetailText: String?

    public init(
        filePath: String,
        fileKind: EditorFileKind,
        fileRevision: Int = 0
    ) {
        self.filePath = filePath
        self.fileKind = fileKind
        self.fileRevision = fileRevision
    }

    private var formatBadgeLabel: String {
        EditorMediaClassifier.formatDisplayLabel(for: filePath, kind: fileKind)
    }

    private var formattedFileSize: String? {
        guard let fileSizeBytes else { return nil }
        return EditorMediaClassifier.formatByteSize(fileSizeBytes)
    }

    public var body: some View {
        VStack(spacing: 0) {
            metadataBar
            Divider()
            viewerContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemBackground))
        .quickLookPreview($quickLookURL)
        .task(id: "\(filePath)|\(fileRevision)") {
            await refreshFileAttributes()
        }
    }

    private var metadataBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text(formatBadgeLabel)
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        )

                    if let formattedFileSize {
                        Text(formattedFileSize)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let mediaDetailText, !mediaDetailText.isEmpty {
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(mediaDetailText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Button {
                quickLookURL = URL(fileURLWithPath: filePath)
            } label: {
                Label("Quick Look", systemImage: "eye")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(.tertiarySystemFill))
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityIdentifier(VibeArborAccessibilityID.Editor.mediaQuickLookButton)
            .help("Open in Quick Look")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.mediaMetadataBar)
    }

    @ViewBuilder
    private var viewerContent: some View {
        switch fileKind {
        case .image:
            EditorImageViewerView(
                filePath: filePath,
                fileRevision: fileRevision,
                onMetadataChanged: { mediaDetailText = $0 },
                onOpenQuickLook: { quickLookURL = URL(fileURLWithPath: filePath) }
            )
            .id("\(filePath)|\(fileRevision)")
        case .video:
            EditorVideoPlayerView(
                filePath: filePath,
                fileRevision: fileRevision,
                onMetadataChanged: { mediaDetailText = $0 },
                onOpenQuickLook: { quickLookURL = URL(fileURLWithPath: filePath) }
            )
            .id("\(filePath)|\(fileRevision)")
        case .audio:
            EditorAudioPlayerView(
                filePath: filePath,
                fileRevision: fileRevision,
                fileSizeBytes: fileSizeBytes,
                onMetadataChanged: { mediaDetailText = $0 },
                onOpenQuickLook: { quickLookURL = URL(fileURLWithPath: filePath) }
            )
            .id("\(filePath)|\(fileRevision)")
        case .pdf:
            EditorPDFViewerView(
                filePath: filePath,
                fileRevision: fileRevision,
                onMetadataChanged: { mediaDetailText = $0 },
                onOpenQuickLook: { quickLookURL = URL(fileURLWithPath: filePath) }
            )
            .id("\(filePath)|\(fileRevision)")
        case .binary, .text, .svg:
            EditorBinaryFileView(
                filePath: filePath,
                fileSizeBytes: fileSizeBytes,
                onOpenQuickLook: { quickLookURL = URL(fileURLWithPath: filePath) }
            )
        }
    }

    private func refreshFileAttributes() async {
        fileSizeBytes = nil
        mediaDetailText = nil
        let targetPath = filePath
        let size = await Task.detached(priority: .utility) { () -> Int64? in
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath),
                  let number = attrs[.size] as? NSNumber
            else {
                return nil
            }
            return number.int64Value
        }.value
        guard !Task.isCancelled else { return }
        fileSizeBytes = size
    }
}

// MARK: - Shared Internal Media Helpers

enum MediaDurationFormatter {
    static func format(seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    static func formatTimestamp(seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

struct MediaUnsupportedFallbackCard: View {
    let systemImage: String
    let title: String
    let message: String
    let fileName: String
    let onOpenQuickLook: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 38, weight: .regular))
                .foregroundStyle(.secondary)

            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)

            Text(fileName)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            if let onOpenQuickLook {
                Button {
                    onOpenQuickLook()
                } label: {
                    Label("Open in Quick Look", systemImage: "eye")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
