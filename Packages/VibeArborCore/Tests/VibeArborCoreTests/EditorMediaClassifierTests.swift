import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("EditorMediaClassifier Tests")
struct EditorMediaClassifierTests {
    @Test("Classifies all supported image extensions case-insensitively")
    func classifiesImages() {
        let exts = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico", "avif"]
        for ext in exts {
            #expect(EditorMediaClassifier.classify(path: "/repo/assets/file.\(ext)") == .image)
            #expect(EditorMediaClassifier.classify(path: "/repo/assets/FILE.\(ext.uppercased())") == .image)
        }
    }

    @Test("Classifies SVG as .svg and marks it dual-mode editable")
    func classifiesSVG() {
        #expect(EditorMediaClassifier.classify(path: "/repo/assets/logo.svg") == .svg)
        #expect(EditorMediaClassifier.classify(path: "/repo/assets/ICON.SVG") == .svg)
        #expect(EditorMediaClassifier.isEditableDualMode(.svg))
        #expect(!EditorMediaClassifier.isEditableDualMode(.image))
        #expect(!EditorMediaClassifier.isEditableDualMode(.text))
        #expect(!EditorMediaClassifier.isEditableDualMode(.binary))
    }

    @Test("Classifies video, audio, PDF, and text extensions")
    func classifiesVideoAudioPDFAndText() {
        for ext in ["mp4", "mov", "m4v", "3gp", "webm"] {
            #expect(EditorMediaClassifier.classify(path: "/repo/media/clip.\(ext)") == .video)
            #expect(EditorMediaClassifier.classify(path: "/repo/media/clip.\(ext.uppercased())") == .video)
        }

        for ext in ["mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf", "ogg"] {
            #expect(EditorMediaClassifier.classify(path: "/repo/media/track.\(ext)") == .audio)
            #expect(EditorMediaClassifier.classify(path: "/repo/media/track.\(ext.uppercased())") == .audio)
        }

        #expect(EditorMediaClassifier.classify(path: "/repo/docs/spec.pdf") == .pdf)
        #expect(EditorMediaClassifier.classify(path: "/repo/docs/SPEC.PDF") == .pdf)

        for path in [
            "/repo/src/App.tsx",
            "/repo/README.md",
            "/repo/Makefile",
            "/repo/assets/sample.bin",
            "/repo/data/archive.wasm",
        ] {
            #expect(EditorMediaClassifier.classify(path: path) == .text)
        }
    }

    @Test("Formats display labels accurately")
    func formatsDisplayLabels() {
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/assets/sample.png", kind: .image) == "PNG")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/assets/logo.svg", kind: .svg) == "SVG")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/media/clip.mp4", kind: .video) == "MP4")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/docs/sample.pdf", kind: .pdf) == "PDF")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/assets/sample.bin", kind: .binary) == "Binary")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/noext", kind: .image) == "Image")
        #expect(EditorMediaClassifier.formatDisplayLabel(for: "/repo/noext", kind: .text) == "Text")
    }

    @Test("Formats byte sizes cleanly including zero and negative clamps")
    func formatsByteSizes() {
        let zero = EditorMediaClassifier.formatByteSize(0)
        let negative = EditorMediaClassifier.formatByteSize(-42)
        let kilobyte = EditorMediaClassifier.formatByteSize(2048)
        let megabyte = EditorMediaClassifier.formatByteSize(5 * 1024 * 1024)

        #expect(!zero.isEmpty)
        #expect(zero == negative)
        #expect(!kilobyte.isEmpty)
        #expect(!megabyte.isEmpty)
    }
}
