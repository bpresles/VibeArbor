import Foundation
import VibeArborContracts

/// Classifies workspace file paths into `EditorFileKind` and formats display metadata
/// without importing UI or media-playback frameworks.
public enum EditorMediaClassifier {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico", "avif",
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "3gp", "webm",
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf", "ogg",
    ]

    /// Classifies a file path by its extension (case-insensitive).
    /// Non-UTF-8 files classified as `.text` fall back to `.binary` when read in the editor.
    public static func classify(path: String) -> EditorFileKind {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if imageExtensions.contains(ext) {
            return .image
        }
        if ext == "svg" {
            return .svg
        }
        if videoExtensions.contains(ext) {
            return .video
        }
        if audioExtensions.contains(ext) {
            return .audio
        }
        if ext == "pdf" {
            return .pdf
        }
        return .text
    }

    /// Returns `true` when the file kind supports editable source plus live preview modes.
    public static func isEditableDualMode(_ kind: EditorFileKind) -> Bool {
        kind == .svg
    }

    /// Formats a byte count into a human-readable file size string.
    public static func formatByteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// Returns a concise format badge label for the media header bar (e.g. `"PNG"`, `"SVG"`, `"MP4"`, `"PDF"`, `"Binary"`).
    public static func formatDisplayLabel(for path: String, kind: EditorFileKind) -> String {
        if kind == .binary {
            return "Binary"
        }
        let ext = URL(fileURLWithPath: path).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty {
            return ext.uppercased()
        }
        switch kind {
        case .image: return "Image"
        case .svg: return "SVG"
        case .video: return "Video"
        case .audio: return "Audio"
        case .pdf: return "PDF"
        case .binary: return "Binary"
        case .text: return "Text"
        }
    }
}
