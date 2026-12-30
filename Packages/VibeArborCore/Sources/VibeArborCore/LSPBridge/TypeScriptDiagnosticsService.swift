import Darwin
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Offline TypeScript/JavaScript/JSON/JSONC/YAML syntax analyzer, context-aware completion provider,
/// and sandbox-safe workspace text search service.
public struct TypeScriptDiagnosticsService: Sendable {
    private static let supportedTSJSExtensions: Set<String> = [
        "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs",
    ]
    private static let maxSearchFileSizeBytes: Int64 = 2 * 1024 * 1024
    private static let skippedDirectoryNames: Set<String> = [
        ".git", "node_modules", ".bun",
    ]

    private let moduleCompiler: (any JSModuleCompiling)?

    /// Measures once at runtime how many header lines `JavaScriptCore`'s `new Function` wrapper prepends.
    private static let jsFunctionLineOffset: Int = {
        var maybeCtx: JSContext? = JSContext()
        guard maybeCtx != nil else { return 0 }
        defer {
            JSSession.vmTeardownLock.withLock {
                maybeCtx = nil
            }
        }
        return autoreleasepool {
            guard let ctx = maybeCtx else { return 0 }
            var reportedLine = 0
            ctx.exceptionHandler = { _, exc in
                reportedLine = Int(exc?.objectForKeyedSubscript("line")?.toInt32() ?? 0)
            }
            ctx.setObject("/*1*/\n/*2*/\nconst =;", forKeyedSubscript: "__vaProbe" as NSString)
            _ = ctx.evaluateScript("new Function(__vaProbe);")
            ctx.exceptionHandler = nil
            return reportedLine >= 3 ? (reportedLine - 3) : 0
        }
    }()

    public init(moduleCompiler: (any JSModuleCompiling)? = nil) {
        self.moduleCompiler = moduleCompiler
    }

    // MARK: - Diagnostics

    /// Analyzes a file's contents for syntax errors (OXC/JSC TS/JS/JSX, JSON/JSONC, and YAML).
    /// Returns an empty array for clean valid source files.
    public func analyze(filePath: String, content: String) -> [EditorDiagnostic] {
        let url = URL(fileURLWithPath: filePath)
        let ext = url.pathExtension.lowercased()
        let fileName = url.lastPathComponent.lowercased()

        if ext == "json" || ext == "jsonc" || ext == "webmanifest" || fileName == "bun.lock" {
            let allowJSONC = ext == "jsonc"
                || fileName == "bun.lock"
                || (ext == "json" && (fileName.hasPrefix("tsconfig") || fileName.hasPrefix("jsconfig")))
            return analyzeJSON(filePath: filePath, content: content, allowJSONC: allowJSONC)
        }

        if ext == "yml" || ext == "yaml" {
            return analyzeYAML(filePath: filePath, content: content)
        }

        guard Self.supportedTSJSExtensions.contains(ext) else {
            return []
        }

        if let moduleCompiler {
            return analyzeWithModuleCompiler(
                moduleCompiler,
                filePath: filePath,
                content: content
            )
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

    /// Returns deduplicated completion items matching `prefix` (delegates to `EditorCompletionEngine`).
    public func completions(
        for prefix: String,
        in content: String,
        filePath: String
    ) -> [EditorCompletionItem] {
        EditorCompletionEngine.completions(
            for: prefix,
            in: content,
            filePath: filePath
        )
    }

    /// Computes context-aware completions and UTF-16 replacement length at `cursorUTF16Offset`.
    public func completionResult(
        in content: String,
        cursorUTF16Offset: Int,
        filePath: String,
        workspaceRoot: String? = nil,
        explicitTrigger: Bool = false
    ) -> EditorCompletionResult {
        EditorCompletionEngine.completionResult(
            in: content,
            cursorUTF16Offset: cursorUTF16Offset,
            filePath: filePath,
            workspaceRoot: workspaceRoot,
            explicitTrigger: explicitTrigger
        )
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

    // MARK: - OXC Parser Analysis

    private struct OxcDiagnosticPayload: Decodable {
        let message: String
        let severity: String
        let line: Int
        let column: Int
    }

    private func analyzeWithModuleCompiler(
        _ compiler: any JSModuleCompiling,
        filePath: String,
        content: String
    ) -> [EditorDiagnostic] {
        let output = compiler.transform(source: content, filename: filePath, mode: .check)
        if output.exitCode == 0 {
            return []
        }

        if let jsonString = output.exportsJSON,
           let data = jsonString.data(using: .utf8),
           let payloads = try? JSONDecoder().decode([OxcDiagnosticPayload].self, from: data),
           !payloads.isEmpty
        {
            return payloads.map { payload in
                let severity: EditorDiagnosticSeverity = switch payload.severity.lowercased() {
                case "warning": .warning
                case "advice": .info
                default: .error
                }
                return EditorDiagnostic(
                    filePath: filePath,
                    line: max(1, payload.line),
                    column: max(1, payload.column),
                    severity: severity,
                    message: payload.message,
                    source: "oxc-parser"
                )
            }
        }

        let fallbackMessage = (output.error?.isEmpty == false ? output.error : nil)
            ?? "Syntax error"
        return [
            EditorDiagnostic(
                filePath: filePath,
                line: 1,
                column: 1,
                severity: .error,
                message: fallbackMessage,
                source: "oxc-parser"
            ),
        ]
    }

    // MARK: - JSON & JSONC Analysis

    private func analyzeJSON(
        filePath: String,
        content: String,
        allowJSONC: Bool
    ) -> [EditorDiagnostic] {
        if !allowJSONC,
           let strictDiagnostic = Self.findStrictJSONViolation(filePath: filePath, content: content)
        {
            return [strictDiagnostic]
        }

        let normalized = allowJSONC ? Self.stripJSONCCommentsAndTrailingCommas(content) : content
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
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

        let data = Data(normalized.utf8)
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return []
        } catch let error as NSError {
            let debugMessage = (error.userInfo[NSDebugDescriptionErrorKey] as? String)
                ?? error.localizedDescription
            let (line, column) = Self.extractJSONLocation(from: debugMessage, content: normalized)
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

    private static func findStrictJSONViolation(filePath: String, content: String) -> EditorDiagnostic? {
        let chars = Array(content)
        let n = chars.count
        var i = 0
        var line = 1
        var col = 1
        var inString = false

        func advance(_ c: Character) {
            if c == "\n" {
                line += 1
                col = 1
            } else {
                col += 1
            }
        }

        while i < n {
            let c = chars[i]
            if inString {
                if c == "\\" && i + 1 < n {
                    advance(c)
                    advance(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "\"" {
                    inString = false
                }
                advance(c)
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
            } else if c == "/" && i + 1 < n && (chars[i + 1] == "/" || chars[i + 1] == "*") {
                return EditorDiagnostic(
                    filePath: filePath,
                    line: line,
                    column: col,
                    severity: .error,
                    message: "Comments are not allowed in strict JSON",
                    source: "json-parser"
                )
            } else if c == "," {
                var lookahead = i + 1
                while lookahead < n && chars[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < n && (chars[lookahead] == "}" || chars[lookahead] == "]") {
                    return EditorDiagnostic(
                        filePath: filePath,
                        line: line,
                        column: col,
                        severity: .error,
                        message: "Trailing comma is not allowed in strict JSON",
                        source: "json-parser"
                    )
                }
            }
            advance(c)
            i += 1
        }
        return nil
    }

    /// Strips `//` line comments, `/* */` block comments, and trailing commas outside string literals
    /// while replacing stripped characters with spaces (preserving `\n`) so line/column offsets stay accurate.
    private static func stripJSONCCommentsAndTrailingCommas(_ content: String) -> String {
        let chars = Array(content)
        let n = chars.count
        var withoutComments = [Character]()
        withoutComments.reserveCapacity(n)

        var i = 0
        var inString = false
        while i < n {
            let c = chars[i]
            if inString {
                withoutComments.append(c)
                if c == "\\" && i + 1 < n {
                    withoutComments.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
                withoutComments.append(c)
                i += 1
            } else if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                withoutComments.append(" ")
                withoutComments.append(" ")
                i += 2
                while i < n && chars[i] != "\n" {
                    withoutComments.append(" ")
                    i += 1
                }
            } else if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                withoutComments.append(" ")
                withoutComments.append(" ")
                i += 2
                while i < n {
                    if chars[i] == "*" && i + 1 < n && chars[i + 1] == "/" {
                        withoutComments.append(" ")
                        withoutComments.append(" ")
                        i += 2
                        break
                    }
                    withoutComments.append(chars[i] == "\n" ? "\n" : " ")
                    i += 1
                }
            } else {
                withoutComments.append(c)
                i += 1
            }
        }

        // Remove trailing commas `,` followed only by whitespace and `}` or `]` outside string literals.
        var result = withoutComments
        inString = false
        i = 0
        while i < result.count {
            let c = result[i]
            if inString {
                if c == "\\" {
                    i += 2
                    continue
                }
                if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                i += 1
                continue
            }
            if c == "," {
                var lookahead = i + 1
                while lookahead < result.count && result[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < result.count && (result[lookahead] == "}" || result[lookahead] == "]") {
                    result[i] = " "
                }
            }
            i += 1
        }

        return String(result)
    }

    // MARK: - YAML Analysis

    private func analyzeYAML(filePath: String, content: String) -> [EditorDiagnostic] {
        YAMLScanner.scan(filePath: filePath, content: content)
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
        var maybeContext: JSContext? = JSContext()
        guard maybeContext != nil else { return [] }
        defer {
            JSSession.vmTeardownLock.withLock {
                maybeContext = nil
            }
        }
        let syntaxError: (line: Int, column: Int, message: String)? = autoreleasepool {
            guard let context = maybeContext else { return nil }
            var captured: (line: Int, column: Int, message: String)?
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
                captured = (adjustedLine, max(1, rawCol), message)
            }

            context.setObject(strippedJS, forKeyedSubscript: "__vaSource" as NSString)
            // Strictly parse with `new Function(__vaSource)` — never invoke the returned function.
            _ = context.evaluateScript("new Function(__vaSource);")
            context.exceptionHandler = nil
            return captured
        }

        guard let syntaxError else { return [] }

        // JSX syntax (e.g., `<div>...</div>`, `<>...</>`) is not native ECMAScript in `new Function`.
        // Avoid false-positive syntax errors caused solely by JSX tokens in `.tsx`/`.jsx` files.
        if isJSXFile,
           syntaxError.message.contains("Unexpected token '<'")
            || syntaxError.message.contains("Unexpected token '>'")
            || syntaxError.message.contains("Unexpected identifier"),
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
        content.range(of: #"<[A-Za-z_][A-Za-z0-9_.]*(?:\s|>|/>)|<>|</[A-Za-z_]"#, options: .regularExpression) != nil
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
}

// MARK: - Lightweight YAML Scanner

private enum YAMLScanner {
    private struct BracketEntry {
        let char: Character
        let line: Int
        let column: Int
    }

    private struct OpenQuoteState {
        let quote: Character
        let line: Int
        let column: Int
    }

    static func scan(filePath: String, content: String) -> [EditorDiagnostic] {
        var diagnostics: [EditorDiagnostic] = []
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var blockScalarIndent: Int? = nil
        var bracketStack: [BracketEntry] = []
        var openQuote: OpenQuoteState? = nil

        for (zeroBasedLine, rawLineSlice) in lines.enumerated() {
            let lineNumber = zeroBasedLine + 1
            let line = String(rawLineSlice)
            let chars = Array(line)

            if openQuote != nil {
                scanLineQuotesAndFlowBrackets(
                    chars: chars,
                    from: 0,
                    filePath: filePath,
                    lineNumber: lineNumber,
                    bracketStack: &bracketStack,
                    openQuote: &openQuote,
                    diagnostics: &diagnostics
                )
                continue
            }

            // Count leading spaces (before any tab or non-whitespace) and detect leading tabs.
            var leadingSpaces = 0
            var firstTabColumn: Int? = nil
            var firstNonWhitespaceIndex: Int? = nil

            for (idx, ch) in chars.enumerated() {
                if ch == " " {
                    if firstTabColumn == nil {
                        leadingSpaces += 1
                    }
                } else if ch == "\t" {
                    if firstTabColumn == nil {
                        firstTabColumn = idx + 1
                    }
                } else {
                    firstNonWhitespaceIndex = idx
                    break
                }
            }

            // Blank / whitespace-only line
            guard let contentStart = firstNonWhitespaceIndex else {
                continue
            }

            // Block scalar continuation check: blank lines or lines indented strictly past blockScalarIndent belong to scalar.
            if let scalarIndent = blockScalarIndent {
                if firstTabColumn == nil && leadingSpaces > scalarIndent {
                    continue
                }
                if let tabCol = firstTabColumn, tabCol - 1 > scalarIndent {
                    continue
                }
                blockScalarIndent = nil
            }

            // Comment-only line `# ...` -> ignore tab/quote/bracket checks.
            if chars[contentStart] == "#" {
                continue
            }

            // 1. Flag leading tab indentation before non-whitespace outside block scalars.
            if let tabColumn = firstTabColumn {
                diagnostics.append(
                    EditorDiagnostic(
                        filePath: filePath,
                        line: lineNumber,
                        column: tabColumn,
                        severity: .error,
                        message: "Tab indentation is not allowed in YAML",
                        source: "yaml-scanner"
                    )
                )
            }

            // Check if this line starts a block scalar (`|` or `>` at the end of a mapping/sequence value).
            if bracketStack.isEmpty && opensBlockScalar(chars: chars, from: contentStart) {
                blockScalarIndent = leadingSpaces
                continue
            }

            // 2. Scan scalar quotes & 3. flow brackets `[` / `{` across lines (handling `#` comments and `${{ ... }}`).
            scanLineQuotesAndFlowBrackets(
                chars: chars,
                from: contentStart,
                filePath: filePath,
                lineNumber: lineNumber,
                bracketStack: &bracketStack,
                openQuote: &openQuote,
                diagnostics: &diagnostics
            )
        }

        if let unclosedQuote = openQuote {
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: unclosedQuote.line,
                    column: unclosedQuote.column,
                    severity: .error,
                    message: "Unterminated quoted scalar",
                    source: "yaml-scanner"
                )
            )
        }

        for unclosed in bracketStack {
            diagnostics.append(
                EditorDiagnostic(
                    filePath: filePath,
                    line: unclosed.line,
                    column: unclosed.column,
                    severity: .error,
                    message: "Unclosed '\(unclosed.char)' in YAML flow expression",
                    source: "yaml-scanner"
                )
            )
        }

        return diagnostics
    }

    private static func opensBlockScalar(chars: [Character], from start: Int) -> Bool {
        // Strip trailing `# comment` outside quotes, then check for `: |`, `: >`, `- |`, `- >` (with optional `[+-]?[1-9]?`).
        var end = chars.count
        var inSingle = false
        var inDouble = false
        var i = start
        while i < chars.count {
            let c = chars[i]
            if inSingle {
                if c == "'" {
                    if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                    inSingle = false
                }
            } else if inDouble {
                if c == "\\" { i += 2; continue }
                if c == "\"" { inDouble = false }
            } else {
                if c == "'" { inSingle = true }
                else if c == "\"" { inDouble = true }
                else if c == "#" && (i == start || chars[i - 1].isWhitespace) {
                    end = i
                    break
                }
            }
            i += 1
        }

        var tail = end - 1
        while tail >= start && chars[tail].isWhitespace { tail -= 1 }
        guard tail >= start else { return false }

        // Skip optional chomping (`+`, `-`) and indent digit (`1`...`9`)
        if chars[tail].isNumber { tail -= 1 }
        if tail >= start && (chars[tail] == "+" || chars[tail] == "-") { tail -= 1 }
        if tail >= start && chars[tail].isNumber { tail -= 1 }
        guard tail >= start && (chars[tail] == "|" || chars[tail] == ">") else { return false }

        // Must be preceded by whitespace (after `:` or `-`) or be at `start` after `- `
        return tail > start && chars[tail - 1].isWhitespace
    }

    private static func scanLineQuotesAndFlowBrackets(
        chars: [Character],
        from start: Int,
        filePath: String,
        lineNumber: Int,
        bracketStack: inout [BracketEntry],
        openQuote: inout OpenQuoteState?,
        diagnostics: inout [EditorDiagnostic]
    ) {
        var i = start
        let n = chars.count
        var scalarCanStart = true

        if let activeQuote = openQuote {
            var closed = false
            while i < n {
                if activeQuote.quote == "\"" {
                    if chars[i] == "\\" {
                        i += 2
                        continue
                    }
                    if chars[i] == "\"" {
                        closed = true
                        i += 1
                        break
                    }
                } else {
                    if chars[i] == "'" {
                        if i + 1 < n && chars[i + 1] == "'" {
                            i += 2
                            continue
                        }
                        closed = true
                        i += 1
                        break
                    }
                }
                i += 1
            }
            if !closed {
                return
            }
            openQuote = nil
            scalarCanStart = false
        }

        while i < n {
            let c = chars[i]

            // Comment outside quotes
            if c == "#" && (i == start || chars[i - 1].isWhitespace) {
                break
            }

            // GitHub Actions / template expression `${{ ... }}`
            if c == "$" && i + 2 < n && chars[i + 1] == "{" && chars[i + 2] == "{" {
                bracketStack.append(BracketEntry(char: "{", line: lineNumber, column: i + 2))
                bracketStack.append(BracketEntry(char: "{", line: lineNumber, column: i + 3))
                i += 3
                scalarCanStart = true
                continue
            }

            if (c == "\"" || c == "'") && scalarCanStart {
                let quote = c
                let startCol = i + 1
                i += 1
                var closed = false
                while i < n {
                    if quote == "\"" {
                        if chars[i] == "\\" {
                            i += 2
                            continue
                        }
                        if chars[i] == "\"" {
                            closed = true
                            i += 1
                            break
                        }
                    } else {
                        if chars[i] == "'" {
                            if i + 1 < n && chars[i + 1] == "'" {
                                i += 2
                                continue
                            }
                            closed = true
                            i += 1
                            break
                        }
                    }
                    i += 1
                }
                if !closed {
                    openQuote = OpenQuoteState(quote: quote, line: lineNumber, column: startCol)
                    return
                }
                scalarCanStart = false
                continue
            }

            if c == "[" || c == "{" {
                bracketStack.append(BracketEntry(char: c, line: lineNumber, column: i + 1))
                scalarCanStart = true
            } else if c == "]" || c == "}" {
                let expectedOpen: Character = (c == "]") ? "[" : "{"
                if let last = bracketStack.last, last.char == expectedOpen {
                    bracketStack.removeLast()
                } else {
                    diagnostics.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: lineNumber,
                            column: i + 1,
                            severity: .error,
                            message: "Unexpected closing '\(c)' in YAML flow expression",
                            source: "yaml-scanner"
                        )
                    )
                }
                scalarCanStart = false
            } else if c == ":" && (i + 1 == n || chars[i + 1].isWhitespace) {
                scalarCanStart = true
            } else if c == "-" && i == start && (i + 1 == n || chars[i + 1].isWhitespace) {
                scalarCanStart = true
            } else if c == "," {
                scalarCanStart = true
            } else if !c.isWhitespace {
                scalarCanStart = false
            }

            i += 1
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

enum LinePreservingTypeScriptStripper {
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
        var result = stripGenericDeclarationParameters(source)
        result = stripVariableTypeAnnotations(result)
        result = stripFunctionParameterAndReturnTypes(result)
        result = stripTypeAssertionKeywords(result)
        return result
    }

    private static func stripGenericDeclarationParameters(_ source: String) -> String {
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

            if matchesKeyword(chars, at: i, keyword: "function") || matchesKeyword(chars, at: i, keyword: "class") {
                let kwLen = matchesKeyword(chars, at: i, keyword: "function") ? 8 : 5
                var j = i + kwLen
                if kwLen == 8 {
                    let ws = skipWhitespace(chars, from: j)
                    if ws < n && chars[ws] == "*" { j = ws + 1 }
                }
                let nameStart = skipWhitespace(chars, from: j)
                var nameEnd = nameStart
                if nameEnd < n && isIdentStart(chars[nameEnd]) {
                    nameEnd += 1
                    while nameEnd < n && isIdentCont(chars[nameEnd]) { nameEnd += 1 }
                }
                let angleStart = skipWhitespace(chars, from: nameEnd)
                if angleStart < n && chars[angleStart] == "<",
                   let angleEnd = skipBalancedPair(chars, from: angleStart, open: "<")
                {
                    let afterAngle = skipWhitespace(chars, from: angleEnd)
                    if afterAngle < n && (chars[afterAngle] == "(" || chars[afterAngle] == "{") {
                        out.append(contentsOf: chars[i..<nameEnd])
                        appendOnlyNewlines(chars[nameEnd..<angleEnd], to: &out)
                        i = angleEnd
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func stripVariableTypeAnnotations(_ source: String) -> String {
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

            let isVarKeyword = matchesKeyword(chars, at: i, keyword: "const")
                || matchesKeyword(chars, at: i, keyword: "let")
                || matchesKeyword(chars, at: i, keyword: "var")
            if isVarKeyword {
                let kwLen = matchesKeyword(chars, at: i, keyword: "const") ? 5 : 3
                let identStart = skipWhitespace(chars, from: i + kwLen)
                if identStart < n && isIdentStart(chars[identStart]) {
                    var identEnd = identStart + 1
                    while identEnd < n && isIdentCont(chars[identEnd]) { identEnd += 1 }
                    var afterIdent = skipWhitespace(chars, from: identEnd)
                    // Support definite assignment assertion `let x!: Type`
                    if afterIdent < n && chars[afterIdent] == "!" {
                        afterIdent = skipWhitespace(chars, from: afterIdent + 1)
                    }
                    if afterIdent < n && chars[afterIdent] == ":" {
                        let typeStart = skipWhitespace(chars, from: afterIdent + 1)
                        if let typeEnd = skipTypeExpression(chars, from: typeStart) {
                            let afterType = skipWhitespace(chars, from: typeEnd)
                            if afterType < n && chars[afterType] == "=" {
                                out.append(contentsOf: chars[i..<identEnd])
                                appendOnlyNewlines(chars[identEnd..<typeEnd], to: &out)
                                i = typeEnd
                                continue
                            }
                        }
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func stripFunctionParameterAndReturnTypes(_ source: String) -> String {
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

            if chars[i] == "(" {
                let prevWord = previousIdentifierWord(chars, before: i)
                let isControlKeyword = prevWord == "if" || prevWord == "while" || prevWord == "for"
                    || prevWord == "switch" || prevWord == "with" || prevWord == "case"

                if !isControlKeyword, let closeParen = findMatchingParen(chars, from: i) {
                    let afterClose = skipWhitespace(chars, from: closeParen + 1)
                    var returnTypeRange: Range<Int>? = nil
                    var isFuncOrArrow = false

                    if afterClose < n && chars[afterClose] == ":" {
                        let typeStart = skipWhitespace(chars, from: afterClose + 1)
                        if let typeEnd = skipTypeExpression(chars, from: typeStart) {
                            let afterType = skipWhitespace(chars, from: typeEnd)
                            if afterType < n && (chars[afterType] == "{" || (chars[afterType] == "=" && afterType + 1 < n && chars[afterType + 1] == ">")) {
                                returnTypeRange = afterClose..<typeEnd
                                isFuncOrArrow = true
                            }
                        }
                    } else if afterClose + 1 < n && chars[afterClose] == "=" && chars[afterClose + 1] == ">" {
                        isFuncOrArrow = true
                    } else if afterClose < n && chars[afterClose] == "{" {
                        isFuncOrArrow = true
                    } else if prevWord == "catch" {
                        isFuncOrArrow = true
                    } else if isPrecededByFunctionSignature(chars, beforeParen: i) {
                        isFuncOrArrow = true
                    }

                    if isFuncOrArrow {
                        let strippedParams = stripParameterTypesInsideParens(
                            chars,
                            openParen: i,
                            closeParen: closeParen
                        )
                        out.append(contentsOf: strippedParams)
                        if let retRange = returnTypeRange {
                            appendOnlyNewlines(chars[(closeParen + 1)..<retRange.upperBound], to: &out)
                            i = retRange.upperBound
                        } else {
                            i = closeParen + 1
                        }
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func stripParameterTypesInsideParens(
        _ chars: [Character],
        openParen: Int,
        closeParen: Int
    ) -> [Character] {
        var out: [Character] = ["("]
        var i = openParen + 1
        var depth = 0
        var sawTernaryQuestion = false

        while i < closeParen {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                let clampedEnd = min(skipped, closeParen)
                out.append(contentsOf: chars[i..<clampedEnd])
                i = clampedEnd
                continue
            }

            let c = chars[i]
            if c == "(" || c == "[" || c == "{" {
                depth += 1
                out.append(c)
                i += 1
                continue
            }
            if c == ")" || c == "]" || c == "}" {
                depth = max(0, depth - 1)
                out.append(c)
                i += 1
                continue
            }

            if depth == 0 {
                if c == "," {
                    sawTernaryQuestion = false
                    out.append(c)
                    i += 1
                    continue
                }
                if c == "?" {
                    let afterQ = skipWhitespace(chars, from: i + 1)
                    if afterQ < closeParen && chars[afterQ] == ":" {
                        // Optional parameter `param?: Type`
                        let typeStart = skipWhitespace(chars, from: afterQ + 1)
                        if let typeEnd = skipTypeExpression(chars, from: typeStart, stopBefore: closeParen) {
                            let afterType = skipWhitespace(chars, from: typeEnd)
                            if afterType >= closeParen || chars[afterType] == "," || chars[afterType] == "=" {
                                appendOnlyNewlines(chars[i..<typeEnd], to: &out)
                                i = typeEnd
                                continue
                            }
                        }
                    } else {
                        sawTernaryQuestion = true
                    }
                } else if c == ":" && !sawTernaryQuestion {
                    let typeStart = skipWhitespace(chars, from: i + 1)
                    if let typeEnd = skipTypeExpression(chars, from: typeStart, stopBefore: closeParen) {
                        let afterType = skipWhitespace(chars, from: typeEnd)
                        if afterType >= closeParen || chars[afterType] == "," || chars[afterType] == "=" {
                            appendOnlyNewlines(chars[i..<typeEnd], to: &out)
                            i = typeEnd
                            continue
                        }
                    }
                }
            }

            out.append(c)
            i += 1
        }

        out.append(")")
        return out
    }

    private static func findMatchingParen(_ chars: [Character], from openParen: Int) -> Int? {
        var i = openParen
        let n = chars.count
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == "(" { depth += 1 }
            else if chars[i] == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func previousIdentifierWord(_ chars: [Character], before index: Int) -> String {
        var j = index - 1
        while j >= 0 && chars[j].isWhitespace { j -= 1 }
        guard j >= 0 && isIdentCont(chars[j]) else { return "" }
        let end = j + 1
        while j >= 0 && isIdentCont(chars[j]) { j -= 1 }
        return String(chars[(j + 1)..<end])
    }

    private static func isPrecededByFunctionSignature(_ chars: [Character], beforeParen index: Int) -> Bool {
        var j = index - 1
        while j >= 0 && chars[j].isWhitespace { j -= 1 }
        if j >= 0 && isIdentCont(chars[j]) {
            let wEnd = j + 1
            while j >= 0 && isIdentCont(chars[j]) { j -= 1 }
            let word = String(chars[(j + 1)..<wEnd])
            if word == "function" { return true }
            while j >= 0 && chars[j].isWhitespace { j -= 1 }
            if j >= 0 && chars[j] == "*" {
                j -= 1
                while j >= 0 && chars[j].isWhitespace { j -= 1 }
            }
            if j >= 0 && isIdentCont(chars[j]) {
                let pEnd = j + 1
                while j >= 0 && isIdentCont(chars[j]) { j -= 1 }
                if String(chars[(j + 1)..<pEnd]) == "function" { return true }
            }
        }
        return false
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

    /// Balanced TypeScript type expression scanner supporting modifiers (`readonly`, `keyof`, `typeof`, `infer`, `unique`),
    /// object types (`{ ... }`), tuple/array types (`[ ... ]`), function/parenthesized types (`( ... ) => ...`),
    /// generics (`<...>`), literal types, type predicates (`is`), array suffixes (`[]`), unions (`|`), and intersections (`&`).
    private static func skipTypeExpression(
        _ chars: [Character],
        from start: Int,
        stopBefore limit: Int? = nil
    ) -> Int? {
        let n = min(chars.count, limit ?? chars.count)
        var i = skipWhitespace(chars, from: start, limit: n)
        guard i < n else { return nil }

        // Support leading `|` or `&` in multiline union/intersection types
        if chars[i] == "|" || chars[i] == "&" {
            i = skipWhitespace(chars, from: i + 1, limit: n)
        }

        var matchedAny = false
        while i < n {
            // Consume prefix type operators: `readonly`, `keyof`, `typeof`, `infer`, `unique`, `asserts`
            var consumedModifier = true
            while consumedModifier && i < n {
                consumedModifier = false
                for modifier in ["readonly", "keyof", "typeof", "infer", "unique", "asserts"] {
                    if matchesKeyword(chars, at: i, keyword: modifier) {
                        let afterMod = i + modifier.count
                        if afterMod < n && chars[afterMod].isWhitespace {
                            i = skipWhitespace(chars, from: afterMod, limit: n)
                            consumedModifier = true
                            break
                        }
                    }
                }
            }
            guard i < n else { break }

            let c = chars[i]
            if c == "{" || c == "[" {
                guard let end = skipBalancedPair(chars, from: i, open: c, limit: n) else { break }
                i = end
                matchedAny = true
            } else if c == "(" {
                guard let end = skipBalancedPair(chars, from: i, open: "(", limit: n) else { break }
                i = end
                matchedAny = true
                let afterParen = skipWhitespace(chars, from: i, limit: n)
                if afterParen + 1 < n && chars[afterParen] == "=" && chars[afterParen + 1] == ">" {
                    let retStart = skipWhitespace(chars, from: afterParen + 2, limit: n)
                    if let retEnd = skipTypeExpression(chars, from: retStart, stopBefore: n) {
                        i = retEnd
                        break
                    }
                }
            } else if c == "\"" || c == "'" || c == "`" {
                guard let end = skipLiteralOrComment(chars, at: i), end <= n else { break }
                i = end
                matchedAny = true
            } else if c.isNumber || (c == "-" && i + 1 < n && chars[i + 1].isNumber) {
                i += 1
                while i < n && (chars[i].isNumber || chars[i] == "." || chars[i] == "_" || chars[i] == "n") {
                    i += 1
                }
                matchedAny = true
            } else if isIdentStart(c) {
                i += 1
                while i < n && (isIdentCont(chars[i]) || chars[i] == ".") {
                    i += 1
                }
                let afterIdent = skipWhitespace(chars, from: i, limit: n)
                if afterIdent < n && chars[afterIdent] == "<" {
                    if let end = skipBalancedPair(chars, from: afterIdent, open: "<", limit: n) {
                        i = end
                    }
                }
                matchedAny = true

                // Support type predicates `param is Type`
                let maybeIs = skipWhitespace(chars, from: i, limit: n)
                if maybeIs < n && matchesKeyword(chars, at: maybeIs, keyword: "is") {
                    let afterIs = maybeIs + 2
                    if afterIs < n && chars[afterIs].isWhitespace {
                        let predStart = skipWhitespace(chars, from: afterIs, limit: n)
                        if let predEnd = skipTypeExpression(chars, from: predStart, stopBefore: n) {
                            i = predEnd
                            break
                        }
                    }
                }
            } else {
                break
            }

            // Consume array suffixes `[]` (and optional indexed access `['key']` / `[number]`)
            while true {
                let wsIdx = skipWhitespace(chars, from: i, limit: n)
                if wsIdx + 1 < n && chars[wsIdx] == "[" && chars[wsIdx + 1] == "]" {
                    i = wsIdx + 2
                } else {
                    break
                }
            }

            let next = skipWhitespace(chars, from: i, limit: n)
            if next < n && (chars[next] == "|" || chars[next] == "&") {
                i = skipWhitespace(chars, from: next + 1, limit: n)
                continue
            }
            break
        }

        return matchedAny ? i : nil
    }

    private static func skipBalancedPair(
        _ chars: [Character],
        from start: Int,
        open: Character,
        limit: Int? = nil
    ) -> Int? {
        let close: Character = switch open {
        case "{": "}"
        case "(": ")"
        case "[": "]"
        case "<": ">"
        default: "}"
        }
        var i = start
        let n = min(chars.count, limit ?? chars.count)
        guard i < n, chars[i] == open else { return nil }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = min(n, skipped)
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

    private static func skipWhitespace(_ chars: [Character], from start: Int, limit: Int) -> Int {
        var i = start
        while i < limit && chars[i].isWhitespace { i += 1 }
        return i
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

    private static func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    private static func isIdentCont(_ c: Character) -> Bool {
        isIdentStart(c) || c.isNumber
    }
}
