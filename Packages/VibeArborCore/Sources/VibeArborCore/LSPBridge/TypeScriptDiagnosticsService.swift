import Darwin
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Lightweight, offline TypeScript/JavaScript/JSON syntax analyzer, completion provider,
/// and sandbox-safe workspace text search service backed by Apple `JavaScriptCore`.
public struct TypeScriptDiagnosticsService: Sendable {
    private static let supportedTSJSExtensions: Set<String> = [
        "ts", "tsx", "js", "jsx", "mjs", "cjs",
    ]
    private static let maxSearchFileSizeBytes: Int64 = 2 * 1024 * 1024
    private static let skippedDirectoryNames: Set<String> = [
        ".git", "node_modules", ".bun",
    ]

    /// Measures once at runtime how many header lines `JavaScriptCore`'s `new Function` wrapper prepends.
    private static let jsFunctionLineOffset: Int = {
        guard let ctx = JSContext() else { return 0 }
        var reportedLine = 0
        ctx.exceptionHandler = { _, exc in
            reportedLine = Int(exc?.objectForKeyedSubscript("line")?.toInt32() ?? 0)
        }
        ctx.setObject("/*1*/\n/*2*/\nconst =;", forKeyedSubscript: "__vaProbe" as NSString)
        _ = ctx.evaluateScript("new Function(__vaProbe);")
        return reportedLine >= 3 ? (reportedLine - 3) : 0
    }()

    public init() {}

    // MARK: - Diagnostics

    /// Analyzes a file's contents for syntax errors (balanced delimiters, literals, JSON, and JS/TS parsing).
    /// Returns an empty array for clean valid TypeScript, JavaScript, or JSON.
    public func analyze(filePath: String, content: String) -> [EditorDiagnostic] {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()

        if ext == "json" {
            return analyzeJSON(filePath: filePath, content: content)
        }

        guard Self.supportedTSJSExtensions.contains(ext) else {
            return []
        }

        let scannerDiagnostics = DelimiterAndLiteralScanner.scan(filePath: filePath, content: content)
        if !scannerDiagnostics.isEmpty {
            return scannerDiagnostics
        }

        let isJSXFile = (ext == "tsx" || ext == "jsx")
        return analyzeWithJavaScriptCore(
            filePath: filePath,
            content: content,
            isJSXFile: isJSXFile
        )
    }

    // MARK: - Completions

    /// Returns deduplicated keyword and document-identifier completion items matching `prefix`.
    public func completions(
        for prefix: String,
        in content: String,
        filePath: String
    ) -> [EditorCompletionItem] {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        let keywords = Self.keywords(forExtension: ext)
        let identifiers = Self.extractIdentifiers(from: content)
        let normalizedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerPrefix = normalizedPrefix.lowercased()

        var seen = Set<String>()
        var items: [EditorCompletionItem] = []

        for keyword in keywords {
            if !lowerPrefix.isEmpty && !keyword.lowercased().hasPrefix(lowerPrefix) {
                continue
            }
            if seen.insert(keyword).inserted {
                items.append(
                    EditorCompletionItem(
                        id: "keyword:\(keyword)",
                        label: keyword,
                        insertText: keyword,
                        detail: "Keyword",
                        kind: "keyword"
                    )
                )
            }
        }

        for ident in identifiers {
            if !lowerPrefix.isEmpty && !ident.lowercased().hasPrefix(lowerPrefix) {
                continue
            }
            if seen.insert(ident).inserted {
                items.append(
                    EditorCompletionItem(
                        id: "identifier:\(ident)",
                        label: ident,
                        insertText: ident,
                        detail: "Document symbol",
                        kind: "identifier"
                    )
                )
            }
        }

        items.sort { lhs, rhs in
            if !normalizedPrefix.isEmpty {
                let lhsExact = lhs.label.hasPrefix(normalizedPrefix)
                let rhsExact = rhs.label.hasPrefix(normalizedPrefix)
                if lhsExact != rhsExact {
                    return lhsExact
                }
            }
            if lhs.kind != rhs.kind {
                return lhs.kind == "keyword"
            }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }

        if items.count > 64 {
            return Array(items.prefix(64))
        }
        return items
    }

    // MARK: - Workspace Search

    /// Recursively searches UTF-8 text files inside `rootPath` for `query`.
    /// Skips `.git`, `node_modules`, `.bun`, binary files, files larger than 2 MB,
    /// and strictly rejects any symlinks resolving outside `rootPath`.
    public func searchWorkspace(
        rootPath: String,
        query: String,
        maxResults: Int = 100
    ) -> [WorkspaceSearchMatch] {
        guard !query.isEmpty, maxResults > 0 else { return [] }
        guard let canonicalRoot = Self.canonicalPath(for: rootPath) else { return [] }

        var rootStat = stat()
        guard lstat(canonicalRoot, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR
        else {
            return []
        }

        var matches: [WorkspaceSearchMatch] = []
        var visitedDirectories = Set<DirectoryIdentity>()
        visitedDirectories.insert(DirectoryIdentity(device: rootStat.st_dev, inode: rootStat.st_ino))

        var directoryQueue: [String] = [canonicalRoot]
        let fileManager = FileManager.default

        while !directoryQueue.isEmpty && matches.count < maxResults {
            let currentDir = directoryQueue.removeFirst()
            guard let entries = try? fileManager.contentsOfDirectory(atPath: currentDir) else {
                continue
            }

            for entry in entries.sorted() {
                if matches.count >= maxResults { break }
                if Self.skippedDirectoryNames.contains(entry) { continue }

                let candidatePath = (currentDir as NSString).appendingPathComponent(entry)
                var linkStat = stat()
                guard lstat(candidatePath, &linkStat) == 0 else { continue }

                let fileType = linkStat.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    guard let resolved = Self.canonicalPath(for: candidatePath),
                          Self.isPath(resolved, insideRoot: canonicalRoot)
                    else {
                        // Reject broken symlinks or symlinks escaping `rootPath`.
                        continue
                    }

                    var targetStat = stat()
                    guard stat(resolved, &targetStat) == 0 else { continue }
                    let targetType = targetStat.st_mode & S_IFMT
                    if targetType == S_IFDIR {
                        let identity = DirectoryIdentity(device: targetStat.st_dev, inode: targetStat.st_ino)
                        if visitedDirectories.insert(identity).inserted {
                            directoryQueue.append(resolved)
                        }
                    } else if targetType == S_IFREG {
                        Self.scanFile(
                            atPath: resolved,
                            sizeBytes: Int64(targetStat.st_size),
                            query: query,
                            maxResults: maxResults,
                            matches: &matches
                        )
                    }
                } else if fileType == S_IFDIR {
                    let identity = DirectoryIdentity(device: linkStat.st_dev, inode: linkStat.st_ino)
                    if visitedDirectories.insert(identity).inserted {
                        directoryQueue.append(candidatePath)
                    }
                } else if fileType == S_IFREG {
                    Self.scanFile(
                        atPath: candidatePath,
                        sizeBytes: Int64(linkStat.st_size),
                        query: query,
                        maxResults: maxResults,
                        matches: &matches
                    )
                }
            }
        }

        return matches
    }

    // MARK: - JSON Analysis

    private func analyzeJSON(filePath: String, content: String) -> [EditorDiagnostic] {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [
                EditorDiagnostic(
                    filePath: filePath,
                    line: 1,
                    column: 1,
                    severity: .error,
                    message: "Empty JSON document",
                    source: "json-parser"
                ),
            ]
        }

        let data = Data(content.utf8)
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return []
        } catch let error as NSError {
            let debugMessage = (error.userInfo[NSDebugDescriptionErrorKey] as? String)
                ?? error.localizedDescription
            let (line, column) = Self.extractJSONLocation(from: debugMessage, content: content)
            return [
                EditorDiagnostic(
                    filePath: filePath,
                    line: line,
                    column: column,
                    severity: .error,
                    message: debugMessage,
                    source: "json-parser"
                ),
            ]
        }
    }

    private static func extractJSONLocation(from message: String, content: String) -> (line: Int, column: Int) {
        if let lineColRegex = try? NSRegularExpression(pattern: #"line\s+(\d+),\s*column\s+(\d+)"#),
           let match = lineColRegex.firstMatch(in: message, range: NSRange(location: 0, length: message.utf16.count))
        {
            let ns = message as NSString
            let line = Int(ns.substring(with: match.range(at: 1))) ?? 1
            let col = Int(ns.substring(with: match.range(at: 2))) ?? 1
            return (max(1, line), max(1, col))
        }

        if let charRegex = try? NSRegularExpression(pattern: #"character\s+(\d+)"#),
           let match = charRegex.firstMatch(in: message, range: NSRange(location: 0, length: message.utf16.count))
        {
            let ns = message as NSString
            let charOffset = Int(ns.substring(with: match.range(at: 1))) ?? 0
            return lineAndColumn(atUTF16Offset: charOffset, in: content)
        }

        return (1, 1)
    }

    private static func lineAndColumn(atUTF16Offset offset: Int, in content: String) -> (line: Int, column: Int) {
        let clamped = max(0, min(offset, content.utf16.count))
        var line = 1
        var col = 1
        var count = 0
        for codeUnit in content.utf16 {
            if count >= clamped { break }
            if codeUnit == 0x0A {
                line += 1
                col = 1
            } else {
                col += 1
            }
            count += 1
        }
        return (line, col)
    }

    // MARK: - JavaScriptCore Syntax-Only Analysis

    private func analyzeWithJavaScriptCore(
        filePath: String,
        content: String,
        isJSXFile: Bool
    ) -> [EditorDiagnostic] {
        let strippedJS = LinePreservingTypeScriptStripper.strip(content)
        guard let context = JSContext() else { return [] }

        var syntaxError: (line: Int, column: Int, message: String)?
        context.exceptionHandler = { _, exception in
            let message = exception?.toString() ?? "SyntaxError"
            let rawLine = Int(exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0)
            let rawCol = Int(exception?.objectForKeyedSubscript("column")?.toInt32() ?? 1)
            let lineCount = max(1, content.split(separator: "\n", omittingEmptySubsequences: false).count)

            let adjustedLine: Int
            if rawLine > Self.jsFunctionLineOffset {
                adjustedLine = min(lineCount, rawLine - Self.jsFunctionLineOffset)
            } else {
                adjustedLine = max(1, min(lineCount, rawLine))
            }
            syntaxError = (adjustedLine, max(1, rawCol), message)
        }

        context.setObject(strippedJS, forKeyedSubscript: "__vaSource" as NSString)
        // Strictly parse with `new Function(__vaSource)` — never invoke the returned function.
        _ = context.evaluateScript("new Function(__vaSource);")

        guard let syntaxError else { return [] }

        // JSX syntax (e.g., `<div>...</div>`) is not native ECMAScript in `new Function`.
        // Avoid false-positive syntax errors caused solely by JSX `<` tokens in `.tsx`/`.jsx` files.
        if isJSXFile,
           syntaxError.message.contains("Unexpected token '<'") || syntaxError.message.contains("Unexpected identifier"),
           Self.containsLikelyJSX(content)
        {
            return []
        }

        return [
            EditorDiagnostic(
                filePath: filePath,
                line: syntaxError.line,
                column: syntaxError.column,
                severity: .error,
                message: syntaxError.message,
                source: "jsc-syntax"
            ),
        ]
    }

    private static func containsLikelyJSX(_ content: String) -> Bool {
        content.range(of: #"<[A-Za-z_][A-Za-z0-9_.]*(\s[^>]*)?/?>|<>|</[A-Za-z_]"#, options: .regularExpression) != nil
    }

    // MARK: - Search Helpers

    private struct DirectoryIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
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

    private static func scanFile(
        atPath path: String,
        sizeBytes: Int64,
        query: String,
        maxResults: Int,
        matches: inout [WorkspaceSearchMatch]
    ) {
        guard sizeBytes >= 0, sizeBytes <= maxSearchFileSizeBytes else { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else {
            return
        }
        // Skip binary files containing NUL bytes in the inspected header.
        let prefixCount = min(data.count, 8192)
        if data.prefix(prefixCount).contains(0) {
            return
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return
        }

        var lineNumber = 1
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if matches.count >= maxResults { break }
            if rawLine.range(of: query, options: .caseInsensitive) != nil {
                matches.append(
                    WorkspaceSearchMatch(
                        filePath: path,
                        line: lineNumber,
                        preview: rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
            }
            lineNumber += 1
        }
    }

    // MARK: - Completion Helpers

    private static func extractIdentifiers(from content: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\b[A-Za-z_$][A-Za-z0-9_$]{1,}\b"#) else {
            return []
        }
        let ns = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            let token = ns.substring(with: match.range)
            if seen.insert(token).inserted {
                result.append(token)
                if result.count >= 500 { break }
            }
        }
        return result
    }

    private static func keywords(forExtension ext: String) -> [String] {
        switch ext {
        case "ts", "tsx", "js", "jsx", "mjs", "cjs":
            return [
                "any", "Array", "as", "async", "await", "boolean", "break", "case", "catch",
                "class", "console", "const", "continue", "debugger", "default", "delete", "do",
                "else", "enum", "export", "extends", "false", "finally", "for", "function", "if",
                "implements", "import", "in", "instanceof", "interface", "let", "never", "new",
                "null", "number", "of", "Partial", "private", "Promise", "protected", "public",
                "readonly", "Record", "Required", "return", "static", "string", "super", "switch",
                "this", "throw", "true", "try", "type", "typeof", "undefined", "unknown", "var",
                "void", "while", "yield",
            ]
        case "swift":
            return [
                "actor", "async", "await", "Binding", "class", "deinit", "else", "enum",
                "extension", "false", "fileprivate", "for", "func", "guard", "if", "import",
                "in", "init", "internal", "let", "MainActor", "nil", "override", "private",
                "protocol", "public", "return", "self", "Self", "Sendable", "State", "static",
                "struct", "switch", "throw", "throws", "true", "try", "var", "View", "where",
                "while",
            ]
        case "rs":
            return [
                "as", "async", "await", "break", "const", "continue", "crate", "else", "enum",
                "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match",
                "mod", "move", "mut", "Option", "pub", "ref", "Result", "return", "self", "Self",
                "static", "String", "struct", "super", "trait", "true", "type", "unsafe", "use",
                "Vec", "where", "while",
            ]
        default:
            return []
        }
    }
}

// MARK: - Balanced Delimiter & Literal Scanner

private enum DelimiterAndLiteralScanner {
    private struct OpenDelimiter {
        let char: Character
        let line: Int
        let column: Int
        let isTemplateInterpolation: Bool
    }

    private enum LexerMode {
        case code
        case singleQuote(startLine: Int, startColumn: Int)
        case doubleQuote(startLine: Int, startColumn: Int)
        case templateLiteral(startLine: Int, startColumn: Int)
        case lineComment
        case blockComment(startLine: Int, startColumn: Int)
        case regexLiteral(inCharClass: Bool)
    }

    private static let regexPrecedingKeywords: Set<String> = [
        "return", "throw", "case", "delete", "typeof", "void", "yield",
        "await", "in", "of", "else", "do",
    ]

    static func scan(filePath: String, content: String) -> [EditorDiagnostic] {
        let chars = Array(content)
        let count = chars.count
        var diagnostics: [EditorDiagnostic] = []

        var stack: [OpenDelimiter] = []
        var mode: LexerMode = .code
        var regexAllowed = true
        var lastWord = ""

        var line = 1
        var column = 1
        var index = 0

        func advance(_ c: Character) {
            if c == "\n" {
                line += 1
                column = 1
            } else {
                column += 1
            }
        }

        while index < count {
            let c = chars[index]
            let next: Character? = (index + 1 < count) ? chars[index + 1] : nil

            switch mode {
            case .lineComment:
                if c == "\n" {
                    mode = .code
                    regexAllowed = true
                }
                advance(c)
                index += 1

            case let .blockComment(startLine, startColumn):
                if c == "*" && next == "/" {
                    advance(c)
                    advance("/")
                    index += 2
                    mode = .code
                } else {
                    advance(c)
                    index += 1
                }
                if index >= count, case .blockComment = mode {
                    diagnostics.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: startLine,
                            column: startColumn,
                            severity: .error,
                            message: "Unterminated block comment",
                            source: "ts-scanner"
                        )
                    )
                }

            case let .singleQuote(startLine, startColumn):
                if c == "\\" {
                    advance(c)
                    index += 1
                    if index < count {
                        advance(chars[index])
                        index += 1
                    }
                } else if c == "'" {
                    mode = .code
                    regexAllowed = false
                    advance(c)
                    index += 1
                } else if c == "\n" {
                    diagnostics.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: startLine,
                            column: startColumn,
                            severity: .error,
                            message: "Unterminated string literal",
                            source: "ts-scanner"
                        )
                    )
                    mode = .code
                    regexAllowed = true
                    advance(c)
                    index += 1
                } else {
                    advance(c)
                    index += 1
                }

            case let .doubleQuote(startLine, startColumn):
                if c == "\\" {
                    advance(c)
                    index += 1
                    if index < count {
                        advance(chars[index])
                        index += 1
                    }
                } else if c == "\"" {
                    mode = .code
                    regexAllowed = false
                    advance(c)
                    index += 1
                } else if c == "\n" {
                    diagnostics.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: startLine,
                            column: startColumn,
                            severity: .error,
                            message: "Unterminated string literal",
                            source: "ts-scanner"
                        )
                    )
                    mode = .code
                    regexAllowed = true
                    advance(c)
                    index += 1
                } else {
                    advance(c)
                    index += 1
                }

            case let .templateLiteral(startLine, startColumn):
                if c == "\\" {
                    advance(c)
                    index += 1
                    if index < count {
                        advance(chars[index])
                        index += 1
                    }
                } else if c == "$" && next == "{" {
                    stack.append(
                        OpenDelimiter(
                            char: "{",
                            line: line,
                            column: column,
                            isTemplateInterpolation: true
                        )
                    )
                    advance(c)
                    advance("{")
                    index += 2
                    mode = .code
                    regexAllowed = true
                } else if c == "`" {
                    mode = .code
                    regexAllowed = false
                    advance(c)
                    index += 1
                } else {
                    advance(c)
                    index += 1
                }
                if index >= count, case .templateLiteral = mode {
                    diagnostics.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: startLine,
                            column: startColumn,
                            severity: .error,
                            message: "Unterminated template literal",
                            source: "ts-scanner"
                        )
                    )
                }

            case let .regexLiteral(inCharClass):
                if c == "\\" {
                    advance(c)
                    index += 1
                    if index < count {
                        advance(chars[index])
                        index += 1
                    }
                } else if c == "[" {
                    mode = .regexLiteral(inCharClass: true)
                    advance(c)
                    index += 1
                } else if c == "]" && inCharClass {
                    mode = .regexLiteral(inCharClass: false)
                    advance(c)
                    index += 1
                } else if c == "/" && !inCharClass {
                    mode = .code
                    regexAllowed = false
                    advance(c)
                    index += 1
                } else if c == "\n" {
                    // Recover gracefully if `/` was division across lines.
                    mode = .code
                    regexAllowed = true
                    advance(c)
                    index += 1
                } else {
                    advance(c)
                    index += 1
                }

            case .code:
                if c == "/" && next == "/" {
                    mode = .lineComment
                    lastWord = ""
                    advance(c)
                    advance("/")
                    index += 2
                    continue
                }
                if c == "/" && next == "*" {
                    mode = .blockComment(startLine: line, startColumn: column)
                    lastWord = ""
                    advance(c)
                    advance("*")
                    index += 2
                    continue
                }
                if c == "'" {
                    mode = .singleQuote(startLine: line, startColumn: column)
                    lastWord = ""
                    advance(c)
                    index += 1
                    continue
                }
                if c == "\"" {
                    mode = .doubleQuote(startLine: line, startColumn: column)
                    lastWord = ""
                    advance(c)
                    index += 1
                    continue
                }
                if c == "`" {
                    mode = .templateLiteral(startLine: line, startColumn: column)
                    lastWord = ""
                    advance(c)
                    index += 1
                    continue
                }
                if c == "/" && regexAllowed && next != "/" && next != "*" {
                    mode = .regexLiteral(inCharClass: false)
                    lastWord = ""
                    advance(c)
                    index += 1
                    continue
                }

                if c == "(" || c == "[" || c == "{" {
                    stack.append(
                        OpenDelimiter(
                            char: c,
                            line: line,
                            column: column,
                            isTemplateInterpolation: false
                        )
                    )
                    regexAllowed = true
                    lastWord = ""
                } else if c == ")" || c == "]" || c == "}" {
                    let expectedOpen: Character = switch c {
                    case ")": "("
                    case "]": "["
                    default: "{"
                    }
                    if let top = stack.last, top.char == expectedOpen {
                        stack.removeLast()
                        if c == "}" && top.isTemplateInterpolation {
                            mode = .templateLiteral(startLine: top.line, startColumn: top.column)
                        } else {
                            regexAllowed = (c == "}")
                        }
                    } else if let top = stack.last {
                        let expectedClose: Character = switch top.char {
                        case "(": ")"
                        case "[": "]"
                        default: "}"
                        }
                        diagnostics.append(
                            EditorDiagnostic(
                                filePath: filePath,
                                line: line,
                                column: column,
                                severity: .error,
                                message: "Unexpected '\(c)' (expected '\(expectedClose)' for '\(top.char)' opened at line \(top.line))",
                                source: "ts-scanner"
                            )
                        )
                        if let matchIdx = stack.lastIndex(where: { $0.char == expectedOpen }) {
                            stack.removeSubrange(matchIdx..<stack.count)
                        }
                    } else {
                        diagnostics.append(
                            EditorDiagnostic(
                                filePath: filePath,
                                line: line,
                                column: column,
                                severity: .error,
                                message: "Unexpected closing '\(c)'",
                                source: "ts-scanner"
                            )
                        )
                    }
                    lastWord = ""
                } else if c.isLetter || c == "_" || c == "$" || (c.isNumber && !lastWord.isEmpty) {
                    lastWord.append(c)
                    regexAllowed = regexPrecedingKeywords.contains(lastWord)
                } else if c.isNumber {
                    lastWord = ""
                    regexAllowed = false
                } else if c.isWhitespace {
                    if !lastWord.isEmpty {
                        regexAllowed = regexPrecedingKeywords.contains(lastWord)
                    }
                } else {
                    lastWord = ""
                    regexAllowed = true
                }

                advance(c)
                index += 1
            }
        }

        switch mode {
        case let .singleQuote(startLine, startColumn),
             let .doubleQuote(startLine, startColumn):
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: startLine,
                    column: startColumn,
                    severity: .error,
                    message: "Unterminated string literal",
                    source: "ts-scanner"
                )
            )
        case let .templateLiteral(startLine, startColumn):
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: startLine,
                    column: startColumn,
                    severity: .error,
                    message: "Unterminated template literal",
                    source: "ts-scanner"
                )
            )
        case let .blockComment(startLine, startColumn):
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: startLine,
                    column: startColumn,
                    severity: .error,
                    message: "Unterminated block comment",
                    source: "ts-scanner"
                )
            )
        case .code, .lineComment, .regexLiteral:
            break
        }

        for unclosed in stack {
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: unclosed.line,
                    column: unclosed.column,
                    severity: .error,
                    message: "Unclosed '\(unclosed.char)'",
                    source: "ts-scanner"
                )
            )
        }

        return diagnostics
    }
}

// MARK: - Line-Preserving TypeScript Stripper

private enum LinePreservingTypeScriptStripper {
    static func strip(_ source: String) -> String {
        var result = stripModuleAndDeclarationBlocks(source)
        result = stripInlineAnnotations(result)
        return result
    }

    private static func stripModuleAndDeclarationBlocks(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            let atStatementStart = i == 0
                || chars[i - 1] == "\n"
                || chars[i - 1] == ";"
                || chars[i - 1] == "{"
                || chars[i - 1] == "}"
                || (chars[i - 1].isWhitespace && isLineStartBeforeWhitespace(chars, index: i - 1))

            if atStatementStart {
                if matchesKeyword(chars, at: i, keyword: "import") {
                    let afterImport = skipHorizontalWhitespace(chars, from: i + 6)
                    // Keep dynamic `import(...)` and `import.meta`.
                    if afterImport < n && chars[afterImport] != "(" && chars[afterImport] != "." {
                        let end = skipStatement(chars, from: i)
                        appendPreservingNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    }
                } else if matchesKeyword(chars, at: i, keyword: "declare") {
                    let end = skipStatement(chars, from: i)
                    appendPreservingNewlines(chars[i..<end], to: &out)
                    i = end
                    continue
                } else if matchesKeyword(chars, at: i, keyword: "export") {
                    let j = skipWhitespace(chars, from: i + 6)
                    if matchesKeyword(chars, at: j, keyword: "type") || matchesKeyword(chars, at: j, keyword: "interface") {
                        let end = matchesKeyword(chars, at: j, keyword: "interface")
                            ? skipBalancedBlock(chars, from: j)
                            : skipTypeAlias(chars, from: j)
                        appendPreservingNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    } else if j < n && (chars[j] == "{" || chars[j] == "*") {
                        let end = skipStatement(chars, from: i)
                        appendPreservingNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    } else if matchesKeyword(chars, at: j, keyword: "default") {
                        let afterDefault = skipHorizontalWhitespace(chars, from: j + 7)
                        appendPreservingNewlines(chars[i..<afterDefault], to: &out)
                        i = afterDefault
                        continue
                    } else if matchesKeyword(chars, at: j, keyword: "enum") {
                        let end = skipBalancedBlock(chars, from: j)
                        appendPreservingNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    } else {
                        // Strip `export` keyword while keeping the exported declaration on its original line.
                        let afterExport = skipHorizontalWhitespace(chars, from: i + 6)
                        appendPreservingNewlines(chars[i..<afterExport], to: &out)
                        i = afterExport
                        continue
                    }
                } else if matchesKeyword(chars, at: i, keyword: "interface") {
                    let end = skipBalancedBlock(chars, from: i)
                    appendPreservingNewlines(chars[i..<end], to: &out)
                    i = end
                    continue
                } else if matchesKeyword(chars, at: i, keyword: "type") {
                    let afterType = skipHorizontalWhitespace(chars, from: i + 4)
                    if afterType < n && isIdentStart(chars[afterType]) {
                        let end = skipTypeAlias(chars, from: i)
                        appendPreservingNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    }
                } else if matchesKeyword(chars, at: i, keyword: "enum") {
                    let afterEnum = skipHorizontalWhitespace(chars, from: i + 4)
                    if afterEnum < n && isIdentStart(chars[afterEnum]) {
                        let nameStart = afterEnum
                        var nameEnd = nameStart + 1
                        while nameEnd < n && isIdentCont(chars[nameEnd]) { nameEnd += 1 }
                        let enumName = String(chars[nameStart..<nameEnd])
                        let end = skipBalancedBlock(chars, from: i)
                        out.append(contentsOf: "var \(enumName) = {};")
                        appendOnlyNewlines(chars[i..<end], to: &out)
                        i = end
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }

        return String(out)
    }

    private static func stripInlineAnnotations(_ source: String) -> String {
        var result = source

        // Strip variable declaration types: `(const|let|var) ident: Type =`
        let varPattern = #"\b(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*[^=;{}()\n]+(?==)"#
        result = replaceOutsideLiterals(in: result, pattern: varPattern) { match, ns in
            let full = ns.substring(with: match.range)
            if let colonIdx = full.firstIndex(of: ":") {
                let prefix = String(full[..<colonIdx])
                let suffix = String(full[colonIdx...])
                return prefix + preserveNewlinesOnly(suffix)
            }
            return full
        }

        // Strip function return types: `): ReturnType {` or `): ReturnType =>`
        let retPattern = #"\)\s*:\s*[A-Za-z_$][A-Za-z0-9_$<>\[\]|&\s,\.?]*(?=\s*(?:\{|=>))"#
        result = replaceOutsideLiterals(in: result, pattern: retPattern) { match, ns in
            let full = ns.substring(with: match.range)
            return ")" + preserveNewlinesOnly(full)
        }

        // Strip parameter type annotations inside `(...)`: `(a: string, b?: Record<string, number>)`
        let paramPattern = #"([\(,]\s*[A-Za-z_$][A-Za-z0-9_$]*)\??\s*:\s*[A-Za-z_$](?:[A-Za-z0-9_$\[\]|&\s\.]|<[^>\n]*>)*(?=\s*(?:[,)=]))"#
        result = replaceOutsideLiterals(in: result, pattern: paramPattern) { match, ns in
            let full = ns.substring(with: match.range)
            let head = ns.substring(with: match.range(at: 1))
            let tail = String(full.dropFirst(head.count))
            return head + preserveNewlinesOnly(tail)
        }

        // Strip generic parameter lists on function/class declarations: `function foo<T, U>(`
        let genericDeclPattern = #"\b(function\s+[A-Za-z_$][A-Za-z0-9_$]*|class\s+[A-Za-z_$][A-Za-z0-9_$]*)\s*<[^>\n]+>(?=\s*[\(\{])"#
        result = replaceOutsideLiterals(in: result, pattern: genericDeclPattern) { match, ns in
            ns.substring(with: match.range(at: 1))
        }

        // Strip `as Type` and `satisfies Type` expressions.
        result = stripTypeAssertionKeywords(result)

        return result
    }

    private static func stripTypeAssertionKeywords(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            var didStripAssertion = false
            for keyword in ["as", "satisfies"] {
                if matchesKeyword(chars, at: i, keyword: keyword),
                   i > 0,
                   chars[i - 1].isWhitespace || chars[i - 1] == ")" || chars[i - 1] == "]" || chars[i - 1] == "}"
                {
                    let afterKeyword = i + keyword.count
                    if afterKeyword < n, chars[afterKeyword].isWhitespace {
                        let typeStart = skipWhitespace(chars, from: afterKeyword)
                        if let typeEnd = skipTypeExpression(chars, from: typeStart) {
                            while let last = out.last, last == " " || last == "\t" {
                                out.removeLast()
                            }
                            appendPreservingNewlines(chars[i..<typeEnd], to: &out)
                            i = typeEnd
                            didStripAssertion = true
                            break
                        }
                    }
                }
            }
            if didStripAssertion {
                continue
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func skipTypeExpression(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        var i = start
        guard i < n else { return nil }

        var matchedAny = false
        while i < n {
            let c = chars[i]
            if c == "{" || c == "(" || c == "[" {
                guard let end = skipBalancedPair(chars, from: i, open: c) else { break }
                i = end
                matchedAny = true
            } else if isIdentStart(c) {
                i += 1
                while i < n && (isIdentCont(chars[i]) || chars[i] == ".") {
                    i += 1
                }
                if i < n && chars[i] == "<" {
                    if let end = skipBalancedPair(chars, from: i, open: "<") {
                        i = end
                    }
                }
                matchedAny = true
            } else {
                break
            }

            while i + 1 < n && chars[i] == "[" && chars[i + 1] == "]" {
                i += 2
            }

            let next = skipWhitespace(chars, from: i)
            if next < n && (chars[next] == "|" || chars[next] == "&") {
                i = skipWhitespace(chars, from: next + 1)
                continue
            }
            break
        }

        return matchedAny ? i : nil
    }

    private static func skipBalancedPair(_ chars: [Character], from start: Int, open: Character) -> Int? {
        let close: Character = switch open {
        case "{": "}"
        case "(": ")"
        case "[": "]"
        case "<": ">"
        default: "}"
        }
        var i = start
        let n = chars.count
        guard i < n, chars[i] == open else { return nil }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == open {
                depth += 1
            } else if chars[i] == close {
                depth -= 1
                if depth == 0 {
                    return i + 1
                }
            }
            i += 1
        }
        return nil
    }

    private static func replaceOutsideLiterals(
        in source: String,
        pattern: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let literalRanges = computeLiteralAndCommentRanges(source)
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return source }

        let mutable = NSMutableString(string: source)
        for match in matches.reversed() {
            let overlapsLiteral = literalRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            if overlapsLiteral { continue }
            let replacement = transform(match, ns)
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private static func computeLiteralAndCommentRanges(_ source: String) -> [NSRange] {
        let utf16 = Array(source.utf16)
        let n = utf16.count
        var ranges: [NSRange] = []
        var i = 0

        while i < n {
            let ch = utf16[i]
            if ch == 0x22 || ch == 0x27 || ch == 0x60 {
                let quote = ch
                let start = i
                i += 1
                while i < n {
                    if utf16[i] == 0x5C {
                        i = min(n, i + 2)
                        continue
                    }
                    if utf16[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2F {
                let start = i
                i += 2
                while i < n && utf16[i] != 0x0A { i += 1 }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < n && !(utf16[i] == 0x2A && utf16[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            i += 1
        }
        return ranges
    }

    private static func skipLiteralOrComment(_ chars: [Character], at i: Int) -> Int? {
        let n = chars.count
        let c = chars[i]
        if c == "\"" || c == "'" || c == "`" {
            var j = i + 1
            while j < n {
                if chars[j] == "\\" {
                    j += 2
                    continue
                }
                if chars[j] == c {
                    return j + 1
                }
                j += 1
            }
            return n
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "/" {
            var j = i + 2
            while j < n && chars[j] != "\n" { j += 1 }
            return j
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "*" {
            var j = i + 2
            while j + 1 < n && !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
            return min(n, j + 2)
        }
        return nil
    }

    private static func skipStatement(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        var braceDepth = 0
        var parenDepth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let c = chars[i]
            if c == "{" { braceDepth += 1 }
            else if c == "}" { braceDepth = max(0, braceDepth - 1) }
            else if c == "(" { parenDepth += 1 }
            else if c == ")" { parenDepth = max(0, parenDepth - 1) }
            else if c == ";" && braceDepth == 0 && parenDepth == 0 {
                return i + 1
            } else if c == "\n" && braceDepth == 0 && parenDepth == 0 {
                return i
            }
            i += 1
        }
        return n
    }

    private static func skipBalancedBlock(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        while i < n && chars[i] != "{" {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
            } else {
                i += 1
            }
        }
        if i >= n { return n }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == "{" { depth += 1 }
            else if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return n
    }

    private static func skipTypeAlias(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        var braceDepth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let c = chars[i]
            if c == "{" { braceDepth += 1 }
            else if c == "}" {
                braceDepth = max(0, braceDepth - 1)
                if braceDepth == 0 {
                    let next = skipHorizontalWhitespace(chars, from: i + 1)
                    if next < n && chars[next] == ";" { return next + 1 }
                    return i + 1
                }
            } else if c == ";" && braceDepth == 0 {
                return i + 1
            } else if c == "\n" && braceDepth == 0 {
                let slice = String(chars[start..<i])
                if slice.contains("=") {
                    let next = skipWhitespace(chars, from: i + 1)
                    if next >= n || (chars[next] != "|" && chars[next] != "&") {
                        return i
                    }
                }
            }
            i += 1
        }
        return n
    }

    private static func isLineStartBeforeWhitespace(_ chars: [Character], index: Int) -> Bool {
        var idx = index
        while idx >= 0 && (chars[idx] == " " || chars[idx] == "\t") {
            if idx == 0 { return true }
            idx -= 1
        }
        return idx < 0 || chars[idx] == "\n" || chars[idx] == ";" || chars[idx] == "{" || chars[idx] == "}"
    }

    private static func matchesKeyword(_ chars: [Character], at i: Int, keyword: String) -> Bool {
        let k = Array(keyword)
        guard i + k.count <= chars.count else { return false }
        for idx in 0..<k.count where chars[i + idx] != k[idx] { return false }
        if i + k.count < chars.count && isIdentCont(chars[i + k.count]) { return false }
        return true
    }

    private static func skipWhitespace(_ chars: [Character], from start: Int) -> Int {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        return i
    }

    private static func skipHorizontalWhitespace(_ chars: [Character], from start: Int) -> Int {
        var i = start
        while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
        return i
    }

    private static func appendPreservingNewlines(_ slice: ArraySlice<Character>, to out: inout [Character]) {
        var hasNewline = false
        for c in slice where c == "\n" {
            out.append("\n")
            hasNewline = true
        }
        if !hasNewline {
            out.append(" ")
        }
    }

    private static func appendOnlyNewlines(_ slice: ArraySlice<Character>, to out: inout [Character]) {
        for c in slice where c == "\n" {
            out.append("\n")
        }
    }

    private static func preserveNewlinesOnly(_ text: String) -> String {
        String(text.filter { $0 == "\n" })
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    private static func isIdentCont(_ c: Character) -> Bool {
        isIdentStart(c) || c.isNumber
    }
}
