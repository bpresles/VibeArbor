import ImageIO
import SwiftUI
import UIKit
import VibeArborCore

/// Pure SwiftUI GitHub Flavored Markdown (GFM) preview renderer with Light/Dark mode support,
/// debounced off-main-actor parsing, safe link handling, copyable code blocks, tables, alerts,
/// task lists, and sandboxed local workspace image rendering.
public struct MarkdownPreviewView: View {
    private struct ParsedSnapshot: Equatable {
        let filePath: String
        let markdown: String
    }

    private let markdown: String
    private let filePath: String
    private let workspaceRoot: String

    @State private var blocks: [MarkdownBlock] = []
    @State private var parseVersion: Int = 0
    @State private var parseTask: Task<Void, Never>?
    @State private var lastParsedSnapshot: ParsedSnapshot?

    public init(
        markdown: String,
        filePath: String,
        workspaceRoot: String
    ) {
        self.markdown = markdown
        self.filePath = filePath
        self.workspaceRoot = workspaceRoot
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 14) {
                if blocks.isEmpty && markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Empty Markdown document")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                } else {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Color(.systemBackground))
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else {
                return .discarded
            }
            return .systemAction
        })
        .onAppear {
            parseImmediately()
        }
        .onChange(of: filePath) { _, _ in
            parseImmediately()
        }
        .onChange(of: markdown) { _, newValue in
            scheduleDebouncedParse(for: newValue)
        }
        .onDisappear {
            parseTask?.cancel()
        }
    }

    // MARK: - Debounced Parsing

    private func parseImmediately() {
        parseTask?.cancel()
        parseVersion &+= 1
        blocks = MarkdownDocumentParser.parse(markdown)
        lastParsedSnapshot = ParsedSnapshot(filePath: filePath, markdown: markdown)
    }

    private func scheduleDebouncedParse(for source: String) {
        let snapshot = ParsedSnapshot(filePath: filePath, markdown: source)
        if lastParsedSnapshot == snapshot {
            return
        }
        parseTask?.cancel()
        parseVersion &+= 1
        let targetVersion = parseVersion
        parseTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }

            let work = Task.detached(priority: .userInitiated) {
                MarkdownDocumentParser.parse(source)
            }
            let parsed = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard !Task.isCancelled, parseVersion == targetVersion else { return }
            blocks = parsed
            lastParsedSnapshot = snapshot
        }
    }

    // MARK: - Block Views

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .heading(level, text):
            headingView(level: level, text: text)

        case let .paragraph(text):
            inlineMarkdownText(text)
                .font(.body)
                .lineSpacing(4)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

        case let .codeBlock(language, code):
            MarkdownCodeBlockView(language: language, code: code)

        case let .table(headers, alignments, rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                inlineRenderer: inlineMarkdownText
            )

        case let .list(ordered, items):
            listView(ordered: ordered, items: items)

        case let .blockquote(text):
            blockquoteView(text: text)

        case let .alert(kind, text):
            alertView(kind: kind, text: text)

        case .thematicBreak:
            Divider()
                .padding(.vertical, 4)

        case let .image(alt, source):
            imageView(alt: alt, source: source)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let font: Font = switch level {
        case 1: .system(size: 26, weight: .bold)
        case 2: .system(size: 21, weight: .semibold)
        case 3: .system(size: 18, weight: .semibold)
        case 4: .system(size: 16, weight: .semibold)
        case 5: .system(size: 14.5, weight: .semibold)
        default: .system(size: 13.5, weight: .semibold)
        }

        return VStack(alignment: .leading, spacing: 6) {
            inlineMarkdownText(text)
                .font(font)
                .foregroundStyle(level >= 6 ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)

            if level == 1 || level == 2 {
                Divider()
            }
        }
        .padding(.top, level <= 2 ? 6 : 2)
    }

    private func listView(ordered: Bool, items: [MarkdownListItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let checked = item.isChecked {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.subheadline)
                            .foregroundStyle(checked ? Color.accentColor : .secondary)
                            .frame(width: 18, alignment: .center)
                    } else if ordered {
                        Text("\(index + 1).")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 20, alignment: .trailing)
                    } else {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, alignment: .center)
                    }

                    inlineMarkdownText(item.text)
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(item.isChecked == true ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 4)
            }
        }
    }

    private func blockquoteView(text: String) -> some View {
        inlineMarkdownText(text)
            .font(.body)
            .lineSpacing(3)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 14)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color(.separator))
                    .frame(width: 3)
            }
            .padding(.leading, 2)
    }

    private func alertView(kind: MarkdownAlertKind, text: String) -> some View {
        let style = alertStyle(for: kind)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: style.icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(style.color)
                Text(style.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(style.color)
            }

            if !text.isEmpty {
                inlineMarkdownText(text)
                    .font(.callout)
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.color.opacity(0.08))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(style.color)
                .frame(width: 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(style.color.opacity(0.25), lineWidth: 0.75)
        )
    }

    private func alertStyle(for kind: MarkdownAlertKind) -> (title: String, icon: String, color: Color) {
        switch kind {
        case .note:
            ("Note", "info.circle.fill", .blue)
        case .tip:
            ("Tip", "lightbulb.fill", .green)
        case .important:
            ("Important", "exclamationmark.bubble.fill", .purple)
        case .warning:
            ("Warning", "exclamationmark.triangle.fill", .orange)
        case .caution:
            ("Caution", "exclamationmark.octagon.fill", .red)
        }
    }

    @ViewBuilder
    private func imageView(alt: String, source: String) -> some View {
        MarkdownLocalImageView(
            alt: alt,
            source: source,
            filePath: filePath,
            workspaceRoot: workspaceRoot
        )
    }

    // MARK: - Inline Markdown Rendering

    private func inlineMarkdownText(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard var attributed = try? AttributedString(markdown: raw, options: options) else {
            return Text(raw)
        }
        for run in attributed.runs {
            if let link = run.link {
                let scheme = link.scheme?.lowercased()
                if scheme != "http" && scheme != "https" {
                    attributed[run.range].link = nil
                }
            }
        }
        return Text(attributed)
    }
}

// MARK: - Subviews

private struct MarkdownLocalImageView: View {
    private nonisolated static let maxImageFileSizeBytes: Int64 = 25 * 1024 * 1024
    private nonisolated static let maxThumbnailPixelSize: CGFloat = 1600

    let alt: String
    let source: String
    let filePath: String
    let workspaceRoot: String

    @State private var image: UIImage?
    @State private var resolvedAttempted = false

    var body: some View {
        Group {
            if let image {
                VStack(alignment: .leading, spacing: 6) {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 420)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.75)
                        )

                    if !alt.isEmpty {
                        Text(alt)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if resolvedAttempted {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(alt.isEmpty ? source : alt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
                )
            }
        }
        .task(id: "\(workspaceRoot)|\(filePath)|\(source)") {
            await loadImage()
        }
    }

    private func loadImage() async {
        image = nil
        resolvedAttempted = false
        let src = source
        let file = filePath
        let root = workspaceRoot

        let work = Task.detached(priority: .utility) {
            Self.loadDownsampledImage(source: src, filePath: file, workspaceRoot: root)
        }
        let decoded = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        guard !Task.isCancelled else { return }
        image = decoded
        resolvedAttempted = true
    }

    private nonisolated static func loadDownsampledImage(
        source: String,
        filePath: String,
        workspaceRoot: String
    ) -> UIImage? {
        guard let localPath = MarkdownDocumentParser.resolveLocalImagePath(
            source: source,
            relativeToFile: filePath,
            workspaceRoot: workspaceRoot
        ) else {
            return nil
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: localPath),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize >= 0,
              fileSize <= maxImageFileSizeBytes
        else {
            return nil
        }

        let url = URL(fileURLWithPath: localPath)
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbnailPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text((language?.isEmpty == false ? language! : "code").lowercased())
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    copyCode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                        Text(didCopy ? "Copied" : "Copy")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(didCopy ? Color.green : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(.tertiarySystemBackground))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy code block")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemBackground).opacity(0.65))

            Divider()

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.75)
        )
        .onDisappear {
            resetTask?.cancel()
        }
    }

    private func copyCode() {
        UIPasteboard.general.string = code
        didCopy = true
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let inlineRenderer: (String) -> Text

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        cellView(
                            text: header,
                            alignment: alignment(forColumn: colIndex),
                            isHeader: true
                        )
                        .background(Color(.secondarySystemBackground))
                    }
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(Array(headers.indices), id: \.self) { colIndex in
                            let value = colIndex < row.count ? row[colIndex] : ""
                            cellView(
                                text: value,
                                alignment: alignment(forColumn: colIndex),
                                isHeader: false
                            )
                            .background(
                                rowIndex.isMultiple(of: 2)
                                    ? Color.clear
                                    : Color(.secondarySystemBackground).opacity(0.45)
                            )
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.75)
            )
        }
    }

    private func cellView(text: String, alignment: Alignment, isHeader: Bool) -> some View {
        inlineRenderer(text)
            .font(isHeader ? .subheadline.weight(.semibold) : .subheadline)
            .foregroundStyle(.primary)
            .multilineTextAlignment(textAlignment(from: alignment))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minWidth: 90, maxWidth: 300, alignment: alignment)
            .overlay(
                Rectangle()
                    .stroke(Color(.separator).opacity(0.35), lineWidth: 0.5)
            )
    }

    private func alignment(forColumn index: Int) -> Alignment {
        guard index < alignments.count else { return .leading }
        switch alignments[index] {
        case .left, .none: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func textAlignment(from alignment: Alignment) -> TextAlignment {
        switch alignment {
        case .center: .center
        case .trailing: .trailing
        default: .leading
        }
    }
}
