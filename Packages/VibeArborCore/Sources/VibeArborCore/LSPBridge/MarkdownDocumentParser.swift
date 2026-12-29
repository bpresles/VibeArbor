import Darwin
import Foundation

/// Column alignment in a GitHub Flavored Markdown table.
public enum MarkdownTableAlignment: String, Sendable, Equatable {
    case left
    case center
    case right
    case none
}

/// Supported GitHub Alert callout types (`> [!NOTE]`, etc.).
public enum MarkdownAlertKind: String, Sendable, Equatable, CaseIterable {
    case note
    case tip
    case important
    case warning
    case caution
}

/// Single list item inside an ordered, unordered, or GFM task list.
public struct MarkdownListItem: Sendable, Equatable {
    public let text: String
    public let isChecked: Bool?

    public init(text: String, isChecked: Bool? = nil) {
        self.text = text
        self.isChecked = isChecked
    }
}

/// Parsed block element of a GitHub Flavored Markdown document.
public enum MarkdownBlock: Sendable, Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String?, code: String)
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case list(ordered: Bool, items: [MarkdownListItem])
    case blockquote(text: String)
    case alert(kind: MarkdownAlertKind, text: String)
    case thematicBreak
    case image(alt: String, source: String)
}

/// Pure-Swift GFM block parser and sandbox-safe local image path resolver.
public enum MarkdownDocumentParser {
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdx"]
    private static let allowedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "ico",
    ]

    private static let orderedListRegex = try! NSRegularExpression(
        pattern: #"^\s{0,3}\d{1,9}[.)]\s+(.*)$"#
    )
    private static let unorderedListRegex = try! NSRegularExpression(
        pattern: #"^\s{0,3}[-*+]\s+(.*)$"#
    )
    private static let schemeRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z][A-Za-z0-9+.-]*:"#
    )

    // MARK: - Public API

    /// Returns `true` when `path` has a Markdown extension (`.md`, `.markdown`, `.mdx`).
    public static func isMarkdownFile(path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return markdownExtensions.contains(ext)
    }

    /// Parses a GFM document string into an ordered array of `MarkdownBlock` values.
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let count = lines.count

        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~, variable length, handles unclosed EOF)
            if let fence = parseOpeningFence(line) {
                var codeLines: [String] = []
                index += 1
                while index < count {
                    if isClosingFence(lines[index], char: fence.char, minLength: fence.length) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. ATX Heading (H1-H6)
            if let heading = parseATXHeading(line) {
                blocks.append(heading)
                index += 1
                continue
            }

            // 3. Thematic break (`---`, `***`, `___`)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            // 4. Blockquote / GitHub Alert (`> [!NOTE]`, etc.)
            if isBlockquoteLine(line) {
                var quoteLines: [String] = []
                while index < count, isBlockquoteLine(lines[index]) {
                    quoteLines.append(stripBlockquotePrefix(lines[index]))
                    index += 1
                }
                blocks.append(parseBlockquoteOrAlert(lines: quoteLines))
                continue
            }

            // 5. Standalone image (`![alt](source)`)
            if let image = parseStandaloneImage(trimmed) {
                blocks.append(image)
                index += 1
                continue
            }

            // 6. GFM Table (header row + delimiter row)
            if index + 1 < count,
               line.contains("|"),
               let alignments = parseTableDelimiterRow(lines[index + 1])
            {
                let headers = splitTableRow(line)
                if headers.count == alignments.count && !headers.isEmpty {
                    var rows: [[String]] = []
                    index += 2
                    while index < count {
                        let rowLine = lines[index]
                        let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                        if rowTrimmed.isEmpty
                            || !rowLine.contains("|")
                            || parseOpeningFence(rowLine) != nil
                            || parseATXHeading(rowLine) != nil
                            || isThematicBreak(rowTrimmed)
                            || isBlockquoteLine(rowLine)
                        {
                            break
                        }
                        var cells = splitTableRow(rowLine)
                        if cells.count < headers.count {
                            cells.append(contentsOf: repeatElement("", count: headers.count - cells.count))
                        } else if cells.count > headers.count {
                            cells = Array(cells.prefix(headers.count))
                        }
                        rows.append(cells)
                        index += 1
                    }
                    blocks.append(.table(headers: headers, alignments: alignments, rows: rows))
                    continue
                }
            }

            // 7. Ordered / Unordered / GFM Task List
            if let firstItem = parseListItemStart(line) {
                let isOrdered = firstItem.ordered
                var items: [MarkdownListItem] = [makeListItem(from: firstItem.rawText)]
                index += 1

                while index < count {
                    let nextLine = lines[index]
                    let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty {
                        break
                    }
                    if parseOpeningFence(nextLine) != nil
                        || parseATXHeading(nextLine) != nil
                        || isThematicBreak(nextTrimmed)
                        || isBlockquoteLine(nextLine)
                    {
                        break
                    }
                    if let nextParsed = parseListItemStart(nextLine) {
                        if nextParsed.ordered != isOrdered {
                            break
                        }
                        items.append(makeListItem(from: nextParsed.rawText))
                        index += 1
                    } else if nextLine.hasPrefix("  ") || nextLine.hasPrefix("\t") {
                        // Indented continuation of previous list item
                        if let last = items.popLast() {
                            let combined = last.text.isEmpty ? nextTrimmed : "\(last.text) \(nextTrimmed)"
                            items.append(MarkdownListItem(text: combined, isChecked: last.isChecked))
                        }
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(ordered: isOrdered, items: items))
                continue
            }

            // 8. Paragraph
            var paragraphLines: [String] = [trimmed]
            index += 1
            while index < count {
                let nextLine = lines[index]
                let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || parseOpeningFence(nextLine) != nil
                    || parseATXHeading(nextLine) != nil
                    || isThematicBreak(nextTrimmed)
                    || isBlockquoteLine(nextLine)
                    || parseStandaloneImage(nextTrimmed) != nil
                    || parseListItemStart(nextLine) != nil
                {
                    break
                }
                if index + 1 < count,
                   nextLine.contains("|"),
                   parseTableDelimiterRow(lines[index + 1]) != nil
                {
                    break
                }
                paragraphLines.append(nextTrimmed)
                index += 1
            }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: " ")))
        }

        return blocks
    }

    /// Resolves a local image `source` relative to `filePath` inside `workspaceRoot`.
    /// Rejects empty paths, remote URLs/schemes, path traversals or absolute paths escaping `workspaceRoot`,
    /// escaping symlinks, non-regular files, and non-image extensions.
    public static func resolveLocalImagePath(
        source: String,
        relativeToFile filePath: String,
        workspaceRoot: String
    ) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }

        let cleaned = stripMarkdownLinkTitleAndQuery(trimmed)
        guard !cleaned.isEmpty, !cleaned.contains("\0") else { return nil }

        // Reject explicit schemes (`http:`, `https:`, `data:`, `javascript:`, `file:`, etc.) and protocol-relative `//`
        if cleaned.hasPrefix("//") {
            return nil
        }
        let cleanedNS = cleaned as NSString
        if schemeRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: cleanedNS.length)) != nil {
            return nil
        }

        let ext = URL(fileURLWithPath: cleaned).pathExtension.lowercased()
        guard allowedImageExtensions.contains(ext) else {
            return nil
        }

        guard let canonicalRoot = canonicalPath(for: workspaceRoot) else {
            return nil
        }

        let candidatePath: String
        if cleaned.hasPrefix("/") {
            candidatePath = cleaned
        } else {
            let baseDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
            candidatePath = (baseDir as NSString).appendingPathComponent(cleaned)
        }

        var linkStat = stat()
        guard lstat(candidatePath, &linkStat) == 0 else {
            return nil
        }

        guard let canonicalTarget = canonicalPath(for: candidatePath),
              isPath(canonicalTarget, insideRoot: canonicalRoot)
        else {
            return nil
        }

        let resolvedExt = URL(fileURLWithPath: canonicalTarget).pathExtension.lowercased()
        guard allowedImageExtensions.contains(resolvedExt) else {
            return nil
        }

        var targetStat = stat()
        guard stat(canonicalTarget, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFREG
        else {
            return nil
        }

        return canonicalTarget
    }

    // MARK: - Block Parsing Helpers

    private static func parseOpeningFence(_ line: String) -> (char: Character, length: Int, language: String?)? {
        let chars = Array(line)
        var idx = 0
        var leadingSpaces = 0
        while idx < chars.count && chars[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx += 1
        }
        guard idx < chars.count else { return nil }
        let fenceChar = chars[idx]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }

        var len = 0
        while idx < chars.count && chars[idx] == fenceChar {
            len += 1
            idx += 1
        }
        guard len >= 3 else { return nil }

        let rest = String(chars[idx...]).trimmingCharacters(in: .whitespaces)
        // Per CommonMark, backtick fence info strings cannot contain backticks
        if fenceChar == "`" && rest.contains("`") {
            return nil
        }
        let language = rest.isEmpty ? nil : rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return (fenceChar, len, language)
    }

    private static func isClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
        let chars = Array(line)
        var idx = 0
        var leadingSpaces = 0
        while idx < chars.count && chars[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx += 1
        }
        var len = 0
        while idx < chars.count && chars[idx] == char {
            len += 1
            idx += 1
        }
        guard len >= minLength else { return false }
        while idx < chars.count {
            if !chars[idx].isWhitespace { return false }
            idx += 1
        }
        return true
    }

    private static func parseATXHeading(_ line: String) -> MarkdownBlock? {
        let chars = Array(line)
        var idx = 0
        var leadingSpaces = 0
        while idx < chars.count && chars[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx += 1
        }
        var level = 0
        while idx < chars.count && chars[idx] == "#" {
            level += 1
            idx += 1
        }
        guard (1...6).contains(level) else { return nil }
        guard idx == chars.count || chars[idx] == " " || chars[idx] == "\t" else { return nil }

        var text = String(chars[idx...]).trimmingCharacters(in: .whitespaces)
        // Strip optional closing `#` sequence preceded by whitespace
        if let lastNonHash = text.lastIndex(where: { $0 != "#" }) {
            let suffixStart = text.index(after: lastNonHash)
            if suffixStart < text.endIndex && text[lastNonHash].isWhitespace {
                text = String(text[..<lastNonHash]).trimmingCharacters(in: .whitespaces)
            }
        } else if !text.isEmpty && text.allSatisfy({ $0 == "#" }) {
            text = ""
        }

        return .heading(level: level, text: text)
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let noSpaces = trimmed.filter { !$0.isWhitespace }
        guard noSpaces.count >= 3, let first = noSpaces.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return noSpaces.allSatisfy { $0 == first }
    }

    private static func isBlockquoteLine(_ line: String) -> Bool {
        let chars = Array(line)
        var idx = 0
        var spaces = 0
        while idx < chars.count && chars[idx] == " " && spaces < 3 {
            spaces += 1
            idx += 1
        }
        return idx < chars.count && chars[idx] == ">"
    }

    private static func stripBlockquotePrefix(_ line: String) -> String {
        let chars = Array(line)
        var idx = 0
        var spaces = 0
        while idx < chars.count && chars[idx] == " " && spaces < 3 {
            spaces += 1
            idx += 1
        }
        guard idx < chars.count && chars[idx] == ">" else { return line }
        idx += 1
        if idx < chars.count && chars[idx] == " " {
            idx += 1
        }
        return String(chars[idx...])
    }

    private static func parseBlockquoteOrAlert(lines: [String]) -> MarkdownBlock {
        guard let first = lines.first else {
            return .blockquote(text: "")
        }
        let firstTrimmed = first.trimmingCharacters(in: .whitespaces)
        if firstTrimmed.hasPrefix("[!") {
            for kind in MarkdownAlertKind.allCases {
                let marker = "[!\(kind.rawValue.uppercased())]"
                if firstTrimmed.uppercased().hasPrefix(marker) {
                    let remainderFirst = String(firstTrimmed.dropFirst(marker.count))
                        .trimmingCharacters(in: .whitespaces)
                    var bodyLines: [String] = []
                    if !remainderFirst.isEmpty {
                        bodyLines.append(remainderFirst)
                    }
                    bodyLines.append(contentsOf: lines.dropFirst())
                    let body = bodyLines
                        .joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return .alert(kind: kind, text: body)
                }
            }
        }
        let joined = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .blockquote(text: joined)
    }

    private static func parseStandaloneImage(_ trimmed: String) -> MarkdownBlock? {
        let chars = Array(trimmed)
        let n = chars.count
        guard n >= 5, chars[0] == "!", chars[1] == "[" else { return nil }

        var idx = 2
        var altEnd: Int? = nil
        while idx < n {
            if chars[idx] == "\\" && idx + 1 < n {
                idx += 2
                continue
            }
            if chars[idx] == "]" {
                altEnd = idx
                break
            }
            idx += 1
        }
        guard let closeBracket = altEnd,
              closeBracket + 1 < n,
              chars[closeBracket + 1] == "("
        else {
            return nil
        }

        let alt = String(chars[2..<closeBracket])
        let destStart = closeBracket + 2
        guard destStart < n else { return nil }

        var i = destStart
        if chars[i] == "<" {
            i += 1
            while i < n && chars[i] != ">" {
                if chars[i] == "\\" && i + 1 < n {
                    i += 2
                    continue
                }
                i += 1
            }
            guard i < n, chars[i] == ">" else { return nil }
            i += 1
            while i < n && chars[i].isWhitespace { i += 1 }
            // Optional title before closing `)`
            if i < n && (chars[i] == "\"" || chars[i] == "'") {
                let q = chars[i]
                i += 1
                while i < n && chars[i] != q {
                    if chars[i] == "\\" && i + 1 < n { i += 2; continue }
                    i += 1
                }
                guard i < n, chars[i] == q else { return nil }
                i += 1
                while i < n && chars[i].isWhitespace { i += 1 }
            }
            guard i == n - 1, chars[i] == ")" else { return nil }
        } else {
            var parenDepth = 1
            while i < n {
                let c = chars[i]
                if c == "\\" && i + 1 < n {
                    i += 2
                    continue
                }
                if c == "(" {
                    parenDepth += 1
                } else if c == ")" {
                    parenDepth -= 1
                    if parenDepth == 0 {
                        break
                    }
                }
                i += 1
            }
            guard parenDepth == 0, i == n - 1 else { return nil }
        }

        let rawSource = String(chars[destStart..<(n - 1)]).trimmingCharacters(in: .whitespaces)
        guard !rawSource.isEmpty else { return nil }
        return .image(alt: alt, source: rawSource)
    }

    private static func parseTableDelimiterRow(_ line: String) -> [MarkdownTableAlignment]? {
        guard line.contains("|") || line.contains("-") else { return nil }
        let rawCells = splitTableRow(line)
        guard !rawCells.isEmpty else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(rawCells.count)
        for cell in rawCells {
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let startsColon = trimmed.hasPrefix(":")
            let endsColon = trimmed.hasSuffix(":")
            var core = trimmed
            if startsColon { core = String(core.dropFirst()) }
            if endsColon && !core.isEmpty { core = String(core.dropLast()) }
            guard !core.isEmpty && core.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if startsColon {
                alignments.append(.left)
            } else if endsColon {
                alignments.append(.right)
            } else {
                alignments.append(.none)
            }
        }
        return alignments
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed = String(trimmed.dropFirst())
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed = String(trimmed.dropLast())
        }

        var cells: [String] = []
        var current = ""
        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && chars[i + 1] == "|" {
                current.append("|")
                i += 2
                continue
            }
            if chars[i] == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(chars[i])
            }
            i += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseListItemStart(_ line: String) -> (ordered: Bool, rawText: String)? {
        let ns = line as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        if let match = unorderedListRegex.firstMatch(in: line, range: fullRange) {
            return (false, ns.substring(with: match.range(at: 1)))
        }
        if let match = orderedListRegex.firstMatch(in: line, range: fullRange) {
            return (true, ns.substring(with: match.range(at: 1)))
        }
        return nil
    }

    private static func makeListItem(from rawText: String) -> MarkdownListItem {
        if rawText.hasPrefix("[ ] ") {
            return MarkdownListItem(text: String(rawText.dropFirst(4)), isChecked: false)
        }
        if rawText.hasPrefix("[x] ") || rawText.hasPrefix("[X] ") {
            return MarkdownListItem(text: String(rawText.dropFirst(4)), isChecked: true)
        }
        if rawText == "[ ]" {
            return MarkdownListItem(text: "", isChecked: false)
        }
        if rawText == "[x]" || rawText == "[X]" {
            return MarkdownListItem(text: "", isChecked: true)
        }
        return MarkdownListItem(text: rawText, isChecked: nil)
    }

    // MARK: - Path Resolution Helpers

    private static func stripMarkdownLinkTitleAndQuery(_ raw: String) -> String {
        var pathPart = raw
        if pathPart.hasPrefix("<"), let closeAngle = pathPart.firstIndex(of: ">") {
            pathPart = String(pathPart[pathPart.index(after: pathPart.startIndex)..<closeAngle])
        } else {
            var prevWasWhitespace = false
            for idx in pathPart.indices {
                let ch = pathPart[idx]
                if (ch == "\"" || ch == "'") && prevWasWhitespace {
                    pathPart = String(pathPart[..<idx]).trimmingCharacters(in: .whitespaces)
                    break
                }
                prevWasWhitespace = ch.isWhitespace
            }
        }

        if let queryOrFragment = pathPart.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            pathPart = String(pathPart[..<queryOrFragment])
        }
        return pathPart.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func canonicalPath(for path: String) -> String? {
        guard let cString = realpath(path, nil) else { return nil }
        defer { free(cString) }
        return String(cString: cString)
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        if candidate == root { return true }
        let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(normalizedRoot)
    }
}
