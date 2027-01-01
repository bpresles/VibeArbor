import Foundation

/// Token categories produced by `SyntaxLexicalScanner`.
public enum SyntaxLexicalTokenKind: Equatable, Hashable, Sendable {
    case string
    case comment
    case jsonPropertyKey
}

/// A non-overlapping lexical token measured in global UTF-16 offsets.
public struct SyntaxLexicalToken: Equatable, Hashable, Sendable {
    public let kind: SyntaxLexicalTokenKind
    public let range: EditorTextRange

    public init(kind: SyntaxLexicalTokenKind, range: EditorTextRange) {
        self.kind = kind
        self.range = range
    }
}

/// Language-specific lexical rules for scanning strings and comments in a single linear pass.
public enum SyntaxLexicalMode: Equatable, Hashable, Sendable {
    case javascript
    case swift
    case rust
    case python
    case go
    case json
    case yaml
    case css
    case toml
    case html
    case sql
    case shell
}

/// Linear O(N) left-to-right UTF-16 lexical scanner emitting non-overlapping strings,
/// comments, and JSON property keys so comment-like sequences inside strings
/// (e.g. `'../secondary/**'`, `'https://...'`) are never misclassified as comments.
public enum SyntaxLexicalScanner {
    private static let slash: UInt16 = 47         // /
    private static let star: UInt16 = 42          // *
    private static let singleQuote: UInt16 = 39   // '
    private static let doubleQuote: UInt16 = 34   // "
    private static let backtick: UInt16 = 96      // `
    private static let backslash: UInt16 = 92     // \
    private static let newline: UInt16 = 10       // \n
    private static let carriageReturn: UInt16 = 13 // \r
    private static let dollar: UInt16 = 36        // $
    private static let openBrace: UInt16 = 123    // {
    private static let closeBrace: UInt16 = 125   // }
    private static let colon: UInt16 = 58         // :
    private static let hash: UInt16 = 35          // #
    private static let dash: UInt16 = 45          // -
    private static let space: UInt16 = 32         // ' '
    private static let tab: UInt16 = 9            // \t
    private static let semicolon: UInt16 = 59     // ;
    private static let ampersand: UInt16 = 38     // &
    private static let pipe: UInt16 = 124         // |
    private static let openParen: UInt16 = 40     // (
    private static let closeParen: UInt16 = 41    // )
    private static let underscore: UInt16 = 95    // _
    private static let openBracket: UInt16 = 91   // [
    private static let comma: UInt16 = 44         // ,
    private static let letterB: UInt16 = 98       // b
    private static let letterF: UInt16 = 102      // f
    private static let letterR: UInt16 = 114      // r
    private static let letterU: UInt16 = 117      // u
    private static let letterX: UInt16 = 120      // x
    private static let lessThan: UInt16 = 60      // <
    private static let greaterThan: UInt16 = 62   // >
    private static let exclamation: UInt16 = 33   // !
    private static let questionMark: UInt16 = 63  // ?
    private static let scriptTagUnits: [UInt16] = [115, 99, 114, 105, 112, 116] // script
    private static let styleTagUnits: [UInt16] = [115, 116, 121, 108, 101]       // style

    /// Scans `text` (or the clamped UTF-16 sub-range `range`) and returns non-overlapping tokens
    /// with global UTF-16 offsets relative to the full `text`.
    public static func scan(
        _ text: String,
        in range: EditorTextRange? = nil,
        mode: SyntaxLexicalMode
    ) -> [SyntaxLexicalToken] {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return [] }

        let baseOffset: Int
        let sliceLength: Int
        if let range {
            guard range.length > 0, range.location < totalLength else { return [] }
            baseOffset = max(0, range.location)
            sliceLength = min(totalLength - baseOffset, range.length)
        } else {
            baseOffset = 0
            sliceLength = totalLength
        }
        guard sliceLength > 0 else { return [] }

        var units = [UInt16](repeating: 0, count: sliceLength)
        nsText.getCharacters(&units, range: NSRange(location: baseOffset, length: sliceLength))

        var tokens: [SyntaxLexicalToken] = []
        switch mode {
        case .javascript:
            scanJavaScript(units, baseOffset: baseOffset, into: &tokens)
        case .swift:
            scanSwift(units, baseOffset: baseOffset, into: &tokens)
        case .rust:
            scanRust(units, baseOffset: baseOffset, into: &tokens)
        case .python:
            scanPython(units, baseOffset: baseOffset, into: &tokens)
        case .go:
            scanGo(units, baseOffset: baseOffset, into: &tokens)
        case .json:
            scanJSON(units, baseOffset: baseOffset, into: &tokens)
        case .yaml:
            scanYAML(units, baseOffset: baseOffset, into: &tokens)
        case .css:
            scanCSS(units, baseOffset: baseOffset, into: &tokens)
        case .toml:
            scanTOML(units, baseOffset: baseOffset, into: &tokens)
        case .html:
            scanHTML(units, baseOffset: baseOffset, into: &tokens)
        case .sql:
            scanSQL(units, baseOffset: baseOffset, into: &tokens)
        case .shell:
            scanShell(units, baseOffset: baseOffset, into: &tokens)
        }
        return tokens
    }

    /// Replaces every UTF-16 code unit other than `\n` and `\r` inside a `.string` or `.comment`
    /// token with an ASCII space (`' '`), preserving exact line numbers (LF and CRLF) and UTF-16 offsets.
    public static func maskStringsAndComments(in text: String, mode: SyntaxLexicalMode) -> String {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return text }

        let tokens = scan(text, mode: mode)
        guard tokens.contains(where: { $0.kind == .string || $0.kind == .comment }) else {
            return text
        }

        var units = [UInt16](repeating: 0, count: totalLength)
        nsText.getCharacters(&units, range: NSRange(location: 0, length: totalLength))

        for token in tokens where token.kind == .string || token.kind == .comment {
            let start = max(0, token.range.location)
            let end = min(totalLength, token.range.upperBound)
            guard start < end else { continue }
            for idx in start..<end where units[idx] != newline && units[idx] != carriageReturn {
                units[idx] = space
            }
        }

        return String(utf16CodeUnits: units, count: totalLength)
    }

    // MARK: - Language Scanners

    private static func scanJavaScript(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        var inTemplateString = false
        var templateChunkStart = 0
        var templateBraceDepths: [Int] = []

        while i < count {
            if inTemplateString {
                let u = units[i]
                if u == backslash {
                    i = (i + 1 < count) ? i + 2 : count
                    continue
                }
                if u == backtick {
                    emit(.string, start: templateChunkStart, end: i + 1, baseOffset: baseOffset, into: &tokens)
                    inTemplateString = false
                    i += 1
                    continue
                }
                if u == dollar && i + 1 < count && units[i + 1] == openBrace {
                    emit(.string, start: templateChunkStart, end: i, baseOffset: baseOffset, into: &tokens)
                    templateBraceDepths.append(0)
                    inTemplateString = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            let u = units[i]
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: false)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }

            if u == singleQuote || u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: u, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }

            if u == backtick {
                inTemplateString = true
                templateChunkStart = i
                i += 1
                continue
            }

            if !templateBraceDepths.isEmpty {
                if u == openBrace {
                    templateBraceDepths[templateBraceDepths.count - 1] += 1
                } else if u == closeBrace {
                    let lastIndex = templateBraceDepths.count - 1
                    if templateBraceDepths[lastIndex] == 0 {
                        templateBraceDepths.removeLast()
                        inTemplateString = true
                        templateChunkStart = i + 1
                    } else {
                        templateBraceDepths[lastIndex] -= 1
                    }
                }
            }

            i += 1
        }

        if inTemplateString && templateChunkStart < count {
            emit(.string, start: templateChunkStart, end: count, baseOffset: baseOffset, into: &tokens)
        }
    }

    private static func scanSwift(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: true)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }
            if u == hash, let rawEnd = tryScanSwiftRawStringEnd(units, at: i) {
                emit(.string, start: i, end: rawEnd, baseOffset: baseOffset, into: &tokens)
                i = rawEnd
                continue
            }
            if u == doubleQuote {
                if hasTripleQuote(units, at: i, quote: doubleQuote) {
                    let end = scanTripleQuotedStringEnd(units, from: i + 3, quote: doubleQuote, backslashEscape: true)
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanRust(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: true)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }

            let precededByIdent = i > 0 && isASCIIIdentifierChar(units[i - 1])
            if !precededByIdent {
                if let rawEnd = tryScanRustRawStringEnd(units, at: i) {
                    emit(.string, start: i, end: rawEnd, baseOffset: baseOffset, into: &tokens)
                    i = rawEnd
                    continue
                }
                if u == letterB && i + 1 < count && units[i + 1] == doubleQuote {
                    let end = scanQuotedStringEnd(units, from: i + 2, quote: doubleQuote, allowNewline: true, backslashEscape: true)
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if u == letterB, i + 1 < count, units[i + 1] == singleQuote,
                   let charEnd = tryScanRustCharLiteralEnd(units, at: i + 1, allowUnicode: false)
                {
                    emit(.string, start: i, end: charEnd, baseOffset: baseOffset, into: &tokens)
                    i = charEnd
                    continue
                }
                if u == singleQuote, let charEnd = tryScanRustCharLiteralEnd(units, at: i) {
                    emit(.string, start: i, end: charEnd, baseOffset: baseOffset, into: &tokens)
                    i = charEnd
                    continue
                }
            }

            if u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: true, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }

            i += 1
        }
    }

    private static func scanJSON(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: false)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }
            if u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: false, backslashEscape: true)
                var peek = end
                while peek < count && isWhitespace(units[peek]) {
                    peek += 1
                }
                let kind: SyntaxLexicalTokenKind = (peek < count && units[peek] == colon) ? .jsonPropertyKey : .string
                emit(kind, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanCSS(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if (i == 0 || !isASCIIIdentifierChar(units[i - 1])),
               let unquotedURLEnd = tryScanCSSUnquotedURLEnd(units, at: i)
            {
                i = unquotedURLEnd
                continue
            }
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: false)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }
            if u == singleQuote || u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: u, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanTOML(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == hash {
                let end = scanLineCommentEnd(units, from: i + 1)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == doubleQuote {
                if hasTripleQuote(units, at: i, quote: doubleQuote) {
                    let end = scanTripleQuotedStringEnd(
                        units,
                        from: i + 3,
                        quote: doubleQuote,
                        backslashEscape: true,
                        allowExtraClosingQuotes: true
                    )
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == singleQuote {
                if hasTripleQuote(units, at: i, quote: singleQuote) {
                    let end = scanTripleQuotedStringEnd(
                        units,
                        from: i + 3,
                        quote: singleQuote,
                        backslashEscape: false,
                        allowExtraClosingQuotes: true
                    )
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                let end = scanQuotedStringEnd(units, from: i + 1, quote: singleQuote, allowNewline: false, backslashEscape: false)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanPython(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == hash {
                let end = scanLineCommentEnd(units, from: i + 1)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            let precededByIdent = i > 0 && isASCIIIdentifierChar(units[i - 1])
            if !precededByIdent, let prefixedEnd = tryScanPythonPrefixedStringEnd(units, at: i) {
                emit(.string, start: i, end: prefixedEnd, baseOffset: baseOffset, into: &tokens)
                i = prefixedEnd
                continue
            }
            if u == doubleQuote || u == singleQuote {
                if hasTripleQuote(units, at: i, quote: u) {
                    let end = scanTripleQuotedStringEnd(units, from: i + 3, quote: u, backslashEscape: true)
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                let end = scanQuotedStringEnd(units, from: i + 1, quote: u, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanGo(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == slash && i + 1 < count {
                let next = units[i + 1]
                if next == slash {
                    let end = scanLineCommentEnd(units, from: i + 2)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if next == star {
                    let end = scanBlockCommentEnd(units, from: i + 2, nested: false)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
            }
            if u == doubleQuote || u == singleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: u, allowNewline: false, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == backtick {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: backtick, allowNewline: true, backslashEscape: false)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanYAML(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == hash && (i == 0 || isWhitespace(units[i - 1])) {
                let end = scanLineCommentEnd(units, from: i + 1)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if (u == singleQuote || u == doubleQuote) && (i == 0 || isYAMLQuotedScalarPreceder(units[i - 1])) {
                if u == singleQuote {
                    let end = scanDoubledSingleQuoteStringEnd(units, from: i + 1)
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                } else {
                    let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: true, backslashEscape: true)
                    emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                }
                continue
            }
            i += 1
        }
    }

    private static func scanHTML(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        var inTag = false
        var currentOpeningRawTag: [UInt16]?
        var rawTextEndTag: [UInt16]?
        var lastNonWhitespaceUnitInTag: UInt16 = 0

        while i < count {
            let u = units[i]
            if let expectedRawEnd = rawTextEndTag {
                if u == lessThan,
                   i + 1 < count,
                   units[i + 1] == slash,
                   let tagCloseIndex = matchHTMLClosingRawTagEnd(units, at: i + 2, tagLowerUnits: expectedRawEnd)
                {
                    rawTextEndTag = nil
                    i = tagCloseIndex + 1
                    continue
                }
                i += 1
                continue
            }

            if !inTag {
                if u == lessThan && i + 3 < count
                    && units[i + 1] == exclamation
                    && units[i + 2] == dash
                    && units[i + 3] == dash
                {
                    let end = scanHTMLCommentEnd(units, from: i + 4)
                    emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                    i = end
                    continue
                }
                if u == lessThan && i + 1 < count && isHTMLTagStartChar(units[i + 1]) {
                    inTag = true
                    lastNonWhitespaceUnitInTag = 0
                    currentOpeningRawTag = detectHTMLOpeningRawTag(units, nameStart: i + 1)
                }
                i += 1
                continue
            }

            if u == singleQuote || u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: u, allowNewline: true, backslashEscape: false)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                lastNonWhitespaceUnitInTag = u
                i = end
                continue
            }
            if u == greaterThan {
                inTag = false
                if let rawTag = currentOpeningRawTag, lastNonWhitespaceUnitInTag != slash {
                    rawTextEndTag = rawTag
                }
                currentOpeningRawTag = nil
                lastNonWhitespaceUnitInTag = 0
                i += 1
                continue
            }
            if !isWhitespace(u) {
                lastNonWhitespaceUnitInTag = u
            }
            i += 1
        }
    }

    private static func scanSQL(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == dash && i + 1 < count && units[i + 1] == dash {
                let end = scanLineCommentEnd(units, from: i + 2)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == slash && i + 1 < count && units[i + 1] == star {
                let end = scanBlockCommentEnd(units, from: i + 2, nested: false)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == singleQuote {
                let end = scanDoubledSingleQuoteStringEnd(units, from: i + 1)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    private static func scanShell(
        _ units: [UInt16],
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        let count = units.count
        var i = 0
        while i < count {
            let u = units[i]
            if u == hash && (i == 0 || isShellCommentPreceder(units[i - 1])) {
                let end = scanLineCommentEnd(units, from: i + 1)
                emit(.comment, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == singleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: singleQuote, allowNewline: true, backslashEscape: false)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            if u == doubleQuote {
                let end = scanQuotedStringEnd(units, from: i + 1, quote: doubleQuote, allowNewline: true, backslashEscape: true)
                emit(.string, start: i, end: end, baseOffset: baseOffset, into: &tokens)
                i = end
                continue
            }
            i += 1
        }
    }

    // MARK: - Primitive Helpers

    private static func emit(
        _ kind: SyntaxLexicalTokenKind,
        start: Int,
        end: Int,
        baseOffset: Int,
        into tokens: inout [SyntaxLexicalToken]
    ) {
        guard end > start else { return }
        tokens.append(
            SyntaxLexicalToken(
                kind: kind,
                range: EditorTextRange(location: baseOffset + start, length: end - start)
            )
        )
    }

    private static func scanLineCommentEnd(_ units: [UInt16], from start: Int) -> Int {
        var j = start
        let count = units.count
        while j < count && units[j] != newline && units[j] != carriageReturn {
            j += 1
        }
        return j
    }

    private static func scanBlockCommentEnd(_ units: [UInt16], from start: Int, nested: Bool) -> Int {
        var j = start
        var depth = 1
        let count = units.count
        while j < count {
            if nested && units[j] == slash && j + 1 < count && units[j + 1] == star {
                depth += 1
                j += 2
                continue
            }
            if units[j] == star && j + 1 < count && units[j + 1] == slash {
                depth -= 1
                j += 2
                if depth == 0 {
                    return j
                }
                continue
            }
            j += 1
        }
        return count
    }

    private static func scanQuotedStringEnd(
        _ units: [UInt16],
        from start: Int,
        quote: UInt16,
        allowNewline: Bool,
        backslashEscape: Bool
    ) -> Int {
        var j = start
        let count = units.count
        while j < count {
            let u = units[j]
            if backslashEscape && u == backslash {
                if j + 2 < count && units[j + 1] == carriageReturn && units[j + 2] == newline {
                    j += 3
                } else {
                    j = (j + 1 < count) ? j + 2 : count
                }
                continue
            }
            if !allowNewline && (u == newline || u == carriageReturn) {
                return j
            }
            if u == quote {
                return j + 1
            }
            j += 1
        }
        return count
    }

    private static func hasTripleQuote(_ units: [UInt16], at index: Int, quote: UInt16) -> Bool {
        index + 2 < units.count
            && units[index] == quote
            && units[index + 1] == quote
            && units[index + 2] == quote
    }

    private static func scanTripleQuotedStringEnd(
        _ units: [UInt16],
        from start: Int,
        quote: UInt16,
        backslashEscape: Bool,
        allowExtraClosingQuotes: Bool = false
    ) -> Int {
        var j = start
        let count = units.count
        while j < count {
            if backslashEscape && units[j] == backslash {
                if j + 2 < count && units[j + 1] == carriageReturn && units[j + 2] == newline {
                    j += 3
                } else {
                    j = (j + 1 < count) ? j + 2 : count
                }
                continue
            }
            if hasTripleQuote(units, at: j, quote: quote) {
                var end = j + 3
                if allowExtraClosingQuotes {
                    var extra = 0
                    while extra < 2 && end < count && units[end] == quote {
                        end += 1
                        extra += 1
                    }
                }
                return end
            }
            j += 1
        }
        return count
    }

    private static func tryScanSwiftRawStringEnd(_ units: [UInt16], at index: Int) -> Int? {
        let count = units.count
        var j = index
        var hashCount = 0
        while j < count && units[j] == hash {
            hashCount += 1
            j += 1
        }
        guard hashCount >= 1, j < count, units[j] == doubleQuote else { return nil }

        let isMultiline = hasTripleQuote(units, at: j, quote: doubleQuote)
        let delimiterLen = isMultiline ? 3 : 1
        j += delimiterLen

        while j < count {
            if !isMultiline && (units[j] == newline || units[j] == carriageReturn) {
                return j
            }
            let matchesDelimiter = isMultiline
                ? hasTripleQuote(units, at: j, quote: doubleQuote)
                : units[j] == doubleQuote
            if matchesDelimiter {
                var matchedHashes = 0
                while matchedHashes < hashCount
                    && j + delimiterLen + matchedHashes < count
                    && units[j + delimiterLen + matchedHashes] == hash
                {
                    matchedHashes += 1
                }
                if matchedHashes == hashCount {
                    return j + delimiterLen + hashCount
                }
            }
            j += 1
        }
        return count
    }

    private static func tryScanCSSUnquotedURLEnd(_ units: [UInt16], at index: Int) -> Int? {
        let count = units.count
        guard index + 4 <= count else { return nil }
        let c0 = units[index] | 32
        let c1 = units[index + 1] | 32
        let c2 = units[index + 2] | 32
        guard c0 == 117, c1 == 114, c2 == 108, units[index + 3] == openParen else {
            return nil
        }
        var j = index + 4
        while j < count && isWhitespace(units[j]) {
            j += 1
        }
        guard j < count, units[j] != singleQuote, units[j] != doubleQuote else {
            return nil
        }
        while j < count && units[j] != closeParen && units[j] != newline && units[j] != carriageReturn {
            j += 1
        }
        return j < count && units[j] == closeParen ? j + 1 : j
    }

    private static func tryScanRustRawStringEnd(_ units: [UInt16], at index: Int) -> Int? {
        let count = units.count
        var j = index
        if units[j] == letterB {
            j += 1
            guard j < count, units[j] == letterR else { return nil }
        } else if units[j] != letterR {
            return nil
        }

        j += 1
        var hashCount = 0
        while j < count && units[j] == hash {
            hashCount += 1
            j += 1
        }
        guard j < count && units[j] == doubleQuote else { return nil }

        j += 1
        while j < count {
            if units[j] == doubleQuote {
                var matchedHashes = 0
                while matchedHashes < hashCount
                    && j + 1 + matchedHashes < count
                    && units[j + 1 + matchedHashes] == hash
                {
                    matchedHashes += 1
                }
                if matchedHashes == hashCount {
                    return j + 1 + hashCount
                }
            }
            j += 1
        }
        return count
    }

    private static func tryScanRustCharLiteralEnd(
        _ units: [UInt16],
        at index: Int,
        allowUnicode: Bool = true
    ) -> Int? {
        let count = units.count
        let j = index + 1
        guard j < count else { return nil }
        let u = units[j]
        if u == newline || u == carriageReturn || u == singleQuote {
            return nil
        }
        if u == backslash {
            let esc = j + 1
            guard esc < count else { return nil }
            let escUnit = units[esc]
            if escUnit == letterX {
                guard esc + 3 < count,
                      isASCIIHexDigit(units[esc + 1]),
                      isASCIIHexDigit(units[esc + 2]),
                      units[esc + 3] == singleQuote
                else {
                    return nil
                }
                return esc + 4
            }
            if escUnit == letterU {
                guard allowUnicode, esc + 1 < count, units[esc + 1] == openBrace else { return nil }
                var k = esc + 2
                var hexDigits = 0
                while k < count && units[k] != closeBrace {
                    if isASCIIHexDigit(units[k]) {
                        hexDigits += 1
                    } else if units[k] != underscore {
                        return nil
                    }
                    k += 1
                }
                guard hexDigits >= 1,
                      k + 1 < count,
                      units[k] == closeBrace,
                      units[k + 1] == singleQuote
                else {
                    return nil
                }
                return k + 2
            }
            guard escUnit != newline,
                  escUnit != carriageReturn,
                  esc + 1 < count,
                  units[esc + 1] == singleQuote
            else {
                return nil
            }
            return esc + 2
        }

        if !allowUnicode && u >= 128 {
            return nil
        }

        let charEnd: Int
        if (0xD800...0xDBFF).contains(u),
           j + 1 < count,
           (0xDC00...0xDFFF).contains(units[j + 1])
        {
            charEnd = j + 2
        } else {
            charEnd = j + 1
        }
        guard charEnd < count && units[charEnd] == singleQuote else { return nil }
        return charEnd + 1
    }

    private static func tryScanPythonPrefixedStringEnd(_ units: [UInt16], at index: Int) -> Int? {
        let count = units.count
        guard index + 1 < count else { return nil }
        let c0 = units[index] | 32
        let quoteIndex: Int
        if c0 == letterR || c0 == letterF || c0 == letterB || c0 == letterU {
            let next = units[index + 1]
            if next == singleQuote || next == doubleQuote {
                quoteIndex = index + 1
            } else if index + 2 < count {
                let c1 = next | 32
                let isValidPair = (c0 == letterR && (c1 == letterF || c1 == letterB))
                    || (c0 == letterF && c1 == letterR)
                    || (c0 == letterB && c1 == letterR)
                let afterPair = units[index + 2]
                guard isValidPair, afterPair == singleQuote || afterPair == doubleQuote else {
                    return nil
                }
                quoteIndex = index + 2
            } else {
                return nil
            }
        } else {
            return nil
        }

        let quote = units[quoteIndex]
        if hasTripleQuote(units, at: quoteIndex, quote: quote) {
            return scanTripleQuotedStringEnd(units, from: quoteIndex + 3, quote: quote, backslashEscape: true)
        }
        return scanQuotedStringEnd(units, from: quoteIndex + 1, quote: quote, allowNewline: false, backslashEscape: true)
    }

    private static func isYAMLQuotedScalarPreceder(_ u: UInt16) -> Bool {
        isWhitespace(u)
            || u == colon
            || u == dash
            || u == openBracket
            || u == openBrace
            || u == comma
    }

    private static func detectHTMLOpeningRawTag(_ units: [UInt16], nameStart: Int) -> [UInt16]? {
        let count = units.count
        for candidate in [scriptTagUnits, styleTagUnits] {
            let len = candidate.count
            guard nameStart + len <= count else { continue }
            var matched = true
            for offset in 0..<len where (units[nameStart + offset] | 32) != candidate[offset] {
                matched = false
                break
            }
            guard matched else { continue }
            if nameStart + len == count {
                return candidate
            }
            let boundary = units[nameStart + len]
            if isWhitespace(boundary) || boundary == greaterThan || boundary == slash {
                return candidate
            }
        }
        return nil
    }

    private static func matchHTMLClosingRawTagEnd(
        _ units: [UInt16],
        at nameStart: Int,
        tagLowerUnits: [UInt16]
    ) -> Int? {
        let count = units.count
        let len = tagLowerUnits.count
        guard nameStart + len < count else { return nil }
        for offset in 0..<len where (units[nameStart + offset] | 32) != tagLowerUnits[offset] {
            return nil
        }
        var j = nameStart + len
        let boundary = units[j]
        guard isWhitespace(boundary) || boundary == greaterThan || boundary == slash else {
            return nil
        }
        while j < count && units[j] != greaterThan {
            j += 1
        }
        return j < count && units[j] == greaterThan ? j : nil
    }

    private static func scanDoubledSingleQuoteStringEnd(_ units: [UInt16], from start: Int) -> Int {
        var j = start
        let count = units.count
        while j < count {
            if units[j] == singleQuote {
                if j + 1 < count && units[j + 1] == singleQuote {
                    j += 2
                    continue
                }
                return j + 1
            }
            j += 1
        }
        return count
    }

    private static func scanHTMLCommentEnd(_ units: [UInt16], from start: Int) -> Int {
        var j = start
        let count = units.count
        while j + 2 < count {
            if units[j] == dash && units[j + 1] == dash && units[j + 2] == greaterThan {
                return j + 3
            }
            j += 1
        }
        return count
    }

    private static func isHTMLTagStartChar(_ u: UInt16) -> Bool {
        (65...90).contains(u)        // A-Z
            || (97...122).contains(u) // a-z
            || u == slash
            || u == exclamation
            || u == questionMark
    }

    private static func isASCIIIdentifierChar(_ u: UInt16) -> Bool {
        (48...57).contains(u)        // 0-9
            || (65...90).contains(u) // A-Z
            || (97...122).contains(u) // a-z
            || u == underscore
    }

    private static func isASCIIHexDigit(_ u: UInt16) -> Bool {
        (48...57).contains(u)        // 0-9
            || (65...70).contains(u) // A-F
            || (97...102).contains(u) // a-f
    }

    private static func isWhitespace(_ u: UInt16) -> Bool {
        u == space || u == tab || u == newline || u == carriageReturn
    }

    private static func isShellCommentPreceder(_ u: UInt16) -> Bool {
        isWhitespace(u)
            || u == semicolon
            || u == ampersand
            || u == pipe
            || u == openParen
            || u == closeParen
    }
}
