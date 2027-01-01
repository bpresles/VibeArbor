import Foundation
import VibeArborContracts

/// Builds Fill-In-the-Middle (FIM) completion payloads, sanitizes returned completions,
/// and supports word-by-word (`⌥→`) and type-through ghost suggestion advancement.
public enum CopilotFIMPromptBuilder: Sendable {
    public static let maxPrefixCharacters = 8_000
    public static let maxSuffixCharacters = 4_000

    private static let languageMap: [String: String] = [
        "ts": "typescript",
        "mts": "typescript",
        "cts": "typescript",
        "tsx": "typescriptreact",
        "js": "javascript",
        "mjs": "javascript",
        "cjs": "javascript",
        "jsx": "javascriptreact",
        "swift": "swift",
        "rs": "rust",
        "py": "python",
        "go": "go",
        "html": "html",
        "htm": "html",
        "css": "css",
        "scss": "scss",
        "json": "json",
        "jsonc": "json",
        "md": "markdown",
        "mdx": "markdown",
        "markdown": "markdown",
        "yml": "yaml",
        "yaml": "yaml",
        "toml": "toml",
        "sh": "shellscript",
        "zsh": "shellscript",
        "bash": "shellscript",
        "svg": "xml",
        "sql": "sql",
    ]

    /// Builds a UTF-16 safe FIM request sliced around `cursorUTF16Offset`.
    public static func buildRequest(
        content: String,
        cursorUTF16Offset: Int,
        filePath: String,
        modelSetting: String
    ) -> CopilotCompletionRequest {
        let nsContent = content as NSString
        let totalLength = nsContent.length
        var safeCursor = min(max(0, cursorUTF16Offset), totalLength)

        // Never split a surrogate pair at the cursor boundary.
        if safeCursor > 0, safeCursor < totalLength,
           isHighSurrogate(nsContent.character(at: safeCursor - 1)),
           isLowSurrogate(nsContent.character(at: safeCursor)) {
            safeCursor -= 1
        }

        var prefixStart = max(0, safeCursor - maxPrefixCharacters)
        if prefixStart < safeCursor, isLowSurrogate(nsContent.character(at: prefixStart)) {
            prefixStart += 1
        }
        var prefixEnd = safeCursor
        if prefixEnd > prefixStart, isHighSurrogate(nsContent.character(at: prefixEnd - 1)) {
            prefixEnd -= 1
        }

        var suffixStart = safeCursor
        if suffixStart < totalLength, isLowSurrogate(nsContent.character(at: suffixStart)) {
            suffixStart += 1
        }
        var suffixEnd = min(totalLength, suffixStart + maxSuffixCharacters)
        if suffixEnd > suffixStart, isHighSurrogate(nsContent.character(at: suffixEnd - 1)) {
            suffixEnd -= 1
        }

        let prefix = prefixEnd > prefixStart
            ? nsContent.substring(with: NSRange(location: prefixStart, length: prefixEnd - prefixStart))
            : ""
        let suffix = suffixEnd > suffixStart
            ? nsContent.substring(with: NSRange(location: suffixStart, length: suffixEnd - suffixStart))
            : ""

        let trimmedModel = modelSetting.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelEngine: String
        if trimmedModel.isEmpty || trimmedModel.caseInsensitiveCompare("auto") == .orderedSame {
            modelEngine = ""
        } else {
            modelEngine = trimmedModel
        }

        let ext = (filePath as NSString).pathExtension.lowercased()
        let languageID = languageMap[ext] ?? "plaintext"

        return CopilotCompletionRequest(
            filePath: filePath,
            prefix: prefix,
            suffix: suffix,
            languageID: languageID,
            modelEngine: modelEngine
        )
    }

    /// Normalizes line endings, trims duplicated prefix/suffix boundary overlaps,
    /// and returns `""` when only whitespace remains.
    public static func sanitizeCompletion(
        _ raw: String,
        prefix: String,
        suffix: String
    ) -> String {
        var result = normalizeNewlines(raw)
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

        // Conservative leading prefix-tail echo removal: only strip an exact match of
        // the current line (or its leading-whitespace-trimmed form) when >= 2 chars.
        let normalizedPrefix = normalizeNewlines(prefix)
        let currentPrefixLine: String
        if let lastNewline = normalizedPrefix.lastIndex(of: "\n") {
            currentPrefixLine = String(normalizedPrefix[normalizedPrefix.index(after: lastNewline)...])
        } else {
            currentPrefixLine = normalizedPrefix
        }
        let trimmedLeadingPrefixLine = dropLeadingHorizontalWhitespace(currentPrefixLine)
        for candidate in [currentPrefixLine, trimmedLeadingPrefixLine] where candidate.count >= 2 {
            if result.hasPrefix(candidate) {
                result = String(result.dropFirst(candidate.count))
                break
            }
        }

        // Trim trailing overlap that duplicates the beginning of `suffix`.
        let normalizedSuffix = normalizeNewlines(suffix)
        if !normalizedSuffix.isEmpty && !result.isEmpty {
            let maxOverlap = min(result.count, min(normalizedSuffix.count, 256))
            if maxOverlap > 0 {
                for overlapLength in stride(from: maxOverlap, through: 1, by: -1) {
                    let suffixHead = normalizedSuffix.prefix(overlapLength)
                    if result.hasSuffix(suffixHead) {
                        result = String(result.dropLast(overlapLength))
                        break
                    }
                }
            }
        }

        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        return result
    }

    /// Strips leading and trailing Markdown code fences (` ```lang\n ... \n``` `)
    /// if a chat model wraps its inline completion in a fenced block.
    public static func stripMarkdownCodeFences(_ raw: String) -> String {
        let normalized = normalizeNewlines(raw)
        var startIndex = normalized.startIndex
        while startIndex < normalized.endIndex,
              normalized[startIndex] == " " || normalized[startIndex] == "\t" || normalized[startIndex] == "\n"
        {
            startIndex = normalized.index(after: startIndex)
        }

        let remainder = normalized[startIndex...]
        guard remainder.hasPrefix("```") else {
            return raw
        }

        var bodyStart = remainder.index(remainder.startIndex, offsetBy: 3)
        if let firstNewline = remainder[bodyStart...].firstIndex(of: "\n") {
            bodyStart = remainder.index(after: firstNewline)
        }

        var body = String(remainder[bodyStart...])

        // Trim trailing whitespace/newlines only to locate a closing fence at the end.
        var trimmedEnd = body.endIndex
        while trimmedEnd > body.startIndex {
            let prev = body.index(before: trimmedEnd)
            if body[prev] == " " || body[prev] == "\t" || body[prev] == "\n" {
                trimmedEnd = prev
            } else {
                break
            }
        }

        let beforeTrailingWhitespace = body[..<trimmedEnd]
        if beforeTrailingWhitespace.hasSuffix("```") {
            let fenceStart = beforeTrailingWhitespace.index(beforeTrailingWhitespace.endIndex, offsetBy: -3)
            var cutIndex = fenceStart
            if cutIndex > beforeTrailingWhitespace.startIndex {
                let prev = beforeTrailingWhitespace.index(before: cutIndex)
                if beforeTrailingWhitespace[prev] == "\n" {
                    cutIndex = prev
                }
            }
            body = String(beforeTrailingWhitespace[..<cutIndex])
        }

        return body
    }

    /// Returns the next logical word/token chunk for `⌥→` partial acceptance.
    /// Always returns a non-empty string when `remainingText` is non-empty.
    public static func nextWordChunk(in remainingText: String) -> String {
        guard !remainingText.isEmpty else {
            return ""
        }

        var index = remainingText.startIndex
        let first = remainingText[index]

        if first.isNewline {
            index = remainingText.index(after: index)
            while index < remainingText.endIndex, isHorizontalWhitespace(remainingText[index]) {
                index = remainingText.index(after: index)
            }
            return String(remainingText[..<index])
        }

        while index < remainingText.endIndex, isHorizontalWhitespace(remainingText[index]) {
            index = remainingText.index(after: index)
        }

        if index == remainingText.endIndex {
            return remainingText
        }

        let current = remainingText[index]
        if current.isNewline {
            return String(remainingText[..<index])
        }

        if isWordCharacter(current) {
            while index < remainingText.endIndex, isWordCharacter(remainingText[index]) {
                index = remainingText.index(after: index)
            }
            return String(remainingText[..<index])
        }

        // Consume one punctuation/symbol token run (e.g. `->`, `===`, `(`).
        while index < remainingText.endIndex {
            let ch = remainingText[index]
            if ch.isNewline || isHorizontalWhitespace(ch) || isWordCharacter(ch) {
                break
            }
            index = remainingText.index(after: index)
        }
        return String(remainingText[..<index])
    }

    /// Advances ghost text when the user types text matching the suggestion prefix.
    /// Returns `nil` when `insertedText` is empty or diverges from `remaining`.
    public static func advanceGhostText(remaining: String, insertedText: String) -> String? {
        guard !insertedText.isEmpty, remaining.hasPrefix(insertedText) else {
            return nil
        }
        return String(remaining.dropFirst(insertedText.count))
    }

    // MARK: - Helpers

    private static func isHighSurrogate(_ unit: unichar) -> Bool {
        (0xD800...0xDBFF).contains(unit)
    }

    private static func isLowSurrogate(_ unit: unichar) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }

    private static func normalizeNewlines(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func dropLeadingHorizontalWhitespace(_ text: String) -> String {
        var idx = text.startIndex
        while idx < text.endIndex, isHorizontalWhitespace(text[idx]) {
            idx = text.index(after: idx)
        }
        return String(text[idx...])
    }

    private static func isHorizontalWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }
}
