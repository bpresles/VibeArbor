import SwiftUI
import UniformTypeIdentifiers
import VibeArborContracts
import VibeArborCore

/// Summary fallback card for non-UTF-8 or binary files with `UTType` metadata
/// and a Quick Look preview trigger.
public struct EditorBinaryFileView: View {
    private let filePath: String
    private let fileSizeBytes: Int64?
    private let onOpenQuickLook: () -> Void

    public init(
        filePath: String,
        fileSizeBytes: Int64? = nil,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.filePath = filePath
        self.fileSizeBytes = fileSizeBytes
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var fileURL: URL {
        URL(fileURLWithPath: filePath)
    }

    private var fileName: String {
        fileURL.lastPathComponent
    }

    private var fileTypeDescription: String {
        let ext = fileURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty,
           let utType = UTType(filenameExtension: ext),
           let description = utType.localizedDescription,
           !description.isEmpty
        {
            return description
        }
        if !ext.isEmpty {
            return "\(ext.uppercased()) Binary File"
        }
        return "Binary File"
    }

    private var iconName: String {
        switch fileURL.pathExtension.lowercased() {
        case "zip", "tar", "gz", "bz2", "xz", "7z":
            return "doc.zipper"
        case "sqlite", "sqlite3", "db":
            return "cylinder"
        case "wasm", "bin", "dylib", "so", "o", "a":
            return "shippingbox"
        default:
            return "doc"
        }
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: iconName)
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)

            Text(fileName)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                Text(fileTypeDescription)
                if let fileSizeBytes {
                    Text("•")
                    Text(EditorMediaClassifier.formatByteSize(fileSizeBytes))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Text("This file contains binary data and cannot be edited as plain text.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            Button {
                onOpenQuickLook()
            } label: {
                Label("Open in Quick Look", systemImage: "eye")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Editor.binaryFallbackCard)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
